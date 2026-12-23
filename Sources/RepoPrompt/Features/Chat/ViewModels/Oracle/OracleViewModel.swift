import Combine
import Observation
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptHTTPProviders
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import SwiftUI

@MainActor
@Observable
final class OracleViewModel {
    let restorePerfRecorder: any WorkspaceRestorePerfRecording
    /// Bumped only on structural message list changes (count/head/tail, purge, reload) so chrome/pill
    /// eligibility refreshes while streaming deltas wake only `transcriptChanges` for that session.
    var sessionMessageStructureRevision: UInt64 = 0
    @ObservationIgnored var messages: [AIChatMessage] = [] {
        willSet {
            if newValue.count != messages.count
                || newValue.first?.id != messages.first?.id
                || newValue.last?.id != messages.last?.id
            {
                sessionMessageStructureRevision &+= 1
            }
        }
        didSet {
            if !isBatchLoadingMessages, !isSessionStreaming(currentSessionID) {
                messagesDidChange.send()
            }
        }
    }

    private let messagesDidChange = PassthroughSubject<Void, Never>()
    private let inputTextChanges = PassthroughSubject<String, Never>()
    private(set) var streamingSessions: Set<UUID> = []
    let transcriptChanges = PassthroughSubject<UUID, Never>()
    var oracleGroupPresentations: [OracleGroupPresentation.Key: OracleGroupPresentation] = [:]
    private(set) var currentQueryId: UUID?

    /// Per-session stream state
    @ObservationIgnored var runStateBySession: [UUID: SessionRunState] = [:]

    /// Per-message routing
    @ObservationIgnored var sessionIDByMessageId: [UUID: UUID] = [:]

    /// Per-session messages
    @ObservationIgnored var messageStore: [UUID: [AIChatMessage]] = [:]

    /// Per-session sequence numbering
    @ObservationIgnored var nextSequenceIndexBySession: [UUID: Int] = [:]

    /// Maps AI message/query IDs to the underlying AIQueriesService stream IDs for targeted cancellation.
    @ObservationIgnored var streamIDsByQueryId: [UUID: ChatStreamID] = [:]

    /// Stores ephemeral message state that persists even when messages array is cleared
    let ephemeralState = EphemeralMessageState()

    /// Gradual message cleanup to prevent UI stalls
    let messageReaper = MessageReaper()

    /// A subject for programmatic text updates
    let programmaticSetText = PassthroughSubject<String, Never>()

    /// An ephemeral dictionary to remember typed drafts across tab changes / onDisappear
    @ObservationIgnored var ephemeralDrafts: [UUID: String] = [:]

    /// Add a flag to signal focusing the input field
    var focusInputField: Bool = false

    // Additional observed properties
    var debugMode: Bool = false
    var isNewChat: Bool = false
    var inputText: String = "" {
        didSet {
            guard inputText != oldValue else { return }
            inputTextChanges.send(inputText)
        }
    }

    // NEW: flag to mute costly token recalcs while we bulk-append messages
    @ObservationIgnored var isBatchLoadingMessages = false

    // NEW: Skip the *first* autosave that occurs right after a workspace
    //       switch creates its implicit "New Chat".
    @ObservationIgnored var skipAutosaveCurrentSessionOnce: Bool = false

    /// Guard against tab-change reentry while switching sessions.
    @ObservationIgnored var isSwitchingTabsForSession: Bool = false

    // Sessions pinned in memory (e.g. MCP tool calls building a reply).
    @ObservationIgnored var pinnedSessionRefCounts: [UUID: Int] = [:]
    @ObservationIgnored var recentDisplayedSessionIDs: [UUID] = []
    let recentDisplayedSessionLimit = 2
    @ObservationIgnored var sessionSwitchGeneration: Int = 0
    @ObservationIgnored var workspaceChatSessionLoadGeneration: UInt64 = 0
    @ObservationIgnored var chatSessionCatalogWorkspaceID: UUID?
    @ObservationIgnored var chatSessionCatalogStoragePath: URL?
    let workspaceSwitchChatStubLoadConcurrency = ContentReadConcurrencyCapacity.maximumConcurrentReads

    /// Session management
    var sessions: [ChatSession] = [] {
        didSet {
            pruneOracleGroupPresentations()
            refreshSessionLists()
        }
    }

