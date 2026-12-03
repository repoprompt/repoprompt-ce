import Combine
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptHTTPProviders
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import SwiftUI

#if DEBUG
    private var oracleViewModelDebugLoggingEnabled = false
#endif

private func oracleViewModelDebugLog(_ message: @autoclosure () -> String) {
    #if DEBUG
        guard oracleViewModelDebugLoggingEnabled else { return }
        print("[OracleViewModel] \(message())")
    #endif
}

/// MessageReaper - Gradually releases messages to prevent UI stalls
@MainActor
protocol MessageReaperTimerFactory {
    func makeRepeatingTimer(
        interval: TimeInterval,
        block: @escaping (Timer) -> Void
    ) -> Timer
}

private struct DefaultMessageReaperTimerFactory: MessageReaperTimerFactory {
    func makeRepeatingTimer(
        interval: TimeInterval,
        block: @escaping (Timer) -> Void
    ) -> Timer {
        Timer.scheduledTimer(withTimeInterval: interval, repeats: true, block: block)
    }
}

@MainActor
private final class MessageReaperState {
    private var bins: [[AIChatMessage]] = []
    private var timer: Timer?
    private var timerChunkSize = 0
    private let timerFactory: any MessageReaperTimerFactory

    /// Minimum tick interval to prevent busy-loop when interval=0.0 is passed
    private static let minTickInterval: TimeInterval = 1.0 / 60.0 // ~16ms

    init(timerFactory: any MessageReaperTimerFactory) {
        self.timerFactory = timerFactory
    }

    deinit {
        timer?.invalidate()
    }

    func drain(
        _ source: inout [AIChatMessage],
        chunkSize: Int = 64,
        interval: TimeInterval = 0.0
    ) {
        guard !source.isEmpty else { return }
        var old = [AIChatMessage]()
        swap(&old, &source) // O(1) – UI becomes responsive immediately
        bins.append(old)
        startTimerIfNeeded(chunkSize: chunkSize, interval: interval)
    }

    private func startTimerIfNeeded(chunkSize: Int, interval: TimeInterval) {
        guard timer == nil else { return }
        timerChunkSize = max(1, chunkSize)
        // Sanitize interval and enforce minimum to prevent busy-loop
        let sanitized = interval.isFinite ? interval : 0
        let tickInterval = max(Self.minTickInterval, max(0.0, sanitized))
        let newTimer = timerFactory.makeRepeatingTimer(interval: tickInterval) { [state = self] timer in
            MainActor.assumeIsolated {
                state.handleDrainTimer(timer)
            }
        }
        newTimer.tolerance = tickInterval * 0.2 // Reduce energy churn
        timer = newTimer
    }

    private func handleDrainTimer(_ timer: Timer) {
        guard !bins.isEmpty else {
            timer.invalidate()
            self.timer = nil
            return
        }

        var bucket = bins.removeLast()
        let n = min(timerChunkSize, bucket.count)

        // Proactively shrink heavy fields before deallocation
        for i in 0 ..< n {
            var message = bucket[i]
            message.makeLightweight()
            bucket[i] = message
        }

        // Keep deallocation bounded to a small slice per tick
        autoreleasepool {
            bucket.removeFirst(n)
        }

        if !bucket.isEmpty {
            bins.append(bucket)
        } else if bins.isEmpty {
            timer.invalidate()
            self.timer = nil
        }
    }
}

@MainActor
final class MessageReaper {
    private let state: MessageReaperState

    convenience init() {
        self.init(timerFactory: DefaultMessageReaperTimerFactory())
    }

    init(timerFactory: any MessageReaperTimerFactory) {
        state = MessageReaperState(timerFactory: timerFactory)
    }

    func drain(
        _ source: inout [AIChatMessage],
        chunkSize: Int = 64,
        interval: TimeInterval = 0.0
    ) {
        state.drain(&source, chunkSize: chunkSize, interval: interval)
    }
}

/// High-level modes a chat turn can operate in.
enum ChatMode: String, Codable {
    case chat
    case plan
    case review

    init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        switch rawValue {
        case "plan": self = .plan
        case "review": self = .review
        case "chat", "edit": self = .chat
        default: self = .chat
        }
    }

    /// Human-readable description for logging / UI.
    var description: String {
        switch self {
        case .chat: "Standard conversation mode"
        case .plan: "High-level planning (read-only)"
        case .review: "Code review mode (diff-focused, no edits)"
        }
    }
}

/// Stores ephemeral message state that shouldn't be cleared when the messages array is cleared
@MainActor
class EphemeralMessageState {
    /// Maps message IDs to their reasoning content
    private var reasoningContentMap: [UUID: String] = [:]

    /// Get reasoning content for a message with guard for nil UUID
    func reasoningContent(for messageId: UUID?) -> String {
        guard let id = messageId else {
            #if DEBUG
                print("Warning: Attempted to access reasoning content with nil messageId")
            #endif
            return ""
        }
        return reasoningContentMap[id] ?? ""
    }

    /// Set reasoning content for a message with guards for nil UUID and content
    func setReasoningContent(_ content: String?, for messageId: UUID?) {
        guard let id = messageId else {
            #if DEBUG
                print("Warning: Attempted to set reasoning content with nil messageId")
            #endif
            return
        }

        // If content is nil, treat it as removing the content
        if content == nil {
            reasoningContentMap.removeValue(forKey: id)
            return
        }

        reasoningContentMap[id] = ReasoningTextFormatter.normalize(content!)
    }

    /// Append to existing reasoning content with guards
    func appendReasoningContent(_ delta: String?, for messageId: UUID?) {
        guard let id = messageId else {
            #if DEBUG
                print("Warning: Attempted to append reasoning content with nil messageId")
            #endif
            return
        }

        // Don't append nil or empty strings
        guard let delta, !delta.isEmpty else {
            return
        }

        let updated = reasoningContentMap[id, default: ""] + delta
        reasoningContentMap[id] = ReasoningTextFormatter.normalize(updated)
    }

    /// Clear all ephemeral state (optional, for memory management)
    func clearAll() {
        reasoningContentMap.removeAll()
    }

    /// Clear state for a specific message with guard for nil UUID
    func clear(for messageId: UUID?) {
        guard let id = messageId else {
            #if DEBUG
                print("Warning: Attempted to clear reasoning content with nil messageId")
            #endif
            return
        }
        reasoningContentMap.removeValue(forKey: id)
    }

    /// Utility method to check if content exists for a message
    func hasContent(for messageId: UUID?) -> Bool {
        guard let id = messageId else { return false }
        return reasoningContentMap[id] != nil
    }
}

// MARK: - Message Finalisation Hub

struct OracleMessageLifecycleActivityEvent: Equatable {
    enum Kind: String {
        case streamActivity = "stream_activity"
        case streamInactivityWatchdogFired = "stream_inactivity_watchdog_fired"
        case finalizationWatchdogArmed = "finalization_watchdog_armed"
        case finalizationWatchdogFired = "finalization_watchdog_fired"
        case finalizationWatchdogCancelled = "finalization_watchdog_cancelled"
        case providerStopObserved = "provider_stop_observed"
        case finalizationStarted = "finalization_started"
        case finalizationCompleted = "finalization_completed"
        case streamCancelled = "stream_cancelled"
        case streamFailed = "stream_failed"
    }

    let kind: Kind

    var resetsInactivityTimeout: Bool {
        switch kind {
        case .streamActivity,
             .streamInactivityWatchdogFired,
             .providerStopObserved,
             .finalizationStarted,
             .finalizationCompleted,
             .streamCancelled,
             .streamFailed:
            true
        case .finalizationWatchdogArmed,
             .finalizationWatchdogFired,
             .finalizationWatchdogCancelled:
            false
        }
    }

    var entersFinalization: Bool {
        switch kind {
        case .streamInactivityWatchdogFired,
             .providerStopObserved,
             .finalizationStarted,
             .finalizationCompleted,
             .streamCancelled,
             .streamFailed:
            true
        case .streamActivity,
             .finalizationWatchdogArmed,
             .finalizationWatchdogFired,
             .finalizationWatchdogCancelled:
            false
        }
    }

    var message: String {
        switch kind {
        case .streamActivity:
            "Oracle stream activity observed"
        case .streamInactivityWatchdogFired:
            "Oracle stream inactivity watchdog fired"
        case .finalizationWatchdogArmed:
            "Oracle finalization watchdog armed"
        case .finalizationWatchdogFired:
            "Oracle finalization watchdog fired"
        case .finalizationWatchdogCancelled:
            "Oracle finalization watchdog cancelled"
        case .providerStopObserved:
            "Oracle provider stop observed"
        case .finalizationStarted:
            "Oracle message finalization started"
        case .finalizationCompleted:
            "Oracle message finalization completed"
        case .streamCancelled:
            "Oracle stream cancellation entered finalization"
        case .streamFailed:
            "Oracle stream failure entered finalization"
        }
    }
}

actor MessageFinalisationHub {
    private struct WaiterKey: Hashable {
        let messageID: UUID
        let waiterID: UUID
    }

    private var waiters: [UUID: [UUID: CheckedContinuation<Void, Never>]] = [:]
    private var cancelledWaiters: Set<WaiterKey> = []
    private var completedOutcomes: [UUID: OracleMessageFinalizationOutcome] = [:]

    func register(
        _ id: UUID,
        waiterID: UUID,
        cont: CheckedContinuation<Void, Never>
    ) {
        let key = WaiterKey(messageID: id, waiterID: waiterID)
        if completedOutcomes[id] != nil || cancelledWaiters.remove(key) != nil {
            cont.resume()
            return
        }
        waiters[id, default: [:]][waiterID] = cont
    }

    func fulfil(_ id: UUID, outcome: OracleMessageFinalizationOutcome) {
        if completedOutcomes[id] == nil {
            completedOutcomes[id] = outcome
        }
        cancelledWaiters = Set(cancelledWaiters.filter { $0.messageID != id })
        guard let list = waiters.removeValue(forKey: id) else { return }
        for continuation in list.values {
            continuation.resume()
        }
    }

    /// Cancels only the requesting task's waiter. Message completion remains authoritative
    /// for every other current or future waiter.
    func cancel(_ id: UUID, waiterID: UUID) {
        guard completedOutcomes[id] == nil else { return }
        if let continuation = waiters[id]?.removeValue(forKey: waiterID) {
            if waiters[id]?.isEmpty == true {
                waiters.removeValue(forKey: id)
            }
            continuation.resume()
        } else {
            cancelledWaiters.insert(WaiterKey(messageID: id, waiterID: waiterID))
        }
    }

    func isCompleted(_ id: UUID) -> Bool {
        completedOutcomes[id] != nil
    }

    func outcome(for id: UUID) -> OracleMessageFinalizationOutcome? {
        completedOutcomes[id]
    }

    /// Clean up any orphaned waiters (safety mechanism)
    func cleanup() {
        let allWaiters = waiters.values.flatMap(\.values)
        waiters.removeAll()
        cancelledWaiters.removeAll()
        for continuation in allWaiters {
            continuation.resume()
        }
    }
}

private struct SessionRunState {
    var pendingAttachmentPreparationID: UUID?
    var activeQueryId: UUID?
    var activeStreamId: ChatStreamID?
    var isStreaming: Bool {
        activeQueryId != nil && activeStreamId != nil
    }
}

enum ChatSessionScope: String, CaseIterable, Identifiable {
    case activeTabOnly
    case all
    case unassigned

    var id: String {
        rawValue
    }

    var label: String {
        switch self {
        case .activeTabOnly:
            "This Tab"
        case .all:
            "All"
        case .unassigned:
            "Unassigned"
        }
    }
}

@MainActor
class OracleViewModel: ObservableObject {
    let restorePerfRecorder: any WorkspaceRestorePerfRecording
    @Published var messages: [AIChatMessage] = []
    @Published private(set) var streamingSessions: Set<UUID> = []
    private let transcriptChanges = PassthroughSubject<UUID, Never>()
    @Published var oracleGroupPresentations: [OracleGroupPresentation.Key: OracleGroupPresentation] = [:]
    @Published private(set) var currentQueryId: UUID?

    /// Per-session stream state
    private var runStateBySession: [UUID: SessionRunState] = [:]

    /// Per-message routing
    private var sessionIDByMessageId: [UUID: UUID] = [:]

    /// Per-session messages
    private var messageStore: [UUID: [AIChatMessage]] = [:]

    /// Per-session sequence numbering
    private var nextSequenceIndexBySession: [UUID: Int] = [:]

    /// Maps AI message/query IDs to the underlying AIQueriesService stream IDs for targeted cancellation.
    private var streamIDsByQueryId: [UUID: ChatStreamID] = [:]

    /// Stores ephemeral message state that persists even when messages array is cleared
    let ephemeralState = EphemeralMessageState()

    /// Gradual message cleanup to prevent UI stalls
    private let messageReaper = MessageReaper()

    /// A subject for programmatic text updates
    let programmaticSetText = PassthroughSubject<String, Never>()

    /// An ephemeral dictionary to remember typed drafts across tab changes / onDisappear
    private var ephemeralDrafts: [UUID: String] = [:]
    /// The original Chat record created by a presentation callback, never a restored record.
    private var implicitDefaultChat: ChatSession?

    /// Add a flag to signal focusing the input field
    @Published var focusInputField: Bool = false

    // Additional published properties
    @Published var debugMode: Bool = false
    @Published var isNewChat: Bool = false
    @Published var inputText: String = ""
    // NEW: flag to mute costly token recalcs while we bulk-append messages
    private var isBatchLoadingMessages = false

    // NEW: Skip the *first* autosave that occurs right after a workspace
    //       switch creates its implicit "New Chat".
    private var skipAutosaveCurrentSessionOnce: Bool = false

    /// Guard against tab-change reentry while switching sessions.
    private var isSwitchingTabsForSession: Bool = false

    // Sessions pinned in memory (e.g. MCP tool calls building a reply).
    private var pinnedSessionRefCounts: [UUID: Int] = [:]
    private var recentDisplayedSessionIDs: [UUID] = []
    private let recentDisplayedSessionLimit = 2
    private var sessionSwitchGeneration: Int = 0
    private var workspaceChatSessionLoadGeneration: UInt64 = 0
    private var chatSessionCatalogWorkspaceID: UUID?
    private var chatSessionCatalogStoragePath: URL?
    private let workspaceSwitchChatStubLoadConcurrency = ContentReadConcurrencyCapacity.maximumConcurrentReads

    /// Session management
    @Published var sessions: [ChatSession] = [] {
        didSet {
            pruneOracleGroupPresentations()
            refreshSessionLists()
        }
    }

    @Published var currentSessionID: UUID? {
        didSet {
            syncMCPGlobalsForCurrentSession()
        }
    }

    @Published private(set) var sessionSwitchInProgressID: UUID?
    @Published private(set) var activeTabSessions: [ChatSession] = []
    @Published var sessionScope: ChatSessionScope = .activeTabOnly {
        didSet {
            refreshVisibleSessions()
        }
    }

    @Published private(set) var visibleSessions: [ChatSession] = []
    @Published private(set) var sessionOperationError: String?

    struct MCPSessionUIState: Equatable {
        var modelInfo: String
        var overrideModelName: String?
        var overrideChatPresetName: String?
    }

    // MCP control state - ephemeral, per session, cleared after each AI response
    @Published var mcpModelInfo: String?
    @Published var mcpOverrideChatPresetName: String?
    @Published var mcpOverrideModelName: String?
    private var mcpUIStateBySession: [UUID: MCPSessionUIState] = [:]

    /// Token tracking for UI
    @Published private(set) var tokenDisplayText: String = ""
    // NEW: live estimate for the *next* user prompt
    @Published private(set) var upcomingInputTokenText: String = ""

    @MainActor
    private func syncMCPGlobalsForCurrentSession() {
        guard let sessionID = currentSessionID else {
            mcpModelInfo = nil
            mcpOverrideChatPresetName = nil
            mcpOverrideModelName = nil
            return
        }
        let state = mcpUIStateBySession[sessionID]
        mcpModelInfo = state?.modelInfo
        mcpOverrideChatPresetName = state?.overrideChatPresetName
        mcpOverrideModelName = state?.overrideModelName
    }

    @MainActor
    func setMCPSessionUIState(_ state: MCPSessionUIState, for sessionID: UUID) {
        mcpUIStateBySession[sessionID] = state
        if sessionID == currentSessionID {
            syncMCPGlobalsForCurrentSession()
        }
    }

    @MainActor
    func clearMCPSessionUIState(for sessionID: UUID) {
        mcpUIStateBySession.removeValue(forKey: sessionID)
        if sessionID == currentSessionID {
            syncMCPGlobalsForCurrentSession()
        }
    }

    /// Estimate tokens for the conversation history that will actually be
    /// re-sent with the next prompt.  This follows the same compression rules
    /// used in `buildConversationEntries()`.
    private func estimateHistoryTokens() -> Int {
        guard let sessionID = currentSessionID else { return 0 }
        let entries = buildConversationEntries(for: sessionID)
        return entries.reduce(0) { partial, entry in
            partial + TokenCalculationService.estimateTokens(for: entry.content)
        }
    }

    @MainActor
    private func updateUpcomingInputTokenText() {
        // Cancel any previous run
        upcomingTokenEstimateTask?.cancel()

        // Quick snapshot
        let inputTextSnap = inputText
        let promptTextTokensSnap = TokenCalculationService.estimateTokens(for: promptViewModel.promptText)
        let duplicateFactorSnap = promptViewModel.duplicateUserInstructionsAtTop ? 2 : 1

        // Capture conversation entries on the MainActor so we avoid hops later
        let entriesSnap = currentSessionID.map { buildConversationEntries(for: $0) } ?? []

        let task = Task.detached { [weak self, entriesSnap] in
            guard let self else { return }

            // Use chat preset's configuration for accurate token count
            let basePromptTokensSnap = await promptViewModel.calculateTokensForChatContext()

            // History tokens (only the portion that will be re-sent)
            let historyTokens = entriesSnap.reduce(0) {
                $0 + TokenCalculationService.estimateTokens(for: $1.content)
            }

            // User input
            let inputTokens = TokenCalculationService.estimateTokens(for: inputTextSnap)

            // Base prompt minus duplicated user-instruction section(s)
            var basePrompt = basePromptTokensSnap
            basePrompt -= promptTextTokensSnap * duplicateFactorSnap
            basePrompt = max(basePrompt, 0)

            // Grand total
            let total = basePrompt + historyTokens + inputTokens

            func fmt(_ n: Int) -> String {
                let k = Double(n) / 1000
                return k.truncatingRemainder(dividingBy: 1) == 0
                    ? String(format: "%.0f", k)
                    : String(format: "%.1f", k)
            }
            let display = "Next msg: ~\(fmt(total))k tokens"

            await MainActor.run {
                self.upcomingInputTokenText = display
                // done
                self.upcomingTokenEstimateTask = nil
            }
        }
        upcomingTokenEstimateTask = task
    }

    // NEW: keep references to background calculations so we can cancel them
    private var latestTokenCountsTask: Task<Void, Never>?
    private var upcomingTokenEstimateTask: Task<Void, Never>?
    private struct TrackedAutosave {
        let sessionID: UUID
        let task: Task<Void, Never>
    }

    private struct PhysicalOracleWork {
        let producer: Task<Void, Never>
        var streamID: ChatStreamID?
    }

    private var autosaveTasksByWorkspaceID: [UUID: [UUID: TrackedAutosave]] = [:]
    private var physicalOracleWork: [UUID: PhysicalOracleWork] = [:]

    /// Store Combine cancellables
    private var cancellables = Set<AnyCancellable>()
    private var activeComposeTabChangedSubscription: AnyCancellable?

    /// Token for tab-close listener (to remove on deinit if needed)
    private var tabCloseListenerToken: UUID?

    var currentSession: ChatSession? {
        guard let id = currentSessionID else { return nil }
        return sessions.first { $0.id == id }
    }

    @MainActor
    private func refreshSessionLists() {
        refreshActiveTabSessions()
        refreshVisibleSessions()
        refreshActiveChatTabs()
    }

    @MainActor
    private func refreshActiveTabSessions() {
        guard let tabID = promptViewModel.activeComposeTabID else {
            activeTabSessions = sessions
            return
        }
        activeTabSessions = sessions.filter { $0.composeTabID == tabID }
    }

    @MainActor
    private func refreshVisibleSessions() {
        switch sessionScope {
        case .activeTabOnly:
            visibleSessions = activeTabSessions
        case .all:
            visibleSessions = sessions
        case .unassigned:
            visibleSessions = sessions.filter { $0.composeTabID == nil }
        }
    }

    @MainActor
    private var windowOwnedStreamingSessions: Set<UUID> {
        streamingSessions.filter { liveOracleTurns[$0]?.ownedByWindow != false }
    }

    @MainActor
    private func refreshActiveChatTabs() {
        let owned = windowOwnedStreamingSessions
        guard !owned.isEmpty else {
            workspaceManager.setActiveChatTabs(Set<UUID>())
            return
        }
        let tabs: Set<UUID> = Set(sessions.compactMap { session in
            guard owned.contains(session.id) else { return nil }
            return session.composeTabID
        })
        workspaceManager.setActiveChatTabs(tabs)
    }

    @MainActor
    func sessions(forTabID tabID: UUID?) -> [ChatSession] {
        guard let tabID else { return sessions }
        return sessions.filter { $0.composeTabID == tabID }
    }

