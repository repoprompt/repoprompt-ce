import Combine
import Foundation
import MCP
import Observation
import OSLog
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

// MARK: - Agent Mode View Model

/// View model for Agent mode - manages per-tab agent chat sessions with long-running agent interactions
@MainActor
@Observable
final class AgentModeViewModel: CodexManagedSessionShutdownParticipant {
    let events = AgentModeEventBus()
    nonisolated static func steeringDebugLog(_ message: @autoclosure () -> String) {
        #if DEBUG
            guard UserDefaults.standard.bool(forKey: "enableSteeringDebugLogging") else { return }
            print(message())
        #endif
    }

    nonisolated static func logCodexDebug(_ message: @autoclosure () -> String) {
        #if DEBUG
            guard UserDefaults.standard.bool(forKey: "enableCodexDebugLogging") else { return }
            print(message())
        #endif
    }

    static let slashSkillSuggestionLimit = 6

    typealias CodexControllerFactory = (
        _ runID: UUID,
        _ tabID: UUID,
        _ windowID: Int,
        _ workspacePaths: CodexRuntimeWorkspacePaths,
        _ permissionProfile: AgentPermissionProfile,
        _ taskLabelKind: AgentModelCatalog.TaskLabelKind?
    ) -> any CodexSessionControlling
    typealias CodexControllerFactoryWithComputerUse = CodexAgentModeCoordinator.CodexControllerFactory
    // Source compatibility for presentation composition; runtime contracts own the types.
    typealias HeadlessProviderFactory = AgentRunExecutionContracts.HeadlessProviderFactory
    typealias ACPProviderFactory = AgentRunExecutionContracts.ACPProviderFactory
    typealias ACPControllerFactory = AgentRunExecutionContracts.ACPControllerFactory
    typealias ConnectionPolicyInstaller = AgentRunExecutionContracts.ConnectionPolicyInstaller
    typealias MCPServerEnabler = AgentRunExecutionContracts.MCPServerEnabler
    typealias MCPRunRoutingCleaner = AgentSessionRuntimeHost.RunRoutingCleaner
    typealias MCPRunToolCanceller = AgentSessionRuntimeHost.RunToolCanceller
    typealias ProviderConversationCleaner = ProviderConversationCleanupRegistry.Cleaner
    typealias PersistedProviderConversationCleaner = ProviderConversationCleaner
    typealias CodexActiveToolQuery = CodexAgentModeCoordinator.ActiveToolQuery
    typealias CodexAgentRunWaitQuery = CodexAgentModeCoordinator.ActiveAgentRunWaitQuery
    typealias CodexAgentRunWaitDrain = AgentSessionRuntimeHost.CodexAgentRunWaitDrain

    // MARK: - Observed Session Proxies