    var currentSessionID: UUID? {
        didSet {
            syncMCPGlobalsForCurrentSession()
        }
    }

    private(set) var sessionSwitchInProgressID: UUID?
    private(set) var activeTabSessions: [ChatSession] = []
    var sessionScope: ChatSessionScope = .activeTabOnly {
        didSet {
            refreshVisibleSessions()
        }
    }

    private(set) var visibleSessions: [ChatSession] = []
    private(set) var sessionOperationError: String?

    struct MCPSessionUIState: Equatable {
        var modelInfo: String
        var overrideModelName: String?
        var overrideChatPresetName: String?
    }

    // MCP control state - ephemeral, per session, cleared after each AI response
    var mcpModelInfo: String?
    var mcpOverrideChatPresetName: String?
    var mcpOverrideModelName: String?
    @ObservationIgnored var mcpUIStateBySession: [UUID: MCPSessionUIState] = [:]

    /// Token tracking for UI
    private(set) var tokenDisplayText: String = ""
    // NEW: live estimate for the *next* user prompt
    private(set) var upcomingInputTokenText: String = ""

    @MainActor
    func syncMCPGlobalsForCurrentSession() {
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
    func estimateHistoryTokens() -> Int {
        guard let sessionID = currentSessionID else { return 0 }
        let entries = buildConversationEntries(for: sessionID)
        return entries.reduce(0) { partial, entry in
            partial + TokenCalculationService.estimateTokens(for: entry.content)
        }
    }

    @MainActor
    func updateUpcomingInputTokenText() {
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
    @ObservationIgnored var latestTokenCountsTask: Task<Void, Never>?
    @ObservationIgnored var upcomingTokenEstimateTask: Task<Void, Never>?
    struct TrackedAutosave {
        let sessionID: UUID
        let task: Task<Void, Never>
    }

    struct PhysicalOracleWork {
        let producer: Task<Void, Never>
        var streamID: ChatStreamID?
        weak var bufferedOutput: OracleStreamCoalescerSession?
    }

    @ObservationIgnored var autosaveTasksByWorkspaceID: [UUID: [UUID: TrackedAutosave]] = [:]
    @ObservationIgnored var physicalOracleWork: [UUID: PhysicalOracleWork] = [:]

    /// Store Combine cancellables
    @ObservationIgnored var cancellables = Set<AnyCancellable>()
    @ObservationIgnored var activeComposeTabChangedSubscription: AnyCancellable?

    /// Token for tab-close listener (to remove on deinit if needed)
    @ObservationIgnored var tabCloseListenerToken: UUID?

    var currentSession: ChatSession? {
        guard let id = currentSessionID else { return nil }
        return sessions.first { $0.id == id }
    }

    @MainActor
    func refreshSessionLists() {
        refreshActiveTabSessions()
        refreshVisibleSessions()
        refreshActiveChatTabs()
    }

    @MainActor
    func refreshActiveTabSessions() {
        guard let tabID = promptViewModel.activeComposeTabID else {
            activeTabSessions = sessions
            return
        }
        activeTabSessions = sessions.filter { $0.composeTabID == tabID }
    }

    @MainActor
    func refreshVisibleSessions() {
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
    var windowOwnedStreamingSessions: Set<UUID> {
        streamingSessions.filter { liveOracleTurns[$0]?.ownedByWindow != false }
    }

    @MainActor
    func refreshActiveChatTabs() {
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
    func beginTabChatWork(for tabID: UUID) {
        OracleHistoryAdmission.shared.beginTabWork(tabID)
    }

    @MainActor
    func endTabChatWork(for tabID: UUID) {
        OracleHistoryAdmission.shared.endTabWork(tabID)
    }

    @MainActor
    func hasTabChatWork(for tabID: UUID) -> Bool {
        OracleHistoryAdmission.shared.hasTabWork(tabID)
    }

    /// An empty UUID assigned on tab visit is not Chat work. Preserve any resident,
    /// saved, draft, or in-flight conversation associated with this carrier.
    @MainActor
    func confirmsNoResidentChat(for carrier: ComposeTabState, workspaceID: UUID) -> Bool {
        canDetachChatTab(carrier, workspaceID: workspaceID, archiving: false)
    }

    /// Archiving keeps the tab ID and its saved chats accessible. Only unloaded history
    /// may accompany an empty placeholder. Drafts, loaded messages and live work still block.
    @MainActor
    func canDetachChatTab(_ carrier: ComposeTabState, workspaceID: UUID, archiving: Bool) -> Bool {
        guard !hasTabChatWork(for: carrier.id) else { return false }
        let associatedSessions = sessions.filter { $0.composeTabID == carrier.id || $0.id == carrier.activeChatSessionID }
        guard associatedSessions.allSatisfy({ session in
            guard session.composeTabID == carrier.id, session.workspaceID == workspaceID else { return false }
            if session.fileURL == nil { return session.effectiveMessageCount == 0 }
            return archiving && session.isListStub
        }) else { return false }
        var ids = Set(associatedSessions.map(\.id))
        if let id = carrier.activeChatSessionID {
            ids.insert(id)
        }
        if promptViewModel.activeComposeTabID == carrier.id || currentSessionID.map(ids.contains) == true {
            guard messages.isEmpty, inputText.isEmpty else { return false }
            if let id = currentSessionID {
                ids.insert(id)
            }
        }
        return ids.allSatisfy { id in
            messageStore[id]?.isEmpty != false
                && ephemeralDrafts[id, default: ""].isEmpty
                && !streamingSessions.contains(id)
                && runStateBySession[id]?.activeQueryId == nil
                && runStateBySession[id]?.activeStreamId == nil
                && runStateBySession[id]?.pendingAttachmentPreparationID == nil
                && pinnedSessionRefCounts[id, default: 0] == 0
                && sessionSwitchInProgressID != id
                && autosaveTasksByWorkspaceID[workspaceID]?.values.contains(where: { $0.sessionID == id }) != true
                && OracleHistoryAdmission.shared.activeTurn(for: id) == nil
        }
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
        _ = sessionMessageStructureRevision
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
        _ = sessionMessageStructureRevision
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
    func recomputeWorkspaceBusyAndFontFreeze() {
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
    func ensureSessionStorage(_ sessionID: UUID) {
        if messageStore[sessionID] == nil { messageStore[sessionID] = [] }
        if runStateBySession[sessionID] == nil { runStateBySession[sessionID] = SessionRunState() }
        if nextSequenceIndexBySession[sessionID] == nil { nextSequenceIndexBySession[sessionID] = 0 }
    }

    @MainActor
    func withSessionMessages(_ sessionID: UUID, _ mutate: (inout [AIChatMessage]) -> Void) {
        ensureSessionStorage(sessionID)
        var arr = messageStore[sessionID] ?? []
        let oldCount = arr.count
        mutate(&arr)
        // Pill eligibility depends on whether a lane has messages. In-place reply
        // updates only need to wake the transcript subscribed to this session.
        if currentSessionID != sessionID, arr.count != oldCount {
            sessionMessageStructureRevision &+= 1
        }
        messageStore[sessionID] = arr
        if currentSessionID == sessionID {
            messages = arr
        }
        transcriptChanges.send(sessionID)
    }

    @MainActor
    func sessionNeedsMessageLoad(_ session: ChatSession) -> Bool {
        guard !session.isListStub else { return true }
        guard let storedMessages = messageStore[session.id] else { return true }
        return storedMessages.isEmpty && session.effectiveMessageCount > 0
    }

    @MainActor
    func sessionNeedsMessageLoad(for sessionID: UUID) -> Bool {
        if liveOracleTurns[sessionID] != nil { return false }
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return false }
        return sessionNeedsMessageLoad(session)
    }

    @MainActor
    func setDisplayedSession(_ sessionID: UUID) {
        messages = messageStore[sessionID] ?? []
        currentQueryId = runStateBySession[sessionID]?.activeQueryId
        noteRecentlyDisplayedSession(sessionID)
    }

    @MainActor
    func noteRecentlyDisplayedSession(_ sessionID: UUID) {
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
    func isSessionPinned(_ sessionID: UUID) -> Bool {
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
    func refreshSessionChatControlsFromLivePromptState(for sessionID: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[index].preferredAIModel = promptViewModel.preferredModel
        sessions[index].selectedChatPresetID = promptViewModel.selectedChatPresetID
    }

    @MainActor
    func registerMessage(_ messageId: UUID, sessionID: UUID) {
        sessionIDByMessageId[messageId] = sessionID
    }

    @MainActor
    func purgeSessionStorage(_ sessionID: UUID) {
        let messageIDs: [UUID]
        if let stored = messageStore.removeValue(forKey: sessionID) {
            sessionMessageStructureRevision &+= 1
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
    func purgeMessageCaches(for messageId: UUID) {
        // Message-scoped cleanup only; does not cancel live streams or touch session-level state.
        sessionIDByMessageId.removeValue(forKey: messageId)
        streamIDsByQueryId.removeValue(forKey: messageId)
        cancelFinalizationWatchdog(for: messageId)
        clearStreamActivityTracking(for: messageId)
        ephemeralState.clear(for: messageId)
    }

    @MainActor
    func clearAllSessionStorage() {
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
        if !storedSessionIDs.isEmpty || !liveOracleTurns.isEmpty {
            sessionMessageStructureRevision &+= 1
        }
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
    func setSessionStreaming(_ sessionID: UUID, queryId: UUID, streamId: ChatStreamID?) {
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
    func clearSessionStreaming(_ sessionID: UUID) {
        runStateBySession[sessionID]?.activeQueryId = nil
        runStateBySession[sessionID]?.activeStreamId = nil
        streamingSessions.remove(sessionID)

        if currentSessionID == sessionID {
            currentQueryId = nil
        }
        recomputeWorkspaceBusyAndFontFreeze()
    }

    @MainActor
    func nextSequenceIndex(for sessionID: UUID) -> Int {
        let next = nextSequenceIndexBySession[sessionID, default: 0]
        nextSequenceIndexBySession[sessionID] = next + 1
        return next
    }

    let chatData: ChatDataService // Changed from private to let for MCP access
    let workspaceManager: WorkspaceManagerViewModel // Changed from private to let for MCP access

    struct LiveOracleTurn {
        var messages: [AIChatMessage]
        let queryID: UUID
        let ownedByWindow: Bool
        let cancel: @MainActor () -> Void
    }

    @ObservationIgnored var liveOracleTurns: [UUID: LiveOracleTurn] = [:]
    let finalisationHub = MessageFinalisationHub()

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
    @ObservationIgnored var promptViewModel: PromptViewModel

    #if DEBUG
        private(set) static var constructionCountForTesting = 0
        typealias OraclePostPackagingTransportOverride = @MainActor @Sendable (
            _ message: AIMessage,
            _ model: AIModel
        ) async throws -> (
            id: ChatStreamID,
            stream: AsyncThrowingStream<ChatStreamOutput, Error>
        )

        @ObservationIgnored var oracleImageThumbnailsForTesting: (@MainActor ([OracleAttachment]) async throws -> [AIChatFileAttachment])?

        @ObservationIgnored var oracleReviewPackagingTraceObserverForTesting:
            OracleReviewPackagingTraceContext.Observer?
        @ObservationIgnored var oraclePostPackagingTransportOverrideForTesting:
            OraclePostPackagingTransportOverride?
        @ObservationIgnored var workspaceChatSessionCancellationBeforeCleanupForTesting: (@MainActor @Sendable (UUID, UUID?) async -> Void)?
        @ObservationIgnored var workspaceChatSessionDeletionBeforeCommitForTesting: (@MainActor @Sendable (UUID) async -> Void)?
        @ObservationIgnored var workspaceChatSessionLoadBeforePublicationForTesting: (@MainActor @Sendable (UUID, UInt64) async -> Void)?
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
    @ObservationIgnored var activeRetryTask: Task<Void, Error>?

    @ObservationIgnored var finalizationWatchdogs: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var finalizationWatchdogTokens: [UUID: UUID] = [:]
    @ObservationIgnored var streamInactivityWatchdogs: [UUID: Task<Void, Never>] = [:]
    typealias MessageLifecycleActivityObserver = @MainActor @Sendable (
        _ event: OracleMessageLifecycleActivityEvent
    ) -> Void
    @ObservationIgnored var messageLifecycleActivityObservers: [UUID: [UUID: MessageLifecycleActivityObserver]] = [:]
    /// Prevents duplicate concurrent finalisers for the same assistant message.
    @ObservationIgnored var finalizingAIResponses: Set<UUID> = []
    @ObservationIgnored var lastAnyStreamActivityAt: [UUID: Date] = [:]
    @ObservationIgnored var lastTextStreamActivityAt: [UUID: Date] = [:]
    @ObservationIgnored var hasSeenNonReasoningText: Set<UUID> = []
    @ObservationIgnored var providerStopSeen: Set<UUID> = []
    @ObservationIgnored var completionPolicies: [UUID: OracleResponseCompletionPolicy] = [:]
    @ObservationIgnored var oracleControlledResponseIDs: Set<UUID> = []
    @ObservationIgnored var contextBuilderScopes: [UUID: ContextBuilderOracleLaneScope] = [:]
    /// Tracks when we last armed the inactivity watchdog per query (for throttling)
    @ObservationIgnored var lastInactivityWatchdogArmAt: [UUID: Date] = [:]
    /// Minimum interval between watchdog re-arms during streaming (reduces Task churn)
    let minWatchdogArmInterval: TimeInterval = 1.0
    let preContentGrace: TimeInterval = 30.0
    static let postContentGrace: TimeInterval = 10.0
    let finalizationSilenceGrace: TimeInterval = 4.0
    let finalizationRetryDelay: TimeInterval = 1.5

    #if DEBUG
        // Neutral scheduler/observation seams: tests drive the existing interactive watchdog,
        // not just a replacement supervisor. Defaults retain the production clock and sleeps.
        @ObservationIgnored var streamWatchdogNowForTesting: (@MainActor @Sendable () -> Date)?
        @ObservationIgnored var streamWatchdogSleepForTesting: (@MainActor @Sendable (TimeInterval) async throws -> Void)?
        @ObservationIgnored var streamOutputObservedForTesting: (@MainActor @Sendable (UUID, ChatStreamOutput) -> Void)?
        @ObservationIgnored var streamWatchdogCheckedForTesting: (@MainActor @Sendable (UUID) -> Void)?
        @ObservationIgnored var streamWatchdogScheduledForTesting: (@MainActor @Sendable (UUID, TimeInterval, Bool) -> Void)?
        @ObservationIgnored var contextBuilderBeforeChatResolutionForTesting: (@MainActor @Sendable (ContextBuilderOracleLaneScope, AIModel) async -> Void)?
        @ObservationIgnored var contextBuilderBeforeAvailabilityForTesting: (@MainActor @Sendable (ContextBuilderOracleLaneScope, AIModel) -> Void)?
        @ObservationIgnored var contextBuilderBeforeFinalizationForTesting: (@MainActor @Sendable (ContextBuilderOracleLaneScope) async -> Void)?
        @ObservationIgnored var contextBuilderLaneReleasedForTesting: (@MainActor @Sendable (ContextBuilderOracleLaneScope) -> Void)?
        @ObservationIgnored var providerConversationCleanupForTesting: (@MainActor @Sendable (ProviderConversationCleanupHandle) async -> Void)?
        @ObservationIgnored var providerCleanupTaskScheduledForTesting: (@MainActor @Sendable (Task<Void, Never>) -> Void)?
    #endif

    var streamWatchdogNow: Date {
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
        inputTextChanges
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
        messagesDidChange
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

        // Setup workspace switch callback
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

    func hydrateActiveOracleTurns(workspaceID: UUID) {
        OracleConversationHistory.replay(workspaceID: workspaceID) { receiveConversationChange($0, workspaceID: workspaceID) }
    }

    func receiveConversationChange(_ change: OracleConversationHistory.Change, workspaceID: UUID) {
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
            sessionMessageStructureRevision &+= 1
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
            sessionMessageStructureRevision &+= 1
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

    // MARK: - Internal State Mutators (preserve private(set) encapsulation)

    func setCurrentQueryId(_ queryId: UUID?) {
        currentQueryId = queryId
    }

    func setSessionSwitchInProgressID(_ sessionID: UUID?) {
        sessionSwitchInProgressID = sessionID
    }

    func setSessionOperationError(_ error: String?) {
        sessionOperationError = error
    }

    func setTokenDisplayText(_ text: String) {
        tokenDisplayText = text
    }
}