    @MainActor
    func resolveExactSessionForPopover(
        chatID rawID: String,
        workspaceID: UUID,
        tabID: UUID
    ) async -> ChatSession? {
        let trimmedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty,
              workspaceManager.activeWorkspaceID == workspaceID,
              let workspace = workspaceManager.activeWorkspace,
              workspace.id == workspaceID
        else { return nil }

        let targetUUID = UUID(uuidString: trimmedID)
        func matchesIdentity(_ session: ChatSession) -> Bool {
            if let targetUUID {
                return session.id == targetUUID
            }
            return session.shortID == trimmedID
        }
        func matchesRequestedTab(_ session: ChatSession) -> Bool {
            matchesIdentity(session)
                && session.workspaceID == workspaceID
                && session.composeTabID == tabID
        }
        func stableScopedSession(_ loaded: ChatSession) -> ChatSession? {
            guard matchesRequestedTab(loaded), workspaceManager.activeWorkspaceID == workspaceID else { return nil }
            if let registered = sessions.first(where: { $0.id == loaded.id }) {
                return matchesRequestedTab(registered) ? registered : nil
            }
            sessions.append(loaded)
            return loaded
        }

        let initialIdentityMatches = sessions.filter(matchesIdentity)
        let initialScopedMatches = initialIdentityMatches.filter(matchesRequestedTab)
        guard initialScopedMatches.count <= 1 else { return nil }
        if targetUUID != nil, let inMemory = initialScopedMatches.first {
            guard initialIdentityMatches.count == 1,
                  let loaded = await ensureSessionLoadedForBackground(inMemory),
                  matchesRequestedTab(loaded)
            else { return nil }
            return stableScopedSession(loaded)
        }
        if targetUUID != nil, !initialIdentityMatches.isEmpty { return nil }

        let persistedLookup: ChatSessionLookupResult
        do {
            persistedLookup = try await chatData.findSessionResult(
                for: workspace,
                id: trimmedID,
                composeTabID: tabID
            )
        } catch {
            return nil
        }
        guard workspaceManager.activeWorkspaceID == workspaceID else { return nil }
        let persisted: ChatSession?
        switch persistedLookup {
        case .notFound:
            persisted = nil
        case let .unique(session):
            persisted = session
        case .ambiguous:
            return nil
        }
        if let persisted, !matchesRequestedTab(persisted) { return nil }

        let refreshedIdentityMatches = sessions.filter(matchesIdentity)
        let refreshedScopedMatches = refreshedIdentityMatches.filter(matchesRequestedTab)
        guard refreshedScopedMatches.count <= 1 else { return nil }
        if let persisted,
           refreshedIdentityMatches.contains(where: { $0.id == persisted.id && !matchesRequestedTab($0) })
        {
            return nil
        }
        if let inMemory = refreshedScopedMatches.first {
            guard persisted.map({ $0.id == inMemory.id }) ?? true,
                  let loaded = await ensureSessionLoadedForBackground(inMemory),
                  matchesRequestedTab(loaded)
            else { return nil }
            return stableScopedSession(loaded)
        }
        if targetUUID != nil, !refreshedIdentityMatches.isEmpty { return nil }
        guard let persisted else { return nil }

        sessions.append(persisted)
        guard let loaded = await ensureSessionLoadedForBackground(persisted), matchesRequestedTab(loaded) else {
            return nil
        }
        return stableScopedSession(loaded)
    }

    var isAnySessionStreaming: Bool {
        !streamingSessions.isEmpty
    }

    @MainActor
    func isSessionStreaming(_ sessionID: UUID?) -> Bool {
        guard let sessionID else { return false }
        return streamingSessions.contains(sessionID)
    }

    @MainActor
    func messagesSnapshot(for sessionID: UUID?) -> [AIChatMessage] {
        guard let sessionID else { return messages }
        if let turn = liveOracleTurns[sessionID] { return turn.messages }
        if let storedMessages = messageStore[sessionID] {
            return storedMessages
        }
        if currentSessionID == sessionID {
            return messages
        }
        return []
    }

    func transcriptChanges(for sessionID: UUID?) -> AnyPublisher<UUID, Never> {
        transcriptChanges.filter { $0 == sessionID }.eraseToAnyPublisher()
    }