    var activeTranscriptPresentation: AgentTranscriptPresentationSnapshot = .empty {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncTranscriptUIState()
        }
    }

    var activeTranscriptFollowBindingState: ActiveTranscriptFollowBindingState = .init() {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncTranscriptUIState()
        }
    }

    var activeSessionLoadInProgressTabID: UUID? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncTranscriptUIState()
        }
    }

    var activeBashLiveExecutionByItemID: [UUID: BashLiveExecutionState] = [:] {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncTranscriptUIState()
        }
    }

    func syncTranscriptUIState() {
        ui.transcript.update(makeTranscriptUISnapshot())
        // The same publication point reports the initial selected restoration to the sidebar join and
        // propagates owner-pending transitions to the sidebar projection (§5.3/§5.5).
        synchronizeSidebarRestoreSelectedSide()
        let isOwnerPending = isSidebarOwnerPending
        if isOwnerPending != lastPublishedSidebarOwnerPending {
            lastPublishedSidebarOwnerPending = isOwnerPending
            syncSidebarUIState(refresh: true, reason: .restoreProjection)
        }
    }

    @ObservationIgnored private(set) var sessionActivationGeneration: Int = 0
    @ObservationIgnored var workspaceSwitchInFlight = false

    func advanceSessionActivationGeneration() -> Int {
        sessionActivationGeneration &+= 1
        return sessionActivationGeneration
    }

    /// Working-thread rows for the active tab. This is the bounded equilibrium view.
    var items: [AgentChatItem] {
        activeTranscriptPresentation.workingRows
    }

    /// Currently visible rendered transcript rows for the active tab.
    var transcriptItems: [AgentChatItem] {
        activeTranscriptPresentation.visibleRows
    }

    /// Structured render blocks for the active tab.
    var visibleTranscriptBlocks: [AgentTranscriptRenderBlock] {
        activeTranscriptPresentation.visibleBlocks
    }

    var workingTranscriptBlocks: [AgentTranscriptRenderBlock] {
        activeTranscriptPresentation.workingBlocks
    }

    var activeArchivedHistoryState: AgentArchivedHistoryState {
        activeTranscriptPresentation.archivedHistoryState
    }

    var activeCompressedHistoryRevealed: Bool {
        activeTranscriptPresentation.isCompressedHistoryRevealed
    }

    var activeTranscriptRowAnchorIndex: [UUID: AgentTranscriptAnchor] {
        activeTranscriptPresentation.rowAnchorIndex
    }

    var activeTranscriptAnchorBlockIndex: [AgentTranscriptAnchor: String] {
        activeTranscriptPresentation.anchorBlockIndex
    }

    var activeTranscriptPresentationRevision: Int {
        activeTranscriptPresentation.revision
    }

    var activeTranscriptPerformanceSnapshot: AgentTranscriptPerformanceSnapshot {
        activeTranscriptPresentation.performanceSnapshot
    }

    var activeSessionBindingsAreHydrated: Bool {
        isActiveTranscriptPresentationHydrated(for: currentTabID)
    }

    /// Whether transcript rendering is currently hiding older compacted turns behind the archive reveal.
    var isTranscriptWindowCappedWhileActive: Bool {
        activeTranscriptPresentation.isWindowCappedWhileActive
    }

    /// Run state for the active tab
    @ObservationIgnored var runState: AgentSessionRunState = .idle {
        didSet {
            guard runState != oldValue else { return }
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
            if !runState.isActive {
                syncRuntimeMetricsUIState()
            }
            syncSidebarUIState(refresh: true, reason: .runState)
        }
    }

    @ObservationIgnored var runningStatusText: String? {
        didSet {
            guard runningStatusText != oldValue else { return }
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    @ObservationIgnored var activeAgentRunStartedAt: Date? {
        didSet {
            guard activeAgentRunStartedAt != oldValue else { return }
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    /// Whether agent is actively producing output in the active tab
    var isAgentBusy: Bool {
        runState == .running
    }

    /// Whether agent is waiting for the next user instruction
    var isWaitingForInstruction: Bool {
        runState == .waitingForUser
    }

    /// Prompt shown while waiting
    @ObservationIgnored var waitingPrompt: String? {
        didSet {
            guard waitingPrompt != oldValue else { return }
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    /// Pending structured ask_user interaction from the agent
    @ObservationIgnored var pendingAskUser: AgentAskUserPendingState? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    @ObservationIgnored var pendingApproval: AgentApprovalRequest? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    @ObservationIgnored var pendingPermissionsRequest: AgentPermissionsRequest? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    @ObservationIgnored var pendingMCPElicitationRequest: AgentMCPElicitationRequest? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    @ObservationIgnored var pendingApplyEditsReview: PendingApplyEditsReview? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    @ObservationIgnored var pendingWorktreeMergeReview: PendingWorktreeMergeReview? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    @ObservationIgnored var autoEditEnabled: Bool = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()
    @ObservationIgnored var activePermissionChromeState: ActivePermissionChromeState = .userConfigured
    @ObservationIgnored var activeProviderControlsBinding: AgentProviderControlsBinding?
    @ObservationIgnored var autoEditPermissionGuidance: AutoEditPermissionGuidance?

    /// Context usage for the active tab
    @ObservationIgnored var contextUsage: AgentContextUsage? {
        didSet {
            guard contextUsage != oldValue else { return }
            guard !isActiveUISyncSuppressed else { return }
            syncRuntimeMetricsUIState()
        }
    }

    @ObservationIgnored var contextUsageSnapshot: ContextUsageSnapshot?
    var pendingFileAttachments: [AgentFileAttachment] = []
    var pendingTaggedFileAttachments: [AgentTaggedFileAttachment] = []
    var draftRestorationEvent: DraftRestorationEvent?
    var codexDynamicModels: [CodexAppServerClient.RemoteModel] = [] {
        didSet {
            events.sendStateChange()
        }
    }

    /// Pre-computed collapsed Codex model options. Rebuilt whenever `codexDynamicModels`
    /// changes so the expensive collapse/regex work never runs on the SwiftUI render path.
    @ObservationIgnored var cachedCollapsedCodexOptions: [AgentModelOption] = []
    var acpDynamicModelRevision: Int = 0 {
        didSet {
            events.sendStateChange()
        }
    }

    var availableAgents: [AgentProviderKind] = AgentModelCatalog.selectableAgents(availability: .none) {
        didSet {
            events.sendStateChange()
        }
    }

    /// Selected workflow for the active tab
    @ObservationIgnored var selectedWorkflow: AgentWorkflowDefinition?

    /// When true, the first message in a new chat will ask the agent to interview
    /// the user with 2–3 clarifying questions before starting work.
    @ObservationIgnored var interviewFirst: Bool = false {
        didSet {
            guard interviewFirst != oldValue else { return }
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
    }

    static let lastUsedAgentKey = "agentMode.lastUsedAgent"
    static let lastUsedModelsByAgentKey = "agentMode.lastUsedModelsByAgent"

    var providerSwitchPreview: ProviderSwitchPreview?
    private(set) var providerSwitchMutationRevision: UInt64 = 0
    var providerSwitchMutation: AgentSessionHandoffRuntime.ProviderSwitchMutation? {
        _ = providerSwitchMutationRevision
        return runtimeSessionStore.handoff.providerSwitchMutation
    }

    func noteProviderSwitchMutationChanged() {
        providerSwitchMutationRevision &+= 1
        events.sendStateChange()
    }

    var providerSwitchBackgroundOutcome: ProviderSwitchBackgroundOutcome?
    #if DEBUG
        @ObservationIgnored var test_providerSwitchRetirement: (@MainActor (TabSession) async -> Void)?
        @ObservationIgnored var test_beforeExactStashWorktreeRelease: (@MainActor (UUID) async -> Void)?
        var test_providerSwitchSkillCatalog: AgentSkillCatalog {
            skillCatalog
        }

        @ObservationIgnored var test_providerSwitchIdleProbe: (@MainActor (TabSession) async throws -> Void)?
        @ObservationIgnored var test_providerSwitchDeadlineGates: [ProviderSwitchDeadline: @Sendable () async -> Void] = [:]
        @ObservationIgnored var test_providerSwitchGeneration: (@MainActor (TabSession, UUID, String) async -> Void)?
        @ObservationIgnored var test_providerSwitchGenerationStart: (@MainActor (TabSession, String, AgentRunStartOutcomeRecorder) async -> Void)?
        @ObservationIgnored var test_providerSwitchGenerationRebuildDidFinish: (@MainActor () -> Void)?
        @ObservationIgnored var test_providerSwitchBeforeSave: (@MainActor (TabSession) -> Void)?
        @ObservationIgnored var test_providerSwitchStart: (@MainActor (TabSession, String, String) async -> Void)?
        @ObservationIgnored var test_beforeProviderSwitchScheduledAdmission: (@MainActor (TabSession) async -> Void)?
        @ObservationIgnored var test_afterExplicitTaggedFilePreparation: (@MainActor (TabSession) async -> Void)?
        @ObservationIgnored var test_beforeProviderSwitchPreviewRefresh: (@MainActor (TabSession) async -> Void)?
        @ObservationIgnored var test_providerSwitchForceStop: (@MainActor (TabSession) async -> Void)?
        @ObservationIgnored var test_providerSwitchStopDeadlineSeconds: TimeInterval = AgentRunStopState.managedStopDeadlineSeconds
    #endif

    /// Selected agent kind
    var selectedAgent: AgentProviderKind = .claudeCode {
        didSet {
            guard selectedAgent != oldValue, !isRestoringState else { return }
            events.sendStateChange()
            if let session = activeSession,
               !canSelectAgent(selectedAgent, for: session)
            {
                isRestoringState = true
                selectedAgent = session.selectedAgent
                selectedModelRaw = session.selectedModelRaw
                selectedReasoningEffortRaw = session.selectedReasoningEffortRaw
                isRestoringState = false
                return
            }
            if usesProductionAgentDefaultsAndModelPolling {
                UserDefaults.standard.set(selectedAgent.rawValue, forKey: Self.lastUsedAgentKey)
            }
            if let session = activeSession {
                let previousAgent = session.selectedAgent
                if previousAgent != selectedAgent {
                    codexCoordinator.handleProviderSwitch(from: previousAgent, to: selectedAgent, session: session)
                    claudeCoordinator.handleProviderIdentityTransitionSync(
                        session: session,
                        from: previousAgent,
                        to: selectedAgent
                    )
                }
                session.selectedAgent = selectedAgent
                if !isModelRawValid(selectedModelRaw, for: selectedAgent) {
                    selectedModelRaw = defaultModelRaw(for: selectedAgent)
                }
                codexCoordinator.normalizeCodexSelectionForSession(session, preservingExplicitEffort: false)
                updatePermissionBindingState(from: session)
                persistenceRuntime.scheduleSave(for: session.tabID)
            }
            persistLastUsedModelIfNeeded(agent: selectedAgent, modelRaw: selectedModelRaw)
            refreshAutoEditPermissionGuidanceForActiveSession()
            updateDynamicModelPolling()
            syncAllActiveUIState()
        }
    }

    /// Selected model
    var selectedModelRaw: String = AgentModel.defaultModel.rawValue {
        didSet {
            guard selectedModelRaw != oldValue, !isRestoringState else { return }
            events.sendStateChange()
            if let session = activeSession,
               !canSelectModel(selectedModelRaw, for: session)
            {
                isRestoringState = true
                selectedModelRaw = session.selectedModelRaw
                isRestoringState = false
                syncComposerUIState()
                syncRuntimeMetricsUIState()
                syncRunInteractionUIState()
                return
            }
            if !isModelRawValid(selectedModelRaw, for: selectedAgent) {
                isRestoringState = true
                selectedModelRaw = defaultModelRaw(for: selectedAgent)
                isRestoringState = false
            }
            // Persist last-used model for this agent so it survives app reboot
            persistLastUsedModelIfNeeded(agent: selectedAgent, modelRaw: selectedModelRaw)
            if let session = activeSession {
                session.selectedModelRaw = selectedModelRaw
                codexCoordinator.normalizeCodexSelectionForSession(session, preservingExplicitEffort: false)
                updatePermissionBindingState(from: session)
                persistenceRuntime.scheduleSave(for: session.tabID)
                claudeCoordinator.scheduleApplyCurrentClaudeModelAndEffortIfPossible(
                    for: session,
                    reason: "selected_model_changed"
                )
            }
            syncComposerUIState()
            ui.statusPills.update(makeStatusPillsSnapshot())
            syncRuntimeMetricsUIState()
            syncRunInteractionUIState()
        }
    }

    var selectedReasoningEffortRaw: String? {
        didSet {
            guard selectedReasoningEffortRaw != oldValue, !isRestoringState else { return }
            events.sendStateChange()
            defer {
                syncComposerUIState()
                ui.statusPills.update(makeStatusPillsSnapshot())
                syncRunInteractionUIState()
            }
            guard let session = activeSession else { return }
            session.selectedReasoningEffortRaw = selectedReasoningEffortRaw
            codexCoordinator.normalizeCodexSelectionForSession(session, preservingExplicitEffort: true)
            if session.selectedAgent == .codexExec,
               let effort = CodexReasoningEffort.parse(session.selectedReasoningEffortRaw)
            {
                CodexAgentToolPreferences.setLastUsedReasoningEffort(
                    effort,
                    forModelRaw: session.selectedModelRaw
                )
                codexCoordinator.recordLastUsedReasoningEffort(effort, forModelRaw: session.selectedModelRaw)
            }
            persistenceRuntime.scheduleSave(for: session.tabID)
        }
    }

    var selectedModel: AgentModel {
        get { AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel }
        set { selectedModelRaw = newValue.rawValue }
    }

    var selectedModelDisplayName: String {
        inputBarModelDisplayName(rawModel: selectedModelRaw, agentKind: selectedAgent)
    }

    var selectedReasoningEffortDisplayName: String {
        codexCoordinator.selectedReasoningEffortDisplayName(raw: selectedReasoningEffortRaw)
    }

    var isProviderPickerLockedForCurrentTab: Bool {
        isProviderPickerLocked(tabID: currentTabID)
    }

    func isProviderPickerLocked(tabID: UUID?) -> Bool {
        guard let tabID,
              let session = sessions[tabID] else { return false }
        return session.isProviderSelectionLocked
    }

    func canSelectAgentInCurrentChat(_ candidate: AgentProviderKind) -> Bool {
        guard let session = activeSession else { return true }
        return canSelectAgent(candidate, for: session)
    }

    var lockedAgentSelectionMessage: String? {
        lockedAgentSelectionMessage(for: activeSession)
    }

    func lockedAgentSelectionMessage(tabID: UUID?) -> String? {
        guard let tabID else { return nil }
        return lockedAgentSelectionMessage(for: sessions[tabID])
    }

    private func lockedAgentSelectionMessage(for session: TabSession?) -> String? {
        guard let session, session.isProviderSelectionLocked else { return nil }
        if session.selectedAgent.usesClaudeNativeRuntime {
            return "Fork (⑂) or start a new chat to switch agent kinds."
        }
        return "Fork (⑂) or start a new chat to switch from \(session.selectedAgent.displayName)."
    }

    func canSelectModel(_ rawModel: String, for session: TabSession) -> Bool {
        session.pendingHandoff.providerSwitchDelivery == nil || rawModel == session.selectedModelRaw
    }

    func canSelectAgent(_ candidate: AgentProviderKind, for session: TabSession) -> Bool {
        session.permitsMCPProviderSelection(candidate)
    }

    // MARK: - Session Management

    typealias SessionIndexOwner = AgentWorkspaceSessionIndexStore.SessionIndexOwner

    struct SessionIndexRefreshToken: Equatable {
        let owner: SessionIndexOwner
        let generation: UInt64
    }

    typealias SidebarPrioritizedIndexBuilder = @Sendable (
        AgentSessionSidebarBuildRequest
    ) async throws -> AgentSessionSidebarBuildResult
    typealias SidebarIndexStreamBuilder = @Sendable (
        AgentSessionSidebarBuildRequest,
        Int
    ) async -> AsyncThrowingStream<AgentSessionSidebarBuildBatch, Error>

    let workspaceHostBinding: WorkspaceHostBinding
    var runtimeHost: AgentSessionRuntimeHost {
        workspaceHostBinding.host
    }

    /// Only installed by composition with a fully registered independent executable route.
    typealias CanonicalWorkspaceHostPreparation = @MainActor (
        WorkspaceModel, SessionIndexOwner, AgentWorkspaceSessionIndexStore
    ) async throws -> AgentSessionRuntimeHost
    @ObservationIgnored var canonicalWorkspaceHostPreparation: CanonicalWorkspaceHostPreparation?

    var runtimeSessionStore: AgentSessionRuntimeStore.Scope {
        runtimeHost.scope
    }

    func presentsRuntimeScope(_ scope: AgentSessionRuntimeStore.Scope) -> Bool {
        runtimeSessionStore === scope
    }

    @ObservationIgnored var runPresentationAttachments: [ObjectIdentifier: AgentSessionPresentationRuntime.Attachment] = [:]
    private(set) var sessionsRevision: UInt64 = 0
    var sessions: [UUID: TabSession] {
        runtimeSessionStore.sessions
    }

    /// Observation-tracked lookup for views that specifically need to react to session install/removal.
    func observedSession(for tabID: UUID) -> TabSession? {
        _ = sessionsRevision
        return runtimeSessionStore.sessions[tabID]
    }

    private func applyRuntimeSessionMutation(removing shouldClearDisclosure: ((UUID) -> Bool)? = nil, keepsOversight: Bool = false, publishWillChange: Bool = true, _ mutate: () -> Void) {
        let previous = runtimeSessionStore.sessions
        // Preserve will-change ordering without a second stored dictionary.
        if publishWillChange {
            events.sendSessionsWillChange()
            sessionsRevision &+= 1
        }
        mutate()
        if !publishWillChange { sessionsRevision &+= 1 }
        // Reset the presentation for the requested removal even while its writer drains.
        if let shouldClearDisclosure {
            for tabID in previous.keys where shouldClearDisclosure(tabID) {
                ui.transcript.clearDisclosureChoices(for: tabID)
            }
        }
        synchronizeRunPresentationAttachments(previous: previous)
        rebuildAgentSessionLinkSubagentCensus()
        syncSidebarUIState(refresh: true, reason: .sessionList)
        // One eager revocation hook covering every live-session removal path (tab close, stash,
        // delete, MCP control teardown) instead of five separate call sites that could drift.
        if keepsOversight {
            AgentSessionLinkRuntimeBridge.shared.noteCandidateReadinessChanged()
            agentSessionLinkPruneProjections()
        } else {
            notifyAgentSessionLinkBindingsChanged(previous: previous)
        }
        syncAttentionNotificationObservers()
    }

    func installRuntimeSession(_ session: TabSession) {
        applyRuntimeSessionMutation {
            runtimeSessionStore.installSession(session)
        }
    }

    func removeRuntimeSession(tabID: UUID) {
        applyRuntimeSessionMutation(removing: { $0 == tabID }) {
            runtimeSessionStore.removeSession(tabID: tabID)
        }
    }

    func clearRuntimeSessions() {
        applyRuntimeSessionMutation(removing: { _ in true }) {
            runtimeSessionStore.removeAllSessions()
        }
    }

    func detachUnavailableRuntimeSession(tabID: UUID) {
        applyRuntimeSessionMutation(removing: { $0 == tabID }, keepsOversight: true, publishWillChange: false) {
            runtimeSessionStore.removeSession(tabID: tabID)
        }
    }

    /// Passive board census, rebuilt once when a source changes rather than once per target.
    @ObservationIgnored var agentSessionLinkSubagentCensus = AgentSessionLinkSubagentCensus(persisted: [], index: [], live: [])
    @ObservationIgnored var agentSessionLinkCensusWorkspace: AgentSessionWorkspaceDescriptor?
    @ObservationIgnored var agentSessionLinkCensusMetadata = AgentSessionLinkCensusMetadata()
    @ObservationIgnored var agentSessionLinkSubagentRefreshGeneration: UInt64 = 0

    /// Cache-first durable child metadata for the lane-board census: the in-memory metadata index, or
    /// one index-file read on a cold cache. Never backfills or reconciles; `nil` means unavailable.
    /// Replaceable in tests.
    @ObservationIgnored var agentSessionLinkPersistedSubagentMetaLoader: @MainActor (WorkspaceModel) async -> [AgentSessionMeta]? = { workspace in
        guard let result = try? await AgentSessionDataService.shared.fastMetadataRecordsIfAvailable(for: workspace)
        else { return nil }
        return result.records.map { $0.agentSessionMeta() }
    }

    let agentSessionLinkSubagentCensusChanged = PassthroughSubject<Set<UUID>, Never>()

    @ObservationIgnored var provisionalParentSessionIDBySessionID: [UUID: UUID] = [:]

    private typealias AgentRunOracleReviewKey = AgentSessionMCPRuntime.AgentRunOracleReviewKey

    /// Ephemeral launch snapshots. They are intentionally outside TabSession persistence.
    private var pendingAgentRunOracleReviewContextsBySessionID: [UUID: PendingAgentRunOracleReviewContext] {
        get { runtimeSessionStore.mcp.pendingAgentRunOracleReviewContextsBySessionID }
        set { runtimeSessionStore.mcp.pendingAgentRunOracleReviewContextsBySessionID = newValue }
    }

    private var delegatedAgentRunOracleReviewContextsByKey: [AgentRunOracleReviewKey: DelegatedAgentRunOracleReviewContext] {
        get { runtimeSessionStore.mcp.delegatedAgentRunOracleReviewContextsByKey }
        set { runtimeSessionStore.mcp.delegatedAgentRunOracleReviewContextsByKey = newValue }
    }

    /// Session index entries for the active workspace. Owned by
    /// `sessionIndexStore`; this projection keeps existing call sites working.
    var sessionIndex: [UUID: AgentSessionIndexEntry] {
        sessionIndexStore.sessionIndex
    }

    /// Cached last-user-message timestamps for tabs (used for list ordering before sessions load)
    var sessionListSortDates: [UUID: Date] {
        sessionIndexStore.sessionListSortDates
    }

    var sessionListCacheReady: Bool {
        sessionIndexStore.sessionListCacheReady
    }

    /// Current session-index owner. Owned by `sessionIndexStore`.
    var sessionIndexOwner: SessionIndexOwner? {
        sessionIndexStore.sessionIndexOwner
    }

    /// Sidebar restoration baseline. Owned by `sessionIndexStore`.
    var sidebarRestoreBaseline: AgentSidebarRestoreBaseline? {
        sessionIndexStore.sidebarRestoreBaseline
    }

    static let sessionSidebarPageSize = 15
    static let sessionSidebarArchivedPageSize = 20
    var sessionSidebarSearchText: String = "" {
        didSet {
            guard sessionSidebarSearchText != oldValue else { return }
            guard sessionSidebarVisibleSessionCount != Self.sessionSidebarPageSize else {
                syncSidebarUIState()
                return
            }
            sessionSidebarVisibleSessionCount = Self.sessionSidebarPageSize
        }
    }

    var sessionSidebarVisibleSessionCount: Int = AgentModeViewModel.sessionSidebarPageSize {
        didSet {
            guard sessionSidebarVisibleSessionCount != oldValue else { return }
            syncSidebarUIState()
        }
    }

    var sessionSidebarArchivedVisibleSessionCount: Int = AgentModeViewModel.sessionSidebarArchivedPageSize {
        didSet {
            guard sessionSidebarArchivedVisibleSessionCount != oldValue else { return }
            syncSidebarUIState()
        }
    }

    /// Set only while publishing the synchronous cleanup batch; never held across an await.
    @ObservationIgnored var batchingOwnedSubagentSidebarFlags = false

    /// Set of tab IDs with active agent runs
    var tabsWithActiveAgentRun: Set<UUID> = [] {
        didSet {
            events.sendStateChange()
            if !batchingOwnedSubagentSidebarFlags { syncSidebarUIState(refresh: true, reason: .runState) }
        }
    }

    /// Set of tab IDs currently under MCP control. Tracked so sidebar/composer
    /// views can reactively show MCP indicators without observing individual TabSession fields.
    var mcpControlledTabIDs: Set<UUID> = [] {
        didSet {
            events.sendStateChange()
            if !batchingOwnedSubagentSidebarFlags {
                syncSidebarUIState(refresh: true, reason: .mcpControl)
                syncComposerUIState()
            }
        }
    }

    @ObservationIgnored lazy var ui = AgentModeUIFacades(perfRecorder: perfRecorder)

    var monitorPillPropsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentMonitorPillProps] {
        get { runtimeSessionStore.presentation.monitorPropsByEndpoint }
        set { runtimeSessionStore.presentation.monitorPropsByEndpoint = newValue }
    }

    @ObservationIgnored var sidebarCreatorDisplayNames: [UUID: String] = [:]

    /// Latest process-wide durable-oversight level, broadcast by the bridge.
    ///
    /// Stored per window rather than read on demand so a link-free tab — which never receives an
    /// authority projection — still repaints when the store finishes loading, becomes blocked, or
    /// quarantines its file. Written only by `AgentModeViewModel+SessionLinks`.
    @ObservationIgnored var agentSessionLinkPersistencePresentation = AgentSessionOversightPersistencePresentation.noDurableLayer

    /// Monotonic level counter for this window's binding discovery.
    ///
    /// A new level begins at the start of every current workspace activation and is marked complete
    /// only by that same activation, once this window's compose-tab bindings are installed. It exists
    /// so automatic oversight restoration can tell "this window has not described its bindings yet"
    /// apart from "this window described them and the session is genuinely absent" — without
    /// hydrating a single lazy tab.
    ///
    /// Written only by `AgentModeViewModel+SessionLinks`.
    @ObservationIgnored var agentSessionLinkDiscoveryGeneration: UInt64 = 0
    /// Workspace the current level belongs to. `nil` is a real level: a window registered with no
    /// workspace still has to settle, or restoration would wait on it forever.
    @ObservationIgnored var agentSessionLinkDiscoveryWorkspaceID: UUID?
    /// Highest level this window has proven complete. A stale activation's late completion is
    /// discarded rather than allowed to settle a successor's level.
    @ObservationIgnored var agentSessionLinkDiscoveryCompletedGeneration: UInt64?

    /// Latest authoritative outbound link inventory per endpoint session, published by the same
    /// bridge pass that rebuilds `monitorPillPropsByEndpoint`.
    ///
    /// Read synchronously by the provider dispatch adapters, which cannot afford an actor hop while a
    /// user turn is already committed. Membership is authoritative for *what the prompt says*; every
    /// actual tool call is still authorized live against the domain authority.
    ///
    /// Each entry carries the exact incarnation it was published to, so a rebound tab reusing the
    /// same session UUID is refused the previous incarnation's inventory rather than inheriting it.
    var agentSessionLinkPromptInventoryBySessionID: [UUID: AgentSessionLinkPublishedPromptInventory] {
        get { linkExecutionRuntime.agentSessionLinkPromptInventoryBySessionID }
        set { linkExecutionRuntime.agentSessionLinkPromptInventoryBySessionID = newValue }
        _modify { yield &linkExecutionRuntime.agentSessionLinkPromptInventoryBySessionID }
    }

    /// Latest server-observed MCP catalog projection for each exact observer incarnation.
    var agentSessionLinkRunCatalogProjectionByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkRunCatalogProjection] {
        get { linkExecutionRuntime.agentSessionLinkRunCatalogProjectionByEndpoint }
        set { linkExecutionRuntime.agentSessionLinkRunCatalogProjectionByEndpoint = newValue }
        _modify { yield &linkExecutionRuntime.agentSessionLinkRunCatalogProjectionByEndpoint }
    }

    #if DEBUG
        /// W0 observes the actual scheduled idle dispatch and refuses before any provider work.
        var test_beforeRoutineIdleFollowUpStart: ((TabSession, UUID) -> Bool)? {
            get { linkExecutionRuntime.test_beforeRoutineIdleFollowUpStart }
            set { linkExecutionRuntime.test_beforeRoutineIdleFollowUpStart = newValue }
            _modify { yield &linkExecutionRuntime.test_beforeRoutineIdleFollowUpStart }
        }

        @ObservationIgnored var test_afterClaudeAttachmentSelfCancel: (@MainActor () async -> Void)?
        @ObservationIgnored var test_claudeAttachmentRestartFinished: (@MainActor () -> Void)?
        var test_afterProviderInputAugmentation: (@MainActor () async -> Void)? {
            get { providerInputRuntime.test_afterProviderInputAugmentation }
            set { providerInputRuntime.test_afterProviderInputAugmentation = newValue }
        }

        @ObservationIgnored var test_beforeACPToolIdleWait: (@MainActor () async throws -> Void)?
        var test_beforeScheduledACPFollowUpStart: (@MainActor @Sendable () async -> Void)? {
            get { runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart }
            set { runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = newValue }
        }

        var test_didFinishScheduledACPFollowUpStart: (@MainActor @Sendable () -> Void)? {
            get { runtimeSessionStore.continuation.test_didFinishScheduledACPFollowUpStart }
            set { runtimeSessionStore.continuation.test_didFinishScheduledACPFollowUpStart = newValue }
        }

        /// Replaces only the provider start of a self worktree relocation's continuation turn.
        @ObservationIgnored var test_selfWorktreeRelocationContinuationStarter: (@MainActor (TabSession, String) async -> Void)?

        /// Test-only live-authority seam for prompt readiness orchestration.
        var test_agentSessionLinkHasActiveOutboundLink: ((DomainAgentSessionLinkEndpointIdentity) async -> Bool)? {
            get { linkExecutionRuntime.test_agentSessionLinkHasActiveOutboundLink }
            set { linkExecutionRuntime.test_agentSessionLinkHasActiveOutboundLink = newValue }
            _modify { yield &linkExecutionRuntime.test_agentSessionLinkHasActiveOutboundLink }
        }

        /// Test-only exact route-token seam for synthetic catalog publications.
        var test_agentSessionLinkAuthoritativeRunCatalogRouteToken: ((UUID, Int, UUID) async -> AgentSessionLinkRunCatalogRouteToken?)? {
            get { linkExecutionRuntime.test_agentSessionLinkAuthoritativeRunCatalogRouteToken }
            set { linkExecutionRuntime.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = newValue }
            _modify { yield &linkExecutionRuntime.test_agentSessionLinkAuthoritativeRunCatalogRouteToken }
        }

        /// Test-only bounded route-token wait seam (run, window, tab, timeout seconds); mirrors the
        /// immediate seam above for `ProviderInputRouteWait`. Must honor the timeout. When only the
        /// immediate seam is installed, waits re-check it until it yields a token or time runs out.
        var test_agentSessionLinkAwaitAuthoritativeRunCatalogRouteToken: ((UUID, Int, UUID, TimeInterval) async -> AgentSessionLinkRunCatalogRouteToken?)? {
            get { linkExecutionRuntime.test_agentSessionLinkAwaitAuthoritativeRunCatalogRouteToken }
            set { linkExecutionRuntime.test_agentSessionLinkAwaitAuthoritativeRunCatalogRouteToken = newValue }
            _modify { yield &linkExecutionRuntime.test_agentSessionLinkAwaitAuthoritativeRunCatalogRouteToken }
        }

        /// Test-only synchronous route fence for synthetic Codex catalog projections.
        var test_agentSessionLinkCurrentRunCatalogRouteToken: ((AgentSessionLinkRunCatalogRouteToken, UUID) -> Bool)? {
            get { linkExecutionRuntime.test_agentSessionLinkCurrentRunCatalogRouteToken }
            set { linkExecutionRuntime.test_agentSessionLinkCurrentRunCatalogRouteToken = newValue }
            _modify { yield &linkExecutionRuntime.test_agentSessionLinkCurrentRunCatalogRouteToken }
        }

        /// Test-only suspension point after async route qualification and before Codex's final route fence.
        var test_agentSessionLinkAfterProviderInputRouteReadiness: (() async -> Void)? {
            get { linkExecutionRuntime.test_agentSessionLinkAfterProviderInputRouteReadiness }
            set { linkExecutionRuntime.test_agentSessionLinkAfterProviderInputRouteReadiness = newValue }
        }

        /// Supplies an optional frozen claim component for real native-adapter release tests.
        var test_agentSessionLinkLocalInputDecoration: ((AgentSessionLinkPromptRenderResult) -> AgentSessionLinkLocalInputDecoration?)? {
            get { linkExecutionRuntime.test_agentSessionLinkLocalInputDecoration }
            set { linkExecutionRuntime.test_agentSessionLinkLocalInputDecoration = newValue }
            _modify { yield &linkExecutionRuntime.test_agentSessionLinkLocalInputDecoration }
        }

        /// Gates only the Read proof, retaining the production claim and synchronous handoff owners.
        var test_agentSessionLinkLocalInputReadProof: ((AgentSessionLinkLocalInputDecoration) async -> Bool)? {
            get { linkExecutionRuntime.test_agentSessionLinkLocalInputReadProof }
            set { linkExecutionRuntime.test_agentSessionLinkLocalInputReadProof = newValue }
            _modify { yield &linkExecutionRuntime.test_agentSessionLinkLocalInputReadProof }
        }

        /// Routes isolated native fixtures to their real authority; final Manage fences remain production-owned.
        var test_agentSessionLinkManagedMetadataProof: ((DomainAgentSessionLinkEndpointIdentity, [DomainAgentSessionManagedObservationRequirement]) async -> [DomainAgentSessionLinkCommitAuthorization]?)? {
            get { linkExecutionRuntime.test_agentSessionLinkManagedMetadataProof }
            set { linkExecutionRuntime.test_agentSessionLinkManagedMetadataProof = newValue }
            _modify { yield &linkExecutionRuntime.test_agentSessionLinkManagedMetadataProof }
        }
    #endif

    /// Endpoints whose prompt inventory is fenced while one or more membership writes that will change
    /// it are in flight.
    ///
    /// Held here rather than in the caller performing the write, because the fence has to be visible
    /// to *every* publisher: the bridge's ordinary projection refresh publishes an inventory it read
    /// from the authority before the fence went up, and a fence that is only a local variable in the
    /// writing function cannot stop it.
    var agentSessionLinkPromptInventoryHoldsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPromptInventoryHold] {
        get { linkExecutionRuntime.agentSessionLinkPromptInventoryHoldsByEndpoint }
        set { linkExecutionRuntime.agentSessionLinkPromptInventoryHoldsByEndpoint = newValue }
        _modify { yield &linkExecutionRuntime.agentSessionLinkPromptInventoryHoldsByEndpoint }
    }

    /// Monotonic, never reset: it only has to distinguish the concurrent participants in one
    /// endpoint's fence, so no writer can settle another's participation or lower a fence others are
    /// still relying on.
    var agentSessionLinkNextPromptInventoryHoldToken: UInt64 {
        get { linkExecutionRuntime.agentSessionLinkNextPromptInventoryHoldToken }
        set { linkExecutionRuntime.agentSessionLinkNextPromptInventoryHoldToken = newValue }
        _modify { yield &linkExecutionRuntime.agentSessionLinkNextPromptInventoryHoldToken }
    }

    /// Latest passive status-notice queue per endpoint session, published by the same bridge pass
    /// that rebuilds `agentSessionLinkPromptInventoryBySessionID`.
    ///
    /// Cached beside the inventory rather than inside it: membership is authority state that decides
    /// what the agent may be told, while this is observer-local delivery state that is joined to the
    /// inventory at dispatch only while their link-set revisions still match.
    ///
    /// Each snapshot carries the exact incarnation it was reduced for, so a rebound tab reusing the
    /// same session UUID is refused the previous incarnation's queue rather than inheriting it.
    var agentSessionLinkPassiveNoticesBySessionID: [UUID: AgentSessionLinkPassiveStatusNotices.Snapshot] {
        get { linkExecutionRuntime.agentSessionLinkPassiveNoticesBySessionID }
        set { linkExecutionRuntime.agentSessionLinkPassiveNoticesBySessionID = newValue }
        _modify { yield &linkExecutionRuntime.agentSessionLinkPassiveNoticesBySessionID }
    }

    /// Ephemeral per-observer claim bookkeeping for the oversight prompt supplement.
    var agentSessionLinkPromptClaimStore: AgentSessionLinkOutboundPromptClaimStore {
        linkExecutionRuntime.agentSessionLinkPromptClaimStore
    }

    /// Host liveness is read synchronously at every periodic admission/fence; injectable for clock tests.
    var agentSessionLinkPeriodicObserverIsLive: (DomainAgentSessionLinkEndpointIdentity) -> Bool {
        get { linkExecutionRuntime.agentSessionLinkPeriodicObserverIsLive }
        set { linkExecutionRuntime.agentSessionLinkPeriodicObserverIsLive = newValue }
        _modify { yield &linkExecutionRuntime.agentSessionLinkPeriodicObserverIsLive }
    }

    // MARK: - Dependencies

    let windowID: Int
    @ObservationIgnored weak var promptManager: PromptViewModel?
    let workspaceFileContextStore: WorkspaceFileContextStore?
    @ObservationIgnored weak var workspaceManager: WorkspaceManagerViewModel?
    @ObservationIgnored weak var mcpServer: MCPServerViewModel?

    /// Narrow read-only drain probe for the self-compaction terminal worker.
    func agentSelfCompactHasActiveMCPTools(runID: UUID) -> Bool {
        mcpServer?.hasActiveToolExecutions(runID: runID) ?? false
    }

    let dataService = AgentSessionDataService.shared
    @ObservationIgnored var sidebarPrioritizedIndexBuilder: SidebarPrioritizedIndexBuilder = { request in
        try await AgentSessionDataService.shared.buildPrioritizedSidebarIndex(request)
    }

    @ObservationIgnored var sidebarIndexStreamBuilder: SidebarIndexStreamBuilder = { request, batchSize in
        await AgentSessionDataService.shared.buildSidebarIndexStream(request, batchSize: batchSize)
    }

    let workflowStore = AgentWorkflowStore.shared
    let attachmentStore = AgentAttachmentStore()
    let attachmentWorkspaceDirectoryProvider: () -> URL?
    /// App composition owns launch policy; file protection is derived from live runtime scopes.
    let attachmentPersistenceIsSuppressed: () -> Bool
    /// Overrides `<workspace>/AgentSessions/attachments` (tests); `nil` uses the active workspace.
    @ObservationIgnored var sessionAttachmentsRootOverride: (() -> URL?)?
    @ObservationIgnored var sessionAttachmentLimits: AgentSessionAttachmentStore.Limits = .standard {
        didSet { runtimeSessionStore.attachments.limits = sessionAttachmentLimits }
    }

    /// Attachment roots already swept this process (`AgentModeViewModel+DraftsAttachments`).
    static var sweptSessionAttachmentRoots: Set<String> = []
    /// Delay before the startup sweep runs, so it never competes with workspace restore.
    @ObservationIgnored var sessionAttachmentSweepDelayNanoseconds: UInt64 = 20_000_000_000
    /// The most recently scheduled sweep; its value is `nil` when the view model went away first.
    @ObservationIgnored var sessionAttachmentSweepTask: Task<AgentSessionAttachmentStore.SweepResult?, Never>?
    let workspacePathProvider: () -> String?
    /// Source of demand-scoped OpenCode model-parameter observations for the composer. Defaults
    /// to the shared polling service; the DEBUG test init can inject a scripted provider so
    /// picker tests never touch a live ACP process.
    let openCodeModelParameterStreamProvider: (String?, String) async -> AsyncStream<OpenCodeACPModelParameterSnapshot>
    let skillCatalog: AgentSkillCatalog
    let connectionPolicyInstaller: ConnectionPolicyInstaller
    let mcpServerEnabler: MCPServerEnabler
    var mcpRunToolCanceller: MCPRunToolCanceller {
        runtimeHost.runToolCanceller
    }

    @ObservationIgnored var providerConversationCleanupRegistry: ProviderConversationCleanupRegistry
    var codexCoordinator: CodexAgentModeCoordinator {
        runtimeHost.codexCoordinator
    }

    let catalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink
    let restorePerfRecorder: any WorkspaceRestorePerfRecording
    let perfRecorder: any AgentModePerfRecording
    var claudeCoordinator: ClaudeAgentModeCoordinator {
        runtimeHost.claudeCoordinator
    }

    var providerBindingService: AgentModeProviderBindingService {
        runtimeHost.providerBindingService
    }

    let shouldManageCodexTooling: Bool
    let usesProductionAgentDefaultsAndModelPolling: Bool
    let clearConsumedAttachmentsAfterProviderConsumption: Bool
    let applyEditsApprovalStore: ApplyEditsApprovalStore
    var runService: AgentModeRunService {
        if let execution = runtimeSessionStore.execution { return execution }
        precondition(
            canonicalWorkspaceHostPreparation == nil && runtimeHost.workspaceActivation == nil,
            "Compose canonical execution before attaching presentation."
        )
        let execution = makeRunService()
        runtimeSessionStore.installExecution(execution)
        return execution
    }

    var runComposition: AgentModeRunComposition {
        AgentModeRunComposition(execution: runService, resources: runtimeHost.providerResources, workspace: .init(fallbackWorkspacePath: workspacePathProvider()))
    }

    let sessionLifecycleAuthority = AgentSessionLifecycleAuthority()
    @ObservationIgnored var modelRouterSettingsStore: GlobalSettingsStore = .shared {
        didSet { codexCoordinator.installModelRouterSettingsStore(modelRouterSettingsStore) }
    }

    @ObservationIgnored var modelRouterRuntime: AgentTaskRouterRuntime?
    typealias StagedTaskRoutingResult = AgentTaskRoutingPolicy.StagedTaskRoutingResult

    typealias FreshTaskRoutingOwnership = AgentFreshTaskRoutingOwnership<StagedTaskRoutingResult>

    var composerSubmitRuntime: AgentSessionComposerSubmitRuntime {
        runtimeSessionStore.submissions
    }

    var freshTaskRoutingByTabID: [UUID: FreshTaskRoutingOwnership] {
        get { composerSubmitRuntime.freshTaskRoutingByTabID }
        set { composerSubmitRuntime.freshTaskRoutingByTabID = newValue }
    }

    @ObservationIgnored var autoWorkflowJudgments: [UUID: Task<DecisionOutcome, Never>] = [:]
    #if DEBUG
        @ObservationIgnored var test_autoWorkflowCatalog: [AgentWorkflowDefinition]?
    #endif

    @ObservationIgnored var isRestoringState = false
    var isActiveUISyncSuppressed: Bool {
        runtimeSessionStore.presentation.isActiveUISyncSuppressed
    }

    let sidebarWriters = AgentSidebarWriterObserver()

    /// Last `AgentSessionRunState` the sidebar attention system observed for
    /// each tab. Used to detect *transitions* (not steady-state) so we only
    /// raise an unseen badge when the run state actually moves into a
    /// user-relevant terminal/waiting state in the background. Seeding on
    /// first observation prevents persisted restored sessions from showing
    /// spurious attention badges on launch. Ephemeral, per VM instance.
    @ObservationIgnored var sidebarObservedRunStateByTabID: [UUID: AgentSessionRunState] = [:]
    @ObservationIgnored var pendingTabIDForLoad: UUID?
    @ObservationIgnored var pendingUIRefreshScopesByTabID: [UUID: Set<UIRefreshScope>] = [:]
    @ObservationIgnored var pendingAssistantPresentationByTabID: [UUID: AssistantPresentationRequest] = [:]
    @ObservationIgnored var uiRefreshTask: Task<Void, Never>?
    @ObservationIgnored var codexModelsSubscriptionTask: Task<Void, Never>?
    @ObservationIgnored var openCodeModelsSubscriptionTask: Task<Void, Never>?
    /// Latest demand-scoped OpenCode model-parameter observation for the composer's current
    /// target. Owned by the view model (not the polling actor); accepted deliveries are gated
    /// on a captured tab/workspace/model target plus a monotonic generation so a stale stream
    /// can never overwrite a newer target's state.
    @ObservationIgnored var openCodeModelParameterObservation: OpenCodeACPModelParameterSnapshot?
    @ObservationIgnored var openCodeModelParameterObservationTask: Task<Void, Never>?
    @ObservationIgnored var openCodeModelParameterObservationTarget: (tabID: UUID, key: OpenCodeACPModelParameterKey)?
    @ObservationIgnored var openCodeModelParameterObservationGeneration: UInt64 = 0
    @ObservationIgnored var cursorModelsSubscriptionTask: Task<Void, Never>?
    @ObservationIgnored var grokBuildModelsSubscriptionTask: Task<Void, Never>?
    @ObservationIgnored var antigravityModelsSubscriptionTask: Task<Void, Never>?
    @ObservationIgnored var skillCatalogDeltaObservationTask: Task<Void, Never>?
    @ObservationIgnored var skillCatalogRefreshDebounceTask: Task<Void, Never>?
    @ObservationIgnored lazy var sessionIndexStore = AgentWorkspaceSessionIndexStore(perfRecorder: perfRecorder)
    var workspaceSwitchProvider: AgentModeWorkspaceSwitchCleanupProvider {
        runtimeHost.workspaceSwitchCleanup
    }

    @ObservationIgnored var sessionListCacheTask: Task<Void, Never>?
    @ObservationIgnored var sessionListCacheGeneration: UInt64 = 0
    @ObservationIgnored var activeSessionIndexRefreshToken: SessionIndexRefreshToken?
    @ObservationIgnored var activeSessionIndexRefreshWorkspace: WorkspaceModel?
    @ObservationIgnored var activeSessionIndexRefreshValidTabIDs: Set<UUID> = []
    @ObservationIgnored var activeSessionIndexRefreshBoundSessionIDByTabID: [UUID: UUID] = [:]
    @ObservationIgnored var activeSessionIndexRefreshBaselineEntries: [UUID: AgentSessionIndexEntry] = [:]
    @ObservationIgnored var activeSessionIndexRefreshPrioritizedEntries: [UUID: AgentSessionIndexEntry] = [:]
    @ObservationIgnored var activeSessionIndexRefreshFullEntries: [UUID: AgentSessionIndexEntry] = [:]
    @ObservationIgnored var activeSessionIndexRefreshHasPublishedFullBatch = false
    typealias AgentSessionPersistenceFailure = RepoPromptAgentRuntime.AgentSessionPersistenceFailure

    typealias AgentSessionSaver = AgentSessionPayloadWriter.Saver
    typealias AgentSessionsDeleter = @MainActor (_ tabID: UUID, _ workspace: WorkspaceModel) async throws -> Void
    typealias AgentSessionsBatchDeleter = @MainActor (
        _ tabIDs: Set<UUID>,
        _ workspace: WorkspaceModel
    ) async -> [UUID: Error]
    typealias AgentSessionDeleter = @MainActor (
        _ sessionID: UUID,
        _ workspace: WorkspaceModel
    ) async throws -> Void
    var saveInFlightSessionIDs: Set<UUID> {
        runtimeSessionStore.saveQueue.inFlightSessionIDs
    }

    @ObservationIgnored var workspaceSaveFlushTasks: [UUID: Task<Void, Never>] = [:]
    #if DEBUG
        @ObservationIgnored private(set) var bypassesAgentSessionPersistenceSuppressionForTesting = false
    #else
        let bypassesAgentSessionPersistenceSuppressionForTesting = false
    #endif
    @ObservationIgnored private(set) var agentSessionSaver: AgentSessionSaver = { session, workspace, canonicalItemCount in
        try await AgentSessionDataService.shared.saveAgentSession(
            session,
            for: AgentSessionWorkspaceDescriptor(workspace),
            preparation: .alreadyCanonicalTranscript,
            trustedCanonicalItemCount: canonicalItemCount
        )
    } {
        didSet { runtimeSessionStore.persistence.saver = agentSessionSaver }
    }

    #if DEBUG
        func test_setAgentSessionSaver(_ saver: @escaping AgentSessionSaver) {
            bypassesAgentSessionPersistenceSuppressionForTesting = true
            agentSessionSaver = saver
        }
    #endif

    @ObservationIgnored var agentSessionsBatchDeleter: AgentSessionsBatchDeleter = { tabIDs, workspace in
        await AgentSessionDataService.shared.deleteAgentSessions(forComposeTabIDs: tabIDs, for: workspace)
    }

    @ObservationIgnored var agentSessionLinkInheritanceHandler: @MainActor (
        DomainAgentSessionLinkEndpointIdentity,
        DomainAgentSessionLinkEndpointIdentity
    ) async -> AgentSessionLinkForkInheritanceSummary = { parent, child in
        await AgentSessionLinkRuntimeBridge.shared.inheritActiveOutboundTargets(
            from: parent,
            to: child
        )
    }

    @ObservationIgnored var agentSessionDeleter: AgentSessionDeleter = { sessionID, workspace in
        try await AgentSessionDataService.shared.deleteAgentSession(id: sessionID, for: workspace)
    }

    typealias MCPSessionTargetDiscardAuthority = AgentModeMCPSessionTargetDiscardAuthority

    /// The registry, rather than an MCP request stack, owns recovery after durable admission.
    /// One outcome-driven retry handles transient settlement without polling; later explicit
    /// discard attempts can resume a responsibility that remains nonterminal.
    @ObservationIgnored var pendingMCPSessionTargetDiscards: [UUID: PendingMCPSessionTargetDiscard] = [:]
    /// A newer same-session target cannot become provider-visible until cleanup holding an older
    /// authority has crossed every suspension point where it could still mutate session state.
    @ObservationIgnored var mcpSessionTargetDiscardAuthorityBySessionID: [UUID: MCPSessionTargetDiscardAuthority] = [:]
    @ObservationIgnored var retiringMCPSessionTargetDiscardSessionIDByRecoveryID: [UUID: UUID] = [:]
    @ObservationIgnored var provisionalRuntimeTargetIdentityByRecoveryID: [UUID: ProvisionalRuntimeTargetIdentity] = [:]

    let sidebarAutoArchivePolicy = AgentModeSidebarAutoArchivePolicy()
    /// Last-published sidebar content fingerprint. Used by
    /// `syncSidebarUIState(refresh:reason:)` to skip duplicate forced refresh
    /// revisions when sidebar-visible content has not changed. Nil before the
    /// first forced refresh so the initial request always publishes.
    @ObservationIgnored var lastSidebarContentFingerprint: AgentSessionSidebarContentFingerprint?
    /// Last owner-pending state propagated from the pane publication point to the sidebar.
    @ObservationIgnored var lastPublishedSidebarOwnerPending = false
    @ObservationIgnored var sidebarSessionRowsCache: (key: SidebarSessionRowsCacheKey, rows: [SidebarSession])?
    @ObservationIgnored var agentChatsSidebarRowsCache: (key: SidebarSessionRowsCacheKey, rows: [SidebarSession])?
    @ObservationIgnored var sidebarListProjectionCache: (key: SidebarListProjectionCacheKey, projection: SidebarListProjection)?
    /// Memoized normalized search fields, keyed by sidebar row id. Populated only
    /// while a sidebar search query is active and replaced by the current row set
    /// on each call, so it stays bounded by the visible sidebar.
    @ObservationIgnored var sidebarSearchFieldsMemo: [UUID: (source: AgentSessionSearchFieldSource, fields: AgentSessionSearchFields)] = [:]
    @ObservationIgnored var lastKnownWorkspaceSnapshot: WorkspaceModel?
    var sidebarRuntimeWorkspaceID: UUID? {
        lastKnownWorkspaceSnapshot?.id
    }

    var draftRuntime: AgentSessionDraftRuntime {
        runtimeSessionStore.drafts
    }

    var tabDraftText: [UUID: String] {
        get { draftRuntime.pendingTabDrafts }
        set { draftRuntime.pendingTabDrafts = newValue }
    }

    var draftRestorationLedger: AgentComposerDraftRestorationLedger {
        get { draftRuntime.ledger }
        set { draftRuntime.ledger = newValue }
    }

    @ObservationIgnored var cancellables = Set<AnyCancellable>()
    var oracleBackgroundRegistry: OracleBackgroundInvocationRegistry {
        OracleBackgroundInvocationRegistry.shared
    }

    let listeners = ListenerRegistry()
    @ObservationIgnored var isAgentModeActive = false
    /// Observation state feeding `AgentNotificationCoordinator` (see `+AttentionNotifications`).
    let notificationAttention = AgentModeNotificationAttentionTracker()
    #if DEBUG
        @ObservationIgnored var test_currentTabIDOverride: UUID?
        @ObservationIgnored var test_activeWorkspaceIDForSessionIndexOverride: UUID?
        @ObservationIgnored var test_suppressesAgentSessionPersistenceOverride: Bool?
        @ObservationIgnored var test_allowsScheduledDerivedTranscriptRefreshWithoutPromptManager = false
        @ObservationIgnored var test_persistentBindingResolutionSnapshotBuildCount = 0
        @ObservationIgnored var test_persistentBindingClaimRowsVisited = 0
        @ObservationIgnored var test_sidebarSessionRowsBuildCount = 0
        @ObservationIgnored var test_sidebarListProjectionBuildCount = 0
        /// Counts rows whose normalized search fields were actually materialized.
        /// Stays at zero while the sidebar search box is empty.
        @ObservationIgnored var test_sidebarSearchFieldsMaterializationCount = 0
        @ObservationIgnored var test_afterDurableChildTabCreation: (@MainActor () async -> Void)?
        @ObservationIgnored var test_afterExplicitTabSessionReady: (@MainActor () async -> Void)?
        @ObservationIgnored var test_afterProvisionalExistingTabBindingInstalled: (@MainActor () async -> Void)?
        @ObservationIgnored var test_afterDurableExplicitTabSessionBinding: (@MainActor () async -> Void)?
        var test_afterMCPControlActivation: (@MainActor (TabSession) async -> Void)? {
            get { mcpRuntime.test_afterMCPControlActivation }
            set { mcpRuntime.test_afterMCPControlActivation = newValue }
        }

        /// Passive: runs synchronously in the real switch listener right after it queues the existing
        /// `handleWorkspaceSwitch` task for `owner`.
        @ObservationIgnored var test_afterWorkspaceSwitchAdoptionQueued: (@MainActor (SessionIndexOwner) -> Void)?
        /// Suspension before the real adoption's destructive slice, for ordered admission tests.
        @ObservationIgnored var test_beforeWorkspaceSwitchAdoption: (@MainActor (SessionIndexOwner) async -> Void)?
        /// Passive: runs synchronously when that queued adoption task finishes, on every exit.
        @ObservationIgnored var test_afterWorkspaceSwitchAdoptionCompleted: (@MainActor (SessionIndexOwner) -> Void)?
        @ObservationIgnored var test_afterPreparingWorkspaceHost: (@MainActor (SessionIndexOwner) async -> Void)?
        @ObservationIgnored var test_workspaceSwitchOversightBridge: AgentSessionLinkRuntimeBridge?
        /// Passive: runs synchronously when `onTabChanged`'s spawned activation task finishes, on every exit.
        @ObservationIgnored var test_afterTabActivationContinuation: (@MainActor (UUID, Int) -> Void)?
        @ObservationIgnored var test_beforeMCPSelectionCommit: (@MainActor () async -> Void)?
        @ObservationIgnored var test_composeTabRemovalTeardownObserver: (@MainActor (UUID) async -> Void)?
        @ObservationIgnored var test_beforeMCPSessionTargetDiscardAuthorityEstablishment: (@MainActor (UUID) async -> Void)?
        @ObservationIgnored var test_afterMCPSessionTargetDiscardRetired: (@MainActor (UUID) async -> Void)?
        @ObservationIgnored var test_afterMCPPersistedSessionResolution: (@MainActor (UUID) async -> Void)?
        var test_terminalPublicationOverride: ((
            AgentRunTerminalCommitRevision,
            AgentRunEpochTransitionKind?,
            TabSession
        ) async -> AgentRunTerminalPublicationResult)? {
            get { runtimeSessionStore.mcp.test_terminalPublicationOverride }
            set { runtimeSessionStore.mcp.test_terminalPublicationOverride = newValue }
        }
    #endif
    @ObservationIgnored weak var preparedSessionRuntimes: (any PreparedAgentSessionRuntimeRegistry)?
    @ObservationIgnored var providerSwitchExactOwnerProbe: (@MainActor (TabSession) -> Bool)?
    let windowCloseState = WindowCloseState()
    static let uiRefreshCoalesceDelayNanos: UInt64 = 75_000_000
    /// The restore service has already loaded and projected all metadata before
    /// it begins yielding preferred rows. Publishing those rows in fixed-size
    /// batches therefore adds no I/O overlap; it only forces the main actor to
    /// rebuild the complete sidebar once per batch. Yield all preferred rows in
    /// one bounded batch (at most one per persisted tab), after the separately
    /// prioritized active-tab result has restored first-paint responsiveness.
    static func sessionSidebarRestoreBatchSize(forPersistedTabCount count: Int) -> Int {
        AgentSessionSidebarRestorePolicy.batchSize(forPersistedTabCount: count)
    }

    nonisolated static let sessionSidebarRestoreRetryLimit = 1
    nonisolated static let transcriptVisibleItemLimit = 50
    private nonisolated static let detachedTranscriptVisibleItemBuffer = 5
    private nonisolated static let detachedTranscriptEvictionChunkSize = 5
    nonisolated static let staleComposerSubmitTargetMessage = AgentSessionComposerSubmitRuntime.staleTargetMessage

    #if DEBUG
        @ObservationIgnored var test_afterRebindOwnershipChecks: (@MainActor () async -> Void)?
        @ObservationIgnored var test_afterRebindWorktreeRelease: (@MainActor () async -> Void)?
        @ObservationIgnored var test_beforeRestorationHydrationAdmission: (@MainActor () async -> Void)?
        @ObservationIgnored var test_beforePersistedHydrationExecution: (@MainActor () async -> Void)?
        @ObservationIgnored var test_restorationHydrationTaskDidFinish: (@MainActor () -> Void)?
        var test_afterMCPControlRegistration: (@MainActor (UUID) async -> Void)? {
            get { mcpRuntime.test_afterMCPControlRegistration }
            set { mcpRuntime.test_afterMCPControlRegistration = newValue }
        }

        var test_afterMCPControlSetupAwait: (@MainActor (TabSession) async -> Void)? {
            get { mcpRuntime.test_afterMCPControlSetupAwait }
            set { mcpRuntime.test_afterMCPControlSetupAwait = newValue }
        }

        /// Holds lane creation after provenance is installed and before configuration.
        @ObservationIgnored var test_afterOversightLaneProvision: (@MainActor (UUID) async -> Void)?
        /// Runs after Handoff's async payload/tab work and before the captured source worktree
        /// bindings are revalidated and installed on the destination.
        @ObservationIgnored var test_beforeHandoffDestinationWorktreeInstall: (@MainActor () async -> Void)?
        @ObservationIgnored var test_afterFreshForegroundSessionCreation: (@MainActor (AgentSessionCreationHandle) async -> Void)?
        var test_afterConfiguredCreationAcknowledgement: (@MainActor @Sendable (AgentSessionCreationHandle) async -> Void)? {
            get { runtimeSessionStore.persistence.test_afterConfiguredCreationAcknowledgement }
            set { runtimeSessionStore.persistence.test_afterConfiguredCreationAcknowledgement = newValue }
        }

        @ObservationIgnored var test_persistHandoffCarrier: (@MainActor (AgentSessionCreationHandle) async -> Bool)?
        @ObservationIgnored var test_afterHandoffDestinationCreation: (@MainActor (TabSession) async -> Void)?
        @ObservationIgnored var test_afterHandoffChatClone: (@MainActor (TabSession) async -> Void)?
        @ObservationIgnored var test_updateBindingsCallCount: Int = 0
        @ObservationIgnored var test_syncComposerCallCount: Int = 0
        @ObservationIgnored var test_stagedSlashCommandPropsCallCount: Int = 0
        @ObservationIgnored var test_syncRuntimeMetricsCallCount: Int = 0
        @ObservationIgnored var test_syncRunInteractionCallCount: Int = 0
        @ObservationIgnored var test_statusPillsSnapshotBuildCount: Int = 0
        var test_workspaceManager: WorkspaceManagerViewModel? {
            workspaceManager
        }

        var test_dataService: AgentSessionDataService {
            dataService
        }

        @ObservationIgnored var test_beforeSessionPersistenceDrainWait: (@MainActor () -> Void)?
    #endif

    // MARK: - Initialization

    @ObservationIgnored weak var oracleViewModel: OracleViewModel?
    @ObservationIgnored var repromptService: AgentRepromptService?
    let repromptUIStore = AgentRepromptUIStore()
    /// Unsaved tabs without a workspace keep activation only for this window.
    @ObservationIgnored var unscopedRepromptEnabled = false
    @ObservationIgnored var repromptDispatchTexts: [UUID: String] = [:]
    @ObservationIgnored var repromptDispatchOriginals: [UUID: String] = [:]
    /// Monotonic uptime of the most recent `syncRuntimeMetricsUIState()` push, used to
    /// throttle 40Hz token-estimate UI churn during active streaming.
    @ObservationIgnored var lastStreamingRuntimeMetricsSyncUptime: TimeInterval = 0
    /// One preparation per composer tab, so a rewrite outlives a switch to another session.
    @ObservationIgnored var repromptOperations: [UUID: AgentRepromptOperation] = [:]
    /// The preparation owned by the visible composer.
    var repromptOperation: AgentRepromptOperation? {
        currentTabID.flatMap { repromptOperations[$0] }
    }

    @ObservationIgnored var repromptSpeculations: [UUID: RepromptSpeculation] = [:]
    @ObservationIgnored var repromptAudits: [UUID: AgentAutomationTurnAudit.Reprompt] = [:]
    @ObservationIgnored var repromptAvailability: ((AIModel) -> Bool)?
    @ObservationIgnored var repromptDefaultModel: (provider: AgentProviderKind?, model: AIModel)?

    private func makeClaudeCoordinatorHostCapabilities() -> ClaudeAgentModeCoordinator.HostCapabilities {
        _ = persistenceRuntime
        _ = mcpRuntime
        return runtimeHost.makeClaudeCapabilities(
            links: linkExecutionRuntime,
            inputEnvironmentForSession: { [source = runtimeInputEnvironmentSource] _ in source() },
            sessionTitle: { [weak manager = workspaceManager] session in
                AgentSessionRestoreSupport.normalizedSessionTitle(manager?.composeTabName(with: session.tabID))
            }
        )
    }

    init(
        windowID: Int,
        runtimeHost: AgentSessionRuntimeHost,
        promptManager: PromptViewModel,
        workspaceManager: WorkspaceManagerViewModel,
        mcpServer: MCPServerViewModel,
        attachmentPersistenceIsSuppressed: @escaping () -> Bool,
        oracleViewModel: OracleViewModel? = nil,
        applyEditsApprovalStore: ApplyEditsApprovalStore = .shared,
        clearConsumedAttachmentsAfterProviderConsumption: Bool = true,
        skillCatalog: AgentSkillCatalog? = nil,
        modelRouterSettingsStore: GlobalSettingsStore = .shared,
        modelRouterRuntime: AgentTaskRouterRuntime? = nil,
        usesProductionAgentDefaultsAndModelPolling: Bool = true,
        catalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink = NoopAgentSessionLinkCatalogEventSink(),
        restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder(),
        canonicalWorkspaceHostPreparation: CanonicalWorkspaceHostPreparation? = nil
    ) {
        self.windowID = windowID
        workspaceHostBinding = WorkspaceHostBinding(runtimeHost)
        self.canonicalWorkspaceHostPreparation = canonicalWorkspaceHostPreparation
        self.promptManager = promptManager
        workspaceFileContextStore = promptManager.workspaceFileContextStore
        self.workspaceManager = workspaceManager
        self.mcpServer = mcpServer
        self.attachmentPersistenceIsSuppressed = attachmentPersistenceIsSuppressed
        self.oracleViewModel = oracleViewModel
        self.applyEditsApprovalStore = applyEditsApprovalStore
        self.modelRouterSettingsStore = modelRouterSettingsStore
        self.modelRouterRuntime = modelRouterRuntime
        self.catalogDiagnosticsSink = catalogDiagnosticsSink
        self.restorePerfRecorder = restorePerfRecorder
        self.perfRecorder = perfRecorder
        self.skillCatalog = skillCatalog ?? AgentSkillCatalog()
        let codexWorkspacePathProvider = { [weak workspaceManager] in
            workspaceManager?.activeWorkspace?.repoPaths.first
        }
        workspacePathProvider = codexWorkspacePathProvider
        openCodeModelParameterStreamProvider = { workspacePath, modelRaw in
            await OpenCodeACPModelPollingService.shared.subscribeModelParameters(
                workspacePath: workspacePath,
                modelRaw: modelRaw
            )
        }
        attachmentWorkspaceDirectoryProvider = { [weak workspaceManager] in
            guard let workspaceManager, workspaceManager.activeWorkspace != nil else {
                return nil
            }
            return FileManager.default.temporaryDirectory
        }
        connectionPolicyInstaller = AgentSessionRuntimeHost.defaultConnectionPolicyInstaller
        mcpServerEnabler = { [weak mcpServer] in
            guard let mcpServer else { return false }
            return await mcpServer.ensureServerReadyForAgentBootstrap()
        }
        providerConversationCleanupRegistry = ProviderConversationCleanupRegistry()
        shouldManageCodexTooling = true
        self.usesProductionAgentDefaultsAndModelPolling = usesProductionAgentDefaultsAndModelPolling
        self.clearConsumedAttachmentsAfterProviderConsumption = clearConsumedAttachmentsAfterProviderConsumption
        installAdministrationComposition(runtimeSessionStore.administration)
        installWorktreeComposition(runtimeSessionStore.worktrees)
        #if DEBUG
            if canonicalWorkspaceHostPreparation != nil {
                installBootstrapPlaceholderLinkExecution()
            } else {
                installLegacyLinkExecution()
                configureCodexRuntime(codexCoordinator)
                claudeCoordinator.installHostCapabilities(
                    makeClaudeCoordinatorHostCapabilities(),
                    providerBindingService: providerBindingService
                )
            }
        #else
            installBootstrapPlaceholderLinkExecution()
        #endif
        observeCodexComputerUseSetting()
        mcpServer.registerAgentWorktreeBindingsProvider { [weak self] sessionID, tabID in
            guard let self else { return .unavailable }
            return mcpWorktreeBindingState(sessionID: sessionID, tabID: tabID)
        }
        mcpServer.registerAgentWorktreeBindingsResolver { [weak self] sessionID, tabID in
            guard let self else { return .unavailable }
            return await resolveWorktreeBindingStateEnsuringOwnership(sessionID: sessionID, tabID: tabID)
        }

        refreshAvailableAgents()

        // Restore last-used agent and model so new sessions default to the user's previous choice.
        if usesProductionAgentDefaultsAndModelPolling {
            restoreLastUsedAgentSelectionIfNeeded()
        }

        setupObservers()
        observeSessionWriters()
        observeRepromptModelCatalog()
        modelRouterRuntime?.readinessChanges
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.handleModelRouterRuntimeChanged() }
            .store(in: &cancellables)
        let routerSettingsObservation = modelRouterSettingsStore.observeChanges { [weak self] _ in
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, !hasPreparedForWindowClose, !hasDetachedClosingPresentation else { return }
                syncAllActiveUIState()
            }
        }
        AnyCancellable { routerSettingsObservation.cancel() }.store(in: &cancellables)
        updateDynamicModelPolling(startCursorPolling: false)
        syncAllActiveUIState()
        scheduleInitialSkillCatalogRefresh()
        sessionIndexStore.delegate = self
        workspaceSwitchProvider.delegate = self
        #if DEBUG
            if canonicalWorkspaceHostPreparation == nil {
                _ = runService
            }
        #endif
    }

    private func observeSessionWriters() {
        let observation = runtimeSessionStore.store.observeWriterRunStateChanges { [weak self] ids in
            guard let self else { return }
            sidebarWriters.refresh(ids, in: self)
            refreshAgentSessionLinkSubagentWriters(ids)
        }
        AnyCancellable { observation.cancel() }.store(in: &cancellables)
    }

    #if DEBUG
        init(
            testWindowID: Int = 1,
            testWorkspacePath: String? = nil,
            testWorkspaceDirectory: URL? = nil,
            attachmentPersistenceIsSuppressed: @escaping () -> Bool = { false },
            applyEditsApprovalStore: ApplyEditsApprovalStore = .shared,
            clearConsumedAttachmentsAfterProviderConsumption: Bool = true,
            shouldManageCodexTooling: Bool = false,
            skillCatalog: AgentSkillCatalog? = nil,
            codexControllerFactory: @escaping CodexControllerFactory,
            codexControllerFactoryWithComputerUse: CodexControllerFactoryWithComputerUse? = nil,
            claudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory? = nil,
            headlessProviderFactory: @escaping HeadlessProviderFactory = { agent, modelString in
                AgentRunProviderComposition.makeHeadlessProvider(agent: agent, modelString: modelString)
            },
            acpProviderFactory: @escaping ACPProviderFactory = { agent, modelString in
                try await ACPAgentProviderFactory.makeProvider(for: agent, modelString: modelString)
            },
            acpControllerFactory: @escaping ACPControllerFactory = { provider, runRequest in
                try ACPAgentSessionController(provider: provider, runRequest: runRequest)
            },
            connectionPolicyInstaller: @escaping ConnectionPolicyInstaller = AgentSessionRuntimeHost.defaultConnectionPolicyInstaller,
            mcpRunRoutingCleaner: @escaping MCPRunRoutingCleaner = { cleanup, windowID, reason in
                await AgentSessionRuntimeHost.cleanRunRouting(
                    cleanup,
                    routeID: windowID,
                    reason: reason
                )
            },
            mcpRunToolCanceller: MCPRunToolCanceller? = nil,
            providerConversationCleanupRegistry: ProviderConversationCleanupRegistry = ProviderConversationCleanupRegistry(),
            mcpServerEnabler: @escaping MCPServerEnabler = { true },
            testMCPServer: MCPServerViewModel? = nil,
            testWorkspaceFileContextStore: WorkspaceFileContextStore? = nil,
            testPromptManager: PromptViewModel? = nil,
            testWorkspaceManager: WorkspaceManagerViewModel? = nil,
            testOracleViewModel: OracleViewModel? = nil,
            testCodexActiveToolQuery: CodexActiveToolQuery? = nil,
            testCodexManagedAuthRecovery: (any CodexManagedAuthRecovering)? = nil,
            testCodexHookApprovalSettingsProvider: (any CodexHookApprovalSettingsProviding)? = nil,
            testCodexComputerUseRuntimeUnavailableMessage: @escaping () -> String? = { nil },
            testCodexComputerUseRuntimePreflight: (() async -> String?)? = nil,
            testCodexComputerUseCompanionReady: @escaping () -> Bool = { CodexNativeSessionController.computerUseClientPath() != nil },
            testCodexComputerUseReservedEntryExists: @escaping () -> Bool = { CodexNativeSessionController.hasReservedComputerUseEntry(MCPIntegrationHelper.codexMCPServerEntries()) },
            testCodexCapabilitiesForLaunch: @escaping (_ isMCPRelated: Bool) -> CodexCapabilitySettings = { _ in .disabled },
            testCodexActiveAgentRunWaitQuery: CodexAgentRunWaitQuery? = nil,
            testCodexActiveAgentRunWaitDrain: CodexAgentRunWaitDrain? = nil,
            testCodexLeaseRoutingTimeoutMs: Int? = nil,
            testCodexRouteOwnerValidator: @escaping CodexAgentModeCoordinator.CodexRouteOwnerValidator = { _, _, _, _ in true },
            testCodexIdleShutdownDelayNanos: UInt64? = nil,
            testCodexStallWatchdogPollIntervalNanos: UInt64? = nil,
            testCodexStallWatchdogProbeThreshold: TimeInterval? = nil,
            testCodexStallWatchdogRecoveryThreshold: TimeInterval? = nil,
            testCodexStallWatchdogInactivityThreshold: TimeInterval? = nil,
            testCodexTransportClosedRecoveryGraceInterval: TimeInterval? = nil,
            testUsesProductionAgentDefaultsAndModelPolling: Bool = false,
            testOpenCodeModelParameterStreamProvider: ((String?, String) async -> AsyncStream<OpenCodeACPModelParameterSnapshot>)? = nil,
            testModelRouterSettingsStore: GlobalSettingsStore = .shared,
            testCatalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink = NoopAgentSessionLinkCatalogEventSink(),
            testRestorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
            testPerfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
        ) {
            windowID = testWindowID
            promptManager = testPromptManager
            workspaceFileContextStore = testWorkspaceFileContextStore
            workspaceManager = testWorkspaceManager
            oracleViewModel = testOracleViewModel
            mcpServer = testMCPServer
            self.attachmentPersistenceIsSuppressed = attachmentPersistenceIsSuppressed
            modelRouterSettingsStore = testModelRouterSettingsStore
            self.applyEditsApprovalStore = applyEditsApprovalStore
            catalogDiagnosticsSink = testCatalogDiagnosticsSink
            restorePerfRecorder = testRestorePerfRecorder
            perfRecorder = testPerfRecorder
            self.skillCatalog = skillCatalog ?? AgentSkillCatalog()
            attachmentWorkspaceDirectoryProvider = {
                if let testWorkspaceDirectory {
                    return testWorkspaceDirectory
                }
                return FileManager.default.temporaryDirectory
            }
            let codexWorkspacePathProvider = { testWorkspacePath }
            let (sessionWorkspacePathProvider, codexRuntimeWorkspacePathsProvider) =
                AgentSessionRuntimeHost.makeSessionWorkspaceProviders(fallbackWorkspacePath: codexWorkspacePathProvider)
            workspacePathProvider = codexWorkspacePathProvider
            openCodeModelParameterStreamProvider = testOpenCodeModelParameterStreamProvider ?? { workspacePath, modelRaw in
                await OpenCodeACPModelPollingService.shared.subscribeModelParameters(
                    workspacePath: workspacePath,
                    modelRaw: modelRaw
                )
            }
            let codexControllerFactory: CodexAgentModeCoordinator.CodexControllerFactory = codexControllerFactoryWithComputerUse
                ?? { runID, tabID, windowID, workspacePaths, permissionProfile, taskLabelKind, _, _, _ in
                    codexControllerFactory(runID, tabID, windowID, workspacePaths, permissionProfile, taskLabelKind)
                }
            self.connectionPolicyInstaller = connectionPolicyInstaller
            self.mcpServerEnabler = mcpServerEnabler
            self.providerConversationCleanupRegistry = providerConversationCleanupRegistry
            self.shouldManageCodexTooling = shouldManageCodexTooling
            usesProductionAgentDefaultsAndModelPolling = testUsesProductionAgentDefaultsAndModelPolling
            let legacyWatchdogThreshold = testCodexStallWatchdogInactivityThreshold
            let testWatchdogProbeThreshold = testCodexStallWatchdogProbeThreshold ?? legacyWatchdogThreshold ?? 0
            let testWatchdogRecoveryThreshold: TimeInterval = if let explicitRecoveryThreshold = testCodexStallWatchdogRecoveryThreshold {
                explicitRecoveryThreshold
            } else if testCodexStallWatchdogProbeThreshold == nil, let legacyWatchdogThreshold {
                legacyWatchdogThreshold * 2
            } else {
                max(testWatchdogProbeThreshold, legacyWatchdogThreshold ?? 0)
            }
            let codexCoordinator = CodexAgentModeCoordinator(
                windowID: testWindowID,
                runtimeWorkspacePathsProvider: codexRuntimeWorkspacePathsProvider,
                codexControllerFactory: codexControllerFactory,
                connectionPolicyInstaller: connectionPolicyInstaller,
                routeOwnerValidator: testCodexRouteOwnerValidator,
                shouldManageCodexTooling: shouldManageCodexTooling,
                codexCapabilitiesForLaunch: testCodexCapabilitiesForLaunch,
                computerUseRuntimeUnavailableMessage: testCodexComputerUseRuntimeUnavailableMessage,
                computerUseRuntimePreflight: testCodexComputerUseRuntimePreflight,
                computerUseCompanionReady: testCodexComputerUseCompanionReady,
                computerUseReservedEntryExists: testCodexComputerUseReservedEntryExists,
                authRecovery: testCodexManagedAuthRecovery ?? CodexManagedAuthRecoveryService.shared,
                codexHookApprovalSettings: testCodexHookApprovalSettingsProvider ?? GlobalSettingsStore.shared,
                activeToolQuery: testCodexActiveToolQuery
                    ?? { [tools = testMCPServer?.toolExecutionRuntime] runID in
                        tools?.hasActiveToolExecutions(runID: runID) ?? false
                    },
                activeAgentRunWaitQuery: testCodexActiveAgentRunWaitQuery
                    ?? { [tools = testMCPServer?.toolExecutionRuntime] runID in
                        tools?.hasActiveChildAgentRunWaits(runID: runID) ?? false
                    },
                leaseRoutingTimeoutMs: testCodexLeaseRoutingTimeoutMs ?? 10000,
                idleShutdownDelayNanos: testCodexIdleShutdownDelayNanos ?? 300_000_000_000,
                stallWatchdogPollIntervalNanos: testCodexStallWatchdogPollIntervalNanos ?? 5_000_000_000,
                stallWatchdogProbeThreshold: testWatchdogProbeThreshold,
                stallWatchdogRecoveryThreshold: testWatchdogRecoveryThreshold,
                transportClosedRecoveryGraceInterval: testCodexTransportClosedRecoveryGraceInterval ?? 1.5,
                catalogDiagnosticsSink: testCatalogDiagnosticsSink,
                perfRecorder: testPerfRecorder,
                initialLastUsedReasoningEffort: CodexAgentToolPreferences.lastUsedReasoningEffort(),
                initialLastUsedReasoningEffortsByModelSlug: CodexAgentToolPreferences.lastUsedReasoningEffortsByModelSlug()
            )
            let claudeCoordinator = ClaudeAgentModeCoordinator(
                windowID: testWindowID,
                workspacePathProvider: sessionWorkspacePathProvider,
                claudeControllerFactory: claudeControllerFactory,
                mcpRunActivity: { [tools = testMCPServer?.toolExecutionRuntime] runID in
                    tools?.runActivity(runID: runID) ?? .init(endedCount: 0, hasActiveTools: false)
                },
                hasActiveChildAgentRunWaits: { [tools = testMCPServer?.toolExecutionRuntime] runID in
                    tools?.hasActiveChildAgentRunWaits(runID: runID) ?? false
                },
                autoEffortConfigurationProvider: { [testModelRouterSettingsStore] in testModelRouterSettingsStore.autoEffortConfiguration() }
            )
            let testRuntimeHost = AgentSessionRuntimeHost(
                route: testMCPServer?.routeResources ?? MCPHostRouteResources(identity: .legacyWindow(testWindowID), coordinator: nil),
                codexCoordinator: codexCoordinator, claudeCoordinator: claudeCoordinator,
                providerResources: .init(headless: headlessProviderFactory, acp: acpProviderFactory, controller: acpControllerFactory),
                runRoutingCleaner: mcpRunRoutingCleaner,
                runToolCanceller: mcpRunToolCanceller ?? { [tools = testMCPServer?.toolExecutionRuntime] runID, reason in
                    tools?.cancelActiveToolsForRun(runID: runID, reason: reason) ?? 0
                },
                activeAgentRunWaitDrain: testCodexActiveAgentRunWaitDrain
            )
            workspaceHostBinding = WorkspaceHostBinding(testRuntimeHost)
            self.clearConsumedAttachmentsAfterProviderConsumption = clearConsumedAttachmentsAfterProviderConsumption
            observeSessionWriters()
            observeRepromptModelCatalog()
            installAdministrationComposition(runtimeSessionStore.administration)
            installWorktreeComposition(runtimeSessionStore.worktrees)
            installLegacyLinkExecution()
            configureCodexRuntime(codexCoordinator)
            observeCodexComputerUseSetting()
            claudeCoordinator.installHostCapabilities(
                makeClaudeCoordinatorHostCapabilities(),
                providerBindingService: providerBindingService
            )
            testMCPServer?.registerAgentWorktreeBindingsProvider { [weak self] sessionID, tabID in
                guard let self else { return .unavailable }
                return mcpWorktreeBindingState(sessionID: sessionID, tabID: tabID)
            }
            testMCPServer?.registerAgentWorktreeBindingsResolver { [weak self] sessionID, tabID in
                guard let self else { return .unavailable }
                return await resolveWorktreeBindingStateEnsuringOwnership(sessionID: sessionID, tabID: tabID)
            }
            refreshAvailableAgents()
            if usesProductionAgentDefaultsAndModelPolling {
                restoreLastUsedAgentSelectionIfNeeded()
                updateDynamicModelPolling(startCursorPolling: false)
            }
            syncAllActiveUIState()
            scheduleInitialSkillCatalogRefresh()
            sessionIndexStore.delegate = self
            workspaceSwitchProvider.delegate = self
            _ = runService
        }
    #endif

    deinit {
        // `prepareForWindowClose()` is the primary cleanup path, called from
        // `WindowState` during window close. It removes listener tokens, drains
        // tool tracking, and stops coordinators on the MainActor.
        //
        // `deinit` is nonisolated and cannot safely hop to @MainActor to remove
        // listeners or stop coordinators — see `WindowState.deinit` for the same
        // constraint. A fire-and-forget `Task { @MainActor in ... }` here would
        // be non-deterministic (may not run during app termination) and is the
        // only view model in this codebase doing it. Listener/token cleanup
        // relies on `prepareForWindowClose()` having been called, matching the
        // convention used by `ContextBuilderAgentViewModel` (no deinit) and
        // `WindowState` (deinit skips MainActor work).
        cancellables.removeAll()
        uiRefreshTask?.cancel()
        codexModelsSubscriptionTask?.cancel()
        openCodeModelsSubscriptionTask?.cancel()
        cursorModelsSubscriptionTask?.cancel()
        skillCatalogDeltaObservationTask?.cancel()
        skillCatalogRefreshDebounceTask?.cancel()
        sessionListCacheTask?.cancel()
        sessionListCacheGeneration &+= 1
    }

    var linkExecutionRuntime: AgentSessionLinkExecutionRuntime {
        guard let runtime = runtimeSessionStore.linkExecution else {
            preconditionFailure("Link execution must be installed by host composition before presentation.")
        }
        return runtime
    }

    // MARK: - Transcript restoration presentation (§4.1)

    let transcriptRestoration = AgentTranscriptRestorationStore()

    /// The presentation scope whose committed projection `activeTranscriptPresentation` currently
    /// holds; attached at each publish boundary, never re-derived from the selected session (§4.1).
    @ObservationIgnored var activeTranscriptPresentationScope: AgentSessionPresentationScope?

    /// The workspace switch operation currently in flight, as last emitted by the manager.
    @ObservationIgnored var activeSwitchOperationID: UUID?

    @ObservationIgnored var emittedActiveWorkspace: ActiveWorkspaceEmission?

    /// The existing activation task spawned by `onTabChanged` that has not finished (observation only).
    @ObservationIgnored var liveActivationContinuation: (tabID: UUID, generation: Int)?

    /// Owner minted by the real switch listener whose existing adoption task has not finished.
    @ObservationIgnored var queuedWorkspaceSwitchOwner: SessionIndexOwner?

    let workspaceAdoptionState = WorkspaceAdoptionState()

    static let performingWorkspaceAdoptionFor = BoxedTaskLocal<ObjectIdentifier?>(nil)
    static let workspaceActivationLog = Logger(subsystem: "com.repoprompt.agents", category: "WorkspaceActivation")
    static let workspaceActivationFailureMessage = "Agent Mode could not start for this workspace. Retry to load Agent Mode."
}