    @MainActor
    @discardableResult
    func ensureSessionMessagesLoaded(_ sessionID: UUID) async -> Bool {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return false }
        return await ensureSessionLoadedForBackground(session) != nil
    }

    @MainActor
    func liveMessageCount(for sessionID: UUID?) -> Int? {
        guard let sessionID else { return nil }

        let persistedCount = sessions.first(where: { $0.id == sessionID })?.effectiveMessageCount

        if let storedMessages = messageStore[sessionID] {
            if !storedMessages.isEmpty {
                return storedMessages.count
            }
            if let persistedCount {
                return max(storedMessages.count, persistedCount)
            }
            if currentSessionID == sessionID {
                return messages.count
            }
            return storedMessages.count
        }

        if currentSessionID == sessionID {
            return messages.count
        }

        return persistedCount
    }

    @MainActor
    func activeQueryId(for sessionID: UUID) -> UUID? {
        runStateBySession[sessionID]?.activeQueryId
    }

    @MainActor
    private func recomputeWorkspaceBusyAndFontFreeze() {
        let anyStreaming = !streamingSessions.isEmpty
        workspaceManager.isChatBusy = !windowOwnedStreamingSessions.isEmpty
        refreshActiveChatTabs()

        if anyStreaming {
            FontScaleManager.shared.freeze()
        } else {
            FontScaleManager.shared.unfreeze()
        }
    }

    @MainActor
    private func ensureSessionStorage(_ sessionID: UUID) {
        if messageStore[sessionID] == nil { messageStore[sessionID] = [] }
        if runStateBySession[sessionID] == nil { runStateBySession[sessionID] = SessionRunState() }
        if nextSequenceIndexBySession[sessionID] == nil { nextSequenceIndexBySession[sessionID] = 0 }
    }

    @MainActor
    private func withSessionMessages(_ sessionID: UUID, _ mutate: (inout [AIChatMessage]) -> Void) {
        ensureSessionStorage(sessionID)
        var arr = messageStore[sessionID] ?? []
        let oldCount = arr.count
        mutate(&arr)
        // Pill eligibility depends on whether a lane has messages. In-place reply
        // updates only need to wake the transcript subscribed to this session.
        if currentSessionID != sessionID, arr.count != oldCount {
            objectWillChange.send()
        }
        messageStore[sessionID] = arr
        if currentSessionID == sessionID {
            messages = arr
        }
        transcriptChanges.send(sessionID)
    }

    @MainActor
    private func sessionNeedsMessageLoad(_ session: ChatSession) -> Bool {
        guard !session.isListStub else { return true }
        guard let storedMessages = messageStore[session.id] else { return true }
        return storedMessages.isEmpty && session.effectiveMessageCount > 0
    }

    @MainActor
    private func setDisplayedSession(_ sessionID: UUID) {
        messages = messageStore[sessionID] ?? []
        currentQueryId = runStateBySession[sessionID]?.activeQueryId
        noteRecentlyDisplayedSession(sessionID)
    }

    @MainActor
    private func noteRecentlyDisplayedSession(_ sessionID: UUID) {
        recentDisplayedSessionIDs.removeAll { $0 == sessionID }
        recentDisplayedSessionIDs.insert(sessionID, at: 0)
        if recentDisplayedSessionIDs.count > recentDisplayedSessionLimit {
            recentDisplayedSessionIDs.removeSubrange(recentDisplayedSessionLimit...)
        }
    }

    // MARK: - Tab-Scoped Focus

    /// Focus a chat session that belongs to the given compose tab.
    /// Unlike `switchToSession`, this **never switches compose tabs** and
    /// silently returns if the session doesn't belong to `tabID`.
    /// Use from Oracle / Agent-mode UI that should stay on the current tab.
    @MainActor
    func focusSession(_ sessionID: UUID, forTab tabID: UUID, setActiveForTab: Bool = true) async {
        guard let session = sessions.first(where: { $0.id == sessionID }),
              session.composeTabID == tabID else { return }
        // Reuse normal focus but suppress compose-tab switching via the
        // existing isSwitchingTabsForSession guard.
        let saved = isSwitchingTabsForSession
        isSwitchingTabsForSession = true
        defer { isSwitchingTabsForSession = saved }
        await switchToSession(sessionID, setActiveForTab: setActiveForTab)
    }

    @MainActor
    func pinSession(_ sessionID: UUID) {
        pinnedSessionRefCounts[sessionID, default: 0] += 1
    }

    @MainActor
    func unpinSession(_ sessionID: UUID) {
        let newCount = (pinnedSessionRefCounts[sessionID] ?? 0) - 1
        if newCount <= 0 {
            pinnedSessionRefCounts.removeValue(forKey: sessionID)
        } else {
            pinnedSessionRefCounts[sessionID] = newCount
        }
        unloadNonCurrentSessions()
    }

    @MainActor
    private func isSessionPinned(_ sessionID: UUID) -> Bool {
        (pinnedSessionRefCounts[sessionID] ?? 0) > 0
    }

    #if DEBUG
        @MainActor
        func isSessionPinnedForTesting(_ sessionID: UUID) -> Bool {
            isSessionPinned(sessionID)
        }
    #endif

    nonisolated static func shouldUseLivePromptStateForAutosave(
        sessionID: UUID,
        currentSessionID: UUID?,
        sessionComposeTabID: UUID?,
        activeComposeTabID: UUID?
    ) -> Bool {
        guard sessionID == currentSessionID else { return false }
        guard let sessionComposeTabID else { return true }
        guard let activeComposeTabID else { return false }
        return sessionComposeTabID == activeComposeTabID
    }

    @MainActor
    private func refreshSessionChatControlsFromLivePromptState(for sessionID: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[index].preferredAIModel = promptViewModel.preferredModel
        sessions[index].selectedChatPresetID = promptViewModel.selectedChatPresetID
    }

    @MainActor
    private func registerMessage(_ messageId: UUID, sessionID: UUID) {
        sessionIDByMessageId[messageId] = sessionID
    }

    @MainActor
    func purgeSessionStorage(_ sessionID: UUID) {
        let messageIDs: [UUID]
        if let stored = messageStore.removeValue(forKey: sessionID) {
            objectWillChange.send()
            transcriptChanges.send(sessionID)
            messageIDs = stored.map(\.id)
        } else {
            messageIDs = sessionIDByMessageId.filter { $0.value == sessionID }.map(\.key)
        }
        for messageId in messageIDs {
            purgeMessageCaches(for: messageId)
        }
        recentDisplayedSessionIDs.removeAll { $0 == sessionID }
        runStateBySession.removeValue(forKey: sessionID)
        nextSequenceIndexBySession.removeValue(forKey: sessionID)
        clearMCPSessionUIState(for: sessionID)
    }

    @MainActor
    private func purgeMessageCaches(for messageId: UUID) {
        // Message-scoped cleanup only; does not cancel live streams or touch session-level state.
        sessionIDByMessageId.removeValue(forKey: messageId)
        streamIDsByQueryId.removeValue(forKey: messageId)
        cancelFinalizationWatchdog(for: messageId)
        clearStreamActivityTracking(for: messageId)
        ephemeralState.clear(for: messageId)
    }

    @MainActor
    private func clearAllSessionStorage() {
        sessionSwitchGeneration += 1
        for (sessionID, state) in runStateBySession {
            guard let queryID = state.activeQueryId, ownsPhysicalOracleTurn(queryID: queryID, sessionID: sessionID) else { continue }
            physicalOracleWork[queryID]?.producer.cancel()
            Task {
                if let streamID = state.activeStreamId { await aiQueriesService.cancelStream(id: streamID) }
                await concludeFinalisation(queryID, sessionID: sessionID, outcome: .cancelled)
            }
        }
        let storedSessionIDs = Array(messageStore.keys)
        messageStore.removeAll(keepingCapacity: false)
        for sessionID in storedSessionIDs {
            transcriptChanges.send(sessionID)
        }
        sessionIDByMessageId.removeAll(keepingCapacity: false)
        runStateBySession.removeAll(keepingCapacity: false)
        nextSequenceIndexBySession.removeAll(keepingCapacity: false)
        liveOracleTurns.removeAll()
        streamingSessions.removeAll()
        pinnedSessionRefCounts.removeAll(keepingCapacity: false)
        recentDisplayedSessionIDs.removeAll(keepingCapacity: false)
        mcpUIStateBySession.removeAll(keepingCapacity: false)
        sessionSwitchInProgressID = nil
        currentQueryId = nil
        recomputeWorkspaceBusyAndFontFreeze()
    }

    @MainActor
    private func setSessionStreaming(_ sessionID: UUID, queryId: UUID, streamId: ChatStreamID?) {
        ensureSessionStorage(sessionID)
        runStateBySession[sessionID]?.activeQueryId = queryId
        runStateBySession[sessionID]?.activeStreamId = streamId
        streamingSessions.insert(sessionID)

        if currentSessionID == sessionID {
            currentQueryId = queryId
        }
        recomputeWorkspaceBusyAndFontFreeze()
    }

    @MainActor
    private func clearSessionStreaming(_ sessionID: UUID) {
        runStateBySession[sessionID]?.activeQueryId = nil
        runStateBySession[sessionID]?.activeStreamId = nil
        streamingSessions.remove(sessionID)

        if currentSessionID == sessionID {
            currentQueryId = nil
        }
        recomputeWorkspaceBusyAndFontFreeze()
    }

    @MainActor
    private func nextSequenceIndex(for sessionID: UUID) -> Int {
        let next = nextSequenceIndexBySession[sessionID, default: 0]
        nextSequenceIndexBySession[sessionID] = next + 1
        return next
    }

    let chatData: ChatDataService // Changed from private to let for MCP access
    let workspaceManager: WorkspaceManagerViewModel // Changed from private to let for MCP access

    private struct LiveOracleTurn {
        var messages: [AIChatMessage]
        let queryID: UUID
        let ownedByWindow: Bool
        let cancel: @MainActor () -> Void
    }

    private var liveOracleTurns: [UUID: LiveOracleTurn] = [:]
    private let finalisationHub = MessageFinalisationHub()

    func oracleBackgroundHistoryAdmissionIsOpen(workspaceID: UUID?, groupID: OracleGroupID?) -> Bool {
        OracleHistoryAdmission.shared.isOpen(workspaceID: workspaceID, groupID: groupID)
    }

    func agentOracleExecution(context: OracleSendTabContext, requireCurrent: @escaping @MainActor @Sendable () async throws -> Void) throws -> OracleConversationExecution {
        guard let workspaceID = context.workspaceID, let workspace = workspaceManager.workspace(withID: workspaceID) else {
            throw ChatToolError.invalidParams("Oracle workspace is unavailable")
        }
        var runtime = headlessRuntime
        #if DEBUG
            if let transport = oraclePostPackagingTransportOverrideForTesting {
                runtime = OracleHeadlessRuntime(sendPrompt: transport, cancelStream: { [aiQueriesService] in await aiQueriesService.cancelStream(id: $0) }, cleanupConversation: { [headlessRuntime] in await headlessRuntime.cleanup($0, model: $1) })
            }
        #endif
        return OracleConversationExecution(
            store: oracleConversationStore, groupRuntime: AppDomainRuntimeComposition.shared.oracleGroupRuntime,
            history: .init(workspace: workspace, data: chatData, tabID: context.tabID, sessionID: context.agentModeSessionID, runID: context.agentModeRunID, presenter: ObjectIdentifier(self)),
            resolver: .init(promptViewModel: promptViewModel),
            runtime: runtime,
            files: promptViewModel.workspaceFileContextStore,
            requireCurrent: requireCurrent
        )
    }

    // Dependencies
    let aiQueriesService: AIQueriesService
    let headlessRuntime: OracleHeadlessRuntime
    var promptViewModel: PromptViewModel

    #if DEBUG
        private(set) static var constructionCountForTesting = 0
        typealias OraclePostPackagingTransportOverride = @MainActor @Sendable (
            _ message: AIMessage,
            _ model: AIModel
        ) async throws -> (
            id: ChatStreamID,
            stream: AsyncThrowingStream<ChatStreamOutput, Error>
        )

        var oracleImageThumbnailsForTesting: (@MainActor ([OracleAttachment]) async throws -> [AIChatFileAttachment])?

        var oracleReviewPackagingTraceObserverForTesting:
            OracleReviewPackagingTraceContext.Observer?
        private var oraclePostPackagingTransportOverrideForTesting:
            OraclePostPackagingTransportOverride?
        var workspaceChatSessionCancellationBeforeCleanupForTesting: (@MainActor @Sendable (UUID, UUID?) async -> Void)?
        var workspaceChatSessionDeletionBeforeCommitForTesting: (@MainActor @Sendable (UUID) async -> Void)?
        var workspaceChatSessionLoadBeforePublicationForTesting: (@MainActor @Sendable (UUID, UInt64) async -> Void)?
        /// Revoke admission before the fixture's first yield; already-enqueued tasks are not cancelled.
        func disableActiveComposeTabChangedListenerForTesting() {
            activeComposeTabChangedSubscription?.cancel()
            activeComposeTabChangedSubscription = nil
        }

        var workspaceChatSessionLoadGenerationForTesting: UInt64 {
            workspaceChatSessionLoadGeneration
        }

        func loadSessionsFromWorkspaceForTesting(_ workspace: WorkspaceModel?) async {
            await handleWorkspaceSwitched(to: workspace)
        }

        func setOracleReviewPackagingTraceObserverForTesting(
            _ observer: OracleReviewPackagingTraceContext.Observer?
        ) {
            oracleReviewPackagingTraceObserverForTesting = observer
        }

        func setOracleRetryTaskForTesting(_ task: Task<Void, Error>?) {
            activeRetryTask = task
        }

        func setOraclePostPackagingTransportOverrideForTesting(
            _ override: OraclePostPackagingTransportOverride?
        ) {
            oraclePostPackagingTransportOverrideForTesting = override
        }
    #endif

    /// Track the active retry task so it can be properly cancelled
    private var activeRetryTask: Task<Void, Error>?

    private var finalizationWatchdogs: [UUID: Task<Void, Never>] = [:]
    private var finalizationWatchdogTokens: [UUID: UUID] = [:]
    private var streamInactivityWatchdogs: [UUID: Task<Void, Never>] = [:]
    typealias MessageLifecycleActivityObserver = @MainActor @Sendable (
        _ event: OracleMessageLifecycleActivityEvent
    ) -> Void
    private var messageLifecycleActivityObservers: [UUID: [UUID: MessageLifecycleActivityObserver]] = [:]
    /// Prevents duplicate concurrent finalisers for the same assistant message.
    private var finalizingAIResponses: Set<UUID> = []
    private var lastAnyStreamActivityAt: [UUID: Date] = [:]
    private var lastTextStreamActivityAt: [UUID: Date] = [:]
    private var hasSeenNonReasoningText: Set<UUID> = []
    private var providerStopSeen: Set<UUID> = []
    private var completionPolicies: [UUID: OracleResponseCompletionPolicy] = [:]
    private var oracleControlledResponseIDs: Set<UUID> = []
    private var contextBuilderScopes: [UUID: ContextBuilderOracleLaneScope] = [:]
    /// Tracks when we last armed the inactivity watchdog per query (for throttling)
    private var lastInactivityWatchdogArmAt: [UUID: Date] = [:]
    /// Minimum interval between watchdog re-arms during streaming (reduces Task churn)
    private let minWatchdogArmInterval: TimeInterval = 1.0
    private let preContentGrace: TimeInterval = 30.0
    static let postContentGrace: TimeInterval = 10.0
    private let finalizationSilenceGrace: TimeInterval = 4.0
    private let finalizationRetryDelay: TimeInterval = 1.5

    #if DEBUG
        // Neutral scheduler/observation seams: tests drive the existing interactive watchdog,
        // not just a replacement supervisor. Defaults retain the production clock and sleeps.
        var streamWatchdogNowForTesting: (@MainActor @Sendable () -> Date)?
        var streamWatchdogSleepForTesting: (@MainActor @Sendable (TimeInterval) async throws -> Void)?
        var streamOutputObservedForTesting: (@MainActor @Sendable (UUID, ChatStreamOutput) -> Void)?
        var streamWatchdogCheckedForTesting: (@MainActor @Sendable (UUID) -> Void)?
        var streamWatchdogScheduledForTesting: (@MainActor @Sendable (UUID, TimeInterval, Bool) -> Void)?
        var contextBuilderBeforeChatResolutionForTesting: (@MainActor @Sendable (ContextBuilderOracleLaneScope, AIModel) async -> Void)?
        var contextBuilderBeforeAvailabilityForTesting: (@MainActor @Sendable (ContextBuilderOracleLaneScope, AIModel) -> Void)?
        var contextBuilderBeforeFinalizationForTesting: (@MainActor @Sendable (ContextBuilderOracleLaneScope) async -> Void)?
        var contextBuilderLaneReleasedForTesting: (@MainActor @Sendable (ContextBuilderOracleLaneScope) -> Void)?
        var providerConversationCleanupForTesting: (@MainActor @Sendable (ProviderConversationCleanupHandle) async -> Void)?
        var providerCleanupTaskScheduledForTesting: (@MainActor @Sendable (Task<Void, Never>) -> Void)?
    #endif

    private var streamWatchdogNow: Date {
        #if DEBUG
            if let now = streamWatchdogNowForTesting { return now() }
        #endif
        return Date()
    }

    init(
        aiQueriesService: AIQueriesService,
        promptViewModel: PromptViewModel,
        workspaceManager: WorkspaceManagerViewModel,
        chatData: ChatDataService,
        restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder()
    ) {
        #if DEBUG
            Self.constructionCountForTesting += 1
        #endif
        self.restorePerfRecorder = restorePerfRecorder
        self.aiQueriesService = aiQueriesService
        headlessRuntime = OracleHeadlessRuntime(aiQueriesService: aiQueriesService)
        self.promptViewModel = promptViewModel
        self.workspaceManager = workspaceManager
        self.chatData = chatData
        debugMode = false

        OracleConversationHistory.changes.sink { [weak self] workspaceID, change in
            self?.receiveConversationChange(change, workspaceID: workspaceID)
        }.store(in: &cancellables)

        if let id = workspaceManager.activeWorkspaceID { hydrateActiveOracleTurns(workspaceID: id) }

        // Debounced input listener – cancels previous attempts automatically
        $inputText
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                updateUpcomingInputTokenText()
                self.promptViewModel.MarkDirty()
            }
            .store(in: &cancellables)

        // Refresh estimate when promptVM finishes heavy token recomputation
        promptViewModel.tokenCalculationCompletedPublisher
            .sink { [weak self] _ in
                self?.updateUpcomingInputTokenText()
            }
            .store(in: &cancellables)

        // Re-calculate estimate whenever chat history changes
        $messages
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                // Skip updates during bulk-load or while streaming.
                if !isBatchLoadingMessages, !isSessionStreaming(currentSessionID) {
                    updateUpcomingInputTokenText()
                }
            }
            .store(in: &cancellables)

        activeComposeTabChangedSubscription = NotificationCenter.default.publisher(for: .activeComposeTabChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let self,
                      let windowID = notification.userInfo?["windowID"] as? Int,
                      windowID == self.promptViewModel.windowID else { return }
                let tabID = notification.userInfo?["tabID"] as? UUID
                Task { [weak self] in
                    await self?.handleActiveComposeTabChanged(tabID: tabID)
                }
            }

        // Initial value
        updateUpcomingInputTokenText()

        /*
         self.workspaceManager.addBeforeSaveListener { [weak self] _ in
         	guard let self = self else { return }
         	self.autosaveChatHistory()
         }
         */

        // Setup workspace switch callback
        // New code using multi-listener approach:
        self.workspaceManager.addWorkspaceDidSwitchListener(label: "chat") { [weak self] newWS in
            guard let self else { return }
            Task { [weak self] in
                await self?.handleWorkspaceSwitched(to: newWS)
            }
        }

        // Register for tab-close events to cancel running streams before tabs are removed
        tabCloseListenerToken = promptViewModel.addComposeTabsWillCloseListener { [weak self] tabIDs in
            guard let self else { return }
            await handleComposeTabsWillClose(tabIDs)
        }
    }

    private func hydrateActiveOracleTurns(workspaceID: UUID) {
        OracleConversationHistory.replay(workspaceID: workspaceID) { receiveConversationChange($0, workspaceID: workspaceID) }
    }

    private func receiveConversationChange(_ change: OracleConversationHistory.Change, workspaceID: UUID) {
        guard workspaceManager.activeWorkspaceID == workspaceID else { return }
        switch change {
        case let .turnStarted(session, queryID, message, modelName, presenter, cancel):
            guard liveOracleTurns[session.id]?.queryID != queryID else { return }
            if !sessions.contains(where: { $0.id == session.id }) { sessions.append(session) }
            var transcript = session.messages.map(Self.parseSingleRawMessage)
            let next = (transcript.map(\.sequenceIndex).max() ?? -1) + 1
            transcript.append(.init(content: message, isUser: true, isFinalized: true, sequenceIndex: next))
            transcript.append(.init(id: queryID, content: "", isUser: false, sequenceIndex: next + 1, modelName: modelName))
            liveOracleTurns[session.id] = .init(messages: transcript, queryID: queryID, ownedByWindow: presenter == ObjectIdentifier(self), cancel: cancel)
            setSessionStreaming(session.id, queryId: queryID, streamId: nil)
            transcriptChanges.send(session.id)
        case let .turnProgress(sessionID, queryID, text, reasoning):
            guard let turn = liveOracleTurns[sessionID], turn.queryID == queryID,
                  let index = turn.messages.indices.last else { return }
            liveOracleTurns[sessionID]?.messages[index].updateContent(text)
            liveOracleTurns[sessionID]?.messages[index].updateReasoningContent(reasoning ?? "")
            transcriptChanges.send(sessionID)
        case let .turnFinished(sessionID, queryID):
            guard liveOracleTurns[sessionID]?.queryID == queryID else { return }
            liveOracleTurns.removeValue(forKey: sessionID)
            if activeQueryId(for: sessionID) == queryID { clearSessionStreaming(sessionID) }
            sessions.removeAll { $0.id == sessionID && $0.fileURL == nil }
            transcriptChanges.send(sessionID)
        case let .group(document, invocationID): recordOracleGroupPresentation(document, invocationID: invocationID)
        case let .progress(event, owner, invocationID): receiveOracleGroupProgress(event, owner: owner, invocationID: invocationID)
        case let .groupLaneModel(member, name, providerID, groupID, owner, turnID, invocationID):
            let key = OracleGroupPresentation.Key(groupID: groupID, owner: owner)
            guard let current = oracleGroupPresentations[key] else { return }
            var presentation = current
            presentation.captureModelName(name, providerID: providerID, member: member, turnID: turnID, invocationID: invocationID)
            if presentation != current { oracleGroupPresentations[key] = presentation }
        case let .finished(invocationID):
            Task { @MainActor [weak self] in
                guard let self, workspaceManager.activeWorkspaceID == workspaceID else { return }
                await finishOracleGroupPresentation(invocationID: invocationID)
            }
        case let .saved(session):
            if let index = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[index] = session
            } else {
                sessions.append(session)
            }
            if currentSessionID == session.id || messageStore[session.id] != nil {
                // Install committed history before the shared turn releases the chat to a window send.
                let committedMessages = session.messages.sorted { $0.sequenceIndex < $1.sequenceIndex }.map(Self.parseSingleRawMessage)
                installSessionMessages(committedMessages, for: session.id, shouldAffectDisplayed: false)
            }
        }
    }

    deinit {
        // Cancel all watchdog tasks
        for (_, task) in finalizationWatchdogs {
            task.cancel()
        }
        for (_, task) in streamInactivityWatchdogs {
            task.cancel()
        }
        for tasks in autosaveTasksByWorkspaceID.values {
            tasks.values.forEach { $0.task.cancel() }
        }

        // Cancel background token calculation tasks
        latestTokenCountsTask?.cancel()
        upcomingTokenEstimateTask?.cancel()

        // Cancel active retry task
        activeRetryTask?.cancel()

        // Cancel any active headless and chat streams
        let headlessRuntime = headlessRuntime
        let chatStreamIDs = Array(streamIDsByQueryId.values)
        let queriesService = aiQueriesService
        Task {
            await headlessRuntime.cancelAllStreams()
            for streamID in chatStreamIDs {
                await queriesService.cancelStream(id: streamID)
            }
        }
    }

    // MARK: - Finalization Watchdog (prevents 'stuck in progress' state)

    @MainActor
    func addMessageLifecycleActivityObserver(
        for queryId: UUID,
        observer: @escaping MessageLifecycleActivityObserver
    ) -> UUID {
        let observerID = UUID()
        messageLifecycleActivityObservers[queryId, default: [:]][observerID] = observer
        return observerID
    }

    @MainActor
    func removeMessageLifecycleActivityObserver(for queryId: UUID, observerID: UUID) {
        messageLifecycleActivityObservers[queryId]?.removeValue(forKey: observerID)
        if messageLifecycleActivityObservers[queryId]?.isEmpty == true {
            messageLifecycleActivityObservers.removeValue(forKey: queryId)
        }
    }

    static func lifecycleActivityKind(
        for output: ChatStreamOutput
    ) -> OracleMessageLifecycleActivityEvent.Kind? {
        if output.isTransportActivity || !output.text.isEmpty || !(output.reasoning?.isEmpty ?? true) {
            return .streamActivity
        }
        return nil
    }

    @MainActor
    @discardableResult
    func recordObservedStreamActivity(for queryId: UUID, at now: Date) -> Bool {
        guard contextBuilderScopes[queryId]?.observeActivity() != false else { return false }
        lastAnyStreamActivityAt[queryId] = now
        if armStreamInactivityWatchdogThrottled(for: queryId, now: now) {
            emitMessageLifecycleActivity(.streamActivity, for: queryId)
        }
        // Report throttling is not rejection of otherwise admitted output.
        return true
    }

    #if DEBUG
        @MainActor
        func lastObservedStreamActivityForTesting(for queryId: UUID) -> Date? {
            lastAnyStreamActivityAt[queryId]
        }
    #endif

    @MainActor
    private func emitMessageLifecycleActivity(
        _ kind: OracleMessageLifecycleActivityEvent.Kind,
        for queryId: UUID
    ) {
        if kind == .providerStopObserved { contextBuilderScopes[queryId]?.observeProviderStop() }
        if kind == .finalizationStarted { contextBuilderScopes[queryId]?.observeFinalizationStart() }
        let event = OracleMessageLifecycleActivityEvent(kind: kind)
        guard let observers = messageLifecycleActivityObservers[queryId] else { return }
        for observer in observers.values {
            observer(event)
        }
    }

    @MainActor
    private func currentInactivityGrace(for queryId: UUID) -> TimeInterval {
        let seenText = hasSeenNonReasoningText.contains(queryId)
        return seenText ? Self.postContentGrace : preContentGrace
    }

    @MainActor
    private func scheduleStreamInactivityWatchdog(for queryId: UUID) {
        streamInactivityWatchdogs[queryId]?.cancel()
        #if DEBUG
            streamWatchdogScheduledForTesting?(
                queryId, currentInactivityGrace(for: queryId), completionPolicies[queryId] != .providerCompleted
            )
        #endif
        guard completionPolicies[queryId] != .providerCompleted else {
            streamInactivityWatchdogs[queryId] = nil
            return
        }
        let grace = currentInactivityGrace(for: queryId)
        let task = Task { [weak self] in
            guard grace > 0 else { return }
            do {
                #if DEBUG
                    if let sleep = self?.streamWatchdogSleepForTesting {
                        try await sleep(grace)
                    } else {
                        try await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
                    }
                #else
                    try await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
                #endif
            } catch {
                return
            }
            guard let self else { return }
            await handleStreamInactivityTimeout(for: queryId)
        }
        streamInactivityWatchdogs[queryId] = task
    }

    @MainActor
    private func cancelStreamInactivityWatchdog(for queryId: UUID) {
        streamInactivityWatchdogs[queryId]?.cancel()
        streamInactivityWatchdogs[queryId] = nil
    }

    /// Throttled watchdog arm: only re-arms if enough time has passed since the last arm.
    /// This dramatically reduces Task allocations/cancellations during fast streaming.
    @MainActor
    @discardableResult
    private func armStreamInactivityWatchdogThrottled(
        for queryId: UUID,
        now: Date = Date()
    ) -> Bool {
        let lastArm = lastInactivityWatchdogArmAt[queryId] ?? .distantPast
        guard now.timeIntervalSince(lastArm) >= minWatchdogArmInterval else { return false }
        lastInactivityWatchdogArmAt[queryId] = now
        scheduleStreamInactivityWatchdog(for: queryId)
        return true
    }

    @MainActor
    private func clearStreamActivityTracking(for queryId: UUID) {
        cancelStreamInactivityWatchdog(for: queryId)
        lastAnyStreamActivityAt.removeValue(forKey: queryId)
        lastTextStreamActivityAt.removeValue(forKey: queryId)
        lastInactivityWatchdogArmAt.removeValue(forKey: queryId)
        hasSeenNonReasoningText.remove(queryId)
        providerStopSeen.remove(queryId)
    }

    @MainActor
    private func handleStreamInactivityTimeout(for queryId: UUID) async {
        #if DEBUG
            defer { streamWatchdogCheckedForTesting?(queryId) }
        #endif
        guard let sessionID = sessionIDByMessageId[queryId],
              isSessionStreaming(sessionID),
              let idx = messageStore[sessionID]?.firstIndex(where: { $0.id == queryId && !$0.isUser }),
              let message = messageStore[sessionID]?[idx],
              !message.isFinalized
        else {
            streamInactivityWatchdogs[queryId] = nil
            return
        }

        if providerStopSeen.contains(queryId) {
            streamInactivityWatchdogs[queryId] = nil
            return
        }

        if !hasSeenNonReasoningText.contains(queryId) {
            // Respect guarantee: never cancel before first non-reasoning token
            scheduleStreamInactivityWatchdog(for: queryId)
            return
        }

        let lastHeartbeat = lastAnyStreamActivityAt[queryId] ?? lastTextStreamActivityAt[queryId]
        guard let lastAnyActivity = lastHeartbeat else {
            // Missing activity timestamp – be conservative and re-arm
            scheduleStreamInactivityWatchdog(for: queryId)
            return
        }

        let now = streamWatchdogNow
        let grace = currentInactivityGrace(for: queryId)
        if !Self.shouldFireStreamInactivityWatchdog(
            lastActivityAt: lastAnyActivity,
            now: now,
            grace: grace
        ) {
            scheduleStreamInactivityWatchdog(for: queryId)
            return
        }

        emitMessageLifecycleActivity(.streamInactivityWatchdogFired, for: queryId)

        // Targeted cancel for this specific stream
        if let streamId = streamIDsByQueryId[queryId] {
            await aiQueriesService.cancelStream(id: streamId)
            streamIDsByQueryId.removeValue(forKey: queryId)
        }
        let content = message.content
        cancelFinalizationWatchdog(for: queryId)
        clearStreamActivityTracking(for: queryId)
        Task {
            await self.finalizeAIResponse(
                aiResponseId: queryId,
                sessionID: sessionID,
                partialBuffer: content,
                outcome: .interactiveWatchdog
            )
        }
    }

    static func shouldFireStreamInactivityWatchdog(
        lastActivityAt: Date,
        now: Date,
        grace: TimeInterval
    ) -> Bool {
        now.timeIntervalSince(lastActivityAt) > grace
    }

    @MainActor
    private func finalizationWatchdogDimensions(
        for queryId: UUID,
        status: String,
        outcome: String? = nil
    ) -> EditFlowPerf.Dimensions {
        EditFlowPerf.Dimensions(
            status: status,
            outcome: outcome,
            activeCount: finalizationWatchdogs.count
        )
    }

    @MainActor
    private func scheduleFinalizationWatchdog(for queryId: UUID, delay: TimeInterval = 1.5) {
        guard completionPolicies[queryId] != .providerCompleted else { return }
        guard finalizationWatchdogs[queryId] == nil else {
            EditFlowPerf.event(
                EditFlowPerf.Stage.Finalization.watchdogSkip,
                finalizationWatchdogDimensions(for: queryId, status: "skipped_existing")
            )
            return
        }

        let token = UUID()
        finalizationWatchdogTokens[queryId] = token
        let task = Task { [weak self] in
            guard delay > 0 else {
                guard let self else { return }
                _ = completeFinalizationWatchdog(
                    for: queryId,
                    token: token,
                    status: "zero_delay",
                    shouldFire: false
                )
                return
            }
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
            guard let self else { return }
            let shouldFire = completeFinalizationWatchdog(
                for: queryId,
                token: token,
                status: "fired",
                shouldFire: true
            )
            guard shouldFire else { return }
            await finalizationWatchdogFired(for: queryId)
        }
        finalizationWatchdogs[queryId] = task
        emitMessageLifecycleActivity(.finalizationWatchdogArmed, for: queryId)
        EditFlowPerf.event(
            EditFlowPerf.Stage.Finalization.watchdogArm,
            finalizationWatchdogDimensions(for: queryId, status: "armed")
        )
    }

    @MainActor
    private func completeFinalizationWatchdog(
        for queryId: UUID,
        token: UUID,
        status: String,
        shouldFire: Bool
    ) -> Bool {
        guard finalizationWatchdogTokens[queryId] == token else {
            EditFlowPerf.event(
                EditFlowPerf.Stage.Finalization.watchdogComplete,
                finalizationWatchdogDimensions(for: queryId, status: "stale")
            )
            return false
        }
        finalizationWatchdogs[queryId] = nil
        finalizationWatchdogTokens[queryId] = nil
        if shouldFire {
            emitMessageLifecycleActivity(.finalizationWatchdogFired, for: queryId)
        }
        EditFlowPerf.event(
            EditFlowPerf.Stage.Finalization.watchdogComplete,
            finalizationWatchdogDimensions(for: queryId, status: status)
        )
        return shouldFire
    }

    @MainActor
    private func cancelFinalizationWatchdog(for queryId: UUID) {
        guard let task = finalizationWatchdogs.removeValue(forKey: queryId) else { return }
        task.cancel()
        finalizationWatchdogTokens[queryId] = nil
        emitMessageLifecycleActivity(.finalizationWatchdogCancelled, for: queryId)
        EditFlowPerf.event(
            EditFlowPerf.Stage.Finalization.watchdogCancel,
            finalizationWatchdogDimensions(for: queryId, status: "cancelled")
        )
    }

    @MainActor
    private func finalizationWatchdogFired(for queryId: UUID) async {
        // If already finished, nothing to do
        guard let sessionID = sessionIDByMessageId[queryId],
              isSessionStreaming(sessionID),
              let idx = messageStore[sessionID]?.firstIndex(where: { $0.id == queryId }),
              let message = messageStore[sessionID]?[idx],
              !message.isFinalized
        else {
            finalizationWatchdogs[queryId] = nil
            finalizationWatchdogTokens[queryId] = nil
            return
        }

        if providerStopSeen.contains(queryId) {
            finalizationWatchdogs[queryId] = nil
            finalizationWatchdogTokens[queryId] = nil
            return
        }

        if !hasSeenNonReasoningText.contains(queryId) {
            scheduleFinalizationWatchdog(for: queryId, delay: finalizationSilenceGrace)
            return
        }

        let lastActivityCandidate = lastAnyStreamActivityAt[queryId] ?? lastTextStreamActivityAt[queryId]
        guard let lastActivity = lastActivityCandidate else {
            scheduleFinalizationWatchdog(for: queryId, delay: finalizationSilenceGrace)
            return
        }

        let elapsed = Date().timeIntervalSince(lastActivity)
        if elapsed < finalizationSilenceGrace {
            let remaining = max(finalizationSilenceGrace - elapsed, finalizationRetryDelay)
            scheduleFinalizationWatchdog(for: queryId, delay: remaining)
            return
        }

        // Stream likely stuck. Cancel upstream and finalize with current content.
        // Targeted cancel for this specific stream
        if let streamId = streamIDsByQueryId[queryId] {
            await aiQueriesService.cancelStream(id: streamId)
            streamIDsByQueryId.removeValue(forKey: queryId)
        }
        let content = message.content

        // Clear the watchdogs to avoid double-finalization races
        cancelFinalizationWatchdog(for: queryId)
        clearStreamActivityTracking(for: queryId)

        Task {
            await self.finalizeAIResponse(
                aiResponseId: queryId,
                sessionID: sessionID,
                partialBuffer: content,
                outcome: .interactiveWatchdog
            )
        }
    }

    // MARK: - Message Finalisation

    nonisolated func waitForContextBuilderCompletion(_ id: UUID) async throws -> String {
        if await finalisationHub.outcome(for: id) == nil {
            let hasExactMessage = await MainActor.run {
                guard let sessionID = self.sessionIDByMessageId[id],
                      let messages = self.messageStore[sessionID]
                else {
                    return false
                }
                return messages.contains(where: { $0.id == id && !$0.isUser })
            }
            guard hasExactMessage else {
                throw OracleContextBuilderCompletionError.missingExactQuery
            }

            try await waitForOracleTurnFinalization(id)
        }

        guard let outcome = await finalisationHub.outcome(for: id) else {
            throw OracleContextBuilderCompletionError.missingFinalizationOutcome
        }
        switch outcome {
        case .providerCompleted:
            let content = await MainActor.run { () -> String? in
                guard let sessionID = self.sessionIDByMessageId[id],
                      let message = self.messageStore[sessionID]?.first(where: { $0.id == id && !$0.isUser }),
                      message.isFinalized
                else {
                    return nil
                }
                return message.content
            }
            guard let content else {
                throw OracleContextBuilderCompletionError.missingExactQuery
            }
            guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OracleContextBuilderCompletionError.emptyProcessedContent
            }
            return content
        case let .providerTerminatedIncomplete(reason):
            throw OracleContextBuilderCompletionError.providerTerminatedIncomplete(reason: reason)
        case let .streamEndedWithoutProviderCompletion(diagnostics):
            throw OracleContextBuilderCompletionError.streamEndedWithoutProviderCompletion(diagnostics: diagnostics)
        case .interactiveWatchdog:
            throw OracleContextBuilderCompletionError.interactiveWatchdogFinalization
        case .cancelled:
            throw CancellationError()
        case let .failed(message):
            throw OracleContextBuilderCompletionError.providerStreamFailed(message: message)
        }
    }

    @MainActor
    func backgroundOracleQueryIdentity(sessionID: UUID, queryID: UUID) -> OracleBackgroundInvocationRegistry.QueryIdentity {
        .init(sessionID: sessionID, queryID: queryID)
    }

    @MainActor
    func backgroundOracleQueryIsCurrent(_ query: OracleBackgroundInvocationRegistry.QueryIdentity) -> Bool {
        activeQueryId(for: query.sessionID) == query.queryID
    }

    @MainActor
    func backgroundOracleQuerySnapshot(_ query: OracleBackgroundInvocationRegistry.QueryIdentity) async -> (OracleMessageFinalizationOutcome?, AIChatMessage?) {
        let outcome = await finalisationHub.outcome(for: query.queryID)
        guard canCommitContextBuilderLane(nil, backgroundQuery: query) else { return (nil, nil) }
        return (outcome, messageStore[query.sessionID]?.first(where: { $0.id == query.queryID && !$0.isUser }))
    }

    @MainActor
    func backgroundOracleCompletedResponse(_ query: OracleBackgroundInvocationRegistry.QueryIdentity) async -> String? {
        let (outcome, message) = await backgroundOracleQuerySnapshot(query)
        guard case .providerCompleted? = outcome, let message, message.isFinalized,
              !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return message.content
    }

    nonisolated func waitUntilMessageFinalised(_ id: UUID) async throws {
        let messageState = await MainActor.run { () -> Bool? in
            guard let sessionID = self.sessionIDByMessageId[id],
                  let messages = self.messageStore[sessionID],
                  let message = messages.first(where: { $0.id == id })
            else {
                return nil
            }
            return message.isFinalized
        }
        if messageState == nil {
            return
        }
        if messageState == true {
            return
        }
        let hubCompleted = await finalisationHub.isCompleted(id)
        if hubCompleted {
            return
        }

        try await waitForOracleTurnFinalization(id)
    }

    private nonisolated func waitForOracleTurnFinalization(_ id: UUID) async throws {
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                Task {
                    await finalisationHub.register(
                        id,
                        waiterID: waiterID,
                        cont: cont
                    )
                }
            }
        } onCancel: {
            Task { await finalisationHub.cancel(id, waiterID: waiterID) }
        }
        try Task.checkCancellation()
    }

    // MARK: - Externally Used Methods

    @MainActor
    func setupSendPromptAction() {
        promptViewModel.sendPromptAction = { [weak self] in
            Task { [weak self] in
                guard let self else { return }
                await sendPromptFromPromptViewModel()
            }
        }
    }

    /// Deletes the given session from disk and memory, mimicking the old logic.
    /// 1) If it has a file URL, we remove the file from disk via `chatData`.
    /// 2) Animate removal from `sessions`.
    /// 3) If this was the current session, switch to another or create a new one.
    @MainActor
    func deleteSession(_ session: ChatSession) async {
        let admission = OracleHistoryAdmission.shared
        guard admission.close(.session(session.workspaceID, session.id), workspace: workspaceForOracleAdmission(session.workspaceID)) else { return }
        defer { admission.reopen(.session(session.workspaceID, session.id)) }
        let invalidateDeletedSnapshot = captureChatSessionCatalogDeletionFence(for: session.workspaceID, sessionID: session.id)
        do {
            if try await deleteOracleGroupIfNeeded(containing: session) { return }
        } catch {
            sessionOperationError = error.asFriendlyString()
            return
        }
        sessionOperationError = nil
        sessionSwitchGeneration += 1
        if invalidateDeletedSnapshot.isCurrent(), isSessionStreaming(session.id) {
            await cancelAIResponse(
                in: session.id,
                skipPartialParseAndSave: true,
                cleanupOwnerIsCurrent: invalidateDeletedSnapshot.isCurrent
            )
        }
        if invalidateDeletedSnapshot.isCurrent() { clearMCPSessionUIState(for: session.id) }
        do {
            var target = session.fileURL
            if target == nil, let id = session.workspaceID, let workspace = workspaceManager.workspace(withID: id) {
                target = try await chatData.oracleSession(id: session.id, workspace: workspace)?.fileURL
            }
            if let target, invalidateDeletedSnapshot.isCurrent() { try await chatData.deleteChatSessionFile(target) }
        } catch {
            sessionOperationError = error.asFriendlyString()
            return
        }

        // 2) Remove from in-memory list with animation on the main actor
        #if DEBUG
            await workspaceChatSessionDeletionBeforeCommitForTesting?(session.id)
        #endif
        guard invalidateDeletedSnapshot.isCurrent() else { return }
        invalidateDeletedSnapshot.invalidate()
        withAnimation {
            guard let idx = sessions.firstIndex(where: { $0.id == session.id }) else { return }
            purgeSessionStorage(session.id)
            sessions.remove(at: idx)

            if let tabID = session.composeTabID,
               workspaceManager.activeChatSessionID(forTabID: tabID) == session.id
            {
                let replacement = sessions
                    .filter { $0.composeTabID == tabID }
                    .sorted(by: { $0.savedAt > $1.savedAt })
                    .first
                workspaceManager.setActiveChatSessionID(replacement?.id, forTabID: tabID)
            }

            // If the deleted session was active, pick a new session or create one
            if session.id == currentSessionID {
                Task { [weak self] in
                    await self?.ensureActiveSessionForCurrentTab(createIfMissing: true)
                }
            }
        }
    }

    // MARK: - Clearing All Chats

    @MainActor
    func clearAllChats() async {
        // Capture the owner before any cancellation or disk suspension.
        guard let activeWS = workspaceManager.activeWorkspace else {
            print("No active workspace found; nothing to clear.")
            return
        }

        let admission = OracleHistoryAdmission.shared
        guard admission.close(.workspace(activeWS.id), workspace: activeWS) else { return }
        defer { admission.reopen(.workspace(activeWS.id)) }
        let invalidateDeletedSnapshot = captureChatSessionCatalogDeletionFence(for: activeWS.id)
        OracleConversationHistory.cancelSingles(workspaceID: activeWS.id)
        await OracleBackgroundInvocationRegistry.shared.closeAll(workspaceID: activeWS.id).value
        await admission.drainGroups(workspaceID: activeWS.id)
        await cancelAllActiveSessionStreams(cleanupOwnerIsCurrent: invalidateDeletedSnapshot.isCurrent)
        await drainTrackedAutosaves(for: activeWS.id)
        guard invalidateDeletedSnapshot.isCurrent(), isActiveChatWorkspace(activeWS) else { return }

        // 2) Delete chat JSON files only for this workspace
        do {
            let store = AppDomainRuntimeComposition.shared.oracleConversationStore
            try await store.deleteAllGroups(
                ownerKind: "app-tab",
                identifierPrefix: "workspace:\(activeWS.id.uuidString):tab:"
            )
            let files = try await chatData.listChatSessions(for: activeWS)
            for file in files {
                try await chatData.deleteChatSessionFile(file)
            }
        } catch {
            sessionOperationError = error.asFriendlyString()
            return
        }
        sessionOperationError = nil
        OracleBackgroundInvocationRegistry.shared.removeSettledWorkspace(activeWS.id)

        // 3) An obsolete deletion must not clear a successor workspace/root's runtime state.
        guard invalidateDeletedSnapshot.isCurrent(), isActiveChatWorkspace(activeWS) else { return }
        invalidateDeletedSnapshot.invalidate()
        sessions.removeAll()
        dropMessagesSafely()
        cleanupShadowHolders()
        clearAllSessionStorage()
        currentSessionID = nil

        if let workspace = workspaceManager.activeWorkspace {
            for tab in workspace.composeTabs {
                workspaceManager.setActiveChatSessionID(nil, forTabID: tab.id)
            }
        }

        await startNewChatSession()
    }

    @MainActor
    private func handleActiveComposeTabChanged(tabID: UUID?) async {
        refreshSessionLists()
        guard !isSwitchingTabsForSession else { return }
        guard tabID != nil else { return }
        _ = await ensureActiveSessionForCurrentTab(createIfMissing: true, fromPresentation: true)
    }

    @MainActor
    @discardableResult
    func ensureActiveSessionForCurrentTab(createIfMissing: Bool = true, fromPresentation: Bool = false) async -> UUID? {
        guard let tabID = promptViewModel.activeComposeTabID else { return nil }

        if let activeID = workspaceManager.activeChatSessionID(forTabID: tabID),
           sessions.contains(where: { $0.id == activeID })
        {
            await switchToSession(activeID, setActiveForTab: false)
            return activeID
        }

        if let candidate = sessions(forTabID: tabID)
            .sorted(by: { $0.savedAt > $1.savedAt })
            .first
        {
            workspaceManager.setActiveChatSessionID(candidate.id, forTabID: tabID)
            await switchToSession(candidate.id, setActiveForTab: false)
            return candidate.id
        }

        guard createIfMissing else { return nil }
        await startNewChatSession(tabID: tabID, fromPresentation: fromPresentation)
        return currentSessionID
    }

    @MainActor
    func isUnusedImplicitDefaultChat(_ id: UUID) -> Bool {
        guard let original = implicitDefaultChat, original.id == id,
              let workspaceID = original.workspaceID, workspaceManager.activeWorkspaceID == workspaceID,
              currentSessionID == id, sessions.count == 1, let current = sessions.first,
              current.id == id, current.fileURL == nil, current.effectiveMessageCount == 0,
              messages.isEmpty, messageStore[id]?.isEmpty != false, inputText.isEmpty, retrieveDraftText(for: id).isEmpty,
              !isSessionStreaming(id), autosaveTasksByWorkspaceID[workspaceID]?.isEmpty != false
        else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let originalBytes = try? encoder.encode(original) else { return false }
        return (try? encoder.encode(current)) == originalBytes
    }

    @MainActor
    @discardableResult
    func ensureSessionLoadedForBackground(
        _ session: ChatSession,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil
    ) async -> ChatSession? {
        guard contextBuilderScope?.isLive != false else { return nil }
        let needsLoad = sessionNeedsMessageLoad(session)
        guard needsLoad else { return session }

        var resolved = session
        if session.isListStub, let fileURL = session.fileURL {
            do {
                resolved = try await chatData.loadChatSession(from: fileURL)
            } catch {
                print("Warning: Failed to load full session for background use: \(error)")
                return nil
            }
        }

        guard contextBuilderScope?.isLive != false else { return nil }
        if let idx = sessions.firstIndex(where: { $0.id == resolved.id }) {
            sessions[idx] = resolved
        }
        await reloadSessionFromMemory(resolved, contextBuilderScope: contextBuilderScope)
        return resolved
    }

    @MainActor
    func ensureTabForSession(
        _ session: ChatSession,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil
    ) async -> UUID? {
        guard contextBuilderScope?.isLive != false else { return nil }
        if let tabID = session.composeTabID,
           workspaceManager.composeTab(with: tabID) != nil
        {
            return tabID
        }

        guard let newTab = await promptViewModel.createBackgroundComposeTab(
            strategy: .blank,
            name: session.name
        ) else { return nil }

        // The tab already exists: link it even if the lane expired meanwhile, rather than leave an
        // unlinked tab behind. Callers re-check the lane before any further work.
        var updatedTab = newTab
        updatedTab.selection = StoredSelection(
            selectedPaths: session.selectedFilePaths,
            slices: [:],
            codemapAutoEnabled: true
        )
        // Note: Chat session prompt IDs are managed separately from compose tab meta prompts.
        // Don't write session.selectedPromptIDs into tab.selectedMetaPromptIDs as they are
        // different concepts (chat prompts vs copy/clipboard meta prompts).
        updatedTab.activeSubView = nil
        workspaceManager.updateComposeTabStoredOnly(updatedTab)

        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx].composeTabID = updatedTab.id
            refreshSessionLists()
            let sessionToSave = sessions[idx]
            scheduleTrackedAutosave(for: sessionToSave) { [weak self] in
                guard let self else { return }
                _ = try? await autosaveSession(sessionToSave)
            }
        }

        return updatedTab.id
    }

    @MainActor
    func assignSession(_ sessionID: UUID, toTabID tabID: UUID, setActiveForTab: Bool) async {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[idx].composeTabID = tabID
        refreshSessionLists()
        if setActiveForTab {
            workspaceManager.setActiveChatSessionID(sessionID, forTabID: tabID)
        }
        let sessionToSave = sessions[idx]
        scheduleTrackedAutosave(for: sessionToSave) { [weak self] in
            guard let self else { return }
            _ = try? await autosaveSession(sessionToSave)
        }
    }

    // MARK: - Workspace Switch Handling

    /// Catalog ownership is bookkeeping, not permission authority. Same-owner hydration must
    /// retain live messages, queries and pins; explicit per-session reload still reads disk.
    func prepareChatSessionCatalog(for workspace: WorkspaceModel) {
        let storagePath = workspace.customStoragePath?.standardizedFileURL
        if chatSessionCatalogWorkspaceID != nil,
           chatSessionCatalogWorkspaceID != workspace.id || chatSessionCatalogStoragePath != storagePath
        {
            invalidateWorkspaceChatSessionLoads()
            sessions.removeAll()
            dropMessagesSafely()
            cleanupShadowHolders()
            clearAllSessionStorage()
            currentSessionID = nil
        }
        chatSessionCatalogWorkspaceID = workspace.id
        chatSessionCatalogStoragePath = storagePath
        hydrateActiveOracleTurns(workspaceID: workspace.id)
    }

    /// Logical deletion invalidates every older disk snapshot, including disk-only entries.
    func invalidateWorkspaceChatSessionLoads() {
        workspaceChatSessionLoadGeneration += 1
    }

    /// Capture before deletion suspends; an old owner must not invalidate a successor's restore.
    func captureChatSessionCatalogDeletionFence(
        for workspaceID: UUID?, sessionID: UUID? = nil
    ) -> (invalidate: @MainActor () -> Void, isCurrent: @MainActor () -> Bool) {
        let ownerID = chatSessionCatalogWorkspaceID
        let storagePath = chatSessionCatalogStoragePath
        // Legacy disk headers can omit workspaceID. Only exact current-catalog membership
        // supplies that bookkeeping fallback; it never grants continuation or routing authority.
        let belongsToOwner = workspaceID == ownerID ||
            (workspaceID == nil && sessions.contains { $0.id == sessionID })
        let isCurrent: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return chatSessionCatalogWorkspaceID == ownerID && chatSessionCatalogStoragePath == storagePath
        }
        return ({ [weak self] in
            guard let self, ownerID != nil, belongsToOwner, isCurrent() else { return }
            invalidateWorkspaceChatSessionLoads()
        }, isCurrent)
    }

    private func isActiveChatWorkspace(_ workspace: WorkspaceModel?) -> Bool {
        workspace?.id == workspaceManager.activeWorkspace?.id &&
            workspace?.customStoragePath?.standardizedFileURL == workspaceManager.activeWorkspace?.customStoragePath?.standardizedFileURL
    }

    @MainActor
    private func handleWorkspaceSwitched(to newWorkspace: WorkspaceModel?) async {
        // A delayed listener callback must not clear a newer workspace's runtime ownership.
        guard isActiveChatWorkspace(newWorkspace) else { return }
        if let newWorkspace { prepareChatSessionCatalog(for: newWorkspace) }
        invalidateWorkspaceChatSessionLoads()
        let chatSessionLoadGeneration = workspaceChatSessionLoadGeneration

        #if DEBUG
            let chatWorkspaceSwitchStartMS = restorePerfRecorder.timestampMSIfEnabled()
            restorePerfRecorder.event(
                "chat.workspaceSwitch.begin",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(newWorkspace?.id),
                    "hasWorkspace": "\(newWorkspace != nil)",
                    "sessionsBefore": "\(sessions.count)",
                    "currentSessionID": restorePerfRecorder.shortID(currentSessionID)
                ]
            )
        #endif
        // If there's no new workspace, clear sessions or do fallback
        guard let workspace = newWorkspace else {
            chatSessionCatalogWorkspaceID = nil
            chatSessionCatalogStoragePath = nil
            // Clear sessions
            #if DEBUG
                let clearStateStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            sessions.removeAll()
            dropMessagesSafely()
            cleanupShadowHolders()
            clearAllSessionStorage()
            currentSessionID = nil
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.clearState",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(nil),
                        "duration": clearStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.end",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(nil),
                        "sessionsAfter": "\(sessions.count)",
                        "currentSessionID": restorePerfRecorder.shortID(currentSessionID),
                        "outcome": "clearedNoWorkspace",
                        "duration": chatWorkspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        // 1) Clear any current sessions
        #if DEBUG
            let clearStateStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        #if DEBUG
            restorePerfRecorder.event(
                "chat.workspaceSwitch.clearState",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "duration": clearStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        // 2) Load all sessions from the newly active workspace's Chats/ folder
        #if DEBUG
            var listedFiles: [URL] = []
            let listSessionsStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        do {
            let files = try await chatData.listChatSessions(for: workspace)
            #if DEBUG
                listedFiles = files
            #endif
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.listSessions",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "fileCount": "\(files.count)",
                        "outcome": "success",
                        "duration": listSessionsStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            #if DEBUG
                let loadStubsStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            let batch = await chatData.loadChatSessionStubs(
                from: files,
                maxConcurrent: workspaceSwitchChatStubLoadConcurrency
            )

            #if DEBUG
                await workspaceChatSessionLoadBeforePublicationForTesting?(workspace.id, chatSessionLoadGeneration)
            #endif

            guard chatSessionLoadGeneration == workspaceChatSessionLoadGeneration,
                  isActiveChatWorkspace(workspace)
            else {
                #if DEBUG
                    restorePerfRecorder.event(
                        "chat.workspaceSwitch.loadStubs",
                        fields: [
                            "workspaceID": restorePerfRecorder.shortID(workspace.id),
                            "fileCount": "\(files.count)",
                            "loaded": "\(batch.loadedCount)",
                            "failed": "\(batch.failedCount)",
                            "mode": "boundedConcurrent",
                            "concurrencyLimit": "\(workspaceSwitchChatStubLoadConcurrency)",
                            "outcome": "staleDiscarded",
                            "duration": loadStubsStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                    restorePerfRecorder.event(
                        "chat.workspaceSwitch.end",
                        fields: [
                            "workspaceID": restorePerfRecorder.shortID(workspace.id),
                            "sessionsAfter": "\(sessions.count)",
                            "currentSessionID": restorePerfRecorder.shortID(currentSessionID),
                            "outcome": "staleDiscarded",
                            "duration": chatWorkspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                #endif
                return
            }

            for failure in batch.failures {
                print("Could not load session at \(failure.fileURL): \(failure.message)")
            }
            // Live entries may have been admitted or updated after the disk snapshot began.
            // Never replace their authority, loaded messages or active query ownership with stubs.
            let liveIDs = Set(sessions.map(\.id))
            sessions.append(contentsOf: batch.sessions.filter { !liveIDs.contains($0.id) })
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.loadStubs",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "fileCount": "\(batch.requestedCount)",
                        "loaded": "\(batch.loadedCount)",
                        "failed": "\(batch.failedCount)",
                        "mode": "boundedConcurrent",
                        "concurrencyLimit": "\(workspaceSwitchChatStubLoadConcurrency)",
                        "outcome": "success",
                        "duration": loadStubsStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
        } catch {
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.listSessions",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "fileCount": "\(listedFiles.count)",
                        "outcome": "error",
                        "duration": listSessionsStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            print("Error listing chat sessions in new workspace: \(error)")
        }

        guard chatSessionLoadGeneration == workspaceChatSessionLoadGeneration,
              isActiveChatWorkspace(workspace)
        else {
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.end",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "sessionsAfter": "\(sessions.count)",
                        "currentSessionID": restorePerfRecorder.shortID(currentSessionID),
                        "outcome": "staleBeforeEnsureActiveSession",
                        "duration": chatWorkspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        // Suppression belongs only to implicit restoration, never a retained live chat.
        skipAutosaveCurrentSessionOnce = currentSessionID == nil
        defer { skipAutosaveCurrentSessionOnce = false }

        #if DEBUG
            let ensureActiveSessionStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        await ensureActiveSessionForCurrentTab(createIfMissing: true, fromPresentation: true)
        #if DEBUG
            restorePerfRecorder.event(
                "chat.workspaceSwitch.ensureActiveSession",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "duration": ensureActiveSessionStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
            restorePerfRecorder.event(
                "chat.workspaceSwitch.end",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "sessionsAfter": "\(sessions.count)",
                    "currentSessionID": restorePerfRecorder.shortID(currentSessionID),
                    "outcome": "completed",
                    "duration": chatWorkspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
    }

    // MARK: - Session Management

    /// Creates a brand-new ChatSession object, clearing the in-memory messages.
    /// If there’s an old session with unsaved messages, tries to save it first.
    @MainActor
    @discardableResult
    func startNewChatSession(
        id: UUID = UUID(),
        name: String = "New Chat",
        workspaceID: UUID? = nil,
        tabID: UUID? = nil,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        oracleGroupID: UUID? = nil,
        oracleLaneIndex: Int? = nil,
        oracleGroupSize: Int? = nil,
        oracleModelRaw: String? = nil,
        activateInUI: Bool = true,
        setActiveForTab: Bool = true,
        reuseBlankSession: Bool = true,
        fromPresentation: Bool = false
    ) async -> UUID? {
        implicitDefaultChat = nil
        if let activeWorkspace = workspaceManager.activeWorkspace,
           workspaceID == nil || workspaceID == activeWorkspace.id
        {
            prepareChatSessionCatalog(for: activeWorkspace)
        }
        let resolvedTabID = tabID ?? promptViewModel.activeComposeTabID

        // If there's already a blank session with that name, just switch to it
        if reuseBlankSession, let existingIndex = sessions.firstIndex(where: {
            $0.name == name &&
                $0.effectiveMessageCount == 0 &&
                $0.composeTabID == resolvedTabID &&
                $0.agentModeSessionID == agentModeSessionID &&
                $0.agentModeRunID == agentModeRunID
        }) {
            let existingID = sessions[existingIndex].id
            if setActiveForTab, let resolvedTabID {
                workspaceManager.setActiveChatSessionID(existingID, forTabID: resolvedTabID)
            }
            if activateInUI {
                currentSessionID = existingID
                setDisplayedSession(existingID)
                promptViewModel.selectedPromptIDsForChat.removeAll()
                promptViewModel.updateSelectedInstructions()
                unloadNonCurrentSessions()
            }
            return existingID
        }

        // Attempt saving the existing session if we have unsaved messages
        if let existingSession = currentSession {
            let hasMessages = !(messageStore[existingSession.id]?.isEmpty ?? messages.isEmpty)
            if hasMessages, !isSessionStreaming(existingSession.id) {
                autosaveChatHistory(for: existingSession.id, force: true)
            }
        }

        if activateInUI {
            promptViewModel.selectedPromptIDsForChat.removeAll()
            promptViewModel.updateSelectedInstructions()
        }

        // Capture current selections so the session restores them later
        let currentSelectedPaths: [String]
        let currentSelectedPrompts: [UUID]
        if !activateInUI, let resolvedTabID,
           let tab = workspaceManager.composeTab(with: resolvedTabID)
        {
            currentSelectedPaths = tab.selection.selectedPaths
            currentSelectedPrompts = tab.selectedMetaPromptIDs
        } else {
            currentSelectedPaths = promptViewModel.fileManager.selectedFiles.map(\.fullPath)
            currentSelectedPrompts = Array(promptViewModel.selectedPromptIDs)
        }
        let preferredModelName = promptViewModel.preferredModel
        let selectedChatPresetId = promptViewModel.selectedChatPresetID

        let newSession = ChatSession(
            id: id,
            workspaceID: workspaceID ?? workspaceManager.activeWorkspace?.id,
            composeTabID: resolvedTabID,
            agentModeSessionID: agentModeSessionID,
            agentModeRunID: agentModeRunID,
            oracleGroupID: oracleGroupID,
            oracleLaneIndex: oracleLaneIndex,
            oracleGroupSize: oracleGroupSize,
            oracleModelRaw: oracleModelRaw,
            name: name,
            selectedFilePaths: currentSelectedPaths,
            selectedPromptIDs: currentSelectedPrompts,
            preferredAIModel: preferredModelName,
            selectedChatPresetID: selectedChatPresetId
        )
        if fromPresentation, let active = workspaceManager.activeWorkspace,
           WorkspaceManagerViewModel.isSyntheticFallbackWorkspace(active),
           newSession.workspaceID == active.id, resolvedTabID == promptViewModel.activeComposeTabID
        {
            implicitDefaultChat = newSession
        }
        sessions.append(newSession)
        if setActiveForTab, let resolvedTabID {
            workspaceManager.setActiveChatSessionID(newSession.id, forTabID: resolvedTabID)
        }
        ensureSessionStorage(newSession.id)
        if activateInUI {
            currentSessionID = newSession.id
            // Clear messages but preserve ephemeral state
            dropMessagesSafely()
            setDisplayedSession(newSession.id)
            updateLatestTokenCounts()
            // Unload non-current sessions to reduce memory pressure
            unloadNonCurrentSessions()
        }
        return newSession.id
    }

    // MARK: - Clone Sessions for Agent Fork

    /// Clones all tab-scoped chat sessions (Oracle) from one compose tab to another.
    /// Creates deep copies with new IDs, sets `composeTabID` to the destination, persists them,
    /// and optionally sets the destination tab's active chat session to the clone of the source's active session.
    ///
    /// - Parameters:
    ///   - sourceTabID: The compose tab to copy sessions from.
    ///   - destTabID: The compose tab to copy sessions into.
    ///   - setActiveSessionToClonedSourceActive: When true (default), sets the destination tab's
    ///     `activeChatSessionID` to the clone of the source tab's active chat session.
    /// - Returns: A mapping of source session ID → cloned session ID.
    @MainActor
    @discardableResult
    func cloneChatSessions(
        fromTabID sourceTabID: UUID,
        toTabID destTabID: UUID,
        setActiveSessionToClonedSourceActive: Bool = true
    ) async throws -> [UUID: UUID] {
        let sourceSessions = sessions(forTabID: sourceTabID)
        guard !sourceSessions.isEmpty else { return [:] }

        let sourceActiveID = workspaceManager.activeChatSessionID(forTabID: sourceTabID)
        var idMapping: [UUID: UUID] = [:]

        for sourceSession in sourceSessions {
            // Force-load the full session to avoid copying empty stubs
            guard let fullSession = await ensureSessionLoadedForBackground(sourceSession) else {
                print("[OracleVM] Warning: skipping session \(sourceSession.id) (\(sourceSession.name)) during fork clone — could not load")
                continue
            }

            let clonedID = UUID()

            // StoredMessage is a value type — copy directly.
            // Use the fully-loaded session's messages (StoredMessage) rather than
            // the live messageStore (AIChatMessage) since we're creating a ChatSession.
            var cloned = ChatSession(
                id: clonedID,
                workspaceID: fullSession.workspaceID,
                composeTabID: destTabID,
                // Handoff clones become destination-tab legacy history. Keeping source
                // Agent Mode ownership would hide them from the destination owner-filtered UI.
                agentModeSessionID: nil,
                agentModeRunID: nil,
                name: fullSession.name,
                savedAt: Date(),
                fileURL: nil,
                messages: fullSession.messages,
                selectedFilePaths: fullSession.selectedFilePaths,
                selectedPromptIDs: fullSession.selectedPromptIDs,
                preferredAIModel: fullSession.preferredAIModel,
                selectedChatPresetID: fullSession.selectedChatPresetID,
                oracleExecutionAuthority: fullSession.oracleExecutionAuthority
            )

            // Persist the clone and capture the file URL so the stub can resolve it later
            do {
                let url = try await autosaveSession(cloned)
                cloned.fileURL = url
            } catch {
                print("[OracleVM] Warning: failed to persist cloned session \(clonedID): \(error)")
                continue
            }

            // Register as a list stub in memory (lazy-loaded when activated)
            sessions.append(cloned.listStub())
            idMapping[fullSession.id] = clonedID
        }

        // Set destination tab's active chat session to the clone of the source active.
        // If the source active wasn't cloned (or was nil), fall back to the first clone
        // to prevent ensureActiveSessionForCurrentTab from creating a blank "New Chat".
        if setActiveSessionToClonedSourceActive, !idMapping.isEmpty {
            let clonedActive: UUID = if let srcActive = sourceActiveID, let mapped = idMapping[srcActive] {
                mapped
            } else {
                // Deterministic fallback: use the clone of the first source session
                idMapping[sourceSessions.first!.id] ?? idMapping.values.first!
            }
            workspaceManager.setActiveChatSessionID(clonedActive, forTabID: destTabID)
        }

        refreshSessionLists()
        return idMapping
    }

    /// Forks the current chat session from the specified message ID.
    @MainActor
    func forkChatSession(from messageId: UUID) async {
        guard let originalSession = currentSession else {
            print("Error: No current session to fork from.")
            return
        }

        // Find the index of the message to fork from
        let liveMessages = messageStore[originalSession.id] ?? messages
        guard let forkMessageIndex = liveMessages.firstIndex(where: { $0.id == messageId }) else {
            print("Error: Could not find the message to fork from in the current session.")
            return
        }

        // Ensure the original session is saved before forking
        do {
            try await autosaveSession(originalSession)
        } catch {
            print("Warning: Failed to save original session before forking: \(error)")
            // Continue anyway, but log the warning
        }

        // Create the list of messages for the new session (up to and including the fork point)
        let messagesToCopy = Array(liveMessages.prefix(through: forkMessageIndex)).map { msg in
            StoredMessage(
                id: msg.id,
                isUser: msg.isUser,
                rawText: msg.content,
                timestamp: Date(),
                sequenceIndex: msg.sequenceIndex,
                allowedFilePaths: msg.allowedFilePaths.isEmpty ? nil : msg.allowedFilePaths,
                fileAttachments: msg.fileAttachments.isEmpty ? nil : msg.fileAttachments,
                promptTokens: msg.promptTokens,
                completionTokens: msg.completionTokens,
                cost: msg.cost,
                modelName: msg.modelName
            )
        }

        // Determine a unique name for the forked session
        // First, extract the base name by removing any existing fork indicators
        let baseName: String
        let existingForkMatch = originalSession.name.range(of: #" \(Forked(?: \d+)?\)$"#, options: .regularExpression)
        if let match = existingForkMatch {
            baseName = String(originalSession.name[..<match.lowerBound])
        } else {
            baseName = originalSession.name
        }

        // Find the highest fork count for this base name
        var maxForkCount = 0
        for session in sessions {
            if session.name == baseName {
                // Base name exists without fork indicator
                maxForkCount = max(maxForkCount, 0)
            } else if session.name.hasPrefix(baseName + " (Forked") {
                // Extract the fork count from the name
                if session.name == baseName + " (Forked)" {
                    maxForkCount = max(maxForkCount, 1)
                } else if let countMatch = session.name.range(of: #"\(Forked (\d+)\)$"#, options: .regularExpression) {
                    let countStr = session.name[countMatch].dropFirst("(Forked ".count).dropLast(")".count)
                    if let count = Int(countStr) {
                        maxForkCount = max(maxForkCount, count)
                    }
                }
            }
        }

        // Create the new name with the next fork count
        let nextForkCount = maxForkCount + 1
        let newName = nextForkCount == 1 ? "\(baseName) (Forked)" : "\(baseName) (Forked \(nextForkCount))"

        // Create the new forked session
        let newSession = ChatSession(
            id: UUID(), // New unique ID
            workspaceID: originalSession.workspaceID,
            composeTabID: originalSession.composeTabID,
            name: newName,
            savedAt: Date(), // Will be updated on save
            fileURL: nil, // New session, no file yet
            messages: messagesToCopy,
            selectedFilePaths: originalSession.selectedFilePaths, // Or maybe capture current selection? Decide based on desired UX
            selectedPromptIDs: originalSession.selectedPromptIDs, // Same as above
            preferredAIModel: originalSession.preferredAIModel,
            selectedChatPresetID: originalSession.selectedChatPresetID,
            oracleExecutionAuthority: originalSession.oracleExecutionAuthority
        )

        // Add the new session to the list and switch to it
        sessions.append(newSession)
        await switchToSession(newSession.id)

        // Trigger an autosave for the newly created session
        autosaveChatHistory() // This will save the *new* current session
    }

    @MainActor
    func switchToSession(_ id: UUID, setActiveForTab: Bool = true) async {
        if setActiveForTab { implicitDefaultChat = nil }
        guard currentSessionID != id else {
            return
        }

        guard let existingSession = sessions.first(where: { $0.id == id }) else { return }

        sessionSwitchGeneration += 1
        let switchGeneration = sessionSwitchGeneration
        sessionSwitchInProgressID = id
        defer {
            if sessionSwitchGeneration == switchGeneration {
                sessionSwitchInProgressID = nil
            }
        }

        // Autosave – but *skip once* if this is the implicit blank chat that was
        // created right after a workspace switch.
        if skipAutosaveCurrentSessionOnce {
            skipAutosaveCurrentSessionOnce = false // consume the ticket
        } else {
            if let currentSessionID, !isSessionStreaming(currentSessionID) {
                autosaveChatHistory(for: currentSessionID)
            }
        }

        let targetTabID = await ensureTabForSession(existingSession)
        guard sessionSwitchGeneration == switchGeneration else { return }
        if setActiveForTab, let targetTabID {
            workspaceManager.setActiveChatSessionID(id, forTabID: targetTabID)
        }

        if let targetTabID,
           promptViewModel.activeComposeTabID != targetTabID
        {
            isSwitchingTabsForSession = true
            await promptViewModel.switchComposeTab(targetTabID, focusIntent: .preservesLiveText)
            isSwitchingTabsForSession = false
        }
        guard sessionSwitchGeneration == switchGeneration else { return }

        let shouldPreload = sessionNeedsMessageLoad(existingSession)
        let resolvedSession: ChatSession
        if shouldPreload {
            guard let loadedSession = await ensureSessionLoadedForBackground(existingSession) else { return }
            guard sessionSwitchGeneration == switchGeneration else { return }
            resolvedSession = loadedSession
        } else {
            resolvedSession = sessions.first(where: { $0.id == id }) ?? existingSession
        }

        currentSessionID = id
        setDisplayedSession(id)
        updateLatestTokenCounts()
        updateUpcomingInputTokenText()
        guard sessionSwitchGeneration == switchGeneration else { return }
        await workspaceManager.restoreChatSessionState(resolvedSession, restoreSelection: false)
        guard sessionSwitchGeneration == switchGeneration else { return }
        unloadNonCurrentSessions()
    }

    /// Selects a session by its short ID (e.g., "plan-ABC123")
    @MainActor
    func selectSession(byShortID shortID: String) {
        guard let session = sessions.first(where: { $0.shortID == shortID }) else { return }
        Task {
            await switchToSession(session.id)
        }
    }

    @MainActor
    func reloadCurrentSession() async {
        if let currentSessionID, isSessionStreaming(currentSessionID) {
            print("Cannot reload current session while AI streaming is in progress.")
            return
        }
        guard let session = currentSession else {
            print("No current session to reload.")
            return
        }

        dropMessagesSafely()
        if let fileURL = session.fileURL {
            await loadChatSession(from: fileURL)
        } else {
            await reloadSessionFromMemory(session)
        }
    }

    /// Recompute *all* prompt- vs. completion-token totals, divide by 1 000, and show "k" notation
    @MainActor
    private func updateLatestTokenCounts() {
        // Cancel any in-flight calculation first
        latestTokenCountsTask?.cancel()

        // Snapshot the data we need on the main thread first
        let aiMessagesSnapshot = messages.filter { !$0.isUser }

        // Spawn the heavy work in background and keep a handle
        let task = Task.detached { [weak self] in
            guard let self else { return }

            // Filter only messages that already have counts
            let aiMessagesWithCounts = aiMessagesSnapshot.filter {
                $0.promptTokens != nil && $0.completionTokens != nil
            }

            // If nothing finalised yet – fallback quickly
            guard !aiMessagesWithCounts.isEmpty else {
                await MainActor.run {
                    self.tokenDisplayText = ""
                    // Clear handle – finished
                    self.latestTokenCountsTask = nil
                }
                return
            }

            // Sum tokens & costs
            let totalInput = aiMessagesWithCounts.reduce(0) { $0 + ($1.promptTokens ?? 0) }
            let totalOutput = aiMessagesWithCounts.reduce(0) { $0 + ($1.completionTokens ?? 0) }
            let totalCost = aiMessagesWithCounts.compactMap(\.cost).reduce(0, +)

            func fmt(_ n: Int) -> String {
                let k = Double(n) / 1000
                return k.truncatingRemainder(dividingBy: 1) == 0
                    ? String(format: "%.0f", k)
                    : String(format: "%.1f", k)
            }
            let display: String = {
                if totalCost > 0 {
                    let costStr = String(format: "%.3f", totalCost)
                    return "Total tok: \(fmt(totalInput))k in | \(fmt(totalOutput))k out | ~$\(costStr)"
                } else {
                    return "Total Tok: \(fmt(totalInput))k in | \(fmt(totalOutput))k out"
                }
            }()

            // Publish back on main thread
            await MainActor.run {
                self.tokenDisplayText = display
                // Clear handle – finished
                self.latestTokenCountsTask = nil
            }
        }
        latestTokenCountsTask = task
    }

    // MARK: - Message Cleanup Helpers

    @MainActor
    private func clearMessagesGradually() {
        messageReaper.drain(&messages)
    }

    @MainActor
    private func dropMessagesSafely() {
        isBatchLoadingMessages = true
        defer { isBatchLoadingMessages = false }
        let messageIds = Set(messages.map(\.id))
        clearMessagesGradually()
        for id in messageIds {
            if let sessionID = sessionIDByMessageId[id],
               streamingSessions.contains(sessionID)
            {
                continue
            }
        }
        // Reserve for upcoming load; avoids thrash on re-fill
        messages.reserveCapacity(512)
    }

    @MainActor
    private func cleanupShadowHolders() {
        ephemeralState.clearAll()
    }

    @MainActor
    private func unloadNonCurrentSessions() {
        guard let currentSessionID else { return }
        let pinnedSessions = Set(pinnedSessionRefCounts.keys)
        let recentSessions = Set(recentDisplayedSessionIDs.prefix(recentDisplayedSessionLimit))
        let protectedSessions = Set([currentSessionID]).union(streamingSessions).union(pinnedSessions).union(recentSessions)

        for idx in sessions.indices {
            guard !protectedSessions.contains(sessions[idx].id) else { continue }
            // Only stub sessions that have a fileURL (so they can be reloaded)
            guard sessions[idx].fileURL != nil else { continue }
            // Skip sessions that are already stubs
            guard !sessions[idx].isListStub else { continue }

            sessions[idx] = sessions[idx].listStub()
        }

        for sessionID in messageStore.keys where !protectedSessions.contains(sessionID) {
            purgeSessionStorage(sessionID)
        }
    }

    // MARK: - Load/Save from Disk

    /// Loads the specified file (a ChatSession JSON) from disk, then updates in-memory.
    func loadChatSession(from fileURL: URL) async {
        do {
            let session = try await chatData.loadChatSession(from: fileURL)
            if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[idx] = session
            } else {
                sessions.append(session)
            }
            currentSessionID = session.id
            await reloadSessionFromMemory(session)
            unloadNonCurrentSessions()
            promptViewModel.MarkDirty()
        } catch {
            print("Error loading chat session: \(error)")
        }
    }

    @MainActor
    private func reloadSessionFromMemory(
        _ session: ChatSession,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil
    ) async {
        guard contextBuilderScope?.isLive != false else { return }
        let shouldAffectDisplayed = session.id == currentSessionID
        if shouldAffectDisplayed, contextBuilderScope == nil {
            // Scoped background loads stage their replacement until the post-await guard, so
            // expiry during parsing cannot leave an empty displayed transcript or loading flag.
            isBatchLoadingMessages = true
            clearMessagesGradually()
        }

        // Sort messages by sequence index
        let sortedMessages = session.messages.sorted { $0.sequenceIndex < $1.sequenceIndex }

        // Parse messages in parallel
        var newMessages = [AIChatMessage]()
        await withTaskGroup(of: AIChatMessage?.self) { group in
            for storedMsg in sortedMessages {
                group.addTask {
                    Self.parseSingleRawMessage(storedMsg)
                }
            }
            for await parsedResult in group {
                if let parsedMessage = parsedResult {
                    newMessages.append(parsedMessage)
                }
            }
        }

        guard contextBuilderScope?.isLive != false else { return }
        let newSortedMessages = newMessages.sorted { $0.sequenceIndex < $1.sequenceIndex }
        installSessionMessages(newSortedMessages, for: session.id, shouldAffectDisplayed: shouldAffectDisplayed)
        // Batch finished – re-enable token updates and do a single refresh
        if shouldAffectDisplayed {
            isBatchLoadingMessages = false
            updateLatestTokenCounts()
            updateUpcomingInputTokenText()
            await workspaceManager.restoreChatSessionState(session, restoreSelection: false)
        }

        // (updateUpcomingInputTokenText already called above)
    }

    private func installSessionMessages(_ replacement: [AIChatMessage], for sessionID: UUID, shouldAffectDisplayed: Bool) {
        if let existing = messageStore[sessionID] {
            for message in existing {
                sessionIDByMessageId.removeValue(forKey: message.id)
            }
        }
        // A reload can change the model label even when the message count is unchanged.
        objectWillChange.send()
        ensureSessionStorage(sessionID)
        nextSequenceIndexBySession[sessionID] = (replacement.last?.sequenceIndex ?? -1) + 1
        messageStore[sessionID] = replacement
        for msg in replacement {
            registerMessage(msg.id, sessionID: sessionID)
        }

        if shouldAffectDisplayed {
            currentQueryId = nil
            setDisplayedSession(sessionID)
        } else if currentSessionID == sessionID {
            messages = replacement
        }

        transcriptChanges.send(sessionID)
    }

    /*
     @MainActor
     func refreshSavedHistoryList() {
     	_ = chatHistoryManager.listSavedHistories()
     }
     */

    /// Returns the newly saved file URL for a given session, if successful.
    /// If the session has no workspace assigned, fails.
    /// If the session is a stub (messages unloaded), loads the full session first
    /// to avoid overwriting disk content with empty messages.
    @discardableResult
    func autosaveSession(_ session: ChatSession) async throws -> URL {
        // Must have a workspace
        guard let wsId = session.workspaceID,
              let ws = workspaceManager.workspaces.first(where: { $0.id == wsId })
        else {
            throw ChatSessionError.invalidFilename("Session is missing a valid workspaceID.")
        }

        var sessionToSave = session

        // Stub-safe: if the session is a stub (messages unloaded), we need to
        // load the full session from disk first to avoid wiping messages.
        if session.isListStub, let fileURL = session.fileURL {
            do {
                let fullSession = try await chatData.loadChatSession(from: fileURL)
                // Merge any updated metadata from the stub into the full session
                sessionToSave = fullSession
                sessionToSave.name = session.name
                sessionToSave.composeTabID = session.composeTabID
                sessionToSave.agentModeSessionID = session.agentModeSessionID
                sessionToSave.agentModeRunID = session.agentModeRunID
                sessionToSave.selectedFilePaths = session.selectedFilePaths
                sessionToSave.selectedPromptIDs = session.selectedPromptIDs
                sessionToSave.preferredAIModel = session.preferredAIModel
                sessionToSave.selectedChatPresetID = session.selectedChatPresetID
                sessionToSave.oracleExecutionAuthority = session.oracleExecutionAuthority
            } catch {
                print("Warning: Failed to load full session for stub-safe save, skipping save: \(error)")
                throw error
            }
        }

        return try await chatData.saveChatSession(sessionToSave, for: ws)
    }

    // MARK: - Loading All Sessions

    /// Load all chat sessions from all known workspaces.
    /// (Used once at init, or if you want to refresh everything.)
    @MainActor
    func loadSessionsFromWorkspace() async {
        await handleWorkspaceSwitched(to: workspaceManager.activeWorkspace)
    }

    // MARK: - Autosave

    func scheduleTrackedAutosave(
        for session: ChatSession,
        operation: @escaping @MainActor () async -> Void
    ) {
        guard let workspaceID = session.workspaceID else { return }
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            await operation()
            self?.finishTrackedAutosave(workspaceID: workspaceID, taskID: taskID)
        }
        autosaveTasksByWorkspaceID[workspaceID, default: [:]][taskID] = TrackedAutosave(sessionID: session.id, task: task)
    }

    func drainTrackedAutosaves(for workspaceID: UUID, sessionID: UUID? = nil) async {
        while let tasks = autosaveTasksByWorkspaceID[workspaceID]?.values.filter({ sessionID == nil || $0.sessionID == sessionID }),
              !tasks.isEmpty
        {
            for tracked in tasks {
                await tracked.task.value
            }
        }
    }

    private func finishTrackedAutosave(workspaceID: UUID, taskID: UUID) {
        autosaveTasksByWorkspaceID[workspaceID]?.removeValue(forKey: taskID)
        if autosaveTasksByWorkspaceID[workspaceID]?.isEmpty == true {
            autosaveTasksByWorkspaceID.removeValue(forKey: workspaceID)
        }
    }

    /// Update the current session’s data from in-memory `messages` & tasks, then save to disk.
    @MainActor
    func autosaveChatHistory(force: Bool = false) {
        guard let currentSessionID else { return }
        autosaveChatHistory(for: currentSessionID, force: force)
    }

    @MainActor
    func autosaveChatHistory(
        for sessionID: UUID,
        force: Bool = false,
        completion: ((Bool) -> Void)? = nil
    ) {
        // ------------------------------------------------------------------
        // 0️⃣  Preconditions
        // ------------------------------------------------------------------
        guard let session = sessions.first(where: { $0.id == sessionID }), session.workspaceID != nil else {
            completion?(false)
            return
        }
        guard let liveMessages = messageStore[sessionID] ?? (sessionID == currentSessionID ? messages : nil) else {
            completion?(false)
            return
        }

        // ------------------------------------------------------------------
        // 1️⃣  Fast‑path: detect "no changes" and bail early
        // ------------------------------------------------------------------
        let isOracleControlled = oracleControlledResponseIDs.contains {
            sessionIDByMessageId[$0] == sessionID
        }
        let usesPromptSelections = !isOracleControlled && Self.shouldUseLivePromptStateForAutosave(
            sessionID: sessionID,
            currentSessionID: currentSessionID,
            sessionComposeTabID: session.composeTabID,
            activeComposeTabID: promptViewModel.activeComposeTabID
        )
        let selectedFilePaths = usesPromptSelections
            ? promptViewModel.fileManager.selectedFiles.map(\.fullPath)
            : session.selectedFilePaths
        let selectedPromptIDs = usesPromptSelections
            ? Array(promptViewModel.selectedPromptIDsForChat)
            : session.selectedPromptIDs

        // Did the last message itself change?
        let lastStored = session.messages.last
        let lastLive = liveMessages.last
        let lastMessageUnchanged: Bool = {
            guard let stored = lastStored,
                  let live = lastLive
            else { return true } // no messages → treat as unchanged
            return stored.id == live.id &&
                stored.rawText == live.content
        }()

        // NEW ▶︎ catch changes to the session‑level preferred model
        // Handle optional vs non-optional comparison properly
        let sessionModel = session.preferredAIModel ?? ""
        let modelChanged = usesPromptSelections
            ? sessionModel != promptViewModel.preferredModel
            : false

        // NEW: Chat preset change detection
        let presetChanged = usesPromptSelections
            ? session.selectedChatPresetID != promptViewModel.selectedChatPresetID
            : false

        // Compare file paths and prompt IDs as sets to ignore order
        let filePathsChanged = Set(session.selectedFilePaths) != Set(selectedFilePaths)
        let promptIDsChanged = Set(session.selectedPromptIDs) != Set(selectedPromptIDs)

        let shouldSkipChangeCheck = sessionID != currentSessionID || session.isListStub
        let nothingChanged =
            session.messages.count == liveMessages.count &&
            !filePathsChanged &&
            !promptIDsChanged &&
            lastMessageUnchanged &&
            !modelChanged && // ← NEW guard
            !presetChanged // ← NEW guard for preset

        /*
         		print("""
         Change Detection:
         - Message count changed: \(currentSession.messages.count != messages.count) (\(currentSession.messages.count) → \(messages.count))
         - File paths changed: \(filePathsChanged)
           - Current session files (\(currentSession.selectedFilePaths.count)): \(currentSession.selectedFilePaths)
           - New selected files (\(selectedFilePaths.count)): \(selectedFilePaths)
           - Added files: \(Set(selectedFilePaths).subtracting(Set(currentSession.selectedFilePaths)))
           - Removed files: \(Set(currentSession.selectedFilePaths).subtracting(Set(selectedFilePaths)))
         - Prompt IDs changed: \(promptIDsChanged)
         - Last message changed: \(!lastMessageUnchanged)
         - Model changed: \(modelChanged) (\(String(describing: currentSession.preferredAIModel)) → \(String(describing: promptViewModel.preferredModel)))
         - Nothing changed: \(nothingChanged)
         """)
         		*/

        if !force && !shouldSkipChangeCheck && nothingChanged {
            oracleViewModelDebugLog("autosaveChatHistory -> skipped (no meaningful changes)")
            completion?(true)
            return
        }

        // ------------------------------------------------------------------
        // 2️⃣  Build StoredMessage array from live messages
        // ------------------------------------------------------------------
        let storedMessages: [StoredMessage] = liveMessages.map { msg in
            StoredMessage(
                id: msg.id,
                isUser: msg.isUser,
                rawText: msg.content,
                timestamp: Date(),
                sequenceIndex: msg.sequenceIndex,
                allowedFilePaths: msg.allowedFilePaths.isEmpty ? nil : msg.allowedFilePaths,
                fileAttachments: msg.fileAttachments.isEmpty ? nil : msg.fileAttachments,
                promptTokens: msg.promptTokens,
                completionTokens: msg.completionTokens,
                cost: msg.cost,
                modelName: msg.modelName
            )
        }

        // ------------------------------------------------------------------
        // 5️⃣  Capture current selections & preferred model
        // ------------------------------------------------------------------
        let sessionSelectedFilePaths = selectedFilePaths
        let sessionSelectedPromptIDs = selectedPromptIDs
        let selectedModelName = usesPromptSelections ? promptViewModel.preferredModel : session.preferredAIModel
        let selectedChatPresetId = usesPromptSelections ? promptViewModel.selectedChatPresetID : session.selectedChatPresetID

        // ------------------------------------------------------------------
        // 6️⃣  Build an updated copy of the session
        // ------------------------------------------------------------------
        var sessionCopy = session
        sessionCopy.messages = storedMessages
        sessionCopy.savedAt = Date()
        sessionCopy.selectedFilePaths = sessionSelectedFilePaths
        sessionCopy.selectedPromptIDs = sessionSelectedPromptIDs
        sessionCopy.preferredAIModel = selectedModelName
        sessionCopy.selectedChatPresetID = selectedChatPresetId

        // ------------------------------------------------------------------
        // 7️⃣  Persist to disk
        // ------------------------------------------------------------------
        scheduleTrackedAutosave(for: sessionCopy) { [weak self] in
            guard let self else { return }
            do {
                let fileURL = try await autosaveSession(sessionCopy)
                if let idx = sessions.firstIndex(where: { $0.id == sessionCopy.id }) {
                    var updated = sessionCopy
                    updated.fileURL = fileURL
                    updated.savedAt = sessionCopy.savedAt

                    // Keep only the active session loaded; list entries should be lightweight.
                    // Skip stubbing if a caller has pinned the session.
                    if sessionCopy.id != currentSessionID, !isSessionPinned(sessionCopy.id) {
                        updated = updated.listStub()
                        updated.fileURL = fileURL
                        updated.savedAt = sessionCopy.savedAt
                    }
                    sessions[idx] = updated
                }
                unloadNonCurrentSessions()
                workspaceManager.pollAndSaveState()
                completion?(true)
            } catch {
                print("Autosave failed: \(error)")
                completion?(false)
            }
        }
    }

    // MARK: - Prompt

    @MainActor
    private func sendPromptFromPromptViewModel() async {
        await startNewChatSession(name: "New Chat")

        storeTextAndSend(for: currentSessionID, promptViewModel.promptText)
        // Only copy stored prompts into Chat when the Chat preset is Manual.
        // For non-manual presets, do not push prompt selections over since the user
        // has no clear visibility into them in that context, and presets may manage
        // their own meta-instructions.
        let isManualChatPreset = promptViewModel.currentChatPreset().id == ChatPreset.BuiltIn.manual.id
        if isManualChatPreset {
            promptViewModel.selectedPromptIDsForChat = promptViewModel.selectedPromptIDs
            // Ensure chat meta-instructions reflect the copied selection
            promptViewModel.updateMetaInstructions()
        }

        // Defer focus change to avoid triggering during layout passes
        DispatchQueue.main.async { [weak self] in
            self?.focusInputField = true
        }
    }

    @MainActor
    func removeMessage(_ messageId: UUID) async {
        // If removing the last AI message, skip partial parse,
        // because the user wants to discard it entirely:
        guard let sessionID = sessionIDByMessageId[messageId] ?? currentSessionID else { return }
        if let last = messageStore[sessionID]?.last, last.id == messageId, !last.isUser {
            await cancelAIResponse(in: sessionID, skipPartialParseAndSave: true)
        }
        withSessionMessages(sessionID) { msgs in
            msgs.removeAll { $0.id == messageId }
        }
        sessionIDByMessageId.removeValue(forKey: messageId)

        // if no more AI messages exist, reset the current query ID:
        if runStateBySession[sessionID]?.activeQueryId == messageId {
            clearSessionStreaming(sessionID)
        }
        autosaveChatHistory(for: sessionID)
    }

    /// Edits a user message and resends the conversation from that point.
    /// If the message being edited is not the last user message, forks the chat.
    @MainActor
    func editAndResendMessage(messageId: UUID, newContent: String) async {
        guard !newContent.isEmpty else { return }
        guard let session = currentSession else { return }
        let liveMessages = messageStore[session.id] ?? messages

        // Find the message to edit
        guard let messageIndex = liveMessages.firstIndex(where: { $0.id == messageId }) else {
            print("Error: Could not find message to edit")
            return
        }

        let messageToEdit = liveMessages[messageIndex]
        guard messageToEdit.isUser else {
            print("Error: Can only edit user messages")
            return
        }

        // Check if there are messages after this one
        let hasSubsequentMessages = messageIndex < liveMessages.count - 1
        // A fork has its own conversation. An in-place edit needs this transcript to be idle.
        if !hasSubsequentMessages || messageIndex == 0 {
            guard OracleHistoryAdmission.shared.activeTurn(for: session.id) == nil else { return }
        }

        if hasSubsequentMessages {
            if messageIndex == 0 {
                // If editing the first message, just remove it and all subsequent messages
                // No need to fork - we're essentially restarting the chat
                let removedIds = messageStore[session.id]?.map(\.id) ?? []
                withSessionMessages(session.id) { $0.removeAll() }
                for id in removedIds {
                    sessionIDByMessageId.removeValue(forKey: id)
                }
            } else {
                // Fork to the message BEFORE the one we're editing
                // This way the forked chat will end right before the message we want to replace
                let previousMessageId = liveMessages[messageIndex - 1].id
                await forkChatSession(from: previousMessageId)
            }
        } else {
            // Just editing the last message - remove it so we can replace it
            withSessionMessages(session.id) { msgs in
                msgs.removeAll { $0.id == messageId }
            }
            sessionIDByMessageId.removeValue(forKey: messageId)
        }

        // Send the edited message (this creates a new user message and gets AI response)
        await sendMessage(newContent)
    }

    private func validatedOverrideAIMessage(
        _ overrideAIMessage: AIMessage,
        newUserMessage: String,
        selectionOverride: StoredSelection?,
        overrideMode: PromptViewModel.PlanActMode?
    ) -> AIMessage? {
        guard selectionOverride != nil else {
            print("Warning: Ignoring overrideAIMessage without selectionOverride to keep prompt scope aligned with UI metadata.")
            return nil
        }
        guard overrideMode != nil else {
            print("Warning: Ignoring overrideAIMessage without overrideMode.")
            return nil
        }
        let packagedUserMessage = """
        <user_instructions>
        \(newUserMessage)
        </user_instructions>
        """
        guard let lastUserMessage = overrideAIMessage.conversationMessages.last(where: { $0.role == .user })?.content,
              lastUserMessage == newUserMessage || lastUserMessage == packagedUserMessage
        else {
            print("Warning: Ignoring overrideAIMessage because its final user message does not match the current send input.")
            return nil
        }
        return overrideAIMessage
    }

    // MARK: - Main Send/Receive Flow

    private func workspaceForOracleAdmission(_ workspaceID: UUID?) -> WorkspaceModel? {
        if let workspaceID { return workspaceManager.workspace(withID: workspaceID) }
        return workspaceManager.activeWorkspace
    }

    func beginPhysicalOracleTurn(sessionID: UUID, workspaceID: UUID?) throws -> OracleHistoryAdmission.Turn {
        try OracleHistoryAdmission.shared.beginTurn(
            sessionID: sessionID, workspaceID: workspaceID, workspace: workspaceForOracleAdmission(workspaceID), origin: .physical(ObjectIdentifier(self))
        )
    }

    func finishPhysicalOracleTurn(_ turn: OracleHistoryAdmission.Turn) async {
        if let workspaceID = turn.workspaceID {
            await drainTrackedAutosaves(for: workspaceID, sessionID: turn.sessionID)
        }
        if activeQueryId(for: turn.sessionID) == turn.queryID {
            clearSessionStreaming(turn.sessionID)
            clearMCPSessionUIState(for: turn.sessionID)
        }
        OracleHistoryAdmission.shared.finishTurn(turn)
    }

    private func ownsPhysicalOracleTurn(queryID: UUID, sessionID: UUID) -> Bool {
        guard let turn = OracleHistoryAdmission.shared.activeTurn(for: sessionID) else { return false }
        return turn.queryID == queryID && turn.origin == .physical(ObjectIdentifier(self))
    }

    @MainActor
    @discardableResult
    func sendMessage(
        _ newUserMessage: String,
        sessionID: UUID? = nil,
        overrideModel: AIModel? = nil,
        overrideChatPresetID: UUID? = nil,
        oraclePromptConfiguration: OraclePromptConfiguration? = nil,
        overrideMode: PromptViewModel.PlanActMode? = nil,
        gitInclusionOverride: GitInclusion? = nil,
        gitBaseOverride: String? = nil,
        selectionOverride: StoredSelection? = nil,
        lookupContextOverride: WorkspaceLookupContext? = nil,
        reviewGitContextOverride: FrozenPromptGitReviewContext? = nil,
        overrideAIMessage: AIMessage? = nil,
        oracleAttachments: [OracleAttachment] = [],
        completionPolicy: OracleResponseCompletionPolicy = .interactive,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil,
        onQueryCreated: ((UUID) -> Void)? = nil,
        onProgress: ((_ text: String, _ reasoning: String?) -> Void)? = nil,
        backgroundJob: OracleBackgroundInvocationRegistry.Job? = nil,
        backgroundLaneIndex: Int = 0,
        reservedTurn: OracleHistoryAdmission.Turn? = nil
    ) async -> UUID? {
        guard !newUserMessage.isEmpty, contextBuilderScope?.isLive != false else { return nil }
        _ = true

        let targetSessionID: UUID
        if let sessionID {
            targetSessionID = sessionID
        } else if let currentSessionID {
            targetSessionID = currentSessionID
        } else {
            await startNewChatSession()
            guard let currentSessionID else { return nil }
            targetSessionID = currentSessionID
        }

        let admission = OracleHistoryAdmission.shared
        if let incumbent = admission.activeTurn(for: targetSessionID), incumbent.queryID != reservedTurn?.queryID {
            guard incumbent.origin == .physical(ObjectIdentifier(self)), physicalOracleWork[incumbent.queryID] != nil else { return nil }
            if finalizingAIResponses.contains(incumbent.queryID) || activeQueryId(for: targetSessionID) != incumbent.queryID {
                try? await waitForOracleTurnFinalization(incumbent.queryID)
            } else {
                await cancelAIResponse(in: targetSessionID, skipPartialParseAndSave: false, contextBuilderSuccessor: contextBuilderScope)
            }
        }

        guard contextBuilderScope?.isLive != false else { return nil }
        ensureSessionStorage(targetSessionID)

        // Create the user message
        // Only suspend when images are attached so the text-only path keeps
        // creating the user message synchronously on the main actor.
        let preparationID = oracleAttachments.isEmpty ? nil : UUID()
        runStateBySession[targetSessionID]?.pendingAttachmentPreparationID = preparationID
        defer {
            if let preparationID,
               runStateBySession[targetSessionID]?.pendingAttachmentPreparationID == preparationID
            {
                runStateBySession[targetSessionID]?.pendingAttachmentPreparationID = nil
            }
        }
        let fileAttachments: [AIChatFileAttachment]
        do {
            if oracleAttachments.isEmpty {
                fileAttachments = []
            } else {
                #if DEBUG
                    if let override = oracleImageThumbnailsForTesting {
                        fileAttachments = try await override(oracleAttachments)
                    } else {
                        fileAttachments = try await AIChatFileAttachment.thumbnails(from: oracleAttachments)
                    }
                #else
                    fileAttachments = try await AIChatFileAttachment.thumbnails(from: oracleAttachments)
                #endif
            }
        } catch {
            return nil
        }
        guard !Task.isCancelled, contextBuilderScope?.isLive != false,
              preparationID == nil || runStateBySession[targetSessionID]?.pendingAttachmentPreparationID == preparationID
        else { return nil }
        if preparationID != nil {
            runStateBySession[targetSessionID]?.pendingAttachmentPreparationID = nil
        }
        let turn: OracleHistoryAdmission.Turn
        if let reservedTurn {
            guard ownsPhysicalOracleTurn(queryID: reservedTurn.queryID, sessionID: targetSessionID) else { return nil }
            do { try admission.requirePublication(reservedTurn) } catch { return nil }
            turn = reservedTurn
        } else {
            let workspaceID = sessions.first(where: { $0.id == targetSessionID })?.workspaceID
            guard let admittedTurn = try? beginPhysicalOracleTurn(sessionID: targetSessionID, workspaceID: workspaceID) else { return nil }
            turn = admittedTurn
        }
        var publishedQuery = false
        defer {
            if !publishedQuery, reservedTurn == nil { admission.finishTurn(turn) }
        }
        if overrideModel == nil {
            clearMCPSessionUIState(for: targetSessionID)
        }
        let userId = UUID()
        let userMessage = AIChatMessage(
            id: userId,
            content: newUserMessage,
            isUser: true,
            sequenceIndex: nextSequenceIndex(for: targetSessionID),
            fileAttachments: fileAttachments
        )
        withSessionMessages(targetSessionID) { msgs in
            msgs.append(userMessage)
        }
        registerMessage(userId, sessionID: targetSessionID)

        let conversation = buildConversationEntries(for: targetSessionID)

        // Gather currently selected file paths
        let selectedPaths = selectionOverride?.selectedPaths ?? promptViewModel.fileManager.selectedFiles.map(\.fullPath)

        let presetModel = promptViewModel.modelFromCurrentChatPreset()
        let model = overrideModel ?? presetModel ?? promptViewModel.preferredAIModel

        // Check if the selected model is actually available (provider configured)
        #if DEBUG
            if let contextBuilderScope { contextBuilderBeforeAvailabilityForTesting?(contextBuilderScope, model) }
        #endif
        // A revoked lane adds no error turn: it falls through to the bind below, which refuses and
        // rolls back the user turn.
        if !promptViewModel.isModelAvailable(model), contextBuilderScope?.isLive != false {
            // Show error in chat instead of silently falling back
            let errorMessage = AIChatMessage(
                id: turn.queryID,
                content: "Error: The model '\(model.displayName)' is not available. Please check that the \(model.providerType.displayName) API key is configured in Settings.",
                isUser: false,
                isFinalized: true
            )
            withSessionMessages(targetSessionID) { msgs in
                msgs.append(errorMessage)
            }
            registerMessage(errorMessage.id, sessionID: targetSessionID)
            clearMCPSessionUIState(for: targetSessionID) // This send ends here; drop the label set for it.
            autosaveChatHistory(for: targetSessionID)
            await finishPhysicalOracleTurn(turn)
            await finalisationHub.fulfil(
                errorMessage.id,
                outcome: .failed(message: errorMessage.content)
            )
            return errorMessage.id
        }

        // Derive a string representation for storage / UI
        let modelDisplayName = model.displayName

        // Normal UI sends should remember the chat controls immediately.  Final
        // autosave can happen after the user switches compose tabs; by then
        // promptViewModel may already reflect the destination tab.
        if overrideModel == nil, selectionOverride == nil {
            refreshSessionChatControlsFromLivePromptState(for: targetSessionID)
        }

        // Create a placeholder AI response
        let aiResponseId = turn.queryID
        guard contextBuilderScope?.bind(queryID: aiResponseId) != false else {
            // Refused before any query exists: undo this call's own user turn (no suspension since the
            // append), so the lane chat never keeps an unanswered turn that a continuation would replay.
            withSessionMessages(targetSessionID) { msgs in msgs.removeAll { $0.id == userId } }
            purgeMessageCaches(for: userId)
            return nil
        }
        contextBuilderScopes[aiResponseId] = contextBuilderScope
        let aiPlaceholder = AIChatMessage(
            id: aiResponseId,
            content: "",
            isUser: false,
            sequenceIndex: nextSequenceIndex(for: targetSessionID),
            allowedFilePaths: selectedPaths,
            modelName: modelDisplayName
        )
        withSessionMessages(targetSessionID) { msgs in
            msgs.append(aiPlaceholder)
        }
        registerMessage(aiResponseId, sessionID: targetSessionID)
        completionPolicies[aiResponseId] = contextBuilderScope == nil ? completionPolicy : .providerCompleted
        if oraclePromptConfiguration != nil {
            oracleControlledResponseIDs.insert(aiResponseId)
        }
        setSessionStreaming(targetSessionID, queryId: aiResponseId, streamId: nil)
        publishedQuery = true
        onQueryCreated?(aiResponseId)
        let backgroundQuery = backgroundJob.map { _ in backgroundOracleQueryIdentity(sessionID: targetSessionID, queryID: aiResponseId) }

        if currentSessionID == targetSessionID {
            updateLatestTokenCounts()
        }

        let producerTask = Task {
            var providerCleanupHandle: ProviderConversationCleanupHandle?
            do {
                let canPublish: @MainActor @Sendable () -> Bool = {
                    self.ownsPhysicalOracleTurn(queryID: aiResponseId, sessionID: targetSessionID) &&
                        self.activeQueryId(for: targetSessionID) == aiResponseId &&
                        self.canCommitContextBuilderLane(contextBuilderScope, backgroundQuery: backgroundQuery)
                }
                let shouldContinueStreaming = {
                    !Task.isCancelled && canPublish() && backgroundJob?.isCancellationRequested != true
                }
                guard shouldContinueStreaming() else {
                    throw CancellationError()
                }

                var aiMessage: AIMessage
                if let overrideAIMessage = overrideAIMessage.flatMap({
                    self.validatedOverrideAIMessage(
                        $0,
                        newUserMessage: newUserMessage,
                        selectionOverride: selectionOverride,
                        overrideMode: overrideMode
                    )
                }) {
                    aiMessage = overrideAIMessage
                } else {
                    let chatPreset: ChatPreset = if let oraclePromptConfiguration {
                        oraclePromptConfiguration.chatPreset
                    } else if let presetID = overrideChatPresetID,
                              let overridePreset = ChatPresetManager.shared.preset(with: presetID)
                    {
                        overridePreset
                    } else {
                        promptViewModel.currentChatPreset()
                    }
                    let overrideContext = oraclePromptConfiguration?.promptContext
                        ?? promptViewModel.resolvedPromptContext(from: chatPreset)

                    aiMessage = try await promptViewModel.packagePrompt(
                        conversation: conversation,
                        overrideModel: model,
                        overridePromptConfig: overrideContext,
                        overrideChatPreset: chatPreset,
                        oraclePromptConfiguration: oraclePromptConfiguration,
                        overrideMode: overrideMode,
                        gitInclusionOverride: gitInclusionOverride,
                        gitBaseOverride: gitBaseOverride,
                        selectionOverride: selectionOverride,
                        lookupContextOverride: lookupContextOverride,
                        reviewGitContextOverride: reviewGitContextOverride
                    )
                }
                if !oracleAttachments.isEmpty {
                    aiMessage.attachments = oracleAttachments
                }
                guard shouldContinueStreaming() else {
                    throw CancellationError()
                }
                #if DEBUG
                    OracleReviewPackagingDiagnostics.recordSubmission(aiMessage)
                    let (streamID, stream) = if let transportOverride =
                        oraclePostPackagingTransportOverrideForTesting
                    {
                        try await transportOverride(aiMessage, model)
                    } else {
                        try await aiQueriesService.sendPrompt(aiMessage, model: model)
                    }
                #else
                    let (streamID, stream) = try await aiQueriesService.sendPrompt(
                        aiMessage,
                        model: model
                    )
                #endif

                self.physicalOracleWork[aiResponseId]?.streamID = streamID
                guard shouldContinueStreaming(), contextBuilderScope?.bindStream(streamID) != false else {
                    await aiQueriesService.cancelStream(id: streamID)
                    await aiQueriesService.waitForProducer(id: streamID)
                    throw CancellationError()
                }

                await MainActor.run {
                    guard canPublish() else { return }
                    self.streamIDsByQueryId[aiResponseId] = streamID
                    self.setSessionStreaming(targetSessionID, queryId: aiResponseId, streamId: streamID)
                }

                var partialBuffer = ""
                var reasoningBuffer = ""
                var latestTokenInfo = ChatTokenInfo()
                var incompleteProviderReason: String?
                var streamEndDiagnostics: ProviderStreamEndDiagnostics?
                var didFinalize = false

                for try await output in stream {
                    guard shouldContinueStreaming() else { throw CancellationError() }
                    if let diagnostics = output.streamEndDiagnostics {
                        // Count-only end-of-stream facts: not activity, content, or an outcome.
                        streamEndDiagnostics = diagnostics
                        continue
                    }
                    let activityKind = Self.lifecycleActivityKind(for: output)
                    if output.isTransportActivity {
                        await MainActor.run {
                            guard canPublish() else { return }
                            if activityKind != nil {
                                guard self.recordObservedStreamActivity(for: aiResponseId, at: self.streamWatchdogNow) else { return }
                            }
                            #if DEBUG
                                self.streamOutputObservedForTesting?(aiResponseId, output)
                            #endif
                        }
                        continue
                    }

                    let delta = output.text
                    let reasoningDelta = output.reasoning
                    let tokenInfo = output.tokens
                    if tokenInfo.promptTokens != nil || tokenInfo.completionTokens != nil || tokenInfo.cost != nil {
                        latestTokenInfo = tokenInfo
                    }
                    let isStreamFinalized = output.isFinal
                    if case let .incomplete(reason) = output.terminalOutcome {
                        incompleteProviderReason = reason
                    }
                    if let cleanupHandle = output.cleanupHandle {
                        providerCleanupHandle = cleanupHandle
                    }

                    partialBuffer += delta
                    reasoningBuffer += reasoningDelta ?? ""
                    reasoningBuffer = ReasoningTextFormatter.normalize(reasoningBuffer)

                    await MainActor.run {
                        guard canPublish() else { return }
                        let sawText = !delta.isEmpty
                        let now = self.streamWatchdogNow
                        if activityKind != nil {
                            guard self.recordObservedStreamActivity(for: aiResponseId, at: now) else { return }
                        }
                        if sawText {
                            self.hasSeenNonReasoningText.insert(aiResponseId)
                            self.lastTextStreamActivityAt[aiResponseId] = now
                        }
                        // MCP reads the live reasoning from ephemeral state.
                        self.ephemeralState.setReasoningContent(reasoningBuffer, for: aiResponseId)

                        self.withSessionMessages(targetSessionID) { msgs in
                            if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                                msgs[idx].updateContent(partialBuffer)
                                msgs[idx].updateReasoningContent(reasoningBuffer)
                            }
                        }
                        onProgress?(partialBuffer, reasoningBuffer.isEmpty ? nil : reasoningBuffer)
                        #if DEBUG
                            self.streamOutputObservedForTesting?(aiResponseId, output)
                        #endif
                    }

                    if isStreamFinalized {
                        didFinalize = true

                        // Store token counts and cost when stream is finalized
                        await MainActor.run {
                            guard canPublish() else { return }
                            self.withSessionMessages(targetSessionID) { msgs in
                                if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                                    msgs[idx].updateTokenInfo(tokenInfo)
                                }
                            }
                            if self.currentSessionID == targetSessionID {
                                self.updateLatestTokenCounts()
                            }
                        }

                        await MainActor.run {
                            guard canPublish() else { return }
                            self.providerStopSeen.insert(aiResponseId)
                            self.emitMessageLifecycleActivity(.providerStopObserved, for: aiResponseId)
                            self.cancelStreamInactivityWatchdog(for: aiResponseId)
                        }

                        let cleanupHandle = providerCleanupHandle
                        if contextBuilderScope != nil { providerCleanupHandle = nil }
                        let finalizer = Task {
                            await self.finalizeAIResponse(
                                aiResponseId: aiResponseId,
                                sessionID: targetSessionID,
                                partialBuffer: partialBuffer,
                                outcome: .providerCompleted,
                                contextBuilderScope: contextBuilderScope,
                                backgroundQuery: backgroundQuery
                            )
                            if contextBuilderScope == nil {
                                await self.cleanupOracleProviderConversation(cleanupHandle, model: model)
                            }
                        }
                        contextBuilderScope?.retain(finalizer)
                        backgroundJob?.retainQueryWork(laneIndex: backgroundLaneIndex, task: finalizer)
                        if contextBuilderScope != nil {
                            self.scheduleUnownedProviderCleanup(cleanupHandle, model: model, after: finalizer)
                        }
                        break
                    }
                }

                if !didFinalize {
                    guard canPublish() else {
                        self.scheduleUnownedProviderCleanup(providerCleanupHandle, model: model)
                        return
                    }
                    await MainActor.run {
                        self.cancelStreamInactivityWatchdog(for: aiResponseId)
                    }
                    await MainActor.run {
                        guard canPublish() else { return }
                        self.withSessionMessages(targetSessionID) { msgs in
                            if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                                msgs[idx].updateTokenInfo(latestTokenInfo)
                            }
                        }
                        if self.currentSessionID == targetSessionID {
                            self.updateLatestTokenCounts()
                        }
                    }
                    let outcome: OracleMessageFinalizationOutcome = if let incompleteProviderReason {
                        .providerTerminatedIncomplete(reason: incompleteProviderReason)
                    } else {
                        .streamEndedWithoutProviderCompletion(diagnostics: streamEndDiagnostics)
                    }
                    let cleanupHandle = providerCleanupHandle
                    if contextBuilderScope != nil { providerCleanupHandle = nil }
                    let finalizer = Task {
                        await self.finalizeAIResponse(
                            aiResponseId: aiResponseId,
                            sessionID: targetSessionID,
                            partialBuffer: partialBuffer,
                            outcome: outcome,
                            contextBuilderScope: contextBuilderScope,
                            backgroundQuery: backgroundQuery
                        )
                        if contextBuilderScope == nil {
                            await self.cleanupOracleProviderConversation(cleanupHandle, model: model)
                        }
                    }
                    contextBuilderScope?.retain(finalizer)
                    backgroundJob?.retainQueryWork(laneIndex: backgroundLaneIndex, task: finalizer)
                    if contextBuilderScope != nil {
                        self.scheduleUnownedProviderCleanup(cleanupHandle, model: model, after: finalizer)
                    }
                }
            } catch {
                #if DEBUG
                    OracleReviewPackagingDiagnostics.recordFailure(error)
                #endif
                let cleanupHandle = providerCleanupHandle
                if contextBuilderScope != nil { providerCleanupHandle = nil }
                let errorWork = Task {
                    await handleSendMessageError(error, aiResponseId: aiResponseId, sessionID: targetSessionID, contextBuilderScope: contextBuilderScope, backgroundQuery: backgroundQuery)
                    if contextBuilderScope == nil {
                        await self.cleanupOracleProviderConversation(cleanupHandle, model: model)
                    }
                }
                contextBuilderScope?.retain(errorWork)
                backgroundJob?.retainQueryWork(laneIndex: backgroundLaneIndex, task: errorWork)
                if contextBuilderScope != nil {
                    self.scheduleUnownedProviderCleanup(cleanupHandle, model: model, after: errorWork)
                }
            }
        }
        physicalOracleWork[aiResponseId] = PhysicalOracleWork(producer: producerTask, streamID: nil)
        contextBuilderScope?.retain(producerTask)
        backgroundJob?.retainQueryWork(laneIndex: backgroundLaneIndex, task: producerTask, cancelOnStop: true)
        return aiResponseId
    }

    private func canCommitContextBuilderLane(_ scope: ContextBuilderOracleLaneScope?, backgroundQuery: OracleBackgroundInvocationRegistry.QueryIdentity? = nil) -> Bool {
        if let backgroundQuery {
            guard runStateBySession[backgroundQuery.sessionID]?.activeQueryId == nil || runStateBySession[backgroundQuery.sessionID]?.activeQueryId == backgroundQuery.queryID,
                  messageStore[backgroundQuery.sessionID]?.contains(where: { $0.id == backgroundQuery.queryID && !$0.isUser }) == true
            else { return false }
        }
        guard let scope else { return true }
        guard scope.isLive else { return false }
        guard let queryID = scope.queryID else { return true }
        let active = runStateBySession[scope.sessionID]?.activeQueryId
        if active == queryID { return true }
        // The finalizer clears streaming before publishing its hub result. That gap is still
        // owned, but a replacement query is never ours to mutate or clear.
        return active == nil && messageStore[scope.sessionID]?.first(where: { $0.id == queryID })?.isFinalized == true
    }

    /// Called only after the lane has latched/revoked. Capture identity before awaits and release
    /// both stream and strict-waiter dependencies before the lane joins any owned task.
    func releaseContextBuilderLane(_ scope: ContextBuilderOracleLaneScope) async {
        guard let queryID = scope.queryID else { return } // Terminal unavailable-model/setup failure.
        let streamID = scope.streamID
        cancelFinalizationWatchdog(for: queryID)
        clearStreamActivityTracking(for: queryID)
        streamIDsByQueryId.removeValue(forKey: queryID)
        contextBuilderScopes.removeValue(forKey: queryID)
        if runStateBySession[scope.sessionID]?.activeQueryId == queryID {
            var droppedEmptyPlaceholder = false
            withSessionMessages(scope.sessionID) { messages in
                guard let index = messages.firstIndex(where: { $0.id == queryID }) else { return }
                if messages[index].content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // Like an ordinary cancel: keep the dispatched user turn, not an empty assistant turn.
                    messages.remove(at: index)
                    droppedEmptyPlaceholder = true
                } else {
                    messages[index].setIsFinalized(true)
                }
            }
            clearSessionStreaming(scope.sessionID)
            clearMCPSessionUIState(for: scope.sessionID)
            // Save the admitted transcript now; the waiter's unpin can unload this chat unsaved.
            autosaveChatHistory(for: scope.sessionID)
            // Purge after saving, as an ordinary cancel does: the save still needs this query's
            // session mapping to keep the lane's frozen Oracle settings.
            if droppedEmptyPlaceholder { purgeMessageCaches(for: queryID) }
        }
        if let streamID { await aiQueriesService.cancelStream(id: streamID) }
        // fulfil is first-wins: cleanup must never replace an authoritative outcome already stored.
        await concludeFinalisation(queryID, sessionID: scope.sessionID, outcome: .cancelled)
        #if DEBUG
            contextBuilderLaneReleasedForTesting?(scope)
        #endif
    }

    /// Remote disposal is best-effort and is not cancelled or joined by the local lane scope.
    /// Transfer the producer's handle before scheduling so its catch path cannot delete twice.
    private func scheduleUnownedProviderCleanup(
        _ handle: ProviderConversationCleanupHandle?,
        model: AIModel,
        after localWork: Task<Void, Never>? = nil
    ) {
        guard let handle else { return }
        let cleanup = Task {
            await localWork?.value
            await self.cleanupOracleProviderConversation(handle, model: model)
        }
        #if DEBUG
            providerCleanupTaskScheduledForTesting?(cleanup)
        #endif
    }

    func cleanupOracleProviderConversation(
        _ handle: ProviderConversationCleanupHandle?,
        model: AIModel
    ) async {
        guard let handle else { return }
        #if DEBUG
            if let providerConversationCleanupForTesting {
                await providerConversationCleanupForTesting(handle)
                return
            }
        #endif
        let outcome = await aiQueriesService.cleanupProviderConversation(handle: handle, model: model, action: .delete)
        #if DEBUG
            print("[OracleViewModel] provider conversation cleanup action=delete provider=\(handle.provider) status=\(outcome.status) message=\(outcome.message ?? "")")
        #endif
    }

    // MARK: - Finalise an AI response

    private func finalizeAIResponse(
        aiResponseId: UUID,
        sessionID: UUID,
        partialBuffer: String,
        outcome: OracleMessageFinalizationOutcome,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil,
        backgroundQuery: OracleBackgroundInvocationRegistry.QueryIdentity? = nil
    ) async {
        let canPublish: @MainActor @Sendable () -> Bool = {
            self.ownsPhysicalOracleTurn(queryID: aiResponseId, sessionID: sessionID) &&
                self.activeQueryId(for: sessionID) == aiResponseId &&
                self.canCommitContextBuilderLane(contextBuilderScope, backgroundQuery: backgroundQuery)
        }
        guard canPublish() else { return }
        // Single-flight finalisation: provider stop, watchdogs, and cancellation can
        // all race to finalize the same message.
        if finalizingAIResponses.contains(aiResponseId) {
            return
        }
        if messageStore[sessionID]?.first(where: { $0.id == aiResponseId })?.isFinalized == true {
            return
        }
        finalizingAIResponses.insert(aiResponseId)
        emitMessageLifecycleActivity(.finalizationStarted, for: aiResponseId)
        defer { finalizingAIResponses.remove(aiResponseId) }

        // Cancel any watchdog to prevent duplicate finalization
        await MainActor.run {
            guard canPublish() else { return }
            self.cancelFinalizationWatchdog(for: aiResponseId)
            self.clearStreamActivityTracking(for: aiResponseId)
            self.streamIDsByQueryId.removeValue(forKey: aiResponseId)
        }

        // 1️⃣ Snapshot the final assistant text (MainActor)
        var finalContent = await MainActor.run { () -> String in
            messageStore[sessionID]?.first(where: { $0.id == aiResponseId })?
                .content ?? partialBuffer
        }
        if case let .providerTerminatedIncomplete(reason) = outcome {
            let error = OracleContextBuilderCompletionError.providerTerminatedIncomplete(reason: reason)
            let incompleteContent = finalContent + "\n\n--\nError:\n\(error.localizedDescription)"
            finalContent = incompleteContent
            await MainActor.run {
                guard canPublish() else { return }
                self.withSessionMessages(sessionID) { msgs in
                    if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                        msgs[idx].updateContent(incompleteContent)
                    }
                }
            }
        }

        #if DEBUG
            if let contextBuilderScope { await contextBuilderBeforeFinalizationForTesting?(contextBuilderScope) }
        #endif
        // 2️⃣ Process final display content before toggling the finished flags that external tools poll for.
        await processAIResponse(finalContent, forQueryId: aiResponseId, sessionID: sessionID, contextBuilderScope: contextBuilderScope, backgroundQuery: backgroundQuery)
        guard canPublish() else { return }

        // 3️⃣ Now – and only now – mark the message / chat turn as complete.
        await MainActor.run {
            guard canPublish() else { return }
            self.withSessionMessages(sessionID) { msgs in
                if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                    msgs[idx].setIsFinalized(true)
                }
            }
            // Trigger notification when AI response is complete
            let session = sessions.first(where: { $0.id == sessionID })
            NotificationService.shared.notifyChatComplete(
                chatName: session?.name,
                groupID: sessionID,
                agentLink: session.flatMap(ChatNotificationAgentLink.init(chatSession:)),
                fallbackToDockBounce: true
            )
        }

        guard canPublish() else { return }
        // 4️⃣ Persist the fully‑processed session state
        // When finalizing after a delegate‑edit retry, force autosave so XML results persist
        // even if the assistant message text hasn't changed (avoids "no meaningful changes" skip).
        let finalizedResponse = messageStore[sessionID]?.first { $0.id == aiResponseId }
        let storedResponse = sessions.first { $0.id == sessionID }?.messages.first { $0.id == aiResponseId }
        let usageChanged = finalizedResponse?.promptTokens != storedResponse?.promptTokens
            || finalizedResponse?.completionTokens != storedResponse?.completionTokens
            || finalizedResponse?.cost != storedResponse?.cost
        let shouldForceAutosave = activeRetryTask != nil || usageChanged
        autosaveChatHistory(for: sessionID, force: shouldForceAutosave)

        // 5️⃣ Notify observers and any waiters that this message is finalised
        emitMessageLifecycleActivity(.finalizationCompleted, for: aiResponseId)
        await concludeFinalisation(aiResponseId, sessionID: sessionID, outcome: outcome)
    }

    private func concludeFinalisation(
        _ id: UUID, sessionID: UUID,
        outcome: OracleMessageFinalizationOutcome
    ) async {
        completionPolicies.removeValue(forKey: id)
        oracleControlledResponseIDs.remove(id)
        if let turn = OracleHistoryAdmission.shared.activeTurn(for: sessionID),
           turn.queryID == id, turn.origin == .physical(ObjectIdentifier(self))
        {
            await physicalOracleWork[id]?.producer.value
            if let streamID = physicalOracleWork[id]?.streamID { await aiQueriesService.waitForProducer(id: streamID) }
            await finishPhysicalOracleTurn(turn)
            physicalOracleWork.removeValue(forKey: id)
        }
        await finalisationHub.fulfil(id, outcome: outcome)
    }

    // MARK: - Error Handling

    @MainActor
    private func handleSendMessageError(
        _ error: Error, aiResponseId: UUID, sessionID: UUID,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil,
        backgroundQuery: OracleBackgroundInvocationRegistry.QueryIdentity? = nil
    ) async {
        guard ownsPhysicalOracleTurn(queryID: aiResponseId, sessionID: sessionID), activeQueryId(for: sessionID) == aiResponseId,
              canCommitContextBuilderLane(contextBuilderScope, backgroundQuery: backgroundQuery) else { return }
        // Clear MCP model info on error
        clearMCPSessionUIState(for: sessionID)

        // Cancel any watchdog for this response and clear activity/stream tracking
        cancelFinalizationWatchdog(for: aiResponseId)
        clearStreamActivityTracking(for: aiResponseId)
        streamIDsByQueryId.removeValue(forKey: aiResponseId)

        if error is CancellationError {
            emitMessageLifecycleActivity(.streamCancelled, for: aiResponseId)
            print("AI response was cancelled.")
            guard let index = messageStore[sessionID]?.firstIndex(where: { $0.id == aiResponseId }) else {
                clearSessionStreaming(sessionID)
                await concludeFinalisation(aiResponseId, sessionID: sessionID, outcome: .cancelled)
                return
            }

            if messageStore[sessionID]?[index].isFinalized == true {
                clearSessionStreaming(sessionID)
                await concludeFinalisation(aiResponseId, sessionID: sessionID, outcome: .cancelled)
                return
            }

            let finalContent = messageStore[sessionID]?[index].content ?? ""
            if finalContent.isEmpty {
                withSessionMessages(sessionID) { msgs in
                    if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                        msgs.remove(at: idx)
                    }
                }
                autosaveChatHistory(for: sessionID)
                purgeMessageCaches(for: aiResponseId)
                clearSessionStreaming(sessionID)
                await concludeFinalisation(aiResponseId, sessionID: sessionID, outcome: .cancelled)
                return
            }

            let finalizer = Task {
                await self.finalizeAIResponse(
                    aiResponseId: aiResponseId,
                    sessionID: sessionID,
                    partialBuffer: finalContent,
                    outcome: .cancelled,
                    contextBuilderScope: contextBuilderScope,
                    backgroundQuery: backgroundQuery
                )
            }
            contextBuilderScope?.retain(finalizer)
            if backgroundQuery != nil { await finalizer.value }
            return
        }

        emitMessageLifecycleActivity(.streamFailed, for: aiResponseId)

        // Pass token count to error message handler for non-cancellation errors
        let tokenCount = promptViewModel.totalTokenCount
        let errorMessage = userFriendlyErrorMessage(for: error, tokenCount: tokenCount)
        if messageStore[sessionID]?.contains(where: { $0.id == aiResponseId }) == true {
            let appendedErrorBlock = "\n\n--\nError:\n\(errorMessage)"
            withSessionMessages(sessionID) { msgs in
                if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                    msgs[idx].appendContent(appendedErrorBlock)
                    msgs[idx].setIsFinalized(true)
                }
            }
            autosaveChatHistory(for: sessionID)
        } else {
            let errorMessageModel = AIChatMessage(
                content: errorMessage,
                isUser: false,
                isFinalized: true
            )
            withSessionMessages(sessionID) { msgs in
                msgs.append(errorMessageModel)
            }
            registerMessage(errorMessageModel.id, sessionID: sessionID)
            autosaveChatHistory(for: sessionID)
        }

        clearSessionStreaming(sessionID)
        await concludeFinalisation(
            aiResponseId,
            sessionID: sessionID,
            outcome: .failed(message: errorMessage)
        )
    }

    // MARK: - Conversation Entries Helper

    /// Builds conversation entries from raw user and assistant text.
    @MainActor
    private func buildConversationEntries(for sessionID: UUID) -> [ConversationEntry] {
        guard let sessionMessages = messageStore[sessionID] else { return [] }
        return sessionMessages.map { msg in
            let role: ConversationEntry.Role = msg.isUser ? .user : .assistant
            return ConversationEntry(role: role, content: msg.content)
        }
    }

    private func userFriendlyErrorMessage(for error: Error, tokenCount: Int = 0) -> String {
        if let unavailable = error as? PromptSelectedFileContentUnavailableError,
           let description = unavailable.errorDescription
        {
            return description
        }
        guard let err = error as NSError?, err.domain == NSURLErrorDomain else {
            // Check if this is an OpenAI request too large error
            if let openAIError = error as? CustomOpenAIProviderError {
                switch openAIError {
                case .requestTooLarge:
                    var message = "Request too large. The model has strict token limits and the provided request exceeds them."
                    if tokenCount > 0 {
                        message += "\n\nCurrent request size: ~\(tokenCount.formatted()) tokens"
                        message += "\nTip: Try deselecting some files to reduce the context size."
                    }
                    return message
                default:
                    // Check if it's the vague "no additional details" error
                    let errorString = error.asFriendlyString()
                    if errorString.contains("no additional details") {
                        var message = "OpenAI error: Request failed. This often occurs when the request is too large or there are insufficient credits on your account."
                        if tokenCount > 0 {
                            message += "\n\nCurrent request size: ~\(tokenCount.formatted()) tokens"
                            message += "\nTip: Try deselecting some files to reduce the context size."
                        }
                        return message
                    }
                    return errorString
                }
            }

            // Also check for the generic error string case
            let errorString = error.asFriendlyString()
            if errorString.contains("no additional details") {
                var message = "Request failed. This often occurs when the request is too large or there are insufficient credits on your account."
                if tokenCount > 0 {
                    message += "\n\nCurrent request size: ~\(tokenCount.formatted()) tokens"
                    message += "\nTip: Try deselecting some files to reduce the context size."
                }
                return message
            }

            return errorString
        }
        switch err.code {
        case NSURLErrorTimedOut:
            return "The request timed out. Please check your internet connection and try again."
        case NSURLErrorCannotConnectToHost:
            return "Unable to connect to the server. Please try again later."
        case NSURLErrorNetworkConnectionLost:
            return "The network connection was lost. Please check your internet connection and try again."
        case NSURLErrorNotConnectedToInternet:
            return "No internet connection. Please check your network settings and try again."
        case NSURLErrorSecureConnectionFailed:
            return "Secure connection failed."
        default:
            return "\(error.asFriendlyString())"
        }
    }

    // MARK: - Resend, Clear

    @MainActor
    func resendLastMessage() {
        guard let sessionID = currentSessionID, !isSessionStreaming(sessionID) else { return }
        guard let lastUserMessageIndex = messages.lastIndex(where: { $0.isUser }) else { return }

        let lastUserContent = messages[lastUserMessageIndex].content
        let removedIds = messages[lastUserMessageIndex ..< messages.endIndex].map(\.id)
        withSessionMessages(sessionID) { msgs in
            msgs.removeSubrange(lastUserMessageIndex ..< msgs.endIndex)
        }
        for id in removedIds {
            sessionIDByMessageId.removeValue(forKey: id)
        }
        Task { [weak self] in
            await self?.sendMessage(lastUserContent)
        }
    }

    @MainActor
    func clearChat() async {
        if messages.isEmpty { return }
        if let session = currentSession, session.oracleGroupID != nil {
            await deleteSession(session)
            return
        }
        if let sessionID = currentSessionID {
            await cancelAIResponse(in: sessionID, skipPartialParseAndSave: true)
        }
        if let session = currentSession {
            await deleteSession(session)
            return
        }
        // Clear messages while preserving ephemeral state
        dropMessagesSafely()
        currentQueryId = nil
        isNewChat = true
    }

    func cancelReponseForUI() {
        Task { [weak self] in
            guard let self, let sessionID = currentSessionID else { return }
            await cancelAIResponse(in: sessionID, skipPartialParseAndSave: false)
        }
    }

    /// Cancel an active headless (plan/question) stream for a specific tab.
    /// Called by ContextBuilderAgentViewModel when user cancels background plan generation.
    @MainActor
    func cancelHeadlessStream(forTabID tabID: UUID) async {
        await headlessRuntime.cancelStream(for: tabID)
    }

    @MainActor
    func cancelStreaming(in sessionID: UUID) async {
        await cancelAIResponse(in: sessionID, skipPartialParseAndSave: false)
    }

    // MARK: - Tab Close Cleanup

    func hasActiveWork(forTabID tabID: UUID) -> Bool {
        headlessRuntime.hasActiveStream(for: tabID) || sessions.contains { session in
            session.composeTabID == tabID
                && (streamingSessions.contains(session.id) || runStateBySession[session.id]?.pendingAttachmentPreparationID != nil)
        }
    }

    /// Called before compose tabs are closed. Cancels all running streams for those tabs.
    @MainActor
    private func handleComposeTabsWillClose(_ tabIDs: Set<UUID>) async {
        for tabID in tabIDs {
            guard PromptViewModel.permitsPostStashCleanup(tabID: tabID) else { continue }
            // Exact subagent archive admits idle Oracle owners and must not drain unrelated
            // work by tab address after the stash commits.
            if !PromptViewModel.hasExactPostStashCleanup, let workspaceID = workspaceManager.activeWorkspaceID {
                await OracleBackgroundInvocationRegistry.shared.closeAll(workspaceID: workspaceID, tabID: tabID).value
            }
            guard PromptViewModel.permitsPostStashCleanup(tabID: tabID) else { continue }
            // 1. Cancel headless stream (plan/question generation) for this tab
            if headlessRuntime.hasActiveStream(for: tabID) {
                await cancelHeadlessStream(forTabID: tabID)
            }

            guard PromptViewModel.permitsPostStashCleanup(tabID: tabID) else { continue }
            // 2. Cancel normal chat streaming sessions associated with this tab
            let sessionsForTab = sessions.filter { $0.composeTabID == tabID }
            let cleanupOwnerIsCurrent: (@MainActor () -> Bool)? = if PromptViewModel.hasExactPostStashCleanup {
                { PromptViewModel.permitsPostStashCleanup(tabID: tabID) }
            } else {
                nil
            }
            for session in sessionsForTab {
                if windowOwnedStreamingSessions.contains(session.id) {
                    await cancelAIResponse(
                        in: session.id, skipPartialParseAndSave: true, cleanupOwnerIsCurrent: cleanupOwnerIsCurrent,
                        preserveGlobalRetryTask: cleanupOwnerIsCurrent != nil
                    )
                }
            }

            // 3. Clear ephemeral drafts for this tab
            if PromptViewModel.permitsPostStashCleanup(tabID: tabID) { ephemeralDrafts.removeValue(forKey: tabID) }
        }
    }

    @MainActor
    func cancelAIResponse(
        in sessionID: UUID, skipPartialParseAndSave: Bool = false,
        contextBuilderSuccessor: ContextBuilderOracleLaneScope? = nil,
        cleanupOwnerIsCurrent: (@MainActor () -> Bool)? = nil,
        preserveGlobalRetryTask: Bool = false
    ) async {
        guard cleanupOwnerIsCurrent?() != false else { return }
        runStateBySession[sessionID]?.pendingAttachmentPreparationID = nil
        if let turn = liveOracleTurns[sessionID], turn.queryID == activeQueryId(for: sessionID) {
            turn.cancel()
            return
        }
        if let query = runStateBySession[sessionID]?.activeQueryId, let scope = contextBuilderScopes[query] {
            await scope.cancelAndDrain()
            return
        }
        // A grouped lane never owns the unrelated global retry task.
        if contextBuilderSuccessor == nil, !preserveGlobalRetryTask {
            activeRetryTask?.cancel()
            activeRetryTask = nil
        }

        // Targeted cancel for the current chat stream only (not headless/context-builder streams)
        let qid = runStateBySession[sessionID]?.activeQueryId
        let streamId = runStateBySession[sessionID]?.activeStreamId ?? (qid.flatMap { streamIDsByQueryId[$0] })
        if let streamId {
            await aiQueriesService.cancelStream(id: streamId)
        }
        #if DEBUG
            await workspaceChatSessionCancellationBeforeCleanupForTesting?(sessionID, qid)
        #endif
        // Another terminal path can clear streaming while its final write is still pending.
        guard runStateBySession[sessionID]?.activeQueryId == qid else {
            if let qid, ownsPhysicalOracleTurn(queryID: qid, sessionID: sessionID) {
                try? await waitForOracleTurnFinalization(qid)
            }
            return
        }
        if let qid, !ownsPhysicalOracleTurn(queryID: qid, sessionID: sessionID) { return }

        if let qid { physicalOracleWork[qid]?.producer.cancel() }
        if cleanupOwnerIsCurrent?() != false {
            clearSessionStreaming(sessionID)
            clearMCPSessionUIState(for: sessionID)
        }
        if let qid {
            cancelFinalizationWatchdog(for: qid)
            clearStreamActivityTracking(for: qid)
            streamIDsByQueryId.removeValue(forKey: qid)
        }

        guard !skipPartialParseAndSave, cleanupOwnerIsCurrent?() != false,
              contextBuilderSuccessor?.isLive != false, let queryId = qid
        else {
            if let qid {
                await concludeFinalisation(qid, sessionID: sessionID, outcome: .cancelled)
            }
            return
        }

        guard let idx = messageStore[sessionID]?.firstIndex(where: { $0.id == queryId && !$0.isUser }) else {
            await concludeFinalisation(queryId, sessionID: sessionID, outcome: .cancelled)
            return
        }

        let finalContent = messageStore[sessionID]?[idx].content.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if finalContent.isEmpty {
            withSessionMessages(sessionID) { msgs in
                if let index = msgs.firstIndex(where: { $0.id == queryId && !$0.isUser }) {
                    msgs.remove(at: index)
                }
            }
            autosaveChatHistory(for: sessionID)
            purgeMessageCaches(for: queryId)
            await concludeFinalisation(queryId, sessionID: sessionID, outcome: .cancelled)
            return
        }

        withSessionMessages(sessionID) { msgs in
            if let index = msgs.firstIndex(where: { $0.id == queryId && !$0.isUser }) {
                msgs[index].setIsFinalized(true)
            }
        }
        await processAIResponse(
            finalContent, forQueryId: queryId, sessionID: sessionID,
            contextBuilderScope: contextBuilderSuccessor,
            allowClearedQuery: true
        )
        guard ownsPhysicalOracleTurn(queryID: queryId, sessionID: sessionID) else { return }
        guard cleanupOwnerIsCurrent?() != false, contextBuilderSuccessor?.isLive != false else {
            await concludeFinalisation(queryId, sessionID: sessionID, outcome: .cancelled)
            return
        }
        autosaveChatHistory(for: sessionID)

        // Notify any waiters that this message is finalised (cancelled)
        await concludeFinalisation(queryId, sessionID: sessionID, outcome: .cancelled)
    }

    @MainActor
    func cancelAllActiveSessionStreams(cleanupOwnerIsCurrent: (@MainActor () -> Bool)? = nil) async {
        guard cleanupOwnerIsCurrent?() != false else { return }
        for sessionID in Array(runStateBySession.keys) {
            runStateBySession[sessionID]?.pendingAttachmentPreparationID = nil
        }
        let activeSessions = windowOwnedStreamingSessions
        for sessionID in activeSessions {
            guard cleanupOwnerIsCurrent?() != false else { return }
            await cancelAIResponse(in: sessionID, skipPartialParseAndSave: true, cleanupOwnerIsCurrent: cleanupOwnerIsCurrent)
        }
    }

    nonisolated static func parseSingleRawMessage(_ stored: StoredMessage) -> AIChatMessage {
        var message = AIChatMessage(
            id: stored.id,
            content: stored.rawText,
            isUser: stored.isUser,
            isFinalized: true,
            sequenceIndex: stored.sequenceIndex,
            allowedFilePaths: stored.allowedFilePaths ?? [],
            modelName: stored.modelName,
            fileAttachments: stored.fileAttachments ?? []
        )

        let tokenInfo = ChatTokenInfo(
            promptTokens: stored.promptTokens,
            completionTokens: stored.completionTokens,
            cost: stored.cost
        )
        message.updateTokenInfo(tokenInfo)
        return message
    }

    @MainActor
    private func renameComposeTabIfDefault(tabID: UUID, sessionName: String) {
        let trimmed = sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        // A placeholder ("Untitled Chat", "New Chat") is no better than "T3"; for agent-owned Oracle
        // chats it would also become the agent session's display name.
        guard !ChatSession.isPlaceholderName(trimmed) else { return }
        guard let tab = workspaceManager.composeTab(with: tabID) else { return }
        guard tab.hasDefaultName else { return }
        if tab.name != trimmed {
            promptViewModel.renameComposeTab(tabID, to: trimmed)
        }
    }

    // MARK: - Finalise an AI response

    private func processAIResponse(
        _ finalContent: String,
        forQueryId queryId: UUID,
        sessionID: UUID,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil,
        allowClearedQuery: Bool = false,
        backgroundQuery: OracleBackgroundInvocationRegistry.QueryIdentity? = nil
    ) async {
        let canCommit: @MainActor @Sendable () -> Bool = {
            let active = self.activeQueryId(for: sessionID)
            return self.ownsPhysicalOracleTurn(queryID: queryId, sessionID: sessionID)
                && (active == queryId || (allowClearedQuery && active == nil))
                && self.canCommitContextBuilderLane(contextBuilderScope, backgroundQuery: backgroundQuery)
        }
        guard canCommit() else { return }
        var mutableContent = finalContent

        // 1️⃣ Optional <chatName …/> extraction.
        if let extractedName = ChatNameExtractor
            .extractAndRemove(from: &mutableContent)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !extractedName.isEmpty
        {
            await MainActor.run {
                guard canCommit() else { return }
                if let idx = sessions.firstIndex(where: { $0.id == sessionID }) {
                    if sessions[idx].name == "New Chat" {
                        sessions[idx].name = extractedName
                        print("Chat session renamed to: \(extractedName)")
                    }
                    if let tabID = sessions[idx].composeTabID {
                        renameComposeTabIfDefault(tabID: tabID, sessionName: sessions[idx].name)
                    }
                }
            }
        } else {
            await MainActor.run {
                guard canCommit() else { return }
                guard let idx = sessions.firstIndex(where: { $0.id == sessionID }),
                      let tabID = sessions[idx].composeTabID else { return }
                renameComposeTabIfDefault(tabID: tabID, sessionName: sessions[idx].name)
            }
        }

        await MainActor.run {
            guard canCommit() else { return }
            self.withSessionMessages(sessionID) { msgs in
                if let msgIdx = msgs.firstIndex(where: { $0.id == queryId }) {
                    msgs[msgIdx].updateContent(mutableContent)
                }
            }
        }
    }

    @MainActor
    func parseAndMergeChanges(forMessageId messageId: UUID) async {
        print("Ignoring unsupported merge request for message \(messageId).")
    }

    @MainActor
    func restoreChanges(forMessageId messageId: UUID) async {
        print("Ignoring unsupported restore request for message \(messageId).")
    }

    // MARK: - Rename Session

    @MainActor
    func renameSession(id: UUID, newName: String) {
        guard !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            print("Cannot rename session to an empty name.")
            return
        }
        guard let index = sessions.firstIndex(where: { $0.id == id }) else {
            print("Session \(id) not found for renaming.")
            return
        }
        if sessions[index].oracleGroupID != nil {
            let session = sessions[index]
            Task { [weak self] in
                do {
                    try await self?.renameOracleGroup(containing: session, newName: newName)
                    self?.sessionOperationError = nil
                } catch {
                    self?.sessionOperationError = error.asFriendlyString()
                }
            }
            return
        }

        sessions[index].name = newName

        // Persist the rename: use the appropriate save method based on whether
        // this is the current session or not.
        if id == currentSessionID {
            // Current session: autosaveChatHistory updates from live messages
            autosaveChatHistory(force: true)
        } else {
            // Non-current session: explicitly save it (stub-safe via autosaveSession)
            let sessionToSave = sessions[index]
            scheduleTrackedAutosave(for: sessionToSave) { [weak self] in
                guard let self else { return }
                do {
                    let savedURL = try await autosaveSession(sessionToSave)
                    // Update the sessions array with the saved fileURL
                    if let idx = sessions.firstIndex(where: { $0.id == id }) {
                        sessions[idx].fileURL = savedURL
                        sessions[idx].savedAt = Date()
                    }
                } catch {
                    print("Error saving renamed session: \(error)")
                }
            }
        }
    }

    // MARK: - Utilities

    func getChatMessage(withId id: UUID) -> AIChatMessage? {
        if let sessionID = sessionIDByMessageId[id],
           let sessionMessages = messageStore[sessionID]
        {
            return sessionMessages.first { $0.id == id }
        }
        return messages.first { $0.id == id }
    }

    @MainActor
    func updateMessage(withId id: UUID, _ mutate: (inout AIChatMessage) -> Void) {
        guard let sessionID = sessionIDByMessageId[id] else { return }
        withSessionMessages(sessionID) { msgs in
            if let idx = msgs.firstIndex(where: { $0.id == id }) {
                mutate(&msgs[idx])
            }
        }
    }

    func isLatestMessage(_ message: AIChatMessage) -> Bool {
        let visibleMessages = visibleMessages(containing: message)
        return visibleMessages.last?.id == message.id
    }

    private func visibleMessages(containing message: AIChatMessage) -> [AIChatMessage] {
        if let sessionID = sessionIDByMessageId[message.id],
           let sessionMessages = messageStore[sessionID]
        {
            return sessionMessages
        }
        return messages
    }

    private func packageConversationHistory() -> String {
        var history = "<conversation_history>\n"
        if let session = currentSession, session.name != "New Chat", !session.name.isEmpty {
            history += "<chatName=\"\(session.name)\"/>\n"
        }
        for i in 0 ..< (messages.count - 1) {
            let msg = messages[i]
            if msg.isUser {
                history += "{user message: \(msg.content)}\n"
            } else {
                history += "{AI response: \(msg.content)}\n"
            }
        }
        history += "</conversation_history>"
        print(history)
        return history
    }

    @MainActor
    func restoreFileSelection(from message: AIChatMessage) async {
        let paths = message.allowedFilePaths
        guard !paths.isEmpty else { return }
        await promptViewModel.fileManager.selectFiles(
            withPaths: paths,
            allowEmpty: false,
            clear: true
        )
    }

    func storeTextAndSend(for sessionId: UUID?, _ text: String) {
        storeDraftText(for: sessionId, text)
        programmaticSetText.send(text)
    }

    /// Programmatically set the input text via the PassthroughSubject
    func programmaticallySetText(_ newText: String) {
        programmaticSetText.send(newText)
    }

    /// Store draft text for a specific session
    func storeDraftText(for sessionId: UUID?, _ text: String) {
        guard let sid = sessionId else { return }
        ephemeralDrafts[sid] = text
        inputText = text
    }

    /// Retrieve draft text for a specific session
    func retrieveDraftText(for sessionId: UUID?) -> String {
        guard let sid = sessionId else { return "" }
        return ephemeralDrafts[sid] ?? ""
    }

    // ------------------------------------------------------------------
    // MARK: – File-selection helpers (used by file-list popover)

    /// ------------------------------------------------------------------
    /// Adds every stored path from the given assistant message to the
    /// current selection *without* clearing existing selections.
    @MainActor
    func addFileSelection(from message: AIChatMessage) async {
        guard !message.allowedFilePaths.isEmpty else { return }
        await promptViewModel.fileManager.selectFiles(
            withPaths: message.allowedFilePaths,
            allowEmpty: false,
            clear: false // ← additive
        )
    }

    /// Toggles a single path on or off in the current file-tree selection.
    @MainActor
    func toggleFileSelection(path: String, select: Bool) async {
        if select {
            promptViewModel.fileManager.selectPath(path, kind: .file)
        } else {
            promptViewModel.fileManager.deselectPath(path, kind: .file)
        }
    }

    /// Returns `true` when the given relative path is currently selected in the file tree.
    @MainActor
    func isFileSelected(_ path: String) -> Bool {
        promptViewModel.fileManager.isFileSelected(path)
    }
}
