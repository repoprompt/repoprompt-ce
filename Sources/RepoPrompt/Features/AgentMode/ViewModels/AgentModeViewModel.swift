import Combine
import Foundation
import MCP
import OSLog
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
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

struct AgentSessionSelectionCapabilities: Equatable {
    let allowedAgentRawValues: [String]
    let allowedModelRawValues: [String]
    let allowedReasoningEffortRawValues: [String]
    let resolvedModelRaw: String
    let resolvedReasoningEffortRaw: String?
    let isMutable: Bool
    let agentUnavailableReason: String?
    let selectionUnavailableReason: String?
}

struct AgentSessionResolvedConfiguration: Equatable {
    let agentRaw: String
    let modelRaw: String
    let reasoningEffortRaw: String?
}

// MARK: - Agent Mode View Model

/// View model for Agent mode - manages per-tab agent chat sessions with long-running agent interactions
@MainActor
final class AgentModeViewModel: ObservableObject, CodexManagedSessionShutdownParticipant {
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

    private static let slashSkillSuggestionLimit = 6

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
    typealias CodexActiveToolQuery = (_ runID: UUID) -> Bool
    typealias CodexAgentRunWaitQuery = (_ runID: UUID) -> Bool
    typealias CodexAgentRunWaitDrain = AgentSessionRuntimeHost.CodexAgentRunWaitDrain

    // MARK: - Published Session Proxies

    @Published private(set) var activeTranscriptPresentation: AgentTranscriptPresentationSnapshot = .empty {
        didSet {
            // Hydration/performance can change without a revision, including during batched sync.
            if let tabID = activeTranscriptPresentation.tabID {
                sessions[tabID]?.quietTranscriptDisplayCache = nil
            }
            guard !isActiveUISyncSuppressed else { return }
            syncTranscriptUIState()
        }
    }

    @Published private(set) var activeTranscriptFollowBindingState: ActiveTranscriptFollowBindingState = .init() {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncTranscriptUIState()
        }
    }

    @Published private(set) var activeSessionLoadInProgressTabID: UUID? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncTranscriptUIState()
        }
    }

    @Published private(set) var activeBashLiveExecutionByItemID: [UUID: BashLiveExecutionState] = [:] {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncTranscriptUIState()
        }
    }

    func syncTranscriptUIState() {
        if prepareQuietTranscriptDisplay() { ui.transcript.update(makeTranscriptUISnapshot()) }
        // The same publication point reports the initial selected restoration to the sidebar join and
        // propagates owner-pending transitions to the sidebar projection (§5.3/§5.5).
        synchronizeSidebarRestoreSelectedSide()
        let isOwnerPending = isSidebarOwnerPending
        if isOwnerPending != lastPublishedSidebarOwnerPending {
            lastPublishedSidebarOwnerPending = isOwnerPending
            syncSidebarUIState(refresh: true, reason: .restoreProjection)
        }
    }

    private(set) var sessionActivationGeneration: Int = 0
    private(set) var workspaceSwitchInFlight = false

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
    var runState: AgentSessionRunState = .idle {
        didSet {
            guard runState != oldValue else { return }
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
            syncSidebarUIState(refresh: true, reason: .runState)
        }
    }

    var runningStatusText: String? {
        didSet {
            guard runningStatusText != oldValue else { return }
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    var activeAgentRunStartedAt: Date? {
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
    var waitingPrompt: String? {
        didSet {
            guard waitingPrompt != oldValue else { return }
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    /// Pending structured ask_user interaction from the agent
    var pendingAskUser: AgentAskUserPendingState? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    var pendingApproval: AgentApprovalRequest? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    var pendingPermissionsRequest: AgentPermissionsRequest? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    var pendingMCPElicitationRequest: AgentMCPElicitationRequest? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    var pendingApplyEditsReview: PendingApplyEditsReview? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    var pendingWorktreeMergeReview: PendingWorktreeMergeReview? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    var autoEditEnabled: Bool = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()
    private(set) var activePermissionChromeState: ActivePermissionChromeState = .userConfigured
    var activeProviderControlsBinding: AgentProviderControlsBinding?
    var autoEditPermissionGuidance: AutoEditPermissionGuidance?

    /// Context usage for the active tab
    var contextUsage: AgentContextUsage? {
        didSet {
            guard contextUsage != oldValue else { return }
            guard !isActiveUISyncSuppressed else { return }
            syncRuntimeMetricsUIState()
        }
    }

    var contextUsageSnapshot: ContextUsageSnapshot?
    @Published var pendingFileAttachments: [AgentFileAttachment] = []
    @Published var pendingTaggedFileAttachments: [AgentTaggedFileAttachment] = []
    @Published var draftRestorationEvent: DraftRestorationEvent? = nil
    @Published private(set) var codexDynamicModels: [CodexAppServerClient.RemoteModel] = []
    /// Pre-computed collapsed Codex model options. Rebuilt whenever `codexDynamicModels`
    /// changes so the expensive collapse/regex work never runs on the SwiftUI render path.
    private(set) var cachedCollapsedCodexOptions: [AgentModelOption] = []
    @Published private(set) var acpDynamicModelRevision: Int = 0
    @Published private(set) var availableAgents: [AgentProviderKind] = AgentModelCatalog.selectableAgents(availability: .none)

    /// Selected workflow for the active tab
    var selectedWorkflow: AgentWorkflowDefinition?

    /// When true, the first message in a new chat will ask the agent to interview
    /// the user with 2–3 clarifying questions before starting work.
    var interviewFirst: Bool = false {
        didSet {
            guard interviewFirst != oldValue else { return }
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
    }

    private static let lastUsedAgentKey = "agentMode.lastUsedAgent"
    private static let lastUsedModelsByAgentKey = "agentMode.lastUsedModelsByAgent"

    @Published var providerSwitchPreview: ProviderSwitchPreview?
    var providerSwitchMutation: AgentSessionHandoffRuntime.ProviderSwitchMutation? {
        runtimeSessionStore.handoff.providerSwitchMutation
    }

    @Published var providerSwitchBackgroundOutcome: ProviderSwitchBackgroundOutcome?
    #if DEBUG
        var test_providerSwitchRetirement: (@MainActor (TabSession) async -> Void)?
        var test_providerSwitchSkillCatalog: AgentSkillCatalog {
            skillCatalog
        }

        var test_providerSwitchIdleProbe: (@MainActor (TabSession) async throws -> Void)?
        var test_providerSwitchDeadlineGates: [ProviderSwitchDeadline: @Sendable () async -> Void] = [:]
        var test_providerSwitchGeneration: (@MainActor (TabSession, UUID, String) async -> Void)?
        var test_providerSwitchGenerationStart: (@MainActor (TabSession, String, AgentRunStartOutcomeRecorder) async -> Void)?
        var test_providerSwitchGenerationRebuildDidFinish: (@MainActor () -> Void)?
        var test_providerSwitchBeforeSave: (@MainActor (TabSession) -> Void)?
        var test_providerSwitchStart: (@MainActor (TabSession, String, String) async -> Void)?
        var test_beforeProviderSwitchScheduledAdmission: (@MainActor (TabSession) async -> Void)?
        var test_afterExplicitTaggedFilePreparation: (@MainActor (TabSession) async -> Void)?
        var test_beforeProviderSwitchPreviewRefresh: (@MainActor (TabSession) async -> Void)?
        var test_providerSwitchForceStop: (@MainActor (TabSession) async -> Void)?
        var test_providerSwitchStopDeadlineSeconds: TimeInterval = AgentRunStopState.managedStopDeadlineSeconds
    #endif

    /// Selected agent kind
    @Published var selectedAgent: AgentProviderKind = .claudeCode {
        didSet {
            guard selectedAgent != oldValue, !isRestoringState else { return }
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
    @Published var selectedModelRaw: String = AgentModel.defaultModel.rawValue {
        didSet {
            guard selectedModelRaw != oldValue, !isRestoringState else { return }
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

    @Published var selectedReasoningEffortRaw: String? = nil {
        didSet {
            guard selectedReasoningEffortRaw != oldValue, !isRestoringState else { return }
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

    private func canSelectModel(_ rawModel: String, for session: TabSession) -> Bool {
        session.pendingHandoff.providerSwitchDelivery == nil || rawModel == session.selectedModelRaw
    }

    private func canSelectAgent(_ candidate: AgentProviderKind, for session: TabSession) -> Bool {
        session.permitsMCPProviderSelection(candidate)
    }

    // MARK: - Session Management

    typealias SessionIndexOwner = AgentWorkspaceSessionIndexStore.SessionIndexOwner

    private struct SessionIndexRefreshToken: Equatable {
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

    private(set) var runtimeHost: AgentSessionRuntimeHost
    /// Only installed by composition with a fully registered independent executable route.
    typealias CanonicalWorkspaceHostPreparation = @MainActor (
        WorkspaceModel, SessionIndexOwner, AgentWorkspaceSessionIndexStore
    ) async throws -> AgentSessionRuntimeHost
    var canonicalWorkspaceHostPreparation: CanonicalWorkspaceHostPreparation?

    var runtimeSessionStore: AgentSessionRuntimeStore.Scope {
        runtimeHost.scope
    }

    private var runPresentationAttachments: [ObjectIdentifier: AgentSessionPresentationRuntime.Attachment] = [:]
    private(set) var sessions: [UUID: TabSession] {
        get { runtimeSessionStore.sessions }
        set {
            let previous = runtimeSessionStore.sessions
            // Preserve @Published's will-change ordering without a second stored dictionary.
            objectWillChange.send()
            runtimeSessionStore.replaceSessions(newValue)
            for tabID in previous.keys where newValue[tabID] == nil {
                ui.transcript.clearDisclosureChoices(for: tabID)
            }
            synchronizeRunPresentationAttachments(previous: previous)
            rebuildAgentSessionLinkSubagentCensus(reconcileLiveObservers: true)
            syncSidebarUIState(refresh: true, reason: .sessionList)
            // One eager revocation hook covering every live-session removal path (tab close, stash,
            // delete, MCP control teardown) instead of five separate call sites that could drift.
            notifyAgentSessionLinkBindingsChanged(previous: previous)
            syncAttentionNotificationObservers()
        }
    }

    /// Passive board census, rebuilt once when a source changes rather than once per target.
    var agentSessionLinkSubagentCensus = AgentSessionLinkSubagentCensus(persisted: [], index: [], live: [])
    var agentSessionLinkCensusWorkspaceID: UUID?
    var agentSessionLinkPersistedSubagentMeta: [AgentSessionMeta] = []
    var agentSessionLinkPersistedSubagentWorkspaceID: UUID?
    var agentSessionLinkSubagentRefreshGeneration: UInt64 = 0
    var agentSessionLinkChildRunSubscriptions: [UUID: AnyCancellable] = [:]

    /// Cache-first durable child metadata for the lane-board census: the in-memory metadata index, or
    /// one index-file read on a cold cache. Never backfills or reconciles; `nil` means unavailable.
    /// Replaceable in tests.
    var agentSessionLinkPersistedSubagentMetaLoader: @MainActor (WorkspaceModel) async -> [AgentSessionMeta]? = { workspace in
        guard let result = try? await AgentSessionDataService.shared.fastMetadataRecordsIfAvailable(for: workspace)
        else { return nil }
        return result.records.map { $0.agentSessionMeta() }
    }

    let agentSessionLinkSubagentCensusChanged = PassthroughSubject<Set<UUID>, Never>()

    private var provisionalParentSessionIDBySessionID: [UUID: UUID] = [:]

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
    @Published var sessionSidebarSearchText: String = "" {
        didSet {
            guard sessionSidebarSearchText != oldValue else { return }
            guard sessionSidebarVisibleSessionCount != Self.sessionSidebarPageSize else {
                syncSidebarUIState()
                return
            }
            sessionSidebarVisibleSessionCount = Self.sessionSidebarPageSize
        }
    }

    @Published var sessionSidebarVisibleSessionCount: Int = AgentModeViewModel.sessionSidebarPageSize {
        didSet {
            guard sessionSidebarVisibleSessionCount != oldValue else { return }
            syncSidebarUIState()
        }
    }

    @Published var sessionSidebarArchivedVisibleSessionCount: Int = AgentModeViewModel.sessionSidebarArchivedPageSize {
        didSet {
            guard sessionSidebarArchivedVisibleSessionCount != oldValue else { return }
            syncSidebarUIState()
        }
    }

    /// Set of tab IDs with active agent runs
    @Published private(set) var tabsWithActiveAgentRun: Set<UUID> = [] {
        didSet {
            syncSidebarUIState(refresh: true, reason: .runState)
        }
    }

    /// Set of tab IDs currently under MCP control. Published so sidebar/composer
    /// views can reactively show MCP indicators without observing individual TabSession fields.
    @Published private(set) var mcpControlledTabIDs: Set<UUID> = [] {
        didSet {
            syncSidebarUIState(refresh: true, reason: .mcpControl)
            syncComposerUIState()
        }
    }

    lazy var ui = AgentModeUIFacades(perfRecorder: perfRecorder)

    var monitorPillPropsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentMonitorPillProps] {
        get { runtimeSessionStore.presentation.monitorPropsByEndpoint }
        set { runtimeSessionStore.presentation.monitorPropsByEndpoint = newValue }
    }

    /// In-memory palette-slot assignments for overseer sessions, reconciled inside the
    /// projection mutation boundary so a row re-rendered by the oversight-change notification
    /// always reads a settled map. Stores slots only; roles stay live via the projections.
    let agentOversightColourAllocator = AgentOversightColourAllocator()

    var sidebarCreatorDisplayNames: [UUID: String] = [:]

    /// Latest process-wide durable-oversight level, broadcast by the bridge.
    ///
    /// Stored per window rather than read on demand so a link-free tab — which never receives an
    /// authority projection — still repaints when the store finishes loading, becomes blocked, or
    /// quarantines its file. Written only by `AgentModeViewModel+SessionLinks`.
    var agentSessionLinkPersistencePresentation = AgentSessionOversightPersistencePresentation.noDurableLayer

    /// Monotonic level counter for this window's binding discovery.
    ///
    /// A new level begins at the start of every current workspace activation and is marked complete
    /// only by that same activation, once this window's compose-tab bindings are installed. It exists
    /// so automatic oversight restoration can tell "this window has not described its bindings yet"
    /// apart from "this window described them and the session is genuinely absent" — without
    /// hydrating a single lazy tab.
    ///
    /// Written only by `AgentModeViewModel+SessionLinks`.
    var agentSessionLinkDiscoveryGeneration: UInt64 = 0
    /// Workspace the current level belongs to. `nil` is a real level: a window registered with no
    /// workspace still has to settle, or restoration would wait on it forever.
    var agentSessionLinkDiscoveryWorkspaceID: UUID?
    /// Highest level this window has proven complete. A stale activation's late completion is
    /// discarded rather than allowed to settle a successor's level.
    var agentSessionLinkDiscoveryCompletedGeneration: UInt64?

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

        var test_afterClaudeAttachmentSelfCancel: (@MainActor () async -> Void)?
        var test_claudeAttachmentRestartFinished: (@MainActor () -> Void)?
        var test_afterProviderInputAugmentation: (@MainActor () async -> Void)? {
            get { providerInputRuntime.test_afterProviderInputAugmentation }
            set { providerInputRuntime.test_afterProviderInputAugmentation = newValue }
        }

        var test_beforeACPToolIdleWait: (@MainActor () async throws -> Void)?
        var test_beforeScheduledACPFollowUpStart: (@MainActor () async -> Void)? {
            get { runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart }
            set { runtimeSessionStore.continuation.test_beforeScheduledACPFollowUpStart = newValue }
        }

        var test_didFinishScheduledACPFollowUpStart: (@MainActor () -> Void)? {
            get { runtimeSessionStore.continuation.test_didFinishScheduledACPFollowUpStart }
            set { runtimeSessionStore.continuation.test_didFinishScheduledACPFollowUpStart = newValue }
        }

        /// Replaces only the provider start of a self worktree relocation's continuation turn.
        var test_selfWorktreeRelocationContinuationStarter: (@MainActor (TabSession, String) async -> Void)?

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
    weak var promptManager: PromptViewModel?
    private let workspaceFileContextStore: WorkspaceFileContextStore?
    weak var workspaceManager: WorkspaceManagerViewModel?
    private weak var mcpServer: MCPServerViewModel?

    /// Narrow read-only drain probe for the self-compaction terminal worker.
    func agentSelfCompactHasActiveMCPTools(runID: UUID) -> Bool {
        mcpServer?.hasActiveToolExecutions(runID: runID) ?? false
    }

    private let dataService = AgentSessionDataService.shared
    private var sidebarPrioritizedIndexBuilder: SidebarPrioritizedIndexBuilder = { request in
        try await AgentSessionDataService.shared.buildPrioritizedSidebarIndex(request)
    }

    private var sidebarIndexStreamBuilder: SidebarIndexStreamBuilder = { request, batchSize in
        await AgentSessionDataService.shared.buildSidebarIndexStream(request, batchSize: batchSize)
    }

    private let workflowStore = AgentWorkflowStore.shared
    let attachmentStore = AgentAttachmentStore()
    let attachmentWorkspaceDirectoryProvider: () -> URL?
    /// App composition owns launch policy; file protection is derived from live runtime scopes.
    let attachmentPersistenceIsSuppressed: () -> Bool
    /// Overrides `<workspace>/AgentSessions/attachments` (tests); `nil` uses the active workspace.
    var sessionAttachmentsRootOverride: (() -> URL?)?
    var sessionAttachmentLimits: AgentSessionAttachmentStore.Limits = .standard {
        didSet { runtimeSessionStore.attachments.limits = sessionAttachmentLimits }
    }

    /// Latest blocked-attach notice surfaced in the composer instead of a mid-run transcript row.
    var imageAttachmentNotice: AgentImageAttachmentNoticeProps?
    /// Attachment roots already swept this process (`AgentModeViewModel+DraftsAttachments`).
    static var sweptSessionAttachmentRoots: Set<String> = []
    /// Delay before the startup sweep runs, so it never competes with workspace restore.
    var sessionAttachmentSweepDelayNanoseconds: UInt64 = 20_000_000_000
    /// The most recently scheduled sweep; its value is `nil` when the view model went away first.
    var sessionAttachmentSweepTask: Task<AgentSessionAttachmentStore.SweepResult?, Never>?
    let workspacePathProvider: () -> String?
    /// Source of demand-scoped OpenCode model-parameter observations for the composer. Defaults
    /// to the shared polling service; the DEBUG test init can inject a scripted provider so
    /// picker tests never touch a live ACP process.
    private let openCodeModelParameterStreamProvider: (String?, String) async -> AsyncStream<OpenCodeACPModelParameterSnapshot>
    private let skillCatalog: AgentSkillCatalog
    private let connectionPolicyInstaller: ConnectionPolicyInstaller
    private let mcpServerEnabler: MCPServerEnabler
    private var mcpRunToolCanceller: MCPRunToolCanceller {
        runtimeHost.runToolCanceller
    }

    private var providerConversationCleanupRegistry: ProviderConversationCleanupRegistry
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

    private let shouldManageCodexTooling: Bool
    private let usesProductionAgentDefaultsAndModelPolling: Bool
    let clearConsumedAttachmentsAfterProviderConsumption: Bool
    let applyEditsApprovalStore: ApplyEditsApprovalStore
    var runService: AgentModeRunService {
        if let execution = runtimeSessionStore.execution { return execution }
        precondition(runtimeHost.workspaceActivation == nil, "Compose canonical execution before attaching presentation.")
        let execution = makeRunService()
        runtimeSessionStore.installExecution(execution)
        return execution
    }

    private var runComposition: AgentModeRunComposition {
        AgentModeRunComposition(execution: runService, resources: runtimeHost.providerResources, workspace: .init(fallbackWorkspacePath: workspacePathProvider()))
    }

    private let sessionLifecycleAuthority = AgentSessionLifecycleAuthority()
    var modelRouterSettingsStore: GlobalSettingsStore = .shared {
        didSet { codexCoordinator.installModelRouterSettingsStore(modelRouterSettingsStore) }
    }

    var modelRouterRuntime: AgentTaskRouterRuntime?
    typealias StagedTaskRoutingResult = AgentTaskRoutingPolicy.StagedTaskRoutingResult

    struct FreshTaskRoutingOwnership {
        let requestID: UUID
        let sourceTabID: UUID
        let destinationTabID: UUID
        let task: Task<StagedTaskRoutingResult, Never>
        var cancellationRequestID: UUID?
    }

    var composerSubmitRuntime: AgentSessionComposerSubmitRuntime {
        runtimeSessionStore.submissions
    }

    var freshTaskRoutingByTabID: [UUID: FreshTaskRoutingOwnership] {
        get { composerSubmitRuntime.freshTaskRoutingByTabID }
        set { composerSubmitRuntime.freshTaskRoutingByTabID = newValue }
    }

    var autoWorkflowJudgments: [UUID: Task<DecisionOutcome, Never>] = [:]
    #if DEBUG
        var test_autoWorkflowCatalog: [AgentWorkflowDefinition]?
    #endif

    var isRestoringState = false
    private var isActiveUISyncSuppressed: Bool {
        runtimeSessionStore.presentation.isActiveUISyncSuppressed
    }

    /// Last `AgentSessionRunState` the sidebar attention system observed for
    /// each tab. Used to detect *transitions* (not steady-state) so we only
    /// raise an unseen badge when the run state actually moves into a
    /// user-relevant terminal/waiting state in the background. Seeding on
    /// first observation prevents persisted restored sessions from showing
    /// spurious attention badges on launch. Ephemeral, per VM instance.
    var sidebarObservedRunStateByTabID: [UUID: AgentSessionRunState] = [:]
    private var pendingTabIDForLoad: UUID?
    private var pendingUIRefreshScopesByTabID: [UUID: Set<UIRefreshScope>] = [:]
    private var pendingAssistantPresentationByTabID: [UUID: AssistantPresentationRequest] = [:]
    private var uiRefreshTask: Task<Void, Never>?
    private var openCodeModelsSubscriptionTask: Task<Void, Never>?
    /// Latest demand-scoped OpenCode model-parameter observation for the composer's current
    /// target. Owned by the view model (not the polling actor); accepted deliveries are gated
    /// on a captured tab/workspace/model target plus a monotonic generation so a stale stream
    /// can never overwrite a newer target's state.
    var openCodeModelParameterObservation: OpenCodeACPModelParameterSnapshot?
    private var openCodeModelParameterObservationTask: Task<Void, Never>?
    private var openCodeModelParameterObservationTarget: (tabID: UUID, key: OpenCodeACPModelParameterKey)?
    private var openCodeModelParameterObservationGeneration: UInt64 = 0
    private var cursorModelsSubscriptionTask: Task<Void, Never>?
    private var grokBuildModelsSubscriptionTask: Task<Void, Never>?
    private var antigravityModelsSubscriptionTask: Task<Void, Never>?
    private var skillCatalogDeltaObservationTask: Task<Void, Never>?
    private var skillCatalogRefreshDebounceTask: Task<Void, Never>?
    lazy var sessionIndexStore = AgentWorkspaceSessionIndexStore(perfRecorder: perfRecorder)
    var workspaceSwitchProvider: AgentModeWorkspaceSwitchCleanupProvider {
        runtimeHost.workspaceSwitchCleanup
    }

    private var sessionListCacheTask: Task<Void, Never>?
    private var sessionListCacheGeneration: UInt64 = 0
    private var activeSessionIndexRefreshToken: SessionIndexRefreshToken?
    private var activeSessionIndexRefreshWorkspace: WorkspaceModel?
    private var activeSessionIndexRefreshValidTabIDs: Set<UUID> = []
    private var activeSessionIndexRefreshBoundSessionIDByTabID: [UUID: UUID] = [:]
    private var activeSessionIndexRefreshBaselineEntries: [UUID: AgentSessionIndexEntry] = [:]
    private var activeSessionIndexRefreshPrioritizedEntries: [UUID: AgentSessionIndexEntry] = [:]
    private var activeSessionIndexRefreshFullEntries: [UUID: AgentSessionIndexEntry] = [:]
    private var activeSessionIndexRefreshHasPublishedFullBatch = false
    typealias AgentSessionPersistenceFailure = RepoPromptApp.AgentSessionPersistenceFailure

    typealias AgentSessionSaver = @MainActor (
        _ session: AgentSession,
        _ workspace: WorkspaceModel,
        _ canonicalItemCount: Int
    ) async throws -> URL
    typealias AgentSessionsDeleter = @MainActor (_ tabID: UUID, _ workspace: WorkspaceModel) async throws -> Void
    typealias AgentSessionsBatchDeleter = @MainActor (
        _ tabIDs: Set<UUID>,
        _ workspace: WorkspaceModel
    ) async -> [UUID: Error]
    typealias AgentSessionDeleter = @MainActor (
        _ sessionID: UUID,
        _ workspace: WorkspaceModel
    ) async throws -> Void
    private var saveInFlightSessionIDs: Set<UUID> {
        runtimeSessionStore.saveQueue.inFlightSessionIDs
    }

    private var workspaceSaveFlushTasks: [UUID: Task<Void, Never>] = [:]
    private var bypassesAgentSessionPersistenceSuppressionForTesting = false
    private var agentSessionSaver: AgentSessionSaver = { session, workspace, canonicalItemCount in
        try await AgentSessionDataService.shared.saveAgentSession(
            session,
            for: workspace,
            preparation: .alreadyCanonicalTranscript,
            trustedCanonicalItemCount: canonicalItemCount
        )
    } {
        didSet { runtimeSessionStore.persistence.saver = agentSessionSaver }
    }

    private var agentSessionsBatchDeleter: AgentSessionsBatchDeleter = { tabIDs, workspace in
        await AgentSessionDataService.shared.deleteAgentSessions(forComposeTabIDs: tabIDs, for: workspace)
    }

    private var agentSessionLinkInheritanceHandler: @MainActor (
        DomainAgentSessionLinkEndpointIdentity,
        DomainAgentSessionLinkEndpointIdentity
    ) async -> AgentSessionLinkForkInheritanceSummary = { parent, child in
        await AgentSessionLinkRuntimeBridge.shared.inheritActiveOutboundTargets(
            from: parent,
            to: child
        )
    }

    private var agentSessionDeleter: AgentSessionDeleter = { sessionID, workspace in
        try await AgentSessionDataService.shared.deleteAgentSession(id: sessionID, for: workspace)
    }

    private enum NormalizedMCPSessionSelector {
        case exact(tabID: UUID, sessionID: UUID)
        case session(UUID)
        case tab(tabID: UUID, sessionID: UUID?, creation: AgentSessionCreationClaim?)
        case fresh(AgentSessionCreationClaim)

        var intendedSessionID: UUID? {
            switch self {
            case let .exact(_, sessionID), let .session(sessionID):
                sessionID
            case let .fresh(creation):
                creation.sessionID
            case let .tab(_, sessionID, _):
                sessionID
            }
        }
    }

    private struct PendingMCPSessionTargetDiscard {
        let target: MCPSessionTarget
        let provisionalIndexEntry: AgentSessionIndexEntry?
        var worktreeOwnershipToken: WorkspaceSessionWorktreeOwnershipToken?
        var attempt: (id: UUID, task: Task<MCPSessionTargetDiscardResult, Never>)?
        var automaticRetryStarted = false
    }

    private struct ProvisionalRuntimeTargetIdentity {
        let sessionObjectIdentifier: ObjectIdentifier
        let lifecycleIdentity: AgentSessionLifecycleAuthority.Identity
    }

    private struct MCPSessionTargetDiscardAuthority {
        let authorityID: UUID
        let workspaceID: UUID?
    }

    /// The registry, rather than an MCP request stack, owns recovery after durable admission.
    /// One outcome-driven retry handles transient settlement without polling; later explicit
    /// discard attempts can resume a responsibility that remains nonterminal.
    private var pendingMCPSessionTargetDiscards: [UUID: PendingMCPSessionTargetDiscard] = [:]
    /// A newer same-session target cannot become provider-visible until cleanup holding an older
    /// authority has crossed every suspension point where it could still mutate session state.
    private var mcpSessionTargetDiscardAuthorityBySessionID: [UUID: MCPSessionTargetDiscardAuthority] = [:]
    private var retiringMCPSessionTargetDiscardSessionIDByRecoveryID: [UUID: UUID] = [:]
    private var bindingOnlyMCPSessionTargetRecoveryIDs: Set<UUID> = []
    private var provisionalRuntimeTargetIdentityByRecoveryID: [UUID: ProvisionalRuntimeTargetIdentity] = [:]

    let sidebarAutoArchivePolicy = AgentModeSidebarAutoArchivePolicy()
    private var initialSystemWorkspaceSessionListRefreshDeferralReason: String?
    private var initialSystemWorkspaceSessionListRefreshDeferralFallbackTask: Task<Void, Never>?
    /// Last-published sidebar content fingerprint. Used by
    /// `syncSidebarUIState(refresh:reason:)` to skip duplicate forced refresh
    /// revisions when sidebar-visible content has not changed. Nil before the
    /// first forced refresh so the initial request always publishes.
    var lastSidebarContentFingerprint: AgentSessionSidebarContentFingerprint?
    /// Last owner-pending state propagated from the pane publication point to the sidebar.
    var lastPublishedSidebarOwnerPending = false
    var sidebarSessionRowsCache: (key: SidebarSessionRowsCacheKey, rows: [SidebarSession])?
    var agentChatsSidebarRowsCache: (key: SidebarSessionRowsCacheKey, rows: [SidebarSession])?
    var sidebarListProjectionCache: (key: SidebarListProjectionCacheKey, projection: SidebarListProjection)?
    /// Memoized normalized search fields, keyed by sidebar row id. Populated only
    /// while a sidebar search query is active and replaced by the current row set
    /// on each call, so it stays bounded by the visible sidebar.
    var sidebarSearchFieldsMemo: [UUID: (source: AgentSessionSearchFieldSource, fields: AgentSessionSearchFields)] = [:]
    private var lastKnownWorkspaceSnapshot: WorkspaceModel?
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

    private var cancellables = Set<AnyCancellable>()
    // Derived UI availability; execution authority stays in the registry and live binding.
    var oracleBackgroundLiveEpochs: [OracleBackgroundInvocationRegistry.Owner: UUID] = [:]
    var oracleBackgroundRegistry: OracleBackgroundInvocationRegistry {
        OracleBackgroundInvocationRegistry.shared
    }

    private let listeners = ListenerRegistry()
    private(set) var isAgentModeActive = false
    /// Observation state feeding `AgentNotificationCoordinator` (see `+AttentionNotifications`).
    let notificationAttention = AgentModeNotificationAttentionTracker()
    #if DEBUG
        private var test_currentTabIDOverride: UUID?
        private var test_activeWorkspaceIDForSessionIndexOverride: UUID?
        private var test_suppressesAgentSessionPersistenceOverride: Bool?
        private var test_allowsScheduledDerivedTranscriptRefreshWithoutPromptManager = false
        private var test_persistentBindingResolutionSnapshotBuildCount = 0
        var test_persistentBindingClaimRowsVisited = 0
        var test_sidebarSessionRowsBuildCount = 0
        var test_sidebarListProjectionBuildCount = 0
        /// Counts rows whose normalized search fields were actually materialized.
        /// Stays at zero while the sidebar search box is empty.
        var test_sidebarSearchFieldsMaterializationCount = 0
        private var test_afterDurableChildTabCreation: (@MainActor () async -> Void)?
        private var test_afterExplicitTabSessionReady: (@MainActor () async -> Void)?
        private var test_afterProvisionalExistingTabBindingInstalled: (@MainActor () async -> Void)?
        private var test_afterDurableExplicitTabSessionBinding: (@MainActor () async -> Void)?
        var test_afterMCPControlActivation: (@MainActor (TabSession) async -> Void)? {
            get { mcpRuntime.test_afterMCPControlActivation }
            set { mcpRuntime.test_afterMCPControlActivation = newValue }
        }

        /// Passive: runs synchronously in the real switch listener right after it queues the existing
        /// `handleWorkspaceSwitch` task for `owner`.
        var test_afterWorkspaceSwitchAdoptionQueued: (@MainActor (SessionIndexOwner) -> Void)?
        /// Suspension before the real adoption's destructive slice, for ordered admission tests.
        var test_beforeWorkspaceSwitchAdoption: (@MainActor (SessionIndexOwner) async -> Void)?
        /// Passive: runs synchronously when that queued adoption task finishes, on every exit.
        var test_afterWorkspaceSwitchAdoptionCompleted: (@MainActor (SessionIndexOwner) -> Void)?
        var test_afterPreparingWorkspaceHost: (@MainActor (SessionIndexOwner) async -> Void)?
        /// Passive: runs synchronously when `onTabChanged`'s spawned activation task finishes, on every exit.
        var test_afterTabActivationContinuation: (@MainActor (UUID, Int) -> Void)?
        var test_beforeMCPSelectionCommit: (@MainActor () async -> Void)?
        private var test_composeTabRemovalTeardownObserver: (@MainActor (UUID) async -> Void)?
        private var test_beforeAutomaticMCPSessionTargetDiscardRetry: (@MainActor () async -> Void)?
        private var test_beforeMCPSessionTargetDiscardAuthorityEstablishment: (@MainActor (UUID) async -> Void)?
        private var test_afterMCPSessionTargetDiscardRetired: (@MainActor (UUID) async -> Void)?
        private var test_afterMCPPersistedSessionResolution: (@MainActor (UUID) async -> Void)?
        private var test_terminalPublicationOverride: ((
            AgentRunTerminalCommitRevision,
            AgentRunEpochTransitionKind?,
            TabSession
        ) async -> AgentRunTerminalPublicationResult)? {
            get { runtimeSessionStore.mcp.test_terminalPublicationOverride }
            set { runtimeSessionStore.mcp.test_terminalPublicationOverride = newValue }
        }
    #endif
    weak var preparedSessionRuntimes: (any PreparedAgentSessionRuntimeRegistry)?
    var providerSwitchExactOwnerProbe: (@MainActor (TabSession) -> Bool)?
    private var hasPreparedForWindowClose = false
    private var hasDetachedClosingPresentation = false
    private var windowClosePreparationTask: Task<Void, Never>?
    private static let uiRefreshCoalesceDelayNanos: UInt64 = 75_000_000
    /// The restore service has already loaded and projected all metadata before
    /// it begins yielding preferred rows. Publishing those rows in fixed-size
    /// batches therefore adds no I/O overlap; it only forces the main actor to
    /// rebuild the complete sidebar once per batch. Yield all preferred rows in
    /// one bounded batch (at most one per persisted tab), after the separately
    /// prioritized active-tab result has restored first-paint responsiveness.
    static func sessionSidebarRestoreBatchSize(forPersistedTabCount count: Int) -> Int {
        max(count, 1)
    }

    private nonisolated static let sessionSidebarRestoreRetryLimit = 1
    nonisolated static let transcriptVisibleItemLimit = 50
    private nonisolated static let detachedTranscriptVisibleItemBuffer = 5
    private nonisolated static let detachedTranscriptEvictionChunkSize = 5
    nonisolated static let staleComposerSubmitTargetMessage = AgentSessionComposerSubmitRuntime.staleTargetMessage

    #if DEBUG
        var test_afterRebindOwnershipChecks: (@MainActor () async -> Void)?
        var test_afterRebindWorktreeRelease: (@MainActor () async -> Void)?
        var test_beforeRestorationHydrationAdmission: (@MainActor () async -> Void)?
        var test_beforePersistedHydrationExecution: (@MainActor () async -> Void)?
        var test_restorationHydrationTaskDidFinish: (@MainActor () -> Void)?
        var test_afterMCPControlRegistration: (@MainActor (UUID) async -> Void)? {
            get { mcpRuntime.test_afterMCPControlRegistration }
            set { mcpRuntime.test_afterMCPControlRegistration = newValue }
        }

        var test_afterMCPControlSetupAwait: (@MainActor (TabSession) async -> Void)? {
            get { mcpRuntime.test_afterMCPControlSetupAwait }
            set { mcpRuntime.test_afterMCPControlSetupAwait = newValue }
        }

        /// Holds lane creation after provenance is installed and before configuration.
        var test_afterOversightLaneProvision: (@MainActor (UUID) async -> Void)?
        /// Runs after Handoff's async payload/tab work and before the captured source worktree
        /// bindings are revalidated and installed on the destination.
        var test_beforeHandoffDestinationWorktreeInstall: (@MainActor () async -> Void)?
        var test_afterFreshForegroundSessionCreation: (@MainActor (AgentSessionCreationHandle) async -> Void)?
        var test_afterConfiguredCreationAcknowledgement: (@MainActor (AgentSessionCreationHandle) async -> Void)? {
            get { runtimeSessionStore.persistence.test_afterConfiguredCreationAcknowledgement }
            set { runtimeSessionStore.persistence.test_afterConfiguredCreationAcknowledgement = newValue }
        }

        var test_afterHandoffDestinationCreation: (@MainActor (TabSession) async -> Void)?
        var test_afterHandoffChatClone: (@MainActor (TabSession) async -> Void)?
        var test_updateBindingsCallCount: Int = 0
        var test_syncComposerCallCount: Int = 0
        var test_syncRuntimeMetricsCallCount: Int = 0
        var test_syncRunInteractionCallCount: Int = 0
        var test_statusPillsSnapshotBuildCount: Int = 0
        var test_workspaceManager: WorkspaceManagerViewModel? {
            workspaceManager
        }

        var test_dataService: AgentSessionDataService {
            dataService
        }

        func test_setAgentSessionSaver(_ saver: @escaping AgentSessionSaver) {
            bypassesAgentSessionPersistenceSuppressionForTesting = true
            agentSessionSaver = saver
        }

        var test_beforeSessionPersistenceDrainWait: (@MainActor () -> Void)?

        func test_drainSessionPersistenceAfterWindowClose() async {
            precondition(hasPreparedForWindowClose)
            while true {
                let debounces = sessions.values.compactMap { session -> Task<Void, Never>? in
                    let task = session.saveDebounceTask
                    session.saveDebounceTask = nil
                    task?.cancel()
                    return task
                }
                let flushes = Array(workspaceSaveFlushTasks.values)
                let inFlightIDs = Array(saveInFlightSessionIDs)
                guard !debounces.isEmpty || !flushes.isEmpty || !inFlightIDs.isEmpty else { return }
                test_beforeSessionPersistenceDrainWait?()
                for task in debounces + flushes {
                    await task.value
                }
                for sessionID in inFlightIDs {
                    await persistenceRuntime.waitForInFlightSave(sessionID: sessionID)
                }
            }
        }

        func test_setAgentSessionLinkInheritanceHandler(
            _ handler: @escaping @MainActor (
                DomainAgentSessionLinkEndpointIdentity,
                DomainAgentSessionLinkEndpointIdentity
            ) async -> AgentSessionLinkForkInheritanceSummary
        ) {
            agentSessionLinkInheritanceHandler = handler
        }

        func test_setAgentSessionsDeleter(_ deleter: @escaping AgentSessionsDeleter) {
            agentSessionsBatchDeleter = { tabIDs, workspace in
                var failures: [UUID: Error] = [:]
                for tabID in tabIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
                    do {
                        try await deleter(tabID, workspace)
                    } catch {
                        failures[tabID] = error
                    }
                }
                return failures
            }
        }

        func test_setAgentSessionDeleter(_ deleter: @escaping AgentSessionDeleter) {
            agentSessionDeleter = deleter
        }

        func test_setComposeTabRemovalTeardownObserver(_ observer: @escaping @MainActor (UUID) async -> Void) {
            test_composeTabRemovalTeardownObserver = observer
        }

        func test_setBeforeAutomaticMCPSessionTargetDiscardRetry(
            _ observer: (@MainActor () async -> Void)?
        ) {
            test_beforeAutomaticMCPSessionTargetDiscardRetry = observer
        }

        func test_setBeforeMCPSessionTargetDiscardAuthorityEstablishment(
            _ observer: (@MainActor (UUID) async -> Void)?
        ) {
            test_beforeMCPSessionTargetDiscardAuthorityEstablishment = observer
        }

        func test_setAfterMCPSessionTargetDiscardRetired(
            _ observer: (@MainActor (UUID) async -> Void)?
        ) {
            test_afterMCPSessionTargetDiscardRetired = observer
        }

        func test_setAfterMCPPersistedSessionResolution(
            _ observer: (@MainActor (UUID) async -> Void)?
        ) {
            test_afterMCPPersistedSessionResolution = observer
        }

        func test_installMCPSessionTargetDiscardAuthority(
            _ discardAuthorityID: UUID,
            sessionID: UUID
        ) {
            mcpSessionTargetDiscardAuthorityBySessionID[sessionID] = MCPSessionTargetDiscardAuthority(
                authorityID: discardAuthorityID,
                workspaceID: nil
            )
        }

        var test_pendingMCPSessionTargetDiscardCount: Int {
            pendingMCPSessionTargetDiscards.count
        }

        var test_outstandingProvisionalMCPSessionTargetCount: Int {
            mcpRuntime.outstandingProvisionalTargets.count
        }

        var test_provisionalRuntimeTargetIdentityCount: Int {
            provisionalRuntimeTargetIdentityByRecoveryID.count
        }

        func test_outstandingProvisionalMCPSessionTarget(
            sessionID: UUID
        ) -> MCPSessionTarget? {
            mcpRuntime.outstandingProvisionalTargets.values.first {
                $0.sessionID == sessionID
            }
        }

        func test_registerOutstandingProvisionalMCPSessionTarget(_ target: MCPSessionTarget) {
            registerOutstandingProvisionalMCPSessionTarget(target)
        }

        var test_codexCoordinator: CodexAgentModeCoordinator {
            codexCoordinator
        }

        var test_claudeCoordinator: ClaudeAgentModeCoordinator {
            claudeCoordinator
        }

        @discardableResult
        func test_initializeRunService(
            mcpServerEnabler: MCPServerEnabler? = nil,
            connectionPolicyInstaller: ConnectionPolicyInstaller? = nil,
            expectedPIDPolicyArmer: ((MCPBootstrapLeaseSpec) async -> Bool)? = nil
        ) -> AgentModeRunService {
            if mcpServerEnabler == nil, connectionPolicyInstaller == nil, expectedPIDPolicyArmer == nil {
                _ = runService
            } else {
                precondition(sessions.values.allSatisfy { $0.activeRunOwnership == nil })
                runtimeSessionStore.test_replaceExecution(makeRunService(mcpServerEnabler: mcpServerEnabler, connectionPolicyInstaller: connectionPolicyInstaller, expectedPIDPolicyArmer: expectedPIDPolicyArmer))
            }
            return runService
        }

        func test_composeRunService(_ execution: AgentModeRunService) -> AgentModeRunComposition {
            AgentModeRunComposition(execution: execution, resources: runtimeHost.providerResources, workspace: .init(fallbackWorkspacePath: workspacePathProvider()))
        }

        func test_consumeClaudeTerminalEvents(
            _ events: AsyncStream<NativeAgentRuntimeEvent>, session: TabSession,
            runID: UUID, owner: AgentRunOwnership
        ) async -> AgentRunTerminalCommitRevision? {
            await runService.test_consumeClaudeTerminalEvents(events, session: session, runID: runID, owner: owner)
        }

        func test_startFollowUpRun(
            for session: TabSession,
            initialMessage: String
        ) async {
            await startFollowUpRun(for: session, instruction: .providerOnly(initialMessage))
        }

        var test_isCursorModelPollingActive: Bool {
            cursorModelsSubscriptionTask != nil
        }

        func test_setActiveSessionBindingsAreHydrated(_ value: Bool) {
            setActiveTranscriptBindingsHydrated(value)
        }

        func test_setCurrentTabIDOverride(_ tabID: UUID?) {
            test_currentTabIDOverride = tabID
        }

        /// Installs the real production observers for a fixture-attached prompt manager.
        func test_setupObservers() {
            setupObservers()
        }

        /// Fixture input for launch-configured persistence suppression; reset to nil after teardown drains.
        func test_setSuppressesAgentSessionPersistence(_ value: Bool?) {
            test_suppressesAgentSessionPersistenceOverride = value
        }

        /// Passive observation of the activation generation a tab change actually used.
        var test_sessionActivationGeneration: Int {
            sessionActivationGeneration
        }

        func test_setWorkspaceSwitchInFlight(_ isInFlight: Bool) {
            workspaceSwitchInFlight = isInFlight
        }

        func test_setPersistedProviderConversationCleaner(
            _ cleaner: @escaping PersistedProviderConversationCleaner
        ) {
            providerConversationCleanupRegistry = ProviderConversationCleanupRegistry(codexCleaner: cleaner)
        }

        func test_setSidebarAutoArchiveDependencies(
            promptManager: PromptViewModel,
            workspaceManager: WorkspaceManagerViewModel
        ) {
            self.promptManager = promptManager
            self.workspaceManager = workspaceManager
            installPromptManagerCascadeResolvers(promptManager)
            installAgentSessionLifecycleProjectionAuthority()
        }

        func test_setAllowsScheduledDerivedTranscriptRefreshWithoutPromptManager(_ value: Bool) {
            test_allowsScheduledDerivedTranscriptRefreshWithoutPromptManager = value
        }

        func test_setAfterDurableChildTabCreation(_ hook: (@MainActor () async -> Void)?) {
            test_afterDurableChildTabCreation = hook
        }

        func test_setAfterExplicitTabSessionReady(_ hook: (@MainActor () async -> Void)?) {
            test_afterExplicitTabSessionReady = hook
        }

        func test_setAfterProvisionalExistingTabBindingInstalled(_ hook: (@MainActor () async -> Void)?) {
            test_afterProvisionalExistingTabBindingInstalled = hook
        }

        func test_setAfterDurableExplicitTabSessionBinding(_ hook: (@MainActor () async -> Void)?) {
            test_afterDurableExplicitTabSessionBinding = hook
        }

        func test_setTerminalPublicationOverride(
            _ hook: ((
                AgentRunTerminalCommitRevision,
                AgentRunEpochTransitionKind?,
                TabSession
            ) async -> AgentRunTerminalPublicationResult)?
        ) {
            test_terminalPublicationOverride = hook
        }

        func test_makeTerminalPublicationEnvelope(
            for session: TabSession,
            ownership: AgentRunOwnership,
            terminalState: AgentSessionRunState,
            providerRunID: UUID? = nil,
            failureReason: AgentRunMCPSnapshot.FailureReason? = nil
        ) -> AgentRunTerminalPublicationEnvelope? {
            makeTerminalPublicationEnvelope(
                for: session,
                ownership: ownership,
                terminalState: terminalState,
                providerRunID: providerRunID,
                failureReason: failureReason
            )
        }

        func test_publishTerminalCommit(
            _ revision: AgentRunTerminalCommitRevision,
            successorKind: AgentRunEpochTransitionKind?,
            for session: TabSession
        ) async -> AgentRunTerminalPublicationResult {
            await mcpRuntime.publishTerminalCommit(revision, successorKind: successorKind, for: session)
        }

        var test_pendingAssistantPresentationCount: Int {
            pendingAssistantPresentationByTabID.count
        }

        func test_installLiveSession(_ session: TabSession) {
            sessions[session.tabID] = session
        }

        func test_installPersistentSessionBinding(
            sessionID: UUID?,
            on session: TabSession
        ) -> AgentPersistentSessionBindingIdentity? {
            installPersistentSessionBinding(
                sessionID: sessionID,
                on: session,
                mutationTarget: .runtimeOnly,
                invalidateAsyncWork: true
            )
        }

        func test_installPersistentSessionBinding(
            sessionID: UUID?,
            on session: TabSession,
            compareAndSetInWorkspaceID workspaceID: UUID
        ) -> AgentPersistentSessionBindingIdentity? {
            installPersistentSessionBinding(
                sessionID: sessionID,
                on: session,
                mutationTarget: .compareAndSet(workspaceID: workspaceID),
                invalidateAsyncWork: true
            )
        }

        func test_installPersistentSessionBinding(
            sessionID: UUID?,
            on session: TabSession,
            updateWorkspaceMetadata: Bool
        ) -> AgentPersistentSessionBindingIdentity? {
            if updateWorkspaceMetadata {
                installPersistentSessionBindingUpdatingInferredWorkspace(
                    sessionID: sessionID,
                    on: session,
                    invalidateAsyncWork: true
                )
            } else {
                installPersistentSessionBinding(
                    sessionID: sessionID,
                    on: session,
                    mutationTarget: .runtimeOnly,
                    invalidateAsyncWork: true
                )
            }
        }

        func test_ensureSessionBoundToTab(_ session: TabSession) -> UUID? {
            ensureSessionBoundToTab(session)
        }

        /// Removes one live tab session through the same `sessions` mutation every real teardown path
        /// uses, so its `didSet` lifecycle hooks fire exactly as they do in production.
        func test_removeSession(tabID: UUID) {
            sessions.removeValue(forKey: tabID)
        }

        func test_bindingResolution(sessionID: UUID) -> PersistentBindingResolution {
            persistentBindingResolution(for: sessionID)
        }

        func test_worktreeBindingStates(
            forAgentSessionIDs sessionIDs: Set<UUID>
        ) -> [UUID: AgentSessionWorktreeBindingState] {
            worktreeBindingStates(forAgentSessionIDs: sessionIDs)
        }

        /// The single production mutation point for a session's worktree bindings.
        ///
        /// Exposed so the oversight location tests drive the real commit — including its
        /// before/after effective-label comparison and its notification — instead of assigning
        /// `session.worktreeBindings` directly, which would prove the sink fires without proving
        /// anything about the production site that has to fire it.
        @discardableResult
        func test_commitWorktreeBindings(
            _ bindings: [AgentSessionWorktreeBinding],
            to session: TabSession
        ) -> [AgentSessionWorktreeBinding] {
            commitWorktreeBindings(bindings, to: session)
        }

        func test_resetPersistentBindingResolutionSnapshotBuildCount() {
            test_persistentBindingResolutionSnapshotBuildCount = 0
        }

        var test_persistentBindingResolutionBuildCount: Int {
            test_persistentBindingResolutionSnapshotBuildCount
        }

        func test_bindingTransitionToken(for session: TabSession) -> PersistentBindingTransitionToken {
            session.persistentBindingTransitionToken()
        }

        func test_isBindingTransitionCurrent(_ token: PersistentBindingTransitionToken) -> Bool {
            persistentBindingTransitionIsCurrent(token)
        }

        func test_canCommitHydration(
            payloadSessionID: UUID,
            token: AgentPersistedHydrationCommitToken
        ) -> Bool {
            payloadSessionID == token.requestedSessionID
                && persistentBindingTransitionIsCurrent(token.transition)
        }

        func test_rebindPersistentSession(
            _ sessionID: UUID,
            to session: TabSession,
            visitIntent: UUID? = nil
        ) async throws -> AgentPersistentSessionBindingIdentity {
            try await rebindPersistentSession(sessionID, to: session, visitIntent: visitIntent)
        }

        func test_saveCommitToken(for session: TabSession, workspaceID: UUID) -> SessionSaveCommitToken? {
            guard let workspace = workspaceManager?.workspace(withID: workspaceID) else { return nil }
            return persistenceRuntime.makeSaveCommitToken(for: session, workspace: workspace)
        }

        func test_isSaveCommitTokenCurrent(_ token: SessionSaveCommitToken) -> Bool {
            persistenceRuntime.isSaveCommitTokenCurrent(token, requireWorkspaceMatch: false)
        }

        func test_shouldAcceptSidebarIndexEntry(_ entry: AgentSessionIndexEntry) -> Bool {
            shouldAcceptSidebarIndexEntry(entry)
        }

        /// Delivers the real index-batch resume synchronously (models a batch already queued ahead of
        /// the activation continuation's first turn).
        func test_resumePendingActiveSessionLoadIfNeeded(updatedTabIDs: Set<UUID>) -> Bool {
            resumePendingActiveSessionLoadIfNeeded(updatedTabIDs: updatedTabIDs)
        }

        func test_setSidebarIndexBuilders(
            prioritized: @escaping SidebarPrioritizedIndexBuilder,
            stream: @escaping SidebarIndexStreamBuilder
        ) {
            sidebarPrioritizedIndexBuilder = prioritized
            sidebarIndexStreamBuilder = stream
        }

        func test_receiveWorkspaceSwitchNotification(_ workspace: WorkspaceModel?) -> SessionIndexOwner {
            sessionIndexStore.receiveWorkspaceSwitchNotification(workspace)
        }

        func test_handleWorkspaceSwitch(
            _ workspace: WorkspaceModel?,
            owner: SessionIndexOwner
        ) async {
            await handleWorkspaceSwitch(workspace, owner: owner)
        }

        func test_refreshSessionListCache(for workspace: WorkspaceModel) {
            guard let owner = sessionIndexStore.sessionIndexOwner else { return }
            refreshSessionListCache(for: workspace, owner: owner)
        }

        func test_waitForSessionListCacheRefresh() async {
            // Await each distinct refresh task actually published. A stale-owner completion keeps its
            // finished handle, so stop once the current handle has already been awaited.
            var awaited: Task<Void, Never>?
            while let task = sessionListCacheTask, task != awaited {
                awaited = task
                await task.value
                await Task.yield()
            }
        }

        func test_drainWorkspaceSwitchBackgroundCleanup(
            timeoutNanoseconds: UInt64 = 5_000_000_000
        ) async throws {
            try await workspaceSwitchProvider.test_drainBackgroundCleanup(
                timeoutNanoseconds: timeoutNanoseconds
            )
        }

        func test_prepareWorkspaceSwitchSessionDiscard(
            _ session: TabSession,
            reason: String = "Cancelled due to workspace switch"
        ) -> WorkspaceSwitchSessionDiscardContext {
            prepareWorkspaceSwitchSessionDiscard(session, reason: reason)
        }

        func test_finalizeWorkspaceSwitchSessionDiscard(
            _ context: WorkspaceSwitchSessionDiscardContext
        ) -> WorkspaceSwitchSessionCleanupTarget {
            finalizeWorkspaceSwitchSessionDiscard(context)
        }

        func test_scheduleWorkspaceSwitchBackgroundCleanup(
            targets: [WorkspaceSwitchSessionCleanupTarget],
            reason: String = "workspace_switch"
        ) {
            workspaceSwitchProvider.scheduleBackgroundCleanup(targets: targets, reason: reason)
        }

        func test_assembleWorkspaceSwitchCleanupTargets(
            preparedContexts: [WorkspaceSwitchSessionDiscardContext],
            reason: String = "Cancelled due to workspace switch"
        ) -> [WorkspaceSwitchSessionCleanupTarget] {
            assembleWorkspaceSwitchCleanupTargets(preparedContexts: preparedContexts, reason: reason)
        }

        func test_setActiveWorkspaceIDForSessionIndex(_ workspaceID: UUID?) {
            test_activeWorkspaceIDForSessionIndexOverride = workspaceID
        }

        var test_sessionIndexOwner: SessionIndexOwner? {
            sessionIndexStore.sessionIndexOwner
        }

        var test_activeSessionIndexRefreshGeneration: UInt64? {
            activeSessionIndexRefreshToken?.generation
        }

        var test_ownerValidatedSessionIndex: [UUID: AgentSessionIndexEntry] {
            ownerValidatedSessionIndex
        }

        var test_ownerValidatedSessionListCacheReady: Bool {
            ownerValidatedSessionListCacheReady
        }

        var test_ownerValidatedSidebarRestoreBaseline: AgentSidebarRestoreBaseline? {
            ownerValidatedSidebarRestoreBaseline
        }

        var test_ownerValidatedSidebarRestoreJoin: AgentSidebarRestoreJoin? {
            sessionIndexStore.ownerValidatedSidebarRestoreJoin
        }

        func test_installSessionIndexSnapshot(
            _ entries: [UUID: AgentSessionIndexEntry],
            owner: SessionIndexOwner,
            latestOwner: SessionIndexOwner,
            activeWorkspace: WorkspaceModel
        ) {
            sessionIndexStore.test_installOwnerState(owner: owner, latestOwner: latestOwner)
            lastKnownWorkspaceSnapshot = activeWorkspace
            test_activeWorkspaceIDForSessionIndexOverride = activeWorkspace.id
            sessionIndexStore.setSessionIndex(entries)
            sessionIndexStore.rebuildSessionSortDatesFromIndex()
            sessionIndexStore.setSessionListCacheReadyDirectly(true)
        }

        func test_sessionTreeCascadePlan(
            forComposeTabIDs tabIDs: Set<UUID>,
            reason: PromptViewModel.ComposeTabRemovalReason
        ) -> PromptViewModel.AgentSessionCascadePlan {
            sessionTreeCascadePlan(composeTabIDs: tabIDs, includingStashed: reason == .close)
        }

        func test_flushPendingUIRefresh() {
            flushPendingUIRefresh(cancelScheduled: true)
        }

        func test_pendingUIRefreshScopes(for tabID: UUID) -> Set<UIRefreshScope> {
            pendingUIRefreshScopesByTabID[tabID] ?? []
        }

        func test_drainScheduledDerivedTranscriptRefresh(tabID: UUID) async {
            while let session = sessions[tabID], let task = session.derivedTranscriptRefreshTask {
                let generation = session.derivedTranscriptRefreshGeneration
                await task.value
                await Task.yield()
                if session.derivedTranscriptRefreshTask != nil,
                   session.derivedTranscriptRefreshGeneration == generation
                {
                    session.derivedTranscriptRefreshTask = nil
                }
            }
        }

        func test_setMCPControlledTabIDs(_ tabIDs: Set<UUID>) {
            mcpControlledTabIDs = tabIDs
        }

        func test_setActiveSessionLoadInProgressTabID(_ tabID: UUID?) {
            activeSessionLoadInProgressTabID = tabID
        }
    #endif

    /// Current tab ID from promptManager
    var currentTabID: UUID? {
        #if DEBUG
            if let test_currentTabIDOverride {
                return test_currentTabIDOverride
            }
        #endif
        return promptManager?.activeComposeTabID
    }

    #if DEBUG
        @discardableResult
        func debugBeginSidebarDeleteRequest(tabID: UUID, source: String, reason: String? = nil) -> UUID {
            let sessionID = boundSessionID(for: tabID)
            let wasRunning = sessions[tabID]?.runState.isActive == true
            return perfRecorder.beginSidebarDelete(
                AgentPerfSidebarDeleteBeginContext(
                    tabID: tabID,
                    sessionID: sessionID,
                    source: source,
                    reason: reason,
                    wasCurrentTab: currentTabID == tabID,
                    wasRunning: wasRunning,
                    isMCPControlled: mcpControlledTabIDs.contains(tabID)
                )
            )
        }
    #endif

    var sidebarContentFingerprintTabs: [ComposeTabState] {
        promptManager?.currentComposeTabs ?? workspaceManager?.activeWorkspace?.composeTabs ?? []
    }

    /// Active session for the current tab
    var activeSession: TabSession? {
        guard let tabID = currentTabID else { return nil }
        return sessions[tabID]
    }

    func scopedActiveTranscriptPresentation(for tabID: UUID?) -> AgentTranscriptPresentationSnapshot {
        guard let tabID,
              activeTranscriptPresentation.tabID == tabID
        else {
            return loadingTranscriptPresentationSnapshot(tabID: tabID, revision: 0)
        }
        return activeTranscriptPresentation
    }

    @MainActor
    func rawToolResultPayloadForRendering(tabID: UUID?, itemID: UUID) -> String? {
        let resolvedTabID = tabID
            ?? activeTranscriptPresentation.tabID
            ?? currentTabID
        guard let resolvedTabID,
              let payload = sessions[resolvedTabID]?.ephemeralToolResultPayloadByItemID[itemID],
              !payload.isEmpty
        else {
            return nil
        }
        return payload
    }

    func isActiveTranscriptPresentationHydrated(for tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        return activeTranscriptPresentation.tabID == tabID
            && activeTranscriptPresentation.bindingsHydrated
    }

    func activeTranscriptPresentationRevision(for tabID: UUID?) -> Int {
        guard let tabID,
              activeTranscriptPresentation.tabID == tabID
        else {
            return 0
        }
        return activeTranscriptPresentation.revision
    }

    var activeTranscriptAnalyticsSnapshot: AgentTranscriptAnalyticsSnapshot {
        activeSession?.transcriptAnalyticsSnapshot ?? .init(selectedAgent: selectedAgent)
    }

    func modelOptions(
        for agentKind: AgentProviderKind,
        includeClaudeEffortVariants: Bool = true
    ) -> [AgentModelOption] {
        guard AgentModelCatalog.isAgentAvailable(agentKind, availability: agentAvailabilityContext) else { return [] }
        return codexCoordinator.modelOptions(
            for: agentKind,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels,
            includeClaudeEffortVariants: includeClaudeEffortVariants
        )
    }

    func selectModel(rawModel: String) {
        if rawModel == selectedModelRaw, selectedAgent.usesClaudeTooling,
           let session = activeSession, canSelectModel(rawModel, for: session),
           let effort = ClaudeModelSpecifier(raw: rawModel).explicitEffortLevel
        {
            setClaudeEffortLevel(effort)
        }
        selectedModelRaw = rawModel
    }

    func canMutateCursorComposerModel(expectedSession: TabSession?, expectedTabID: UUID?) -> Bool {
        guard let expectedSession, let session = activeSession,
              session === expectedSession, session.tabID == expectedTabID,
              !session.runState.isActive, !isMCPControlled(tabID: session.tabID)
        else { return false }
        return canSelectAgentInCurrentChat(.cursor)
    }

    func selectACPModelParameter(
        _ target: ACPModelParameterSelection,
        openCodeDiscoveryKey: OpenCodeACPModelParameterKey? = nil
    ) {
        guard let providerID = selectedAgent.acpProviderID,
              providerID == target.providerID,
              let session = activeSession,
              !session.runState.isActive,
              !isMCPControlled(tabID: session.tabID)
        else { return }

        // OpenCode selections must carry a live demand-scoped observation: the click is valid
        // only against the exact (workspace, model) the displayed metadata came from. A missing
        // or mismatched key rejects (never retargets). Cursor uses its static catalogue and
        // needs no such authority.
        let openCodeParameters: OpenCodeACPModelParameterSnapshot?
        let openCodeAuthorityWorkspace: String?
        if providerID == .openCode {
            let observation = openCodeModelParameterObservation
            guard let openCodeDiscoveryKey,
                  let currentObservation = observation,
                  openCodeDiscoveryKey == currentObservation.key,
                  // The click is valid only against the authority derived by the SAME single
                  // operation the projection used. A resolution that now fails returns nil and
                  // rejects; a resolved key (which may legitimately hold workspacePath: nil)
                  // must match the observation's key exactly.
                  openCodeDiscoveryKey == openCodeParameterDiscoveryKey(session: session, modelRaw: selectedModelRaw)
            else { return }
            openCodeParameters = currentObservation
            openCodeAuthorityWorkspace = currentObservation.key.workspacePath
        } else {
            openCodeParameters = nil
            openCodeAuthorityWorkspace = nil
        }

        guard let parameterSet = ACPModelParameterResolver.parameterSet(
            providerID: providerID,
            selectedModelRaw: selectedModelRaw,
            workspacePath: providerID == .openCode
                ? openCodeAuthorityWorkspace
                : (try? effectiveWorkspacePath(for: session)) ?? workspacePathProvider(),
            openCodeParameters: openCodeParameters
        )
        else { return }
        guard ACPModelParameterIdentity.canonicalBaseModelRaw(target.baseModelRaw, providerID: providerID)
            == ACPModelParameterIdentity.canonicalBaseModelRaw(selectedModelRaw, providerID: providerID)
        else { return }
        guard let definition = parameterSet.definition(configID: target.configID),
              let choice = definition.choice(matching: target.valueRaw)
        else { return }

        let selection = ACPModelParameterSelection(
            providerID: providerID,
            baseModelRaw: parameterSet.baseModelRaw,
            kind: definition.kind,
            configID: definition.configID,
            valueRaw: choice.rawValue
        )
        session.recordAcceptedACPModelParameterWrite([selection])
        let updatedSelections = ACPModelParameterSelection.normalized(
            session.acpModelParameterSelections + [selection]
        )
        guard updatedSelections != session.acpModelParameterSelections else { return }
        session.acpModelParameterSelections = updatedSelections
        session.isDirty = true
        persistenceRuntime.scheduleSave(for: session.tabID)
        syncComposerUIState()
        syncRunInteractionUIState()
    }

    func clearCursorModelParameter(_ identity: ACPModelParameterIdentity) {
        guard selectedAgent == .cursor, identity.providerID == .cursor,
              identity.canonicalBaseModelRaw == ACPModelParameterIdentity.canonicalBaseModelRaw(selectedModelRaw, providerID: .cursor),
              let session = activeSession, !session.runState.isActive,
              !isMCPControlled(tabID: session.tabID)
        else { return }
        var clearedModel: String?
        if let specifier = try? CursorAIModelCatalog.ModelSpecifier(raw: selectedModelRaw), !specifier.overrides.isEmpty,
           let definition = ACPModelParameterResolver.parameterSet(providerID: .cursor, selectedModelRaw: selectedModelRaw)?.definition(kind: identity.kind)
        {
            clearedModel = specifier.replacing(configID: definition.configID, valueRaw: nil)
        }
        session.recordAcceptedACPModelParameterWrite(ACPModelParameterResolver.effectiveSelections(providerID: .cursor, selectedModelRaw: selectedModelRaw, persistedSelections: session.acpModelParameterSelections).filter { $0.identity == identity })
        let updated = session.acpModelParameterSelections.filter { $0.identity != identity }
        guard updated != session.acpModelParameterSelections || (clearedModel != nil && clearedModel != selectedModelRaw) else { return }
        if let clearedModel {
            // Removing an override is not a new model selection. Preserve the same base model
            // even if connectivity changed while this menu was open.
            isRestoringState = true
            selectedModelRaw = clearedModel
            isRestoringState = false
            session.selectedModelRaw = clearedModel
            persistLastUsedModelIfNeeded(agent: .cursor, modelRaw: clearedModel)
        }
        session.acpModelParameterSelections = updated
        session.isDirty = true
        persistenceRuntime.scheduleSave(for: session.tabID)
        syncComposerUIState()
        syncRunInteractionUIState()
    }

    /// Persist the last-used model for a given agent to UserDefaults.
    private static func persistModelForAgent(agentRaw: String, modelRaw: String) {
        var dict = UserDefaults.standard.dictionary(forKey: lastUsedModelsByAgentKey) as? [String: String] ?? [:]
        dict[agentRaw] = modelRaw
        UserDefaults.standard.set(dict, forKey: lastUsedModelsByAgentKey)
    }

    /// Read the last-used model for a given agent from UserDefaults.
    private static func lastUsedModelRaw(forAgentRaw agentRaw: String) -> String? {
        let dict = UserDefaults.standard.dictionary(forKey: lastUsedModelsByAgentKey) as? [String: String]
        return dict?[agentRaw]
    }

    func remoteDefaultSelection() -> AgentSessionResolvedConfiguration {
        let savedAgentRaw = UserDefaults.standard.string(forKey: Self.lastUsedAgentKey)
        let savedModelRaw = savedAgentRaw.flatMap { Self.lastUsedModelRaw(forAgentRaw: $0) }
        let normalized = normalizedSelection(agentRaw: savedAgentRaw, modelRaw: savedModelRaw)
        let discoveryAgent = remoteSelectableDiscoveryAgent(for: normalized.agent)
        let discoveryModel = discoveryAgent.flatMap {
            Self.discoveryModel(matching: normalized.modelRaw, in: $0)
        }
        let preferredEffort = normalized.agent == .codexExec
            ? CodexAgentToolPreferences.lastUsedReasoningEffort(forModelRaw: normalized.modelRaw)?.rawValue
            : nil
        return AgentSessionResolvedConfiguration(
            agentRaw: normalized.agent.rawValue,
            modelRaw: discoveryModel?.id ?? normalized.modelRaw,
            reasoningEffortRaw: discoveryModel.flatMap {
                try? Self.resolveRemoteReasoningEffort(for: $0, agent: normalized.agent, currentEffort: preferredEffort)
            }
        )
    }

    /// Read the defaults used by a fresh window without borrowing a historical foreground tab.
    /// Catalog inputs may come from a donor, but this function never changes its selection.
    static func freshComposerSelection(
        defaults: UserDefaults = .standard,
        availability: AgentModelCatalog.AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> AgentModelCatalog.NormalizedAgentSelection {
        let agent = defaults.string(forKey: lastUsedAgentKey) ?? AgentProviderKind.claudeCode.rawValue
        let models = defaults.dictionary(forKey: lastUsedModelsByAgentKey) as? [String: String]
        return AgentModelCatalog.normalizeSelection(
            agentRaw: agent, modelRaw: models?[agent], availability: availability,
            codexDynamicModels: codexDynamicModels, preserveUnavailableAgent: true
        )
    }

    private func restoreLastUsedAgentSelectionIfNeeded() {
        guard let savedAgentRaw = UserDefaults.standard.string(forKey: Self.lastUsedAgentKey) else { return }
        let savedModelRaw = Self.lastUsedModelRaw(forAgentRaw: savedAgentRaw)
        let normalized = normalizedSelection(
            agentRaw: savedAgentRaw,
            modelRaw: savedModelRaw,
            preserveUnavailableAgent: true
        )
        isRestoringState = true
        selectedAgent = normalized.agent
        selectedModelRaw = normalized.modelRaw
        isRestoringState = false
    }

    private func persistLastUsedModelIfNeeded(agent: AgentProviderKind, modelRaw: String) {
        guard usesProductionAgentDefaultsAndModelPolling else { return }
        guard shouldPersistLastUsedModel(agent: agent, modelRaw: modelRaw) else { return }
        Self.persistModelForAgent(agentRaw: agent.rawValue, modelRaw: modelRaw)
    }

    private func shouldPersistLastUsedModel(agent: AgentProviderKind, modelRaw: String) -> Bool {
        true
    }

    func selectReasoningEffort(_ effort: CodexReasoningEffort?) {
        selectedReasoningEffortRaw = effort?.rawValue
    }

    func reasoningEffortOptionsForCurrentSelection() -> [CodexReasoningEffort] {
        codexCoordinator.reasoningEffortOptions(
            forModelRaw: selectedModelRaw,
            agentKind: selectedAgent,
            precomputedOptions: cachedCollapsedCodexOptions.isEmpty ? nil : cachedCollapsedCodexOptions
        )
    }

    func updateCodexDynamicModels(_ models: [CodexAppServerClient.RemoteModel]) {
        if codexDynamicModels != models {
            codexDynamicModels = models
            // Rebuild the collapsed option cache eagerly (off the render path) so
            // that reasoningEffortOptionsForCurrentSelection() is cheap in SwiftUI bodies.
            cachedCollapsedCodexOptions = codexCoordinator.modelOptions(
                for: .codexExec,
                codexDynamicModels: models
            )
            syncComposerUIState()
        }
        // Note: Registry updates are owned exclusively by CodexModelPollingService.
        // Do NOT call AgentModelCatalogRuntime.shared.codexRegistry.updateLiveModels() here.
    }

    func applyCodexSelectionToBindings(modelRaw: String, reasoningEffortRaw: String?) {
        isRestoringState = true
        selectedModelRaw = modelRaw
        selectedReasoningEffortRaw = reasoningEffortRaw
        isRestoringState = false
        syncComposerUIState()
    }

    func setAgentRunActive(_ tabID: UUID, isActive: Bool) {
        let session = session(for: tabID, createIfNeeded: false)
        if let session { AgentSessionPresentationRuntime.applyRunActivity(to: session, isActive: isActive) }
        publishAgentRunActivity(tabID: tabID, session: session, isActive: isActive)
    }

    private func publishAgentRunActivity(tabID: UUID, session: TabSession?, isActive: Bool) {
        if isActive {
            tabsWithActiveAgentRun.insert(tabID)
            // A new/resumed run clears any stale "completed in background"
            // badge the user hasn't acknowledged yet. The run-state transition
            // observer also handles this on .running, but some provider paths
            // call setAgentRunActive(true) before session.runState has been
            // observed by the sidebar — clearing here keeps the two in sync.
            acknowledgeSidebarRunAttention(tabID: tabID)
        } else {
            tabsWithActiveAgentRun.remove(tabID)
            // Intentionally do NOT clear/mark attention here. Provider paths
            // sometimes call setAgentRunActive(false) before session.runState
            // has been mutated to its terminal/waiting value — detection must
            // happen from the run-state transition observer instead, which
            // runs when the new runState is actually visible on the session.
        }
        publishActiveAgentRunStartedAt(for: tabID, session: session)
        syncComposerUIState()
    }

    /// Applies run-activity projection only to the exact supplied session.
    /// A recycled tab identifier must not let a predecessor update its successor.
    func setAgentRunActive(_ session: TabSession, isActive: Bool) {
        AgentSessionPresentationRuntime.applyRunActivity(to: session, isActive: isActive)
        guard sessions[session.tabID] === session else { return }
        publishAgentRunActivity(tabID: session.tabID, session: session, isActive: isActive)
    }

    private func synchronizeRunPresentationAttachments(previous: [UUID: TabSession]) {
        for (tabID, session) in previous where sessions[tabID] !== session {
            if let attachment = runPresentationAttachments.removeValue(forKey: ObjectIdentifier(session)) {
                runtimeSessionStore.presentation.detach(attachment)
            }
        }
        guard !hasPreparedForWindowClose, !hasDetachedClosingPresentation else { return }
        let host = runtimeHost
        host.scope.installDetachedNotificationSink(routeID: host.routeID)
        for (tabID, session) in sessions where previous[tabID] !== session {
            let sink = AgentSessionPresentationRuntime.Sink(
                activityChanged: { [weak self] session, isActive in
                    guard let self, sessions[session.tabID] === session else { return }
                    publishAgentRunActivity(tabID: session.tabID, session: session, isActive: isActive)
                },
                refresh: { [weak self] session, urgent, scope in
                    guard let self, sessions[session.tabID] === session else { return }
                    requestUIRefresh(tabID: session.tabID, urgent: urgent, scope: scope)
                },
                turnComplete: { [weak self] session in
                    guard let self, sessions[session.tabID] === session else { return }
                    notifyAgentTurnComplete(for: session)
                },
                turnFailed: { [weak self] session, error in
                    guard let self, sessions[session.tabID] === session else { return }
                    notifyAgentTurnFailed(for: session, errorText: error)
                },
                assistantDelta: { [weak self] session, revision, generation in
                    guard let self, sessions[session.tabID] === session else { return }
                    requestAssistantPresentationRefresh(session: session, sourceItemsRevision: revision, flushGeneration: generation)
                },
                derivedTranscript: { [weak self] session in
                    guard let self, sessions[session.tabID] === session else { return }
                    publishDerivedTranscriptState(for: session)
                },
                prepareTerminal: { [weak self] session in
                    guard let self, sessions[session.tabID] === session else { return }
                    removePendingUIRefresh(for: session.tabID)
                },
                composerClaim: { [weak self] session in
                    guard let self, sessions[session.tabID] === session, currentTabID == session.tabID else { return }
                    syncComposerUIState(tabID: session.tabID)
                },
                composerStartWithdrawal: { [weak self] session, attemptID in
                    guard let self, sessions[session.tabID] === session else { return }
                    finishWithdrawnComposerSubmission(session: session, attemptID: attemptID)
                },
                binding: { [weak self] session in
                    guard let self, sessions[session.tabID] === session else { return }
                    updateBindingsFromSession(session)
                },
                interaction: { [weak self] session in
                    guard let self, sessions[session.tabID] === session, currentTabID == session.tabID else { return }
                    syncRunInteractionUIState()
                },
                elapsedTime: { [weak self] session in
                    guard let self, sessions[session.tabID] === session else { return }
                    publishActiveAgentRunStartedAt(for: session.tabID, session: session)
                },
                runState: { [weak self] session in
                    guard let self, sessions[session.tabID] === session else { return }
                    republishTranscriptPresentationForRunStateChangeIfNeeded(session)
                },
                oversightBinding: { [weak self] session in
                    self?.agentSessionLinkRepaintCurrentPillIfOwned(session)
                },
                oversightProjection: { [weak self] session in
                    guard let self, sessions[session.tabID] === session else { return }
                    agentSessionLinkProjectionDidChange()
                },
                oversightPolicy: { [weak self] session in
                    self?.agentSessionLinkWakePolicyDidChange(session)
                },
                permissions: { [weak self] session in
                    guard let self, sessions[session.tabID] === session, currentTabID == session.tabID else { return }
                    refreshAutoEditPermissionGuidanceForActiveSession()
                },
                providerSwitchSummary: { [weak self] tabID in
                    guard let self, let session = sessions[tabID] else { return }
                    providerSwitchGenerationSettled(session)
                },
                worktreeOperations: { [weak self] session in
                    guard let self, sessions[session.tabID] === session else { return }
                    publishWorktreeMergeOperationsChange(in: session)
                },
                draftChanged: { [weak self] session, previousText in
                    guard let self, sessions[session.tabID] === session else { return }
                    publishDraftTextChange(tabID: session.tabID, previousText: previousText, session: session)
                },
                draftRestored: { [weak self] session, event in
                    guard let self, sessions[session.tabID] === session else { return }
                    publishDraftRestoration(event)
                },
                modelConfiguration: { [weak self] session, selection in
                    self?.publishSessionLinkModelConfiguration(session, selection: selection)
                },
                reasoningEffort: { [weak self] session in
                    guard let self, sessions[session.tabID] === session, currentTabID == session.tabID else { return }
                    let restoring = isRestoringState
                    isRestoringState = true
                    defer { isRestoringState = restoring }
                    selectedReasoningEffortRaw = session.selectedReasoningEffortRaw
                },
                mcpControl: { [weak self] session, controlled in
                    guard let self, sessions[session.tabID] === session else { return }
                    if controlled { mcpControlledTabIDs.insert(session.tabID) }
                    else { mcpControlledTabIDs.remove(session.tabID) }
                    if session.tabID == currentTabID { updateBindingsFromSession(session) }
                },
                hydration: { [weak self] session, event in
                    guard let self, sessions[session.tabID] === session else { return }
                    switch event {
                    case let .sortDate(date):
                        if let date { sessionIndexStore.setSortDate(date, forTabID: session.tabID) }
                        else { sessionIndexStore.removeSortDate(forTabID: session.tabID) }
                    case let .restored(entry):
                        if session.tabID == currentTabID {
                            applyCodexSelectionToBindings(
                                modelRaw: session.selectedModelRaw,
                                reasoningEffortRaw: session.selectedReasoningEffortRaw
                            )
                        }
                        applyLocalSessionIndexUpsert(entry)
                    }
                },
                saveCommitted: { [weak self, weak host] session, receipt, count in
                    guard let self, let host, runtimeHost === host, sessions[session.tabID] === session,
                          !hasDetachedClosingPresentation, !hasPreparedForWindowClose else { return }
                    publishSessionSave(session, receipt: receipt, canonicalItemCount: count)
                },
                isAvailable: { [weak self] in self != nil }
            )
            let identity = ObjectIdentifier(session)
            if let activation = host.workspaceActivation, let sessionID = session.activeAgentSessionID {
                guard let destination = sessionIndexOwner,
                      destination.workspaceID == activation.key.owner.workspaceID,
                      !host.scope.presentation.hasPresenter(for: session),
                      case let .unique(writer) = host.scope.resolveWriter(sessionID: sessionID),
                      writer.scope === host.scope, writer.session === session
                else { continue }
                let writerIdentity = writer.identity
                runPresentationAttachments[identity] = host.scope.presentation.attachCurrent(
                    session, sink: sink, isDestinationCurrent: { [weak self, weak host, weak session] in
                        guard let self, let host, let session, runtimeHost === host,
                              !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
                              sessions[tabID] === session, sessionIndexStore.isOwnerCurrent(destination),
                              host.workspaceActivation?.owns(scope: host.scope, route: host.route) == true,
                              host.scope.holdsPresentationIncarnation(of: writerIdentity, session: session)
                        else { return false }
                        return true
                    }, seed: { [weak self] session in
                        self?.seedAttachedRunPresentation(session)
                    }
                )
            } else {
                runPresentationAttachments[identity] = host.scope.presentation.attach(session, sink: sink)
            }
        }
    }

    private func seedAttachedRunPresentation(_ session: TabSession) {
        let tabID = session.tabID
        if session.runState.isActive { tabsWithActiveAgentRun.insert(tabID) }
        else { tabsWithActiveAgentRun.remove(tabID) }
        if session.mcpControlContext != nil { mcpControlledTabIDs.insert(tabID) }
        else { mcpControlledTabIDs.remove(tabID) }
        publishActiveAgentRunStartedAt(for: tabID, session: session)
        publishDerivedTranscriptState(for: session)
    }

    private func detachRunPresentation() {
        for attachment in runPresentationAttachments.values {
            runtimeSessionStore.presentation.detach(attachment)
        }
        runPresentationAttachments.removeAll()
    }

    private func publishActiveAgentRunStartedAt(for tabID: UUID, session: TabSession?) {
        let nextStartedAt = session?.activeAgentRunStartedAt
        if tabID == currentTabID, activeAgentRunStartedAt != nextStartedAt {
            activeAgentRunStartedAt = nextStartedAt
        }
    }

    func modelDisplayName(
        rawModel: String,
        agentKind: AgentProviderKind
    ) -> String {
        codexCoordinator.selectedModelDisplayName(
            rawModel: rawModel,
            agentKind: agentKind,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels
        )
    }

    func inputBarModelDisplayName(
        rawModel: String,
        agentKind: AgentProviderKind
    ) -> String {
        AgentModelCatalog.displayName(
            for: rawModel,
            agentKind: agentKind,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels,
            includeEffortSuffix: false
        )
    }

    var agentAvailabilityContext: AgentModelCatalog.AvailabilityContext {
        promptManager?.apiSettingsViewModel?.agentModeAvailabilityContext ?? .current
    }

    var modelRouterAvailabilityContext: AgentModelCatalog.AvailabilityContext {
        promptManager?.apiSettingsViewModel?.modelRouterAvailabilityContext ?? .current
    }

    var hasAvailableAgentProviders: Bool {
        !availableAgents.isEmpty
    }

    var isSelectedAgentAvailable: Bool {
        AgentModelCatalog.isAgentAvailable(selectedAgent, availability: agentAvailabilityContext)
    }

    var canSendWithCurrentProvider: Bool {
        isSelectedAgentAvailable
            && !(selectedAgent == .codexExec && CodexManagedSessionFence.shared.isFenced)
    }

    var unavailableSelectedAgentMessage: String? {
        guard !isSelectedAgentAvailable else { return nil }
        return unavailableAgentMessage(for: selectedAgent)
    }

    private func unavailableAgentMessage(for agent: AgentProviderKind) -> String {
        if hasAvailableAgentProviders {
            return "\(agent.displayName) is not connected. Fork or start a new chat to switch providers, or connect it in Settings."
        }
        return "Connect a CLI provider in Settings before starting Agent Mode."
    }

    private func isModelRawValid(
        _ rawModel: String,
        for agent: AgentProviderKind
    ) -> Bool {
        AgentModelCatalog.isValid(
            rawModel: rawModel,
            for: agent,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels
        )
    }

    func defaultModelRaw(for agent: AgentProviderKind) -> String {
        AgentModelCatalog.defaultModelRaw(for: agent, availability: agentAvailabilityContext, codexDynamicModels: codexDynamicModels)
    }

    private func normalizedSelection(
        agentRaw: String?,
        modelRaw: String?,
        preserveUnavailableAgent: Bool = false
    ) -> AgentModelCatalog.NormalizedAgentSelection {
        AgentModelCatalog.normalizeSelection(
            agentRaw: agentRaw,
            modelRaw: modelRaw,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels,
            preserveUnavailableAgent: preserveUnavailableAgent
        )
    }

    private func refreshAvailableAgents() {
        availableAgents = AgentModelCatalog.selectableAgents(availability: agentAvailabilityContext)
        syncComposerUIState()
    }

    private func handleAgentProviderAvailabilityChanged() {
        refreshAvailableAgents()
        if let activeSession,
           activeSession.runState.isActive || activeSession.isProviderSelectionLocked
        {
            return
        }
        let normalized = normalizedSelection(agentRaw: selectedAgent.rawValue, modelRaw: selectedModelRaw)
        guard normalized.agent != selectedAgent || normalized.modelRaw.caseInsensitiveCompare(selectedModelRaw) != .orderedSame else {
            return
        }
        isRestoringState = true
        selectedAgent = normalized.agent
        selectedModelRaw = normalized.modelRaw
        isRestoringState = false
        if let session = activeSession {
            session.selectedAgent = normalized.agent
            session.selectedModelRaw = normalized.modelRaw
            codexCoordinator.normalizeCodexSelectionForSession(session, preservingExplicitEffort: false)
            persistenceRuntime.scheduleSave(for: session.tabID)
        }
        updateDynamicModelPolling()
        syncAllActiveUIState()
    }

    private func updateDynamicModelPolling(startCursorPolling: Bool = true) {
        guard usesProductionAgentDefaultsAndModelPolling else { return }
        codexCoordinator.updateCodexModelPolling()
        updateOpenCodeModelPolling()
        updateCursorModelPolling(startPolling: startCursorPolling)
        updateGrokBuildModelPolling(startPolling: startCursorPolling)
        updateAntigravityModelPolling(startPolling: startCursorPolling)
    }

    private func updateOpenCodeModelPolling() {
        if selectedAgent == .openCode {
            startOpenCodeModelsSubscriptionIfNeeded()
        } else {
            stopOpenCodeModelsSubscription()
        }
    }

    private func makeACPModelsSubscription(
        for agent: AgentProviderKind,
        subscribe: @escaping @Sendable (String?) async -> AsyncStream<some Sendable>
    ) -> Task<Void, Never> {
        let workspacePath = workspacePathProvider()
        return Task { [weak self, workspacePath] in
            let stream = await subscribe(workspacePath)
            for await _ in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    acpDynamicModelRevision &+= 1
                    syncSelectedACPModelFromRegistryIfNeeded(for: agent)
                    syncComposerUIState()
                }
            }
        }
    }

    private func startOpenCodeModelsSubscriptionIfNeeded() {
        guard openCodeModelsSubscriptionTask == nil else { return }
        openCodeModelsSubscriptionTask = makeACPModelsSubscription(for: .openCode) { workspacePath in
            await OpenCodeACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
        }
    }

    private func stopOpenCodeModelsSubscription() {
        openCodeModelsSubscriptionTask?.cancel()
        openCodeModelsSubscriptionTask = nil
        cancelOpenCodeModelParameterObservation()
    }

    // MARK: - Demand-scoped OpenCode model-parameter observation

    //
    // The view model (not the polling actor) owns interest in the composer's displayed target.
    // Reconcile before publishing committed composer state, including restored bindings and
    // automatic model adoption. An unchanged tab + canonical discovery key keeps its subscription;
    // a changed target cancels + clears synchronously before acquisition. Deliveries must still
    // match the captured target and generation, so stale streams cannot overwrite newer state.
    //
    // The workspace key uses the same source that builds that tab's run request
    // (`effectiveWorkspacePath(for:)` — worktree bindings with the workspace fallback), not the
    // polling service's preferred workspace.
    //
    // Acquisition, the projection, and the setter all derive their authority through ONE
    // operation (`openCodeParameterDiscoveryKey`), so they can never disagree: a resolution
    // failure returns no key and every consumer withholds authority identically, while a
    // resolved key may legitimately carry `workspacePath: nil` (no binding, no fallback)
    // without being confused with "resolution failed".

    /// The single authority derivation for OpenCode model-parameter acquisition, rendering, and
    /// selection. Returns `nil` when the session's effective workspace fails to resolve —
    /// withholding authority rather than discovering from a fallback root — so a failed
    /// resolution is never collapsed into the (legitimate) nil-workspace key. A non-nil key is a
    /// successful resolution that may still hold `workspacePath: nil` as a distinct context.
    /// Internal (not `private`) so the `+ComposerUI` extension can project the same key.
    func openCodeParameterDiscoveryKey(session: TabSession?, modelRaw: String) -> OpenCodeACPModelParameterKey? {
        let workspacePath: String?
        if let session {
            do {
                workspacePath = try effectiveWorkspacePath(for: session)
            } catch {
                return nil
            }
        } else {
            workspacePath = workspacePathProvider()
        }
        return OpenCodeACPModelParameterKey(workspacePath: workspacePath, modelRaw: modelRaw)
    }

    func reconcileOpenCodeModelParameterObservation() {
        guard usesProductionAgentDefaultsAndModelPolling, !isRestoringState else { return }
        // The catalogue subscription owns the polling lifetime. Composer refreshes after a
        // stop (mode exit, workspace switch, window close) must not restart discovery.
        guard openCodeModelsSubscriptionTask != nil,
              selectedAgent == .openCode,
              let tabID = currentTabID,
              // Trim to agree with the probe view, which trims before building its key. A
              // whitespace-only model would otherwise pass here and fail inside discovery,
              // leaving the control silently absent rather than unavailable.
              !selectedModelRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let key = openCodeParameterDiscoveryKey(session: sessions[tabID], modelRaw: selectedModelRaw)
        else {
            cancelOpenCodeModelParameterObservation()
            return
        }
        guard openCodeModelParameterObservationTarget?.tabID != tabID
            || openCodeModelParameterObservationTarget?.key != key
        else { return }

        cancelOpenCodeModelParameterObservation()
        openCodeModelParameterObservationTarget = (tabID, key)
        let generation = openCodeModelParameterObservationGeneration
        let modelRaw = selectedModelRaw
        let workspacePath = key.workspacePath
        let streamProvider = openCodeModelParameterStreamProvider
        openCodeModelParameterObservationTask = Task { [weak self, workspacePath, modelRaw] in
            let stream = await streamProvider(workspacePath, modelRaw)
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                let matches = await MainActor.run { [weak self] () -> Bool in
                    guard let self,
                          openCodeModelParameterObservationGeneration == generation,
                          currentTabID == tabID,
                          selectedAgent == .openCode,
                          openCodeModelParameterObservationTarget?.key == key
                    else { return false }
                    // Same construction as acquisition: a resolved key (possibly nil-workspace)
                    // matches; a resolution that would now fail yields no key and rejects.
                    guard snapshot.key == key,
                          key == openCodeParameterDiscoveryKey(session: sessions[tabID], modelRaw: selectedModelRaw)
                    else { return false }
                    openCodeModelParameterObservation = snapshot
                    return true
                }
                // A rejected delivery rejects only this snapshot, never the subscription. The
                // loop's exit conditions are cancellation and stream termination (checked
                // above); a stale task exits via `guard !Task.isCancelled` on the next event, so
                // `continue` leaks nothing. Using `return` here would let one stray or late
                // foreign snapshot permanently kill an otherwise unchanged subscription.
                guard matches else { continue }
                await MainActor.run { [weak self] in
                    self?.syncComposerUIState()
                }
            }
        }
    }

    private func cancelOpenCodeModelParameterObservation() {
        openCodeModelParameterObservationTarget = nil
        openCodeModelParameterObservationTask?.cancel()
        openCodeModelParameterObservationTask = nil
        openCodeModelParameterObservation = nil
        openCodeModelParameterObservationGeneration &+= 1
    }

    #if DEBUG
        /// Test support: install a demand-scoped OpenCode model-parameter observation directly,
        /// synchronously, bypassing the async subscription stream. Picker/selection tests use
        /// this to drive `acpModelParameterControls` and the setter without a live ACP process.
        /// `nil` clears any observation.
        func test_setOpenCodeModelParameterObservation(_ observation: OpenCodeACPModelParameterSnapshot?) {
            cancelOpenCodeModelParameterObservation()
            openCodeModelParameterObservation = observation
            // Stamp the observation's identity so a later composer publish reconciles to a no-op
            // instead of cancelling the injection. Without this the seam only survives while
            // production polling happens to be disabled — an invariant every test using it would
            // otherwise have to know and preserve.
            if let observation, let tabID = currentTabID {
                openCodeModelParameterObservationTarget = (tabID, observation.key)
            }
        }
    #endif

    private func updateCursorModelPolling(startPolling: Bool = true) {
        guard selectedAgent == .cursor else {
            stopCursorModelsSubscription()
            return
        }
        guard startPolling,
              AgentModelCatalog.isAgentAvailable(.cursor, availability: agentAvailabilityContext)
        else {
            return
        }
        startCursorModelsSubscriptionIfNeeded()
    }

    private func startCursorModelsSubscriptionIfNeeded() {
        guard cursorModelsSubscriptionTask == nil else { return }
        cursorModelsSubscriptionTask = makeACPModelsSubscription(for: .cursor) { workspacePath in
            await CursorACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
        }
    }

    private func stopCursorModelsSubscription() {
        cursorModelsSubscriptionTask?.cancel()
        cursorModelsSubscriptionTask = nil
    }

    private func updateGrokBuildModelPolling(startPolling: Bool = true) {
        guard selectedAgent == .grokBuild else {
            stopGrokBuildModelsSubscription()
            return
        }
        guard startPolling,
              AgentModelCatalog.isAgentAvailable(.grokBuild, availability: agentAvailabilityContext)
        else {
            return
        }
        startGrokBuildModelsSubscriptionIfNeeded()
    }

    private func startGrokBuildModelsSubscriptionIfNeeded() {
        guard grokBuildModelsSubscriptionTask == nil else { return }
        grokBuildModelsSubscriptionTask = makeACPModelsSubscription(for: .grokBuild) { workspacePath in
            await GrokBuildACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
        }
    }

    private func stopGrokBuildModelsSubscription() {
        grokBuildModelsSubscriptionTask?.cancel()
        grokBuildModelsSubscriptionTask = nil
    }

    private func updateAntigravityModelPolling(startPolling: Bool = true) {
        guard selectedAgent == .antigravity else { antigravityModelsSubscriptionTask?.cancel()
            antigravityModelsSubscriptionTask = nil
            return
        }
        guard startPolling, AgentModelCatalog.isAgentAvailable(.antigravity, availability: agentAvailabilityContext) else { return }
        guard antigravityModelsSubscriptionTask == nil else { return }
        antigravityModelsSubscriptionTask = makeACPModelsSubscription(for: .antigravity) { workspacePath in
            await AntigravityACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
        }
    }

    private func syncSelectedACPModelFromRegistryIfNeeded(for agent: AgentProviderKind) {
        guard Self.shouldAdoptDiscoveredPreferredModel(for: agent) else { return }
        guard selectedAgent == agent,
              let providerID = agent.acpProviderID,
              let snapshot = AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshot(for: providerID),
              let preferredModelRaw = snapshot.preferredModelRaw
        else {
            return
        }

        let trimmedSelection = selectedModelRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedIsDefault = trimmedSelection.isEmpty
            || trimmedSelection.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) == .orderedSame
        let selectedOption = snapshot.option(matching: selectedModelRaw)
        let selectedIsPlaceholder = selectedIsDefault || selectedOption?.isPlaceholderDefault == true
        guard selectedIsPlaceholder else { return }
        guard selectedModelRaw.caseInsensitiveCompare(preferredModelRaw) != .orderedSame else { return }

        isRestoringState = true
        selectedModelRaw = preferredModelRaw
        if let session = activeSession, session.selectedAgent == agent {
            session.selectedModelRaw = preferredModelRaw
            codexCoordinator.normalizeCodexSelectionForSession(session, preservingExplicitEffort: true)
            persistenceRuntime.scheduleSave(for: session.tabID)
        }
        isRestoringState = false
        persistLastUsedModelIfNeeded(agent: agent, modelRaw: preferredModelRaw)
    }

    private nonisolated static func shouldAdoptDiscoveredPreferredModel(
        for agent: AgentProviderKind
    ) -> Bool {
        // Grok's default sends no model mutation. Cursor's release catalog is the
        // selection authority, while discovery only reconciles runtime capabilities.
        agent != .grokBuild && agent != .cursor
    }

    #if DEBUG
        @_spi(TestSupport)
        public nonisolated static func test_shouldAdoptDiscoveredPreferredModel(
            for agent: AgentProviderKind
        ) -> Bool {
            shouldAdoptDiscoveredPreferredModel(for: agent)
        }
    #endif

    // MARK: - Initialization

    private weak var oracleViewModel: OracleViewModel?
    var repromptService: AgentRepromptService?
    let repromptUIStore = AgentRepromptUIStore()
    /// Unsaved tabs without a workspace keep activation only for this window.
    var unscopedRepromptEnabled = false
    var repromptDispatchTexts: [UUID: String] = [:]
    var repromptDispatchOriginals: [UUID: String] = [:]
    /// One preparation per composer tab, so a rewrite outlives a switch to another session.
    var repromptOperations: [UUID: AgentRepromptOperation] = [:]
    /// The preparation owned by the visible composer.
    var repromptOperation: AgentRepromptOperation? {
        currentTabID.flatMap { repromptOperations[$0] }
    }

    var repromptSpeculations: [UUID: RepromptSpeculation] = [:]
    var repromptAudits: [UUID: AgentAutomationTurnAudit.Reprompt] = [:]
    var repromptAvailability: ((AIModel) -> Bool)?
    var repromptDefaultModel: (provider: AgentProviderKind?, model: AIModel)?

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
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    ) {
        self.windowID = windowID
        self.runtimeHost = runtimeHost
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
        installLegacyLinkExecution()
        configureCodexRuntime(codexCoordinator)
        observeCodexComputerUseSetting()
        claudeCoordinator.installHostCapabilities(
            makeClaudeCoordinatorHostCapabilities(),
            providerBindingService: providerBindingService
        )
        mcpServer.registerAgentWorktreeBindingsProvider { [weak self] sessionID, tabID in
            guard let self else { return .unavailable }
            return worktreeBindingState(forAgentSessionID: sessionID, tabID: tabID)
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
        modelRouterRuntime?.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.handleModelRouterRuntimeChanged() }
            .store(in: &cancellables)
        modelRouterSettingsStore.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    await Task.yield()
                    self?.syncAllActiveUIState()
                }
            }
            .store(in: &cancellables)
        updateDynamicModelPolling(startCursorPolling: false)
        syncAllActiveUIState()
        scheduleInitialSkillCatalogRefresh()
        sessionIndexStore.delegate = self
        workspaceSwitchProvider.delegate = self
        _ = runService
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
                toolEndedCount: { [tools = testMCPServer?.toolExecutionRuntime] runID in
                    tools?.toolEndedCount(runID: runID) ?? 0
                },
                hasActiveMCPTools: { [tools = testMCPServer?.toolExecutionRuntime] runID in
                    tools?.hasActiveToolExecutions(runID: runID) ?? false
                },
                hasActiveChildAgentRunWaits: { [tools = testMCPServer?.toolExecutionRuntime] runID in
                    tools?.hasActiveChildAgentRunWaits(runID: runID) ?? false
                },
                autoEffortConfigurationProvider: { [testModelRouterSettingsStore] in testModelRouterSettingsStore.autoEffortConfiguration() }
            )
            runtimeHost = AgentSessionRuntimeHost(
                route: testMCPServer?.routeResources ?? MCPHostRouteResources(identity: .legacyWindow(testWindowID), coordinator: nil),
                codexCoordinator: codexCoordinator, claudeCoordinator: claudeCoordinator,
                providerResources: .init(headless: headlessProviderFactory, acp: acpProviderFactory, controller: acpControllerFactory),
                runRoutingCleaner: mcpRunRoutingCleaner,
                runToolCanceller: mcpRunToolCanceller ?? { [tools = testMCPServer?.toolExecutionRuntime] runID, reason in
                    tools?.cancelActiveToolsForRun(runID: runID, reason: reason) ?? 0
                },
                activeAgentRunWaitDrain: testCodexActiveAgentRunWaitDrain
            )
            self.clearConsumedAttachmentsAfterProviderConsumption = clearConsumedAttachmentsAfterProviderConsumption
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
                return worktreeBindingState(forAgentSessionID: sessionID, tabID: tabID)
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
        openCodeModelsSubscriptionTask?.cancel()
        cursorModelsSubscriptionTask?.cancel()
        skillCatalogDeltaObservationTask?.cancel()
        skillCatalogRefreshDebounceTask?.cancel()
        initialSystemWorkspaceSessionListRefreshDeferralFallbackTask?.cancel()
        sessionListCacheTask?.cancel()
        sessionListCacheGeneration &+= 1
    }

    var linkExecutionRuntime: AgentSessionLinkExecutionRuntime {
        guard let runtime = runtimeSessionStore.linkExecution else {
            preconditionFailure("Link execution must be installed by host composition before presentation.")
        }
        return runtime
    }

    /// Transitional app composition for the scope-owned link executor. Only the remaining
    /// canonical admission/start/switch commands depend on this adapter; inventories, claims,
    /// route proof, wake tasks, snoozes and physical settlement live in the runtime.
    private func installLegacyLinkExecution() {
        _ = persistenceRuntime
        _ = attachmentRuntime
        _ = mcpRuntime
        _ = draftRuntime
        let runtime = runtimeSessionStore.makeLinkExecution(routeID: windowID, commands: .init(
            isAvailable: { [weak self] in self != nil },
            modelAvailability: { [weak apiSettings = promptManager?.apiSettingsViewModel] in apiSettings?.agentAvailability },
            workspaceID: { [weak self] session in
                guard let self, sessions[session.tabID] === session else { return nil }
                return workspaceManager?.activeWorkspaceID
            },
            input: providerInputRuntime,
            workspacePaths: { [weak self] in self?.runtimeInputWorkspacePaths() ?? [] },
            inputWorkspace: { [weak self] session, _ in self?.runtimeInputWorkspaceSource(session: session) },
            initialThreadInput: { [weak self] session, _ in
                guard let self else { return nil }
                return captureInitialThreadInput(tabID: session.tabID, workspace: runtimeInputWorkspaceSource(session: session))
            },
            modelDisplayName: { [weak self] session in
                self?.inputBarModelDisplayName(rawModel: session.selectedModelRaw, agentKind: session.selectedAgent) ?? session.selectedModelRaw
            },
            start: { [weak self] command, text, attachments, options, outcome, preparation in
                let session = command.writer.session
                guard let self, command.writer.scope === runtimeSessionStore,
                      command.isCurrent, sessions[session.tabID] === session else { return nil }
                return await startAgentRun(
                    tabID: session.tabID,
                    initialMessage: text,
                    attachments: attachments,
                    directStartOptions: options,
                    startOutcome: outcome,
                    providerSwitchPreparation: preparation
                )
            },
            settleSelfCompact: { [weak scope = runtimeSessionStore] session in scope?.linkExecution?.agentSelfCompactSettleStaleParkedNote(session) },
            selfCompactBlocksWake: { [weak scope = runtimeSessionStore] session in scope?.linkExecution?.agentSelfCompactBlocksNotificationWake(session) ?? true },
            selfCompactHoldsWakeAcquisition: { [weak scope = runtimeSessionStore] session in scope?.linkExecution?.agentSelfCompactHoldsWakeAcquisition(session) ?? true },
            managedInputEnvironment: { [weak self] _ in self?.runtimeInputEnvironmentSource() }
        ), diagnostics: catalogDiagnosticsSink)
        runtime.codexCoordinator = codexCoordinator
        runtime.activeMCPToolProbe = { [tools = runtimeHost.route.toolExecutionRuntime] runID in
            tools.hasActiveToolExecutions(runID: runID)
        }
        runtimeSessionStore.worktrees.terminalContinuationLauncher = { [weak self] command, message, options, outcome in
            guard let self, command.isCurrent, command.writer.scope === runtimeSessionStore else {
                outcome.recordStartFailure(message: "The legacy execution host is unavailable.")
                return
            }
            let session = command.writer.session
            #if DEBUG
                if let starter = test_selfWorktreeRelocationContinuationStarter {
                    await starter(session, message)
                    outcome.recordAccepted()
                    return
                }
            #endif
            _ = await startAgentRun(
                tabID: session.tabID, initialMessage: message,
                directStartOptions: options,
                startOutcome: outcome
            )
        }
        runtime.perfRecorder = perfRecorder
    }

    var interactionRuntime: AgentSessionInteractionRuntime {
        let runtime = runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore)
        runtime.observer = codexCoordinator
        runtime.installClaudeCancellationCommands(claudeCoordinator)
        _ = persistenceRuntime
        return runtime
    }

    var usageRuntime: AgentSessionUsageRuntime {
        runtimeSessionStore.usage
    }

    var presentationRuntime: AgentSessionPresentationRuntime {
        runtimeSessionStore.presentation
    }

    var streamRuntime: AgentSessionStreamRuntime {
        runtimeSessionStore.stream
    }

    var mcpRuntime: AgentSessionMCPRuntime {
        let runtime = runtimeSessionStore.mcp
        if runtimeHost.workspaceActivation != nil { return runtime }
        if let mcpServer { runtime.installRunRoute(id: windowID, bindings: mcpServer.runRouteBindings) }
        if runtime.workspaceHasProvisionalClaim == nil {
            runtime.workspaceHasProvisionalClaim = { [weak self] workspaceID, sessionID in
                self?.workspaceManager?.hasActiveProvisionalAgentSession(workspaceID: workspaceID, sessionID: sessionID) == true
            }
        }
        if runtime.metadata == nil {
            runtime.metadata = .init(
                sessionName: { [weak self] session, sessionID in
                    guard let self else { return nil }
                    return workspaceManager?.composeTabName(with: session.tabID)
                        ?? ownerValidatedSessionIndex[sessionID]?.name
                },
                parentIsWorktreeBound: { [weak self] sessionID in
                    self?.worktreeBindingState(forAgentSessionID: sessionID).bindings.map { !$0.isEmpty }
                }
            )
            runtime.codexCoordinator = codexCoordinator
            runtime.claudeCoordinator = claudeCoordinator
        }
        return runtime
    }

    func slashSkillSuggestions(for query: String, tabID explicitTabID: UUID? = nil) async -> [MentionSuggestion] {
        let sourceTabID = explicitTabID ?? currentTabID
        let sourceSession = explicitTabID.flatMap { sessions[$0] } ?? (explicitTabID == nil ? activeSession : nil)
        // Workspace search/catalog resources cannot serve a stashed project's tab. Never
        // borrow the foreground project's skills, or materialize a missing session to suggest.
        if explicitTabID != nil {
            guard let sourceSession else { return [] }
            if let bound = sourceSession.persistentSessionBindingIdentity,
               workspaceManager?.activeWorkspaceID != bound.workspaceID { return [] }
        }
        let sourceBinding = sourceSession?.persistentSessionBindingIdentity
        let sourceGeneration = sourceSession?.bindingTransitionGeneration
        let sourceControllerID = sourceSession?.claudeController.map(ObjectIdentifier.init)
        let slashSession: TabSession? = {
            if let sourceSession {
                return sourceSession
            }
            guard explicitTabID == nil, selectedAgent == .codexExec,
                  let tabID = currentTabID
            else {
                return nil
            }
            let ephemeralSession = TabSession(tabID: tabID, perfRecorder: perfRecorder)
            ephemeralSession.selectedAgent = selectedAgent
            ephemeralSession.runState = runState
            return ephemeralSession
        }()
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isExplicitSkillNamespaceQuery = normalizedQuery.hasPrefix("skill:")
        let skillQuery = isExplicitSkillNamespaceQuery
            ? String(query.dropFirst("skill:".count))
            : query
        let agentKind = slashSession?.selectedAgent ?? selectedAgent
        func requestIsCurrent() -> Bool {
            let ownsPresentation = explicitTabID == nil
                ? currentTabID == sourceTabID && activeSession === sourceSession
                : sourceTabID.flatMap { sessions[$0] } === sourceSession
                && sourceSession?.persistentSessionBindingIdentity == sourceBinding
                && sourceSession?.bindingTransitionGeneration == sourceGeneration
                && (sourceBinding == nil || workspaceManager?.activeWorkspaceID == sourceBinding?.workspaceID)
            return ownsPresentation
                && (sourceSession?.selectedAgent ?? selectedAgent) == agentKind
                && sourceSession?.claudeController.map(ObjectIdentifier.init) == sourceControllerID
        }
        var nativeSuggestions = isExplicitSkillNamespaceQuery ? [] : (slashSession.map {
            codexCoordinator.nativeSlashCommandSuggestions(
                for: $0,
                query: query,
                limit: Self.slashSkillSuggestionLimit
            )
        } ?? [])
        if agentKind == .claudeCode, !isExplicitSkillNamespaceQuery {
            let commands = await slashSession?.claudeController?.availableSlashCommands() ?? []
            guard requestIsCurrent() else { return [] }
            let canCompact: Bool = if let slashSession {
                await linkExecutionRuntime.agentSessionLinkCompactSupport(for: slashSession) == .claudeCode
            } else {
                false
            }
            nativeSuggestions = Self.claudeSlashCommandSuggestions(for: query, runtimeCommands: commands, canCompact: canCompact)
        }
        let nativeNames: Set<String> = switch agentKind {
        case .codexExec where slashSession != nil:
            Set(CodexAgentModeCoordinator.NativeSlashCommand.allCases.map { $0.rawValue.lowercased() })
        case .claudeCode:
            [AgentProviderControlCommand.Kind.compact.rawValue]
        default:
            []
        }
        guard requestIsCurrent() else { return [] }
        let nativeCommandOwner = agentKind == .claudeCode ? "Claude Code" : "Codex"
        if explicitTabID == nil {
            await refreshSkillCatalog(force: false, agentKind: agentKind)
        } else {
            await refreshSkillCatalog(force: false, agentKind: agentKind, shouldPublish: requestIsCurrent)
        }
        guard requestIsCurrent() else { return [] }
        // Preserve local-skill precedence for non-compact collisions, even an advertised
        // built-in such as /context. The local row describes what expansion will execute.
        // /compact is the reserved exception, with its skill available as /skill:compact.
        nativeSuggestions.removeAll {
            !nativeNames.contains($0.relativePath.lowercased()) && skillCatalog.contains(name: $0.relativePath)
        }
        let skillLimit = agentKind == .claudeCode
            ? Self.slashSkillSuggestionLimit
            : max(0, Self.slashSkillSuggestionLimit - nativeSuggestions.count)
        let skillSuggestions = skillCatalog.suggestions(prefix: skillQuery, limit: Self.slashSkillSuggestionLimit)
            .prefix(skillLimit)
            .map { suggestion in
                let description = suggestion.description?.trimmingCharacters(in: .whitespacesAndNewlines)
                let baseSubtitle = (description?.isEmpty == false) ? description : nil
                let collidesWithNativeCommand = nativeNames.contains(suggestion.name.lowercased())
                let relativePath = collidesWithNativeCommand ? "skill:\(suggestion.name)" : suggestion.name
                let displayName = collidesWithNativeCommand ? "/skill:\(suggestion.name)" : "/\(suggestion.name)"
                let subtitle = collidesWithNativeCommand
                    ? ["Slash skill — use /skill:\(suggestion.name) to bypass \(nativeCommandOwner) native /\(suggestion.name)", baseSubtitle]
                    .compactMap(\.self)
                    .joined(separator: " — ")
                    : baseSubtitle
                return MentionSuggestion(
                    displayName: displayName,
                    relativePath: relativePath,
                    kind: .skill,
                    subtitle: subtitle
                )
            }
        return agentKind == .claudeCode
            ? Self.mergeClaudeSlashSuggestions(native: nativeSuggestions, skills: skillSuggestions, query: query)
            : nativeSuggestions + skillSuggestions
    }

    /// Use advertised headless commands, not the interactive terminal's command catalog.
    /// A stored provider conversation permits /compact even without a live runtime.
    static func claudeSlashCommandSuggestions(
        for query: String,
        runtimeCommands: [NativeAgentRuntimeSlashCommand],
        canCompact: Bool
    ) -> [MentionSuggestion] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let compact = NativeAgentRuntimeSlashCommand(
            name: AgentProviderControlCommand.Kind.compact.rawValue,
            description: "Compact Claude Code conversation context",
            argumentHint: "",
            builtin: true
        )
        // Honor the runtime's builtin marker when multiple rows share a name. Prefer
        // runtime metadata over the compact fallback so argument hints are not lost.
        let commands = runtimeCommands.filter(\.builtin) + runtimeCommands + (canCompact ? [compact] : [])
        let exactCommands = commands.filter {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedQuery
        }
        let compactCommands = commands.filter { $0.name.lowercased() == compact.name }
        var seen: Set<String> = []
        return (exactCommands + compactCommands + commands).compactMap { command -> MentionSuggestion? in
            let name = command.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedName = name.lowercased()
            guard !name.isEmpty, normalizedName.hasPrefix(normalizedQuery),
                  normalizedName != compact.name || canCompact,
                  seen.insert(normalizedName).inserted
            else { return nil }
            let subtitle = [command.description, command.argumentHint]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " — ")
            return MentionSuggestion(
                displayName: "/\(name)",
                relativePath: name,
                kind: .skill,
                subtitle: subtitle.isEmpty ? nil : subtitle,
                submitsOnExactEnter: (command.builtin || normalizedName == compact.name)
                    && command.argumentHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
        // Apply the cap only after merging with local skills.
    }

    static func mergeClaudeSlashSuggestions(
        native: [MentionSuggestion],
        skills: [MentionSuggestion],
        query: String
    ) -> [MentionSuggestion] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var seen: Set<String> = []
        var merged: [MentionSuggestion] = []
        func append(_ suggestion: MentionSuggestion) {
            if seen.insert(suggestion.relativePath.lowercased()).inserted {
                merged.append(suggestion)
            }
        }
        // Exact matches stay first; interleaving then guarantees skills a share of the menu.
        for suggestion in native + skills where suggestion.relativePath.lowercased() == normalizedQuery {
            append(suggestion)
        }
        for index in 0 ..< max(native.count, skills.count) {
            if native.indices.contains(index) { append(native[index]) }
            if skills.indices.contains(index) { append(skills[index]) }
        }
        return Array(merged.prefix(Self.slashSkillSuggestionLimit))
    }

    func effectiveWorkspacePath(for session: TabSession) throws -> String? {
        try Self.effectiveWorkspacePath(
            for: session,
            fallbackWorkspacePath: workspacePathProvider()
        )
    }

    func codexRuntimeWorkspacePaths(for session: TabSession) throws -> CodexRuntimeWorkspacePaths {
        try Self.codexRuntimeWorkspacePaths(
            for: session,
            fallbackWorkspacePath: workspacePathProvider()
        )
    }

    func primaryExecutionBinding(for session: TabSession) -> AgentSessionWorktreeBinding? {
        Self.primaryExecutionBinding(in: session.worktreeBindings, fallbackWorkspacePath: workspacePathProvider())
    }

    func primaryExecutionWorktreeIndicator(forTabID tabID: UUID) -> AgentWorktreeIndicator? {
        if let session = sessions[tabID], let binding = primaryExecutionBinding(for: session) {
            return AgentWorktreeIndicatorResolver.indicator(for: binding.summary)
        }
        let indicators = AgentWorktreeIndicatorResolver.indicators(for: worktreeBindingSummaries(forTabID: tabID))
        let primaryWorkspacePath = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(workspacePathProvider())
        return primaryWorkspacePath.flatMap { primaryPath in
            indicators.first { AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath($0.logicalRootPath) == primaryPath }
        } ?? (primaryWorkspacePath == nil && indicators.count == 1 ? indicators[0] : nil)
    }

    private static func primaryExecutionBinding(
        in bindings: [AgentSessionWorktreeBinding],
        fallbackWorkspacePath: String?
    ) -> AgentSessionWorktreeBinding? {
        AgentWorktreeRuntimeWorkspaceResolver.primaryExecutionBinding(
            in: bindings,
            fallbackWorkspacePath: fallbackWorkspacePath
        )
    }

    private static func effectiveWorkspacePath(
        for session: TabSession,
        fallbackWorkspacePath: String?
    ) throws -> String? {
        try AgentWorktreeRuntimeWorkspaceResolver.effectiveWorkspacePath(
            bindings: session.worktreeBindings,
            fallbackWorkspacePath: fallbackWorkspacePath
        )
    }

    private static func codexRuntimeWorkspacePaths(
        for session: TabSession,
        fallbackWorkspacePath: String?
    ) throws -> CodexRuntimeWorkspacePaths {
        try AgentWorktreeRuntimeWorkspaceResolver.codexRuntimeWorkspacePaths(
            bindings: session.worktreeBindings,
            fallbackWorkspacePath: fallbackWorkspacePath
        )
    }

    private func currentWorkspacePath() -> String? {
        AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(workspacePathProvider())
    }

    /// Returns all repo paths from the active workspace for skill discovery.
    /// Unlike `currentWorkspacePath()` which returns only the first root,
    /// this returns every loaded root so skills from all directories are discovered.
    private func currentWorkspacePaths() -> [String] {
        guard let paths = workspaceManager?.activeWorkspace?.repoPaths else {
            return currentWorkspacePath().map { [$0] } ?? []
        }
        return paths.compactMap { rawPath in
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return URL(fileURLWithPath: trimmed).standardizedFileURL.path
        }
    }

    private func refreshSkillCatalog(force: Bool, agentKind: AgentProviderKind? = nil, shouldPublish: @MainActor () -> Bool = { true }) async {
        let paths = currentWorkspacePaths()
        let agent = agentKind ?? activeSession?.selectedAgent ?? selectedAgent
        if force {
            await skillCatalog.refresh(workspacePaths: paths, agentKind: agent, shouldPublish: shouldPublish)
            return
        }
        await skillCatalog.refreshIfNeeded(workspacePaths: paths, agentKind: agent, shouldPublish: shouldPublish)
    }

    private func scheduleInitialSkillCatalogRefresh() {
        let catalog = skillCatalog
        let paths = currentWorkspacePaths()
        let agent = activeSession?.selectedAgent ?? selectedAgent
        Task {
            await catalog.refresh(workspacePaths: paths, agentKind: agent)
        }
    }

    private func scheduleSkillCatalogRefresh(agentKind: AgentProviderKind? = nil) {
        let agent = agentKind ?? activeSession?.selectedAgent ?? selectedAgent
        skillCatalog.scheduleRefresh(workspacePaths: currentWorkspacePaths(), agentKind: agent)
    }

    // MARK: - Skill catalog FS-delta filtering

    /// Returns `true` when a workspace file-system delta touches a path relevant to skill discovery.
    private func containsSkillPathDelta(_ event: WorkspaceFileSystemDeltaEvent) -> Bool {
        Self.isSkillCatalogRelevant(relativePath: FileSystemDeltaPreparation.standardizedRelativePath(for: event.delta))
    }

    /// Determines whether a relative path falls within a skill or command directory tree.
    ///
    /// Returns `true` for:
    /// - Any `SKILL.md` file (case-insensitive) under `.agents/skills/` or `.claude/skills/`
    /// - Any immediate child directory of those skill roots (covers directory add/remove
    ///   when the `SKILL.md` delta may arrive separately or be coalesced away)
    /// - Any `.md` file under `.claude/commands/` or `.agents/slash/` (legacy flat commands)
    /// - Any immediate child file/directory of those legacy roots
    private static func isSkillCatalogRelevant(relativePath: String) -> Bool {
        let lower = (
            relativePath.hasPrefix("/")
                ? String(relativePath.dropFirst())
                : relativePath
        ).lowercased()

        // Folder-based skill roots (SKILL.md per subdirectory)
        let skillPrefixes = [".agents/skills/", ".claude/skills/"]
        for prefix in skillPrefixes {
            guard lower.hasPrefix(prefix) else { continue }

            // Any SKILL.md anywhere under the skills tree
            if lower.hasSuffix("/skill.md") {
                return true
            }

            // Immediate child directory of the skills root (depth == 1).
            // e.g. ".agents/skills/my-skill" but not ".agents/skills/my-skill/sub/dir"
            let remainder = String(lower.dropFirst(prefix.count))
            let slashCount = remainder.count(where: { $0 == "/" })
            if slashCount == 0, !remainder.isEmpty {
                return true // e.g. ".agents/skills/my-skill"
            }
        }

        // Legacy flat command roots (.md files directly in the directory)
        let legacyPrefixes = [".claude/commands/", ".agents/slash/"]
        for prefix in legacyPrefixes {
            guard lower.hasPrefix(prefix) else { continue }

            let remainder = String(lower.dropFirst(prefix.count))
            // Any immediate child of the legacy root (no nested slashes).
            // Covers .md file add/edit/remove as well as directory-level deltas.
            if !remainder.contains("/"), !remainder.isEmpty {
                return true
            }
        }

        return false
    }

    /// Composition installs concrete execution services independently of the optional UI attachment.
    func configureCodexRuntime(_ coordinator: CodexAgentModeCoordinator) {
        runtimeHost.installCodexRuntime(
            coordinator, routeID: windowID, approvalStore: applyEditsApprovalStore,
            links: linkExecutionRuntime, mcpServerEnabler: mcpServerEnabler,
            modelRouterSettingsStore: modelRouterSettingsStore
        )
        coordinator.attachPresentation(self)
    }

    private func makeRunService(
        mcpServerEnabler: MCPServerEnabler? = nil,
        connectionPolicyInstaller: ConnectionPolicyInstaller? = nil,
        expectedPIDPolicyArmer: ((MCPBootstrapLeaseSpec) async -> Bool)? = nil
    ) -> AgentModeRunService {
        let publication = mcpRuntime
        let dependencies = AgentModeRunService.Dependencies(
            windowID: runtimeHost.routeID,
            connectionPolicyInstaller: connectionPolicyInstaller ?? self.connectionPolicyInstaller,
            expectedPIDPolicyArmer: expectedPIDPolicyArmer ?? { spec in
                guard spec.requiresExpectedAgentPID, let clientName = spec.clientName else {
                    return !spec.requiresExpectedAgentPID
                }
                return await ServerNetworkManager.shared.requireExpectedAgentPIDForPendingPolicy(
                    for: clientName,
                    runID: spec.runID,
                    windowID: spec.windowID
                )
            },
            mcpServerEnabler: mcpServerEnabler ?? self.mcpServerEnabler,
            codexCoordinator: codexCoordinator,
            claudeCoordinator: claudeCoordinator,
            shouldManageCodexTooling: shouldManageCodexTooling,
            providerRuntimePermissionResolver: { [providerBindingService] agent, profile in
                providerBindingService.runtimePermission(for: agent, profile: profile)
            },
            bindPendingOracleReviewContext: { tabID, runID in
                publication.mcpBindPendingAgentRunOracleReviewContext(tabID: tabID, runID: runID)
            },
            cancelMCPToolsForRun: { [mcpRunToolCanceller] runID, reason in
                _ = mcpRunToolCanceller(runID, reason)
            },
            awaitNoActiveMCPTools: { [weak self, tools = runtimeHost.route.toolExecutionRuntime] runID in
                #if DEBUG
                    if let hook = self?.test_beforeACPToolIdleWait {
                        try await hook()
                        return
                    }
                #endif
                try await tools.awaitNoActiveToolExecutions(runID: runID)
            },
            activeAgentRunWaitQuery: { [tools = runtimeHost.route.toolExecutionRuntime] runID in
                tools.hasActiveChildAgentRunWaits(runID: runID)
            },
            childAgentRunWaitDrainTimeoutSeconds: AgentSessionRuntimeHost.childAgentRunWaitDrainTimeoutSeconds
        )
        _ = persistenceRuntime
        _ = attachmentRuntime
        _ = draftRuntime
        _ = interactionRuntime
        return runtimeHost.makeExecution(
            dependencies: dependencies,
            inputEnvironmentForSession: { [source = runtimeInputEnvironmentSource] _ in source() },
            sessionTitle: { [weak manager = workspaceManager] session in
                AgentSessionRestoreSupport.normalizedSessionTitle(manager?.composeTabName(with: session.tabID))
            },
            prepareLaunch: { [weak self] in self?.makeFollowUpLaunch() },
            perfRecorder: perfRecorder
        )
    }

    private func startFollowUpRun(for session: TabSession, instruction: TabSession.PendingInstruction) async {
        await runtimeSessionStore.continuation.startFollowUp(
            session: session, instruction: instruction, launch: makeFollowUpLaunch()
        )
    }

    /// Capture this request's existing authorities before scheduling its producer. The closure
    /// calls the concrete startup runtime, never back into a VM implementation of startup.
    /// Canonical host composition must replace these legacy workspace inputs at host cutover.
    private func makeFollowUpLaunch() -> AgentSessionRunContinuationRuntime.Launch {
        let environment = makeRunStartEnvironment()
        let startup = runtimeSessionStore.startup
        let coordinator = claudeCoordinator
        let links = linkExecutionRuntime
        return .init { session, instruction, outcome in
            _ = await startup.start(
                session: session, initialMessage: instruction.providerText,
                directStartOptions: .init(skipsSlashExpansion: instruction.skipsSlashExpansion, stopFence: instruction.stopFence),
                startOutcome: outcome, claudeCoordinator: coordinator, links: links, environment: environment
            )
        }
    }

    func toggleComputerUse(tabID: UUID, expectedSessionIdentity: ObjectIdentifier) async {
        guard let session = sessions[tabID], ObjectIdentifier(session) == expectedSessionIdentity,
              currentTabID == tabID, computerUseComposerProps(session: session).isVisible else { return }
        if session.isCodexComputerUseArmed {
            await codexCoordinator.revokeCodexComputerUse(session: session, reason: "user-off")
        } else if let message = await armComputerUseForLocalUser(session: session), !message.isEmpty {
            guard sessions[tabID] === session else { return }
            session.appendItem(.error(message, sequenceIndex: session.nextSequenceIndex))
        }
        requestUIRefresh(tabID: tabID, urgent: true)
    }

    /// No activation is published until consent and asynchronous eligibility both succeed.
    func armComputerUseForLocalUser(
        session: TabSession,
        confirmOptIn: (() async -> Bool)? = nil
    ) async -> String? {
        guard sessions[session.tabID] === session, currentTabID == session.tabID,
              computerUseComposerProps(session: session).isVisible else { return CodexComputerUseWorkflow.ineligibleMessage }
        if session.isCodexComputerUseArmed {
            return nil
        }
        guard session.codexComputerUseArmingRequestID == nil, !session.runState.isActive else {
            return "Wait for the current Codex operation to finish before enabling Computer Use."
        }
        let requestID = UUID()
        let binding = session.persistentSessionBindingIdentity
        let generation = session.bindingTransitionGeneration
        session.codexComputerUseArmingRequestID = requestID
        requestUIRefresh(tabID: session.tabID, urgent: true)
        defer {
            if session.codexComputerUseArmingRequestID == requestID {
                session.codexComputerUseArmingRequestID = nil
            }
            requestUIRefresh(tabID: session.tabID, urgent: true)
        }
        func stillCurrent() -> Bool {
            !Task.isCancelled && sessions[session.tabID] === session && currentTabID == session.tabID
                && session.codexComputerUseArmingRequestID == requestID
                && session.persistentSessionBindingIdentity == binding && session.bindingTransitionGeneration == generation
                && computerUseComposerProps(session: session).isVisible
        }
        let runtimeMessage = await codexCoordinator.computerUseRuntimeRequirementMessage()
        guard stillCurrent() else { return CodexComputerUseWorkflow.ineligibleMessage }
        if let runtimeMessage { return runtimeMessage }
        if !CodexComputerUseWorkflow.isEnabled {
            let accepted: Bool = if let confirmOptIn {
                await confirmOptIn()
            } else {
                await presentComputerUseOptIn()
            }
            guard accepted else { return "" }
            guard stillCurrent() else { return CodexComputerUseWorkflow.ineligibleMessage }
            GlobalSettingsStore.shared.setCodexComputerUseEnabled(true)
        }
        guard stillCurrent() else { return CodexComputerUseWorkflow.ineligibleMessage }
        let hydrated = await ensureSessionReady(tabID: session.tabID)
        guard hydrated === session, stillCurrent() else { return CodexComputerUseWorkflow.ineligibleMessage }
        if let message = session.operationAdmissionFailureMessage {
            return message
        }
        var creation: AgentSessionCreationHandle?
        guard ensureSessionBoundToTab(session, onCreated: { creation = $0 }) != nil else {
            return CodexComputerUseWorkflow.ineligibleMessage
        }
        let armedBindingToken = session.currentRestorationBindingToken
        if let creation, await !commitConfiguredSessionCreation(handle: creation) {
            return "This session could not be saved before enabling Computer Use. Retry Saving first."
        }
        guard !Task.isCancelled, sessions[session.tabID] === session, currentTabID == session.tabID,
              session.codexComputerUseArmingRequestID == requestID,
              session.currentRestorationBindingToken == armedBindingToken,
              session.operationAdmissionFailureMessage == nil else { return CodexComputerUseWorkflow.ineligibleMessage }
        do {
            try await codexCoordinator.armCodexComputerUse(session: session, requestID: requestID)
            return nil
        } catch { return error.localizedDescription }
    }

    private func presentComputerUseOptIn() async -> Bool {
        guard let window = WindowStatesManager.shared.window(withID: windowID)?.nsWindow,
              window.attachedSheet == nil else { return false }
        let alert = NSAlert()
        alert.messageText = "Turn on Computer Use?"
        alert.informativeText = "Codex can control apps on your Mac in this chat when you ask. macOS may ask you to allow RepoPrompt CE to use Apple Events."
        alert.addButton(withTitle: "Turn On")
        alert.addButton(withTitle: "Cancel")
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
        }
    }

    private func observeCodexComputerUseSetting() {
        // The subscription is owned by this presenter. Passing self as the publisher's
        // object filter would retain it even after its presentation lease is released.
        NotificationCenter.default.publisher(for: .agentSessionLinkOverseerProjectionDidChange)
            .sink { [weak self] notification in
                guard let self, notification.object as? AgentModeViewModel === self else { return }
                syncComposerUIState()
            }
            .store(in: &cancellables)
        // This notification is emitted synchronously by the MainActor settings setters. Take
        // admission holds now, so a rapid off/on cannot re-arm while teardown is suspended.
        NotificationCenter.default.publisher(for: .codexComputerUseDidChange)
            .sink { [weak self] _ in
                guard let self, !CodexComputerUseWorkflow.isEnabled else { return }
                for session in sessions.values where session.isCodexComputerUseArmed || session.codexComputerUseArmingRequestID != nil
                    || session.codexControllerFeatureState?.computerUseEnabled == true
                {
                    session.codexController?.revokeComputerUseAutoApproval()
                    session.codexComputerUseArmingRequestID = nil
                    let releaseAdmission = session.holdCodexComputerUseAdmission()
                    Task { @MainActor [weak self] in
                        defer {
                            releaseAdmission()
                            self?.requestUIRefresh(tabID: session.tabID, urgent: true)
                        }
                        await self?.codexCoordinator.revokeCodexComputerUse(session: session, reason: "setting-off")
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func setupObservers() {
        if let secureStore = providerBindingService.preferences.securePermissions {
            NotificationCenter.default.publisher(for: .agentPermissionPresentationDidChange, object: secureStore)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, let session = activeSession else { return }
                    let controlsChanged = updatePermissionBindingState(from: session, syncUI: false)
                    let guidanceChanged = refreshAutoEditPermissionGuidanceForActiveSession(syncUI: false)
                    if controlsChanged {
                        syncComposerUIState(tabID: session.tabID)
                    }
                    if controlsChanged || guidanceChanged {
                        ui.statusPills.update(makeStatusPillsSnapshot())
                    }
                }
                .store(in: &cancellables)
        }
        OracleBackgroundInvocationRegistry.shared.availabilityChanges
            .sink { [weak self] owner in self?.refreshOracleBackgroundCancelTarget(owner: owner) }
            .store(in: &cancellables)
        guard let promptManager else { return }
        installPromptManagerCascadeResolvers(promptManager)
        installAgentSessionLifecycleProjectionAuthority()

        // Observe post-storage tab changes. This notification does not replay the current value;
        // setAgentModeActive(true) remains the explicit activation bootstrap.
        NotificationCenter.default.publisher(for: .activeComposeTabChanged)
            .sink { [weak self] notification in
                guard let self,
                      let notificationWindowID = notification.userInfo?["windowID"] as? Int,
                      notificationWindowID == windowID
                else {
                    return
                }
                onTabChanged(notification.userInfo?["tabID"] as? UUID)
            }
            .store(in: &cancellables)

        // Required persistence is the only vetoable removal phase.
        listeners.addToken(
            promptManager.setComposeTabsRemovalPreflight { [weak self] tabIDs, reason, workspaceID in
                guard let self else { return .proceed }
                return await preflightComposeTabsRemoval(tabIDs, reason: reason, workspaceID: workspaceID)
            }
        ) { [weak promptManager] token in
            promptManager?.removeComposeTabsRemovalPreflight(token)
        }
        listeners.addToken(
            promptManager.addComposeTabsDidRemoveListener { [weak self] tabIDs, reason, workspaceID in
                guard let self else { return [] }
                return await handleComposeTabsDidRemove(tabIDs, reason: reason, workspaceID: workspaceID)
            }
        ) { [weak promptManager] token in
            promptManager?.removeComposeTabsDidRemoveListener(token)
        }

        // Early pane invalidation (§4.5): record each emitted active workspace ID (delivered in willSet)
        // and resynchronize; never installs an owner or starts a load.
        workspaceManager?.$activeWorkspaceID
            .sink { [weak self] emittedWorkspaceID in
                guard let self else { return }
                emittedActiveWorkspace = .init(
                    workspaceID: emittedWorkspaceID,
                    duringSwitch: workspaceManager?.isSwitchingWorkspace == true,
                    switchOperationID: workspaceManager?.activeWorkspaceSwitch?.operationID
                )
                if !isActiveUISyncSuppressed {
                    syncTranscriptUIState()
                    if isAgentModeActive || isAwaitingWorkspaceAdoption || refusedWorkspaceActivationOwner != nil || workspaceSwitchInFlight {
                        syncComposerUIState()
                    }
                }
            }
            .store(in: &cancellables)
        // Switch start/finish re-evaluates awaiting targets (emitted value; the flag is not re-read).
        workspaceManager?.$activeWorkspaceSwitch
            .sink { [weak self] activity in
                guard let self else { return }
                activeSwitchOperationID = activity?.operationID
                if !isActiveUISyncSuppressed {
                    syncTranscriptUIState()
                    if isAgentModeActive || isAwaitingWorkspaceAdoption || refusedWorkspaceActivationOwner != nil || workspaceSwitchInFlight {
                        syncComposerUIState()
                    }
                }
                if activity == nil {
                    // A deferral declined while the switch held the owner non-current settles now.
                    settleDeclinedSystemDeferralJoin()
                    // Re-evaluate again after the manager finishes the switch operation (§3/§4.5).
                    Task { @MainActor [weak self] in
                        guard let self, !isActiveUISyncSuppressed else { return }
                        syncTranscriptUIState()
                        if isAgentModeActive || isAwaitingWorkspaceAdoption || refusedWorkspaceActivationOwner != nil || workspaceSwitchInFlight {
                            syncComposerUIState()
                        }
                    }
                }
            }
            .store(in: &cancellables)

        // Observe workspace changes
        listeners.addToken(
            workspaceManager?.addWorkspaceDidSwitchListener(label: "agentMode") { [weak self] workspace in
                guard let self else { return }
                let owner = sessionIndexStore.receiveWorkspaceSwitchNotification(workspace)
                queuedWorkspaceSwitchOwner = owner
                beginDestructiveWorkspaceAdoption(owner)
                logAgentSessionDiscoveryAdoption(owner: owner, workspace: workspace, stage: 0)
                Task { @MainActor in
                    #if DEBUG
                        defer { self.test_afterWorkspaceSwitchAdoptionCompleted?(owner) }
                    #endif
                    await Self.performingWorkspaceAdoptionFor.withValue(ObjectIdentifier(self)) {
                        #if DEBUG
                            await self.test_beforeWorkspaceSwitchAdoption?(owner)
                        #endif
                        await self.performWorkspaceAdoption(workspace, owner: owner)
                    }
                }
                #if DEBUG
                    test_afterWorkspaceSwitchAdoptionQueued?(owner)
                #endif
            }
        ) { [weak workspaceManager] token in
            workspaceManager?.removeWorkspaceDidSwitchListener(token)
        }

        // Save before workspace saves
        listeners.addToken(
            workspaceManager?.addBeforeSaveListener { [weak self] _ in
                guard let self else { return }
                persistCurrentSession()
            }
        ) { [weak workspaceManager] token in
            workspaceManager?.removeBeforeSaveListener(token)
        }

        if let apiSettingsViewModel = promptManager.apiSettingsViewModel {
            // Level-triggered: the current availability is replayed on subscription and
            // later changes arrive deduplicated by value.
            apiSettingsViewModel.$agentAvailability
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.handleAgentProviderAvailabilityChanged()
                }
                .store(in: &cancellables)
            Publishers.CombineLatest(
                apiSettingsViewModel.$contextBuilderVerifiedCLIProviders,
                apiSettingsViewModel.$isContextBuilderProviderValidationComplete
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleModelRouterAvailabilityChanged()
            }
            .store(in: &cancellables)
        }

        // Observe workspace file-system deltas and invalidate the skill catalog
        // when changes touch skill directories (.agents/skills/ or .claude/skills/).
        // Mark dirty immediately (so any concurrent `refreshIfNeeded` will rescan),
        // then debounce the eager pre-fetch to coalesce bursts (e.g. multi-file installs).
        skillCatalogDeltaObservationTask?.cancel()
        let workspaceFileContextStore = promptManager.workspaceFileContextStore
        skillCatalogDeltaObservationTask = Task { @MainActor [weak self] in
            let stream = await workspaceFileContextStore.fileSystemDeltaEvents()
            for await event in stream {
                guard let self, containsSkillPathDelta(event) else { continue }
                skillCatalog.markDirty(reason: "fs_delta")
                skillCatalogRefreshDebounceTask?.cancel()
                skillCatalogRefreshDebounceTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: 300_000_000)
                        self?.scheduleSkillCatalogRefresh()
                    } catch {
                        // Cancellation is expected while coalescing bursts of file-system deltas.
                    }
                }
            }
        }

        workflowStore.$customWorkflows
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.revalidateSelectedCustomWorkflows()
            }
            .store(in: &cancellables)
    }

    private func installAgentSessionLifecycleProjectionAuthority() {
        workspaceManager?.setAgentSessionProjectionReconciler { [weak self] projected, current, repairBaselines in
            guard let self else {
                return AgentSessionLifecycleAuthority.ProjectionOutcome(
                    workspaces: projected,
                    protectedWorkspaceIDs: [],
                    protectedClaimCount: 0,
                    newlyRequiredRepairWorkspaceIDs: []
                )
            }
            return sessionLifecycleAuthority.reconcileProjection(
                projectedWorkspaces: projected,
                currentWorkspaces: current,
                claims: agentSessionLifecycleProtectionClaims(in: current),
                repairBaselines: repairBaselines
            )
        }
    }

    private func agentSessionLifecycleProtectionClaims(
        in workspaces: [WorkspaceModel]
    ) -> [AgentSessionLifecycleAuthority.ProtectionClaim] {
        let ownedWorkspaceID = workspaceManager?.activeWorkspaceID
        return workspaces.flatMap { workspace in
            workspace.composeTabs.compactMap { tab in
                let sessionID = tab.activeAgentSessionID
                if let sessionID, workspaceManager?.hasActiveProvisionalAgentSession(workspaceID: workspace.id, sessionID: sessionID) == true {
                    // A projection observed during first-save cannot repair an unpublished row
                    // after the initiating admission rolls it back.
                    return nil
                }
                let liveSession: AgentTabSession?
                if let sessionID, runtimeHost.workspaceActivation == nil, let local = sessions[tab.id],
                   local.activeAgentSessionID == sessionID, !local.qualifiedRestorationReadiness.isCreating
                {
                    liveSession = local
                } else if let sessionID, !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
                          !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID),
                          case let .unique(writer) = runtimeSessionStore.resolveWriter(sessionID: sessionID, expectedWorkspaceID: workspace.id),
                          writer.session.tabID == tab.id, !writer.scope.isRetiring,
                          !writer.session.qualifiedRestorationReadiness.isCreating,
                          let activation = writer.scope.executableHost?.workspaceActivation,
                          activation.isCurrent, activation.savedCarrierSessionID == nil
                {
                    // Writer discovery is global; stale carrier repair is not. Even a pin in
                    // this window's selected workspace cannot override the actual presenter.
                    guard activation.lifecycleProjectionOwner === sessionIndexStore else { return nil }
                    liveSession = writer.session
                } else {
                    liveSession = nil
                }
                let isLive = liveSession != nil
                // Every window mirrors the catalog, but a cold pin in an inactive workspace
                // is not this window's local intent. Protecting that cached row would undo an
                // authorized unpin or archive from the window that actually owns its presentation.
                guard isLive || (workspace.id == ownedWorkspaceID && tab.isPinned) else { return nil }
                return AgentSessionLifecycleAuthority.ProtectionClaim(
                    identity: AgentSessionLifecycleAuthority.Identity(
                        workspaceID: workspace.id,
                        tabID: tab.id,
                        sessionID: sessionID,
                        persistentBindingGeneration: liveSession?.persistentSessionBindingIdentity?.generation,
                        bindingTransitionGeneration: liveSession?.bindingTransitionGeneration ?? 0
                    ),
                    tab: tab,
                    isLive: isLive,
                    isActive: workspace.activeComposeTabID == tab.id,
                    isPinned: tab.isPinned,
                    hasActiveRun: liveSession?.runState.isActive == true
                )
            }
        }
    }

    /// Narrow lifecycle-identity adapter.
    ///
    /// Cross-window oversight must derive its endpoint DTOs from exactly this identity rather than
    /// from a raw `(tabID, sessionID)` pair, so it is internal instead of private. It intentionally
    /// stays read-only: it produces an identity and never mutates or retargets anything.
    func agentSessionLifecycleIdentity(
        tabID: UUID,
        expectedSessionID: UUID
    ) -> AgentSessionLifecycleAuthority.Identity? {
        guard let session = sessions[tabID],
              session.activeAgentSessionID == expectedSessionID,
              let workspaceID = workspaceManager?.agentSessionLifecycleWorkspaceID(
                  tabID: tabID, sessionID: expectedSessionID
              )
        else { return nil }
        return AgentSessionLifecycleAuthority.Identity(
            workspaceID: workspaceID,
            tabID: tabID,
            sessionID: expectedSessionID,
            persistentBindingGeneration: session.persistentSessionBindingIdentity?.generation,
            bindingTransitionGeneration: session.bindingTransitionGeneration
        )
    }

    private func agentSessionLifecycleClaim(
        tabID: UUID,
        expectedSessionID: UUID
    ) -> AgentSessionLifecycleAuthority.ProtectionClaim? {
        guard let identity = agentSessionLifecycleIdentity(
            tabID: tabID,
            expectedSessionID: expectedSessionID
        ),
            let workspace = workspaceManager?.workspace(withID: identity.workspaceID),
            let tab = workspace.composeTabs.first(where: { $0.id == tabID }),
            let session = sessions[tabID]
        else { return nil }
        return AgentSessionLifecycleAuthority.ProtectionClaim(
            identity: identity,
            tab: tab,
            isLive: true,
            isActive: workspace.activeComposeTabID == tabID,
            isPinned: tab.isPinned,
            hasActiveRun: session.runState.isActive
        )
    }

    func resolveAgentSessionLifecycleMutationTarget(
        tabID: UUID,
        expectedSessionID: UUID?,
        intent: AgentSessionLifecycleAuthority.Intent
    ) throws -> AgentSessionLifecycleAuthority.MutationTarget {
        guard let expectedSessionID else {
            guard workspaceManager?.composeTab(with: tabID) != nil else {
                throw MCPError.invalidParams("The Agent session target no longer exists; bind the current context again.")
            }
            if let sessionID = sessions[tabID]?.activeAgentSessionID,
               let identity = agentSessionLifecycleIdentity(
                   tabID: tabID,
                   expectedSessionID: sessionID
               )
            {
                return .init(tabID: tabID, identity: identity)
            }
            return .init(tabID: tabID, identity: nil)
        }

        guard let current = agentSessionLifecycleClaim(
            tabID: tabID,
            expectedSessionID: expectedSessionID
        ) else {
            sessionLifecycleAuthority.record(.init(
                caller: .agentSessionControl,
                intent: intent,
                phase: .mutationValidation,
                decision: .rejected,
                identity: nil,
                previousSessionID: expectedSessionID,
                currentSessionID: sessions[tabID]?.activeAgentSessionID,
                isPinned: workspaceManager?.composeTab(with: tabID)?.isPinned ?? false,
                isLive: sessions[tabID] != nil,
                isActive: workspaceManager?.activeWorkspace?.activeComposeTabID == tabID,
                isProtected: false,
                workspaceSaveResult: "not_applicable",
                reason: AgentSessionLifecycleAuthority.RejectionReason.sessionIdentityChanged.rawValue
            ))
            throw MCPError.invalidParams(
                "The Agent session binding changed before this operation completed; bind the current context again."
            )
        }
        return .init(tabID: tabID, identity: current.identity)
    }

    @discardableResult
    private func requireCurrentAgentSessionLifecycleTarget(
        _ target: AgentSessionLifecycleAuthority.MutationTarget,
        intent: AgentSessionLifecycleAuthority.Intent
    ) throws -> TabSession? {
        guard let expected = target.identity else {
            guard workspaceManager?.composeTab(with: target.tabID) != nil else {
                throw MCPError.invalidParams("The Agent session target no longer exists; bind the current context again.")
            }
            return sessions[target.tabID]
        }
        guard let expectedSessionID = expected.sessionID else {
            throw MCPError.invalidParams(
                "The Agent session target has no session identity; no mutation was applied."
            )
        }
        let current = agentSessionLifecycleClaim(
            tabID: expected.tabID,
            expectedSessionID: expectedSessionID
        )
        switch sessionLifecycleAuthority.validateMutationTarget(expected: expected, current: current) {
        case .success:
            return sessions[target.tabID]
        case let .failure(reason):
            sessionLifecycleAuthority.record(.init(
                caller: .agentSessionControl,
                intent: intent,
                phase: .mutationValidation,
                decision: .rejected,
                identity: expected,
                previousSessionID: expected.sessionID,
                currentSessionID: sessions[target.tabID]?.activeAgentSessionID,
                isPinned: current?.isPinned ?? false,
                isLive: current?.isLive ?? false,
                isActive: current?.isActive ?? false,
                isProtected: current?.isProtected ?? false,
                workspaceSaveResult: "not_applicable",
                reason: reason.rawValue
            ))
            throw MCPError.invalidParams(
                "The Agent session identity changed before this operation completed; no mutation was applied."
            )
        }
    }

    func recordAgentSessionProviderLifecycle(
        target: MCPSessionTarget,
        phase: AgentSessionLifecycleAuthority.Phase,
        decision: AgentSessionLifecycleAuthority.Decision,
        reason: String
    ) {
        let claim = target.lifecycleIdentity.flatMap { identity in
            identity.sessionID.flatMap { sessionID in
                agentSessionLifecycleClaim(tabID: identity.tabID, expectedSessionID: sessionID)
            }
        }
        sessionLifecycleAuthority.record(.init(
            caller: .providerLifecycle,
            intent: .providerStart,
            phase: phase,
            decision: decision,
            identity: target.lifecycleIdentity,
            previousSessionID: target.sessionID,
            currentSessionID: sessions[target.tabID]?.activeAgentSessionID,
            isPinned: claim?.isPinned ?? false,
            isLive: claim?.isLive ?? false,
            isActive: claim?.isActive ?? false,
            isProtected: claim?.isProtected ?? false,
            workspaceSaveResult: target.lifecycleIdentity == nil ? "not_admitted" : "binding_persisted",
            reason: reason
        ))
    }

    /// Final lifecycle-admission fence used immediately before provider dispatch.
    /// Worktree preparation and other async setup may complete after the target was
    /// first resolved, so the immutable binding identity must still be current.
    func requireCurrentAgentSessionLifecycleAdmission(
        _ target: MCPSessionTarget
    ) throws {
        guard let sessionID = target.sessionID,
              let identity = target.lifecycleIdentity,
              identity.sessionID == Optional(sessionID)
        else {
            sessionLifecycleAuthority.record(.init(
                caller: .providerLifecycle,
                intent: .providerStart,
                phase: .beforeProviderStart,
                decision: .rejected,
                identity: target.lifecycleIdentity,
                previousSessionID: target.sessionID,
                currentSessionID: sessions[target.tabID]?.activeAgentSessionID,
                isPinned: workspaceManager?.composeTab(with: target.tabID)?.isPinned ?? false,
                isLive: sessions[target.tabID] != nil,
                isActive: workspaceManager?.activeWorkspace?.activeComposeTabID == target.tabID,
                isProtected: false,
                workspaceSaveResult: "not_admitted",
                reason: AgentSessionLifecycleAuthority.RejectionReason.sessionMissing.rawValue
            ))
            throw MCPError.invalidParams(
                "The Agent session did not retain a durable lifecycle identity. No provider was started."
            )
        }
        _ = try requireCurrentAgentSessionLifecycleTarget(
            .init(tabID: target.tabID, identity: identity),
            intent: .providerStart
        )
        if let recoveryClaim = target.recoveryClaim {
            if recoveryClaim.state == .accepted, let handle = target.creationHandle,
               freshSessionCreationIsCurrent(handle),
               handle.session.qualifiedRestorationReadiness == .authoritative(handle.bindingToken, .freshBindingDurablyCreated)
            {
                try requireSettledClaimlessMCPSessionTarget(target, discardAuthorityID: nil)
                return
            }
            guard outstandingProvisionalMCPSessionTargetMatches(target),
                  recoveryClaim.state == .provisional,
                  mcpSessionTargetDiscardAuthorityIsCurrent(target),
                  pendingMCPSessionTargetDiscards[recoveryClaim.identity.recoveryID] == nil,
                  retiringMCPSessionTargetDiscardSessionIDByRecoveryID[
                      recoveryClaim.identity.recoveryID
                  ] == nil
            else {
                throw MCPError.invalidParams(
                    "The Agent session recovery claim changed before provider dispatch."
                )
            }
        } else {
            try requireSettledClaimlessMCPSessionTarget(target, discardAuthorityID: nil)
        }
    }

    private func installPromptManagerCascadeResolvers(_ promptManager: PromptViewModel) {
        promptManager.composeTabCascadeResolver = { [weak self] tabIDs, reason in
            guard let self else { return .init() }
            return await MainActor.run {
                self.sessionTreeCascadePlan(composeTabIDs: tabIDs, includingStashed: reason == .close)
            }
        }
        promptManager.stashedTabCascadeResolver = { [weak self] stashedTabIDs in
            guard let self else { return .init() }
            return await MainActor.run {
                self.sessionTreeCascadePlan(stashedTabIDs: stashedTabIDs)
            }
        }
        promptManager.agentSessionCascadeSnapshotResolver = makeAgentSessionCascadeSnapshotResolver()
    }

    private func makeAgentSessionCascadeSnapshotResolver() -> PromptViewModel.AgentSessionCascadeSnapshotResolver {
        { [weak self] composeTabIDs, archivedTargets, reason in
            guard let self else { return .init() }
            var plan = sessionTreeCascadePlan(composeTabIDs: composeTabIDs, includingStashed: reason == .close)
            let archivedPlan = sessionTreeCascadePlan(
                stashedTabIDs: Set(archivedTargets.map(\.stashedTabID))
            )
            plan.composeTabIDs.formUnion(archivedPlan.composeTabIDs)
            plan.archivedTargets.formUnion(archivedPlan.archivedTargets)
            return plan
        }
    }

    func isComposeTabProtectedFromSidebarArchiveSuggestion(_ tabID: UUID) -> Bool {
        guard let session = sessions[tabID] else { return true }
        if session.runState.isActive {
            return true
        }
        if tabsWithActiveAgentRun.contains(tabID) {
            return true
        }
        if session.mcpControlContext != nil {
            return true
        }
        if session.hasPendingQuestionUI {
            return true
        }
        if session.pendingApproval != nil {
            return true
        }
        if session.hasPendingCodexHookReviewWait {
            return true
        }
        if session.pendingPermissionsRequest != nil {
            return true
        }
        if session.pendingMCPElicitationRequest != nil {
            return true
        }
        if session.pendingApplyEditsReview != nil {
            return true
        }
        if session.pendingUserInputRequest != nil {
            return true
        }
        if session.waitingPrompt != nil {
            return true
        }
        if session.instructionContinuation != nil {
            return true
        }
        return false
    }

    private func sessionTreeCascadePlan(
        composeTabIDs: Set<UUID> = [],
        stashedTabIDs: Set<UUID> = [],
        includingStashed: Bool = true
    ) -> PromptViewModel.AgentSessionCascadePlan {
        let rootSessionIDs = sessionTreeRootSessionIDs(composeTabIDs: composeTabIDs, stashedTabIDs: stashedTabIDs)
        guard !rootSessionIDs.isEmpty else {
            return .init()
        }
        let nodes = sessionTreeNodes()
        let descendantSessionIDs = descendantSessionTreeIDs(startingWith: rootSessionIDs, nodes: nodes)
        var composeDescendantTabIDs: Set<UUID> = []
        var stashedDescendantTabIDs: Set<UUID> = []
        for sessionID in descendantSessionIDs {
            guard let node = nodes[sessionID] else { continue }
            composeDescendantTabIDs.formUnion(node.composeTabIDs)
            if includingStashed {
                stashedDescendantTabIDs.formUnion(node.stashedTabIDs)
            }
        }
        composeDescendantTabIDs.subtract(composeTabIDs)
        stashedDescendantTabIDs.subtract(stashedTabIDs)
        return .init(
            composeTabIDs: composeDescendantTabIDs,
            archivedTargets: archivedMutationTargets(for: stashedDescendantTabIDs)
        )
    }

    private func archivedMutationTargets(
        for stashedTabIDs: Set<UUID>
    ) -> Set<PromptViewModel.ArchivedTabMutationTarget> {
        let stashedTabs = workspaceManager?.activeWorkspace?.stashedTabs ?? []
        return Set(stashedTabs.compactMap { stashedTab -> PromptViewModel.ArchivedTabMutationTarget? in
            guard stashedTabIDs.contains(stashedTab.id) else { return nil }
            return .init(stashedTabID: stashedTab.id, tabID: stashedTab.tab.id)
        })
    }

    private func sessionTreeRootSessionIDs(
        composeTabIDs: Set<UUID>,
        stashedTabIDs: Set<UUID>
    ) -> Set<UUID> {
        let currentWorkspace = workspaceManager?.activeWorkspace ?? lastKnownWorkspaceSnapshot
        let composeTabsByID = Dictionary(
            uniqueKeysWithValues: (promptManager?.currentComposeTabs ?? currentWorkspace?.composeTabs ?? [])
                .map { ($0.id, $0) }
        )
        let stashedTabsByID = Dictionary(
            uniqueKeysWithValues: (currentWorkspace?.stashedTabs ?? [])
                .map { ($0.id, $0) }
        )
        var rootSessionIDs: Set<UUID> = []
        for tabID in composeTabIDs {
            let composeTab = composeTabsByID[tabID]
            if let sessionID = composeTab.flatMap({ authoritativeSessionID(for: $0) })
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tabID, tabName: composeTab?.name, entries: sessionIndexStore.ownerValidatedEntries(forTabID: tabID))?.id
            {
                rootSessionIDs.insert(sessionID)
            }
        }
        for stashedTabID in stashedTabIDs {
            guard let stashedTab = stashedTabsByID[stashedTabID] else { continue }
            if let sessionID = authoritativeSessionID(for: stashedTab.tab)
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: stashedTab.tab.id, tabName: stashedTab.tab.name, entries: sessionIndexStore.ownerValidatedEntries(forTabID: stashedTab.tab.id))?.id
            {
                rootSessionIDs.insert(sessionID)
            }
        }
        return rootSessionIDs
    }

    private func sessionTreeNodes() -> [UUID: SessionTreeNode] {
        let currentWorkspace = workspaceManager?.activeWorkspace ?? lastKnownWorkspaceSnapshot
        let composeTabs = promptManager?.currentComposeTabs ?? currentWorkspace?.composeTabs ?? []
        let stashedTabs = currentWorkspace?.stashedTabs ?? []
        let validComposeTabIDs = Set(composeTabs.map(\.id))
        let validStashedTabIDs = Set(stashedTabs.map(\.tab.id))
        let allTabs = composeTabs + stashedTabs.map(\.tab)
        var explicitSessionIDByTabID: [UUID: UUID] = [:]
        var explicitTabIDBySessionID: [UUID: UUID] = [:]
        for tab in allTabs {
            guard let sessionID = authoritativeSessionID(for: tab) else { continue }
            explicitSessionIDByTabID[tab.id] = sessionID
            explicitTabIDBySessionID[sessionID] = tab.id
        }
        var nodes: [UUID: SessionTreeNode] = [:]

        func merge(
            sessionID: UUID,
            parentSessionID: UUID?,
            composeTabID: UUID? = nil,
            stashedTabID: UUID? = nil
        ) {
            var node = nodes[sessionID] ?? SessionTreeNode()
            if node.parentSessionID == nil,
               let parentSessionID,
               parentSessionID != sessionID
            {
                node.parentSessionID = parentSessionID
            }
            if let composeTabID {
                node.composeTabIDs.insert(composeTabID)
            }
            if let stashedTabID {
                node.stashedTabIDs.insert(stashedTabID)
            }
            nodes[sessionID] = node
        }

        for (sessionID, parentSessionID) in provisionalParentSessionIDBySessionID {
            merge(sessionID: sessionID, parentSessionID: parentSessionID)
        }
        for session in sessions.values where validComposeTabIDs.contains(session.tabID) {
            guard let sessionID = session.activeAgentSessionID else { continue }
            if let explicitSessionID = explicitSessionIDByTabID[session.tabID],
               explicitSessionID != sessionID
            {
                continue
            }
            merge(
                sessionID: sessionID,
                parentSessionID: session.hasLoadedPersistedState ? session.parentSessionID : nil,
                composeTabID: session.tabID
            )
        }
        for entry in ownerValidatedSessionIndex.values {
            guard validComposeTabIDs.contains(entry.tabID) || validStashedTabIDs.contains(entry.tabID) else {
                continue
            }
            if let explicitSessionID = explicitSessionIDByTabID[entry.tabID],
               explicitSessionID != entry.id
            {
                continue
            }
            if let explicitTabID = explicitTabIDBySessionID[entry.id],
               explicitTabID != entry.tabID
            {
                continue
            }
            merge(
                sessionID: entry.id,
                parentSessionID: entry.parentSessionID,
                composeTabID: validComposeTabIDs.contains(entry.tabID) ? entry.tabID : nil
            )
        }
        for tab in composeTabs {
            if let sessionID = explicitSessionIDByTabID[tab.id]
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tab.id, tabName: tab.name, entries: sessionIndexStore.ownerValidatedEntries(forTabID: tab.id))?.id
            {
                merge(sessionID: sessionID, parentSessionID: nil, composeTabID: tab.id)
            }
        }
        for stashedTab in stashedTabs {
            if let sessionID = explicitSessionIDByTabID[stashedTab.tab.id]
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: stashedTab.tab.id, tabName: stashedTab.tab.name, entries: sessionIndexStore.ownerValidatedEntries(forTabID: stashedTab.tab.id))?.id
            {
                merge(sessionID: sessionID, parentSessionID: nil, stashedTabID: stashedTab.id)
            }
        }
        return nodes
    }

    private func descendantSessionTreeIDs(
        startingWith rootSessionIDs: Set<UUID>,
        nodes: [UUID: SessionTreeNode]
    ) -> Set<UUID> {
        guard !rootSessionIDs.isEmpty else { return [] }
        var childrenByParent: [UUID: Set<UUID>] = [:]
        for (sessionID, node) in nodes {
            guard let parentSessionID = node.parentSessionID,
                  parentSessionID != sessionID
            else {
                continue
            }
            childrenByParent[parentSessionID, default: []].insert(sessionID)
        }
        var visited: Set<UUID> = []
        var stack = Array(rootSessionIDs)
        while let sessionID = stack.popLast() {
            guard visited.insert(sessionID).inserted else { continue }
            if let children = childrenByParent[sessionID] {
                stack.append(contentsOf: children)
            }
        }
        return visited
    }

    static func reconciledCustomWorkflowSelection(
        _ selectedWorkflow: AgentWorkflowDefinition?,
        against customWorkflows: [AgentWorkflowDefinition]
    ) -> AgentWorkflowDefinition? {
        guard let selectedWorkflow else { return nil }
        guard let customID = selectedWorkflow.customID else {
            return selectedWorkflow
        }
        return customWorkflows.first(where: { $0.customID == customID }) ?? selectedWorkflow
    }

    static func pendingUserTurnState(from session: TabSession?) -> PendingUserTurnState {
        PendingUserTurnState(
            workflow: session?.selectedWorkflow,
            attachments: session?.pendingFileAttachments ?? [],
            taggedFileAttachments: session?.pendingTaggedFileAttachments ?? [],
            initialStartLocation: session?.pendingInitialStartLocation ?? .local
        )
    }

    private func installPendingUserTurnState(_ pendingState: PendingUserTurnState, on destinationSession: TabSession) {
        #if DEBUG
            assert(
                destinationSession.selectedWorkflow == nil
                    && destinationSession.pendingFileAttachments.isEmpty
                    && destinationSession.pendingTaggedFileAttachments.isEmpty,
                "installPendingUserTurnState should only target a fresh destination session"
            )
        #endif
        destinationSession.selectedWorkflow = pendingState.workflow
        destinationSession.pendingFileAttachments = pendingState.attachments
        destinationSession.pendingTaggedFileAttachments = pendingState.taggedFileAttachments
        destinationSession.pendingInitialStartLocation = pendingState.initialStartLocation
    }

    private func clearPendingUserTurnState(on session: TabSession?) {
        session?.selectedWorkflow = nil
        session?.pendingFileAttachments.removeAll()
        session?.pendingTaggedFileAttachments.removeAll()
        session?.pendingInitialStartLocation = .local
    }

    private func revalidateSelectedCustomWorkflows() {
        var didUpdateCurrentTab = false
        for (tabID, session) in sessions {
            guard let reconciledWorkflow = Self.reconciledCustomWorkflowSelection(
                session.selectedWorkflow,
                against: workflowStore.customWorkflows
            ) else {
                continue
            }
            guard reconciledWorkflow != session.selectedWorkflow else { continue }

            session.selectedWorkflow = reconciledWorkflow
            if tabID == currentTabID {
                selectedWorkflow = reconciledWorkflow
                didUpdateCurrentTab = true
            }
            persistenceRuntime.scheduleSave(for: tabID)
        }
        if didUpdateCurrentTab {
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
    }

    func deferInitialSystemWorkspaceSessionListRefresh(reason: String) {
        initialSystemWorkspaceSessionListRefreshDeferralReason = reason
        initialSystemWorkspaceSessionListRefreshDeferralFallbackTask?.cancel()
        initialSystemWorkspaceSessionListRefreshDeferralFallbackTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 10_000_000_000)
            } catch {
                return
            }
            self?.finishInitialSystemWorkspaceSessionListRefreshDeferral(refreshIfStillSystem: true)
        }
        #if DEBUG
            restorePerfRecorder.log(
                "agentSessionIndex.initialSystemRefreshDeferral armed windowID=\(windowID) reason=\(reason) fallbackMS=10000"
            )
        #endif
    }

    func finishInitialSystemWorkspaceSessionListRefreshDeferral(refreshIfStillSystem: Bool = true) {
        guard let reason = initialSystemWorkspaceSessionListRefreshDeferralReason else { return }
        initialSystemWorkspaceSessionListRefreshDeferralFallbackTask?.cancel()
        initialSystemWorkspaceSessionListRefreshDeferralFallbackTask = nil
        initialSystemWorkspaceSessionListRefreshDeferralReason = nil
        #if DEBUG
            restorePerfRecorder.log(
                "agentSessionIndex.initialSystemRefreshDeferral cleared windowID=\(windowID) reason=\(reason) refreshIfStillSystem=\(refreshIfStillSystem)"
            )
        #endif
        guard refreshIfStillSystem,
              isAgentModeActive,
              workspaceManager?.isSwitchingWorkspace != true,
              let workspace = workspaceManager?.activeWorkspace,
              workspace.isSystemWorkspace
        else {
            settleDeclinedSystemDeferralJoin()
            return
        }
        guard let owner = sessionIndexOwner,
              sessionIndexStore.isOwnerCurrent(owner)
        else {
            return
        }
        sessionIndexStore.setSessionListCacheReady(false, for: owner)
        refreshSessionListCache(for: workspace, owner: owner)
    }

    /// A cleared System deferral that starts no refresh must not leave a join pending on it (§5.5):
    /// a scheduled switch/adoption replaces the owner, Agent Mode off retains deferred-inactive, and
    /// otherwise the abandoned deferral settles with the existing skip policy (empty base, ready).
    private func settleDeclinedSystemDeferralJoin() {
        // An in-flight switch is not relied on to settle it: an aborted switch keeps this owner, and a
        // completed one installs a successor that discards this join anyway.
        guard initialSystemWorkspaceSessionListRefreshDeferralReason == nil,
              let owner = currentPaneOwner,
              let join = sessionIndexStore.ownerValidatedSidebarRestoreJoin,
              join.index == .deferred(.initialSystemDeferral)
        else { return }
        if !isAgentModeActive {
            sessionIndexStore.deferSidebarRestoreIndex(.agentModeInactive, owner: owner)
            return
        }
        sessionIndexStore.recordSidebarRestoreIndexTerminal(
            generation: nil,
            owner: owner,
            outcome: .skipped,
            entries: [:],
            ready: true
        )
    }

    func toggleContextComposerIfActive() {
        guard isAgentModeActive else { return }
        ui.contextDrawer.toggle()
    }

    /// Toggle whether agent mode UI is active (used to defer heavy session loads).
    func setAgentModeActive(_ isActive: Bool) {
        #if DEBUG
            let activationStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let activationCount = isActive ? restorePerfRecorder.nextAgentActivationTrueCount() : nil
            let workspaceIDForLog = workspaceManager?.activeWorkspace?.id
        #endif
        isAgentModeActive = isActive
        NotificationService.shared.agentNotifications.visibilityMayHaveChanged()
        guard isActive else {
            #if DEBUG
                restorePerfRecorder.log(
                    "agentActivation.inactive windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspaceIDForLog))"
                )
            #endif
            if runtimeHost.workspaceActivation == nil {
                codexCoordinator.stop()
                claudeCoordinator.stop()
            }
            stopOpenCodeModelsSubscription()
            stopCursorModelsSubscription()
            let cancelledOwner = activeSessionIndexRefreshToken?.owner
            cancelSessionIndexRefresh()
            // Not a terminal cancellation: keep the baseline/join deferred-inactive until the same owner
            // reactivates or tears down; the selected side settles not-presented (§5.5).
            if let owner = cancelledOwner ?? currentPaneOwner {
                sessionIndexStore.deferSidebarRestoreIndex(.agentModeInactive, owner: owner)
                // Selected hydration is intentionally deferred; never force a load for sidebar release.
                recordSidebarRestoreSelected(.settled(.notPresented), owner: owner)
            }
            return
        }
        let targetTabID = pendingTabIDForLoad ?? currentTabID
        #if DEBUG
            let targetTabIDForLog = targetTabID?.uuidString.prefix(8).description ?? "nil"
            restorePerfRecorder.log(
                "agentActivation.begin windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspaceIDForLog)) activationTrueCount=\(activationCount ?? 0) targetTabID=\(targetTabIDForLog) sessionCount=\(sessions.count) indexedSessionCount=\(sessionIndex.count)"
            )
        #endif
        pendingTabIDForLoad = nil
        activeSessionLoadInProgressTabID = targetTabID
        if let workspace = workspaceManager?.activeWorkspace,
           let owner = sessionIndexOwner,
           sessionIndexStore.isOwnerCurrent(owner),
           owner.workspaceID == workspace.id
        {
            sessionIndexStore.setSessionListCacheReady(false, for: owner)
            refreshSessionListCache(for: workspace, owner: owner)
        }
        #if DEBUG
            let tabChangeStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        onTabChanged(targetTabID)
        #if DEBUG
            if let activationStartMS {
                let tabChangeDuration = tabChangeStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                restorePerfRecorder.log(
                    "agentActivation.end windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspaceIDForLog)) activationTrueCount=\(activationCount ?? 0) targetTabID=\(targetTabIDForLog) onTabChanged=\(tabChangeDuration) total=\(restorePerfRecorder.formatElapsedMS(since: activationStartMS))"
                )
            }
        #endif
    }

    /// Removes observer registrations owned by this view model.
    ///
    /// Called from `prepareForWindowClose()` (the primary teardown path). Not
    /// called from `deinit`, which is nonisolated and cannot safely hop to
    /// @MainActor — see `deinit` and `WindowState.deinit` for the rationale.
    private func unregisterObserverRegistrations() {
        listeners.removeAll()
        cancellables.removeAll()
    }

    /// Only an independent activation can keep its originating resources without a window.
    func preservableExecutionHost() -> AgentSessionRuntimeHost? {
        let host = runtimeHost
        guard host.route.identity.kind == .independent, !host.scope.isRetiring,
              host.workspaceActivation?.owns(scope: host.scope, route: host.route) == true
        else { return nil }
        return host
    }

    /// Withdraw this presenter before window teardown can suspend. The scope remains admitted.
    func detachExecutionForWindowClose() -> AgentSessionRuntimeHost? {
        guard !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
              let host = preservableExecutionHost()
        else { return nil }
        host.scope.retainExecutableHost()
        hasDetachedClosingPresentation = true
        withdrawUnpublishedComposerSubmissionsForPresentationLoss()
        detachRunPresentation()
        cleanUpClosingPresentation()
        retireEmptyDetachedHost(host)
        return host
    }

    private func retireEmptyDetachedHost(_ host: AgentSessionRuntimeHost) {
        guard host.scope.sessions.isEmpty, !host.scope.isRetiring, !host.scope.hasPendingHostEffects else { return }
        host.beginRetirement().startIfNeeded()
    }

    func prepareForWindowClose() async {
        if let task = windowClosePreparationTask {
            await task.value
            return
        }
        guard !hasPreparedForWindowClose, !hasDetachedClosingPresentation else { return }
        if detachExecutionForWindowClose() == nil { await retireAndCancelRuntime() }
    }

    /// Quit and a non-preserving close explicitly retire the runtime. Do not reconsider detach.
    func retireRuntimeForClosingOrQuit() async {
        await retireAndCancelRuntime()
    }

    #if DEBUG
        /// Fixture cleanup deliberately retires/cancels the runtime, even after window close
        /// becomes presentation-only. Characterisation tests still call the real close entry.
        func test_retireAndCancelFixture() async {
            await retireAndCancelRuntime()
            await attachmentRuntime.waitForRetention()
            await test_drainSessionPersistenceAfterWindowClose()
        }
    #endif

    private func retireAndCancelRuntime() async {
        autoWorkflowJudgments.values.forEach { $0.cancel() }
        autoWorkflowJudgments.removeAll()
        cancelReprompt()
        repromptUIStore.recoveries.removeAll()
        if let task = windowClosePreparationTask {
            await task.value
            return
        }
        guard !hasPreparedForWindowClose else { return }
        hasPreparedForWindowClose = true
        workspaceAdoption?.finish(.refused)
        // Explicit retirement and the legacy owner fence producers before the first await.
        // Final originating IO remains permitted.
        let canonicalDrain = runtimeHost.workspaceActivation == nil ? nil : runtimeHost.beginAuthorizedRetirement()
        if canonicalDrain == nil { runtimeSessionStore.beginRetirement() }
        closeOracleBackgroundWindowAdmission()
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await performWindowClosePreparation(canonicalDrain: canonicalDrain)
        }
        windowClosePreparationTask = task
        await task.value
        // Preserve the legacy close path's terminal notifications/activity projection until
        // its existing drain finishes. Runtime-host detachment need not cancel that drain.
        runtimeSessionStore.removeDetachedNotificationSink()
        detachRunPresentation()
    }

    private func cleanUpClosingPresentation() {
        workspaceAdoption?.finish(.refused)
        queuedWorkspaceSwitchOwner = nil
        unregisterObserverRegistrations()
        stopOpenCodeModelsSubscription()
        stopCursorModelsSubscription()
        uiRefreshTask?.cancel()
        uiRefreshTask = nil
        pendingUIRefreshScopesByTabID.removeAll()
        pendingAssistantPresentationByTabID.removeAll()
        cancelSessionIndexRefresh()
        // Teardown drops the ephemeral restoration join/baseline; nothing publishes into a successor.
        sessionIndexStore.abandonSidebarRestore(owner: nil)
    }

    private func performWindowClosePreparation(canonicalDrain: AgentSessionHostDrainRuntime?) async {
        cleanUpClosingPresentation()
        workspaceSwitchProvider.cancelAllBackgroundCleanup()
        if let canonicalDrain {
            // The host retained the producer. A window wait is not a release receipt.
            _ = await canonicalDrain.wait(until: .now.advanced(by: .seconds(2)))
            return
        }
        let tabIDs = Array(sessions.keys)
        await withTaskGroup(of: Void.self) { group in
            for tabID in tabIDs {
                group.addTask { @MainActor [weak self] in
                    guard let self, let session = sessions[tabID] else { return }
                    await prepareSessionForWindowClose(session)
                }
            }
        }
        // Window teardown drops ephemeral presentation state; late producers find no current attempt.
        transcriptRestoration.removeAll()
        liveActivationContinuation = nil
        activeTranscriptPresentationScope = nil
        codexCoordinator.stop()
        claudeCoordinator.stop()
        await runtimeSessionStore.continuation.drainPendingStarts()
        await interactionRuntime.drainPendingEffects()
        await runtimeSessionStore.linkExecution?.drainPendingSendEffects()
        await runtimeSessionStore.linkExecution?.drainPendingStopEffects()
        await applyEditsApprovalStore.cleanupWindowScopes(
            windowID: windowID,
            reason: "Cancelled because window is closing"
        )
    }

    func stopCodexSessionsForManagedLogout() async {
        codexCoordinator.stopRuntimeTasksForManagedLogout()
        let codexSessions = sessions.values.filter(Self.sessionOwnsCodexRuntimeState)
        await withTaskGroup(of: Void.self) { group in
            for session in codexSessions {
                group.addTask { @MainActor [weak self, weak session] in
                    guard let self, let session else { return }
                    if session.selectedAgent == .codexExec {
                        session.cancelEphemeralRuntimeState()
                        interactionRuntime.cancelPendingQuestion(for: session)
                        interactionRuntime.cancelPendingApproval(for: session)
                        await teardownApplyEditsApprovalSessionSync(for: session, cleanupScope: true)
                        AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
                        await teardownMCPControl(for: session, cleanupSessionStore: true)
                        if session.runState.isActive {
                            await cancelAgentRun(
                                tabID: session.tabID,
                                completion: .terminalTeardownCompleted,
                                origin: .internalLifecycle
                            )
                        }
                        await session.disposeProviderIfPresent()
                        await codexCoordinator.shutdownCodexSession(session)
                        let sessionID = boundSessionID(for: session.tabID)
                        await cleanupLegacyMCPRunRoutingIfPresent(
                            boundSessionID: sessionID,
                            liveSession: session,
                            reason: "managed_codex_logout"
                        )
                    } else {
                        await codexCoordinator.shutdownCodexSession(
                            session,
                            preserveNonCodexRunState: true
                        )
                    }
                    persistenceRuntime.scheduleSave(for: session.tabID)
                }
            }
        }
    }

    private static func sessionOwnsCodexRuntimeState(_ session: TabSession) -> Bool {
        session.selectedAgent == .codexExec
            || session.codexController != nil
            || session.codexConversationID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || session.codexRolloutPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private func prepareSessionForWindowClose(_ session: TabSession) async {
        if let drain = runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).closeOracleBackground(for: session), !OracleBackgroundInvocationRegistry.shared.isShuttingDown {
            await drain.value
        }
        removePendingUIRefresh(for: session.tabID)
        cancelPersistedLoad(for: session)
        // cancelEphemeralRuntimeState() cancels and nils agentTask before the
        // graceful cancelAgentRun() path below. This ordering is safe because
        // cancelAgentRun → runService.cancelRun only uses agentTask for a
        // belt-and-suspenders cancel() call (a no-op when nil); the real work
        // — terminal commit barrier, provider dispose, MCP tool cancellation —
        // does not depend on agentTask being non-nil. Cancelling the task
        // handle early just sends the stop signal sooner; the graceful path
        // still finalizes run state and disposes the provider.
        session.cancelEphemeralRuntimeState()
        interactionRuntime.cancelPendingQuestion(for: session)
        interactionRuntime.cancelPendingApproval(for: session)
        await teardownApplyEditsApprovalSessionSync(for: session, cleanupScope: true)
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
        await teardownMCPControl(for: session, cleanupSessionStore: true)
        if workspaceManager?.isSessionRuntimeProjection == true {
            // Private retirement releases supporting infrastructure next. Join existing owned
            // teardown, but never manufacture an attempt for idle or restored revisionless state.
            if session.runState.isActive || (session.runState.isTerminalForCommit && session.lastTerminalCommitRevision != nil) {
                await cancelAgentRun(tabID: session.tabID, completion: .terminalTeardownCompleted, origin: .internalLifecycle)
            }
        } else if session.runState.isActive {
            await cancelAgentRun(tabID: session.tabID, origin: .internalLifecycle)
        }
        await cleanupACPStateForDeletedSession(session)
        await session.disposeProviderIfPresent()
        await codexCoordinator.shutdownCodexSession(session)
        await claudeCoordinator.shutdownClaudeSession(session)
        let sessionID = boundSessionID(for: session.tabID)
        await cleanupLegacyMCPRunRoutingIfPresent(
            boundSessionID: sessionID,
            liveSession: session,
            reason: "window_close"
        )
        await releaseSessionWorktreeOwnership(sessionID: sessionID)
    }

    // MARK: - Tab Management

    private func onTabChanged(_ tabID: UUID?, allowDuringWorkspaceSwitch: Bool = false) {
        // A prepared runtime has no UI selection. Only explicit, consent-fenced preparation may
        // hydrate it; a projected tab publication must never reconnect its provider.
        guard workspaceManager?.isSessionRuntimeProjection != true else { return }
        // An actual duplicate of the complete target with live work joins it; it never advances the
        // generation and abandons that work's continuation (§4.5).
        if let tabID, isDuplicateActivationOfLiveTarget(tabID) {
            return
        }
        sessionActivationGeneration &+= 1
        let activationGeneration = sessionActivationGeneration
        noteSidebarRestoreSelection(tabID)
        let shouldDeferForWorkspaceSwitch = !allowDuringWorkspaceSwitch && workspaceManager?.isSwitchingWorkspace == true
        // Opening a session is the canonical "I've seen it" interaction —
        // clear any unseen-run-state badge the sidebar had queued for it.
        // Runs for every tab activation path (click, keyboard shortcut,
        // programmatic switch, deep link), not just sidebar row selection.
        if let tabID {
            acknowledgeSidebarRunAttention(tabID: tabID)
        }

        guard let tabID else {
            if workspaceSwitchInFlight || shouldDeferForWorkspaceSwitch {
                pendingTabIDForLoad = nil
                publishLoadingTranscriptPresentation(tabID: nil)
                if !isActiveUISyncSuppressed { syncComposerUIState(tabID: nil) }
                return
            }
            activeSessionLoadInProgressTabID = nil
            clearBindings()
            return
        }

        if refusedWorkspaceActivationOwner != nil {
            pendingTabIDForLoad = tabID
            activeSessionLoadInProgressTabID = nil
            if !isActiveUISyncSuppressed { syncComposerUIState(tabID: tabID) }
            return
        }
        if shouldDeferForWorkspaceSwitch || (canonicalWorkspaceHostPreparation != nil && isAwaitingWorkspaceAdoption) {
            pendingTabIDForLoad = tabID
            activeSessionLoadInProgressTabID = tabID
            publishLoadingTranscriptPresentation(tabID: tabID)
            if !isActiveUISyncSuppressed, isAgentModeActive || isAwaitingWorkspaceAdoption || workspaceSwitchInFlight {
                syncComposerUIState(tabID: tabID)
            }
            return
        }

        guard isAgentModeActive else {
            pendingTabIDForLoad = tabID
            return
        }

        guard let session = session(for: tabID, createIfNeeded: false) else {
            if workspaceSwitchInFlight,
               !allowDuringWorkspaceSwitch,
               workspaceManager?.composeTab(with: tabID) == nil
            {
                activeSessionLoadInProgressTabID = tabID
                publishLoadingTranscriptPresentation(tabID: tabID)
                if !isActiveUISyncSuppressed { syncComposerUIState(tabID: tabID) }
                return
            }
            workspaceSwitchInFlight = false
            // No bound agent session for this tab yet.
            activeSessionLoadInProgressTabID = nil
            clearBindings()
            return
        }

        guard !session.hasLoadedPersistedState else {
            workspaceSwitchInFlight = false
            activeSessionLoadInProgressTabID = nil
            applySessionToBindings(session)
            return
        }

        // Newer local content left by a cancelled load owns the scope: re-present it and never
        // automatically retry disk over it (§4.3/§4.5).
        if retainsCancelledLocalDrift(session) {
            workspaceSwitchInFlight = false
            activeSessionLoadInProgressTabID = nil
            publishRetainedLocalProjection(session)
            return
        }

        activeSessionLoadInProgressTabID = tabID
        publishLoadingTranscriptPresentation(tabID: tabID)
        applySessionToBindings(session)
        liveActivationContinuation = (tabID, activationGeneration)
        Task { [weak self] in
            guard let self else { return }
            defer {
                if liveActivationContinuation?.tabID == tabID,
                   liveActivationContinuation?.generation == activationGeneration
                {
                    liveActivationContinuation = nil
                }
            }
            #if DEBUG
                defer { test_afterTabActivationContinuation?(tabID, activationGeneration) }
            #endif
            await loadSessionFromDisk(for: session)
            guard sessionActivationGeneration == activationGeneration else { return }
            guard currentTabID == tabID else { return }
            guard sessions[tabID] === session else { return }
            workspaceSwitchInFlight = false
            // A cancelled load whose newer local content owns the scope keeps that projection instead
            // of the strict loading frame (§4.3).
            if retainsCancelledLocalDrift(session) {
                activeSessionLoadInProgressTabID = nil
                publishRetainedLocalProjection(session)
                return
            }
            applySessionToBindings(session)
            activeSessionLoadInProgressTabID = nil
            if session.operationAdmissionFailureMessage == nil,
               session.selectedAgent == .codexExec, session.runState.isActive
            {
                await codexCoordinator.ensureCodexNativeSession(session: session)
            }
            if session.operationAdmissionFailureMessage == nil,
               session.selectedAgent.usesClaudeNativeRuntime, session.runState.isActive
            {
                await reconnectClaudeNativeSessionIfNeeded(session)
            }
        }
    }

    func authoritativeSessionID(for tab: ComposeTabState) -> UUID? {
        sessions[tab.id]?.activeAgentSessionID ?? tab.activeAgentSessionID
    }

    func explicitActiveSessionID(for tabID: UUID) -> UUID? {
        if let sessionID = sessions[tabID]?.activeAgentSessionID {
            return sessionID
        }
        if let tabSessionID = workspaceManager?.composeTab(with: tabID)?.activeAgentSessionID {
            return tabSessionID
        }
        if let tabSessionID = workspaceManager?.activeAgentSessionID(forTabID: tabID) {
            return tabSessionID
        }
        let canUseWorkspaceSnapshot = workspaceSwitchInFlight
            || workspaceManager?.isSwitchingWorkspace == true
            || workspaceManager == nil
        guard canUseWorkspaceSnapshot else {
            return nil
        }
        if let tabSessionID = lastKnownWorkspaceSnapshot?.composeTabs.first(where: { $0.id == tabID })?.activeAgentSessionID {
            return tabSessionID
        }
        if let tabSessionID = lastKnownWorkspaceSnapshot?.stashedTabs.first(where: { $0.tab.id == tabID })?.tab.activeAgentSessionID {
            return tabSessionID
        }
        return nil
    }

    func composerSourceAgentSessionID(tabID: UUID, session: TabSession?) -> UUID? {
        session?.activeAgentSessionID ?? explicitActiveSessionID(for: tabID)
    }

    private func preferredSidebarSessionID(for tabID: UUID) -> UUID? {
        if let workspaceManager,
           let workspaceID = workspaceManager.activeWorkspaceID,
           let tab = workspaceManager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID)
        {
            return preferredActiveSidebarEntry(for: tabID, tabName: tab.name, workspaceID: workspaceID)?.id
        }
        return AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tabID, tabName: nil, entries: sessionIndexStore.ownerValidatedEntries(forTabID: tabID))?.id
    }

    func boundSessionID(for tabID: UUID) -> UUID? {
        explicitActiveSessionID(for: tabID) ?? preferredSidebarSessionID(for: tabID)
    }

    func agentWorkspaceLookupContextIdentity(tabID: UUID?, session: TabSession? = nil) -> AgentWorkspaceLookupContextIdentity {
        guard let tabID else {
            return AgentWorkspaceLookupContextSource(activeAgentSessionID: nil, worktreeBindings: []).identity
        }
        let resolvedSession = session ?? sessions[tabID]
        return AgentWorkspaceLookupContextSource(
            activeAgentSessionID: composerSourceAgentSessionID(tabID: tabID, session: resolvedSession),
            worktreeBindings: resolvedSession?.worktreeBindings ?? []
        ).identity
    }

    func activeAgentWorkspaceLookupContext() async -> WorkspaceLookupContext {
        guard let tabID = currentTabID else { return .visibleWorkspace }
        return await agentWorkspaceLookupContext(tabID: tabID, session: sessions[tabID])
    }

    func agentWorkspaceLookupContext(tabID: UUID, session: TabSession? = nil) async -> WorkspaceLookupContext {
        guard let source = providerWorkspaceSource(tabID: tabID, session: session) else { return .visibleWorkspace }
        return await source.lookupContext()
    }

    private func providerWorkspaceSource(tabID: UUID?, session: TabSession?) -> AgentSessionProviderInputRuntime.WorkspaceSource? {
        guard let store = promptManager?.workspaceFileContextStore else { return nil }
        guard let tabID else { return .init(store: store, lookupSource: nil) }
        let resolvedSession = session ?? sessions[tabID]
        let source: AgentWorkspaceLookupContextSource? = resolvedSession?.worktreeBindingTransitionInProgress == true ? nil : .init(
            activeAgentSessionID: composerSourceAgentSessionID(tabID: tabID, session: resolvedSession),
            worktreeBindings: resolvedSession?.worktreeBindings ?? []
        )
        return .init(store: store, lookupSource: source)
    }

    private func makeSession(for tabID: UUID) -> TabSession {
        _ = persistenceRuntime
        _ = mcpRuntime
        runtimeSessionStore.observation.coalescesDerivedRefresh = { [weak self] in
            guard let self else { return false }
            #if DEBUG
                return promptManager != nil || test_allowsScheduledDerivedTranscriptRefreshWithoutPromptManager
            #else
                return promptManager != nil
            #endif
        }
        let newSession = runtimeSessionStore.makeSession(tabID: tabID, perfRecorder: perfRecorder)
        // Initialize new session with current UI selection
        newSession.selectedAgent = selectedAgent
        newSession.selectedModelRaw = selectedModelRaw
        newSession.selectedReasoningEffortRaw = selectedReasoningEffortRaw
        newSession.autoEditEnabled = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()
        if let sessionID = explicitActiveSessionID(for: tabID),
           let indexEntry = ownerValidatedSessionIndex[sessionID]
        {
            seedUnhydratedSession(newSession, from: indexEntry)
        } else if explicitActiveSessionID(for: tabID) == nil, newSession.selectedAgent.usesClaudeTooling {
            newSession.selectedClaudeEffortRaw = newSession.selectedClaudeEffortRaw ?? providerBindingService.claudeEffortLevel(
                forModelRaw: newSession.selectedModelRaw,
                agentKind: newSession.selectedAgent
            ).rawValue
        }
        if let draft = tabDraftText.removeValue(forKey: tabID) {
            newSession.draftText = draft
        }
        return newSession
    }

    func agentMessageRuntimeFooters(for tabID: UUID?) -> [UUID: AgentMessageRuntimeFooter] {
        guard let tabID,
              let session = sessions[tabID]
        else {
            return [:]
        }
        return session.agentMessageRuntimeFootersByItemID
    }

    /// Reversal record for `recordAgentTurnUserAnchor`, so an optimistic user
    /// bubble that is later removed before provider dispatch can also roll back
    /// the turn-runtime bookkeeping recorded for it. Every restore is guarded
    /// against interleaved mutations: state is only reverted when it still
    /// matches what `recordAgentTurnUserAnchor` wrote.
    typealias AgentTurnUserAnchorRollbackState = RepoPromptApp.AgentTurnUserAnchorRollbackState

    /// Internal rather than private so the cross-session send transaction records and rolls back
    /// exactly the same turn-runtime bookkeeping as a local submit. A parallel implementation would
    /// be a second source of truth for elapsed timers and turn footers.
    @discardableResult
    func recordAgentTurnUserAnchor(
        for session: TabSession,
        userItem: AgentChatItem
    ) -> AgentTurnUserAnchorRollbackState {
        runtimeSessionStore.turnTiming.recordAgentTurnUserAnchor(for: session, userItem: userItem)
    }

    /// Rolls back the turn-runtime bookkeeping recorded for an optimistic user
    /// bubble whose turn was never delivered to the provider. Restores are
    /// conditional so state mutated by other runtime activity in the meantime
    /// is never overwritten.
    func rollbackAgentTurnUserAnchor(
        _ rollback: AgentTurnUserAnchorRollbackState,
        session: TabSession
    ) {
        runtimeSessionStore.turnTiming.rollbackAgentTurnUserAnchor(rollback, session: session)
    }

    @discardableResult
    private func completeNextAgentTurnRuntimeFooterIfNeeded(
        for session: TabSession,
        endedAt: Date,
        maxSequenceIndexExclusive explicitMaxSequenceIndexExclusive: Int? = nil
    ) -> AgentTurnUserAnchorRollbackState.CompletedFooter? {
        runtimeSessionStore.turnTiming.completeNextAgentTurnRuntimeFooterIfNeeded(for: session, endedAt: endedAt, maxSequenceIndexExclusive: explicitMaxSequenceIndexExclusive)
    }

    private func prepareSessionForRunStart(tabID: UUID, session: TabSession) async {
        if session.activeAgentSessionID == nil,
           let explicitSessionID = explicitActiveSessionID(for: tabID)
        {
            _ = installPersistentSessionBinding(
                sessionID: explicitSessionID,
                on: session,
                mutationTarget: .runtimeOnly,
                invalidateAsyncWork: false
            )
        }

        guard session.activeAgentSessionID != nil else {
            return
        }

        if !session.hasLoadedPersistedState {
            await loadSessionFromDisk(for: session)
        }
    }

    func session(for tabID: UUID, createIfNeeded: Bool) -> TabSession? {
        if let existing = sessions[tabID] {
            interactionRuntime.ensureApprovalSync(for: existing)
            return existing
        }
        guard canonicalWorkspaceHostPreparation == nil || !isAwaitingWorkspaceAdoption else { return nil }
        let explicitSessionID = explicitActiveSessionID(for: tabID)
        guard createIfNeeded || explicitSessionID != nil else {
            return nil
        }
        let newSession = makeSession(for: tabID)
        if let explicitSessionID {
            _ = installPersistentSessionBinding(
                sessionID: explicitSessionID,
                on: newSession,
                mutationTarget: .runtimeOnly,
                invalidateAsyncWork: false
            )
        }
        if newSession.activeAgentSessionID == nil {
            newSession.initializeUnboundConversation()
        }
        seedSortMetadataForUnhydratedSession(newSession, tabID: tabID)
        sessions[tabID] = newSession
        if let scope = transcriptPresentationScope(for: newSession) {
            if explicitSessionID != nil { transcriptRestoration.expectSavedBinding(in: scope) }
            if tabID == currentTabID, !isActiveUISyncSuppressed { syncTranscriptUIState() }
        }
        interactionRuntime.ensureApprovalSync(for: newSession)
        return newSession
    }

    private func seedSortMetadataForUnhydratedSession(_ session: TabSession, tabID: UUID) {
        guard session.activeAgentSessionID != nil, !session.hasLoadedPersistedState else { return }
        if let sessionID = session.activeAgentSessionID,
           let indexEntry = ownerValidatedSessionIndex[sessionID]
        {
            seedUnhydratedSession(session, from: indexEntry)
        }
        if let cachedLastUserMessageAt = ownerValidatedSessionListSortDates[tabID] {
            session.lastUserMessageAt = cachedLastUserMessageAt
        }
        if let tabLastModified = promptManager?.currentComposeTabs.first(where: { $0.id == tabID })?.lastModified
            ?? workspaceManager?.composeTab(with: tabID)?.lastModified
        {
            session.lastActivityAt = tabLastModified
        }
    }

    private func seedUnhydratedSession(_ session: TabSession, from indexEntry: AgentSessionIndexEntry) {
        let normalizedSelection = AgentModelCatalog.normalizePersistedSelection(
            agentRaw: indexEntry.agentKindRaw,
            modelRaw: indexEntry.agentModelRaw
        )
        session.selectedAgent = normalizedSelection.agent
        session.selectedModelRaw = normalizedSelection.modelRaw
        session.selectedReasoningEffortRaw = indexEntry.agentReasoningEffortRaw
        session.selectedClaudeEffortRaw = session.selectedAgent.usesClaudeTooling
            ? indexEntry.agentReasoningEffortRaw : nil
        session.acpModelParameterSelections = indexEntry.acpModelParameterSelections
        session.createdByOverseerSessionID = indexEntry.createdByOverseerSessionID
        session.organizationalParentID = indexEntry.organizationalParentID
        session.delegationScopeID = indexEntry.delegationScopeID
        session.autoEditEnabled = indexEntry.autoEditEnabled
        session.oversight.autoWakeOnUpdates = indexEntry.autoWakeOnOversightUpdates
        session.oversight.autoWakeTargetSessionIDs = indexEntry.agentSessionLinkAutoWakeTargetSessionIDs
        session.oversight.routineWakeIntervalEnabled = indexEntry.routineWakeIntervalEnabled
        session.oversight.routineWakeIntervalSeconds = AgentSessionLinkRoutineWakeInterval.normalized(indexEntry.routineWakeIntervalSeconds)
        session.oversight.periodicIdleWakeEnabled = indexEntry.periodicIdleWakeEnabled
        session.oversight.periodicIdleWakeIntervalSeconds = AgentSessionLinkPeriodicWakeInterval.normalized(indexEntry.periodicIdleWakeIntervalSeconds)
    }

    func applyTranscriptViewportBindingState(
        to session: TabSession,
        viewportState: AgentTranscriptViewportState,
        armingState: AgentTranscriptAutoFollowArmingState? = nil
    ) {
        let nextArmingState = armingState ?? session.transcriptAutoFollowArmingState
        guard session.transcriptViewportState != viewportState
            || session.transcriptAutoFollowArmingState != nextArmingState
        else {
            return
        }
        session.transcriptViewportState = viewportState
        session.transcriptAutoFollowArmingState = nextArmingState
        guard session.tabID == currentTabID else { return }
        updateBindingsFromSession(session)
    }

    func cancelPersistedLoad(for session: TabSession) {
        session.persistedLoadTask?.cancel()
        session.persistedLoadTask = nil
    }

    func markSessionAsFreshlyCreated(_ session: TabSession) {
        guard case .creating = session.qualifiedRestorationReadiness else { return }
        cancelPersistedLoad(for: session)
        let isLiveSession = sessions[session.tabID] === session
        if isLiveSession { transcriptRestoration.invalidateBinding(for: session.tabID) }
        defer {
            if isLiveSession { syncTranscriptUIState() }
        }
        session.hasLoadedPersistedState = true
        session.lastActivityAt = Date()
        session.lastUserMessageAt = nil
        session.parentSessionID = nil
        session.createdByOverseerSessionID = nil
        session.organizationalParentID = nil
        session.delegationScopeID = nil
        session.worktreeBindings = []
        session.worktreeMergeOperations = []
        sessionIndexStore.removeSortDate(forTabID: session.tabID)
        if currentTabID == session.tabID {
            activeSessionLoadInProgressTabID = nil
            workspaceSwitchInFlight = false
            setActiveTranscriptBindingsHydrated(true)
        }
    }

    func session(for tabID: UUID) -> TabSession {
        // The create-if-needed path only refuses while the canonical presenter lacks authority.
        // Never bypass it by inserting a fallback into the old scope.
        session(for: tabID, createIfNeeded: true) ?? unadmittedSession(tabID: tabID)
    }

    func applyEditsScope(for tabID: UUID) -> ApplyEditsApprovalScope {
        ApplyEditsApprovalScope(windowID: windowID, tabID: tabID)
    }

    private func teardownApplyEditsApprovalSessionSync(
        for session: TabSession,
        cleanupScope: Bool
    ) async {
        await interactionRuntime.teardownApprovalSync(for: session, cleanupScope: cleanupScope)
    }

    private func handleSidebarRefreshBindingMutation(
        tabID: UUID,
        sessionID: UUID?
    ) {
        // Native row providers capture the UUID from the sidebar's cached row.
        // Publish identity changes even when no index refresh is in flight.
        syncSidebarUIState(refresh: true, reason: .sessionList)
        guard let token = activeSessionIndexRefreshToken,
              sessionIndexStore.isOwnerCurrent(token.owner),
              activeSessionIndexRefreshValidTabIDs.contains(tabID)
        else {
            return
        }
        let expectedSessionID = activeSessionIndexRefreshBoundSessionIDByTabID[tabID]
        guard expectedSessionID != sessionID else { return }

        let workspace = currentWorkspaceSnapshot(for: token.owner)
            ?? activeSessionIndexRefreshWorkspace
        cancelSessionIndexRefresh()
        sessionIndexStore.setSessionListCacheReady(false, for: token.owner)
        guard let workspace,
              workspace.id == token.owner.workspaceID,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            // Mismatched owner/workspace abandons the old transaction (§5.5).
            sessionIndexStore.abandonSidebarRestore(owner: token.owner)
            return
        }
        // Same-owner restart is a replacement: the join transfers to the new token.
        refreshSessionListCache(for: workspace, owner: token.owner)
    }

    /// Identity-only preparation of already-loaded state. Never mounts, hydrates, or resumes.
    /// A repaired binding remains pending: menu activity cannot earn restoration authority.
    func prepareSidebarOversightSession(tabID: UUID, sessionID: UUID, workspaceID: UUID) {
        guard let session = sessions[tabID], session.activeAgentSessionID == nil,
              session.hasLoadedPersistedState, session.persistedLoadTask == nil,
              !session.bindingTransitionInProgress, !bindingHasSynchronousOwnership(session), !session.isDirty,
              !Task.isCancelled, workspaceManager?.activeWorkspaceID == workspaceID,
              agentSessionLinkComposeTabDescriptors().contains(where: {
                  $0.tabID == tabID && $0.sessionID == sessionID && $0.workspaceID == workspaceID
              }),
              AgentSessionLinkRuntimeBridge.shared.canPrepareSidebarSession(.init(
                  windowID: windowID, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID
              )),
              !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
              !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID)
        else { return }
        _ = installPersistentSessionBinding(
            sessionID: sessionID, on: session, mutationTarget: .runtimeOnly, invalidateAsyncWork: false
        )
        if currentTabID == session.tabID {
            publishTranscriptPresentation(from: session)
        }
    }

    private enum PersistentSessionBindingMutationTarget {
        case runtimeOnly
        case compareAndSet(workspaceID: UUID)
    }

    /// Single mutation path for the runtime binding between a compose tab and a
    /// persistent Agent session. Workspace metadata mirrors this identity but is
    /// never used as a generation source.
    @discardableResult
    private func installPersistentSessionBinding(
        sessionID: UUID?,
        on session: TabSession,
        mutationTarget: PersistentSessionBindingMutationTarget,
        invalidateAsyncWork: Bool,
        freshCreation: AgentSessionCreationClaim? = nil
    ) -> AgentPersistentSessionBindingIdentity? {
        if let sessionID, !runtimeSessionStore.permitsBinding(sessionID, on: session) { return nil }
        if let sessionID, workspaceManager?.isSessionRuntimeProjection != true,
           preparedSessionRuntimes?.hasPreparedRuntime(sessionID) == true
        {
            return nil
        }
        if let freshCreation, case let .compareAndSet(workspaceID) = mutationTarget,
           freshCreation.workspaceID != workspaceID { return nil }
        var qualifiesUnscopedBinding = false
        if session.activeAgentSessionID == sessionID {
            guard case let .compareAndSet(workspaceID) = mutationTarget,
                  let binding = session.persistentSessionBindingIdentity
            else {
                return session.persistentSessionBindingIdentity
            }
            if let boundWorkspaceID = binding.workspaceID {
                return boundWorkspaceID == workspaceID ? binding : nil
            }
            // An explicit carrier CAS may qualify an otherwise idle unscoped binding. Rotate
            // its incarnation and rehydrate; neither UI selection nor old readiness earns the
            // new workspace's payload authority. Never disturb admitted work or an in-flight save.
            guard !session.bindingTransitionInProgress, !session.isDirty,
                  !session.qualifiedRestorationReadiness.isCreating,
                  !bindingHasSynchronousOwnership(session),
                  !saveInFlightSessionIDs.contains(binding.sessionID),
                  workspaceManager?.activeAgentSessionID(forTabID: session.tabID, inWorkspaceID: workspaceID) == binding.sessionID
            else { return nil }
            qualifiesUnscopedBinding = true
        }

        if let owner = session.oracleBackgroundOwner {
            runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).closeOracleBackground(for: session)
            guard OracleBackgroundInvocationRegistry.shared.isDrained(owner) else { return nil }
            session.oracleBackgroundOwner = nil
            session.oracleBackgroundDrain = nil
            session.oracleBackgroundAwareness.resetContext()
        }
        let previousSessionID = session.activeAgentSessionID
        let previousBinding = session.persistentSessionBindingIdentity
        var deferredCreationWorkspaceID: UUID?
        switch mutationTarget {
        case .runtimeOnly:
            break
        case let .compareAndSet(workspaceID):
            guard let workspaceManager else { return nil }
            let currentWorkspaceSessionID = workspaceManager.activeAgentSessionID(
                forTabID: session.tabID,
                inWorkspaceID: workspaceID
            )
            guard currentWorkspaceSessionID == previousSessionID else {
                #if DEBUG
                    perfRecorder.event(
                        "agentSessionBinding.workspaceConflict",
                        tabID: session.tabID,
                        fields: [
                            "expectedSessionID": previousSessionID?.uuidString ?? "nil",
                            "currentSessionID": currentWorkspaceSessionID?.uuidString ?? "nil",
                            "requestedSessionID": sessionID?.uuidString ?? "nil"
                        ]
                    )
                #endif
                return nil
            }
            if freshCreation != nil {
                guard previousSessionID == nil else { return nil }
                deferredCreationWorkspaceID = workspaceID
            } else {
                guard workspaceManager.compareAndSetActiveAgentSessionID(
                    expected: previousSessionID,
                    replacement: sessionID,
                    forTabID: session.tabID,
                    inWorkspaceID: workspaceID
                ) else {
                    return nil
                }
            }
        }

        if session.claudeController != nil {
            let retiredRunID = session.runID
            claudeCoordinator.prepareForConversationResetSync(session)
            if let retiredRunID {
                Task { await self.cleanupLegacyMCPRunRoutingIfPresent(boundSessionID: previousSessionID, liveSession: nil, explicitRunID: retiredRunID, reason: "claudeNative.rebind") }
            }
        }
        if invalidateAsyncWork {
            cancelPersistedLoad(for: session)
            removePendingUIRefresh(for: session.tabID)
        }
        _ = session.beginPersistentBindingTransition()
        let bindingWorkspaceID: UUID?
        switch mutationTarget {
        case let .compareAndSet(workspaceID):
            bindingWorkspaceID = workspaceID
        case .runtimeOnly:
            let carriers = workspaceManager?.workspaces.filter { workspace in
                workspace.composeTabs.contains { $0.id == session.tabID }
                    || workspace.stashedTabs.contains { $0.tab.id == session.tabID }
            } ?? []
            let workspaceIDs = Set(carriers.map(\.id))
            bindingWorkspaceID = freshCreation?.workspaceID ?? (workspaceIDs.count == 1 ? workspaceIDs.first : nil)
        }
        let binding = sessionID.map {
            AgentPersistentSessionBindingIdentity(tabID: session.tabID, sessionID: $0, workspaceID: bindingWorkspaceID)
        }
        session.installPersistentSessionBinding(binding)
        if qualifiesUnscopedBinding { session.hasLoadedPersistedState = false }
        if let freshCreation {
            _ = session.acceptFreshCreation(freshCreation, workspaceID: freshCreation.workspaceID)
        }
        if let workspaceID = deferredCreationWorkspaceID {
            guard freshCreation?.creationHandle != nil,
                  workspaceManager?.compareAndSetActiveAgentSessionID(
                      expected: previousSessionID, replacement: sessionID,
                      forTabID: session.tabID, inWorkspaceID: workspaceID
                  ) == true
            else {
                // Only this unpublished fresh binding is rolled back. Its consumed claim is retired.
                session.installPersistentSessionBinding(previousBinding)
                return nil
            }
        }
        // The previous incarnation's presentation evidence never describes the new scope (§4.1/§4.2).
        if sessions[session.tabID] === session {
            transcriptRestoration.invalidateBinding(for: session.tabID)
            if !isActiveUISyncSuppressed {
                syncTranscriptUIState()
            }
        }
        handleSidebarRefreshBindingMutation(
            tabID: session.tabID,
            sessionID: sessionID
        )
        rebuildAgentSessionLinkSubagentCensus()
        postAgentSessionBindingDidChange(
            tabID: session.tabID,
            previousSessionID: previousSessionID,
            sessionID: sessionID
        )

        if session.tabID == currentTabID {
            publishLoadingTranscriptPresentation(tabID: session.tabID)
        }
        #if DEBUG
            let workspaceMetadataUpdated = switch mutationTarget {
            case .runtimeOnly: false
            case .compareAndSet: true
            }
            perfRecorder.event(
                "agentSessionBinding.mutated",
                tabID: session.tabID,
                fields: [
                    "sessionID": sessionID?.uuidString ?? "nil",
                    "bindingGeneration": binding?.generation.uuidString ?? "nil",
                    "transitionGeneration": String(session.bindingTransitionGeneration),
                    "workspaceMetadataUpdated": String(workspaceMetadataUpdated)
                ]
            )
        #endif
        return binding
    }

    @discardableResult
    private func installPersistentSessionBindingUpdatingInferredWorkspace(
        sessionID: UUID?,
        on session: TabSession,
        invalidateAsyncWork: Bool,
        freshCreation: AgentSessionCreationClaim? = nil
    ) -> AgentPersistentSessionBindingIdentity? {
        guard let workspaceManager else {
            return installPersistentSessionBinding(
                sessionID: sessionID,
                on: session,
                mutationTarget: .runtimeOnly,
                invalidateAsyncWork: invalidateAsyncWork,
                freshCreation: freshCreation
            )
        }

        let workspaceID: UUID? = if let activeWorkspaceID = workspaceManager.activeWorkspaceID {
            activeWorkspaceID
        } else if let ownerWorkspaceID = sessionIndexOwner?.workspaceID {
            ownerWorkspaceID
        } else if let snapshotWorkspaceID = lastKnownWorkspaceSnapshot?.id {
            snapshotWorkspaceID
        } else {
            workspaceManager.workspaces.first(where: { workspace in
                workspace.composeTabs.contains(where: { $0.id == session.tabID })
                    || workspace.stashedTabs.contains(where: { $0.tab.id == session.tabID })
            })?.id
        }
        guard let workspaceID else { return nil }
        return installPersistentSessionBinding(
            sessionID: sessionID,
            on: session,
            mutationTarget: .compareAndSet(workspaceID: workspaceID),
            invalidateAsyncWork: invalidateAsyncWork,
            freshCreation: freshCreation
        )
    }

    private func postAgentSessionBindingDidChange(
        tabID: UUID,
        previousSessionID: UUID?,
        sessionID: UUID?
    ) {
        NotificationCenter.default.post(
            name: .agentSessionBindingDidChange,
            object: self,
            userInfo: [
                "tabID": tabID,
                "windowID": windowID,
                "previousSessionID": previousSessionID as Any,
                "sessionID": sessionID as Any
            ]
        )
    }

    /// Single creation point for attaching an Agent session identity to a compose tab.
    @discardableResult
    private func ensureSessionBoundToTab(
        _ session: TabSession, onCreated: ((AgentSessionCreationHandle) -> Void)? = nil
    ) -> UUID? {
        if let existing = session.activeAgentSessionID {
            return existing
        }
        guard let workspaceID = workspaceManager?.activeWorkspaceID else { return nil }
        let creation = AgentSessionCreationClaim(workspaceID: workspaceID)
        let binding = runtimeSessionStore.presentation.withActiveUISyncSuppressed {
            installPersistentSessionBindingUpdatingInferredWorkspace(
                sessionID: creation.sessionID,
                on: session,
                invalidateAsyncWork: true,
                freshCreation: creation
            )
        }
        syncTranscriptUIState()
        if let handle = creation.creationHandle {
            onCreated?(handle)
        }
        return binding?.sessionID
    }

    /// A point snapshot closes over the target's real tab claims, including claims by another
    /// identity on those tabs. No unrelated carrier or metadata row participates in resolution.
    private func makePersistentBindingResolutionSnapshot(for sessionIDs: Set<UUID>) -> PersistentBindingResolutionSnapshot {
        guard let workspaceManager else { return makePersistentBindingResolutionSnapshot() }
        #if DEBUG
            test_persistentBindingResolutionSnapshotBuildCount &+= 1
        #endif
        let index = ownerValidatedSessionIndex
        var indexed: [UUID: UUID] = [:]
        var tabIDs: Set<UUID> = []
        for id in sessionIDs {
            if let tabID = index[id]?.tabID {
                indexed[id] = tabID
                tabIDs.insert(tabID)
            }
            tabIDs.formUnion(runtimeSessionStore.liveSessionTabIDs(for: id))
        }
        let persisted = workspaceManager.sessionBindingCarrierSnapshot(sessionIDs: sessionIDs, additionalTabIDs: tabIDs)
        tabIDs.formUnion(persisted.claims.keys)
        var live: [UUID: UUID] = [:]
        for tabID in tabIDs {
            #if DEBUG
                test_persistentBindingClaimRowsVisited += 1
            #endif
            if let id = sessions[tabID]?.activeAgentSessionID {
                live[tabID] = id
            }
        }
        return persistentBindingSnapshot(
            liveClaimsByTabID: live, workspaceClaimsByTabID: persisted.claims,
            indexedTabIDBySessionID: indexed, composeTabIDs: persisted.composeTabIDs
        )
    }

    private func persistentBindingSnapshot(
        liveClaimsByTabID: [UUID: UUID], workspaceClaimsByTabID: [UUID: Set<UUID>],
        indexedTabIDBySessionID: [UUID: UUID], composeTabIDs: Set<UUID>
    ) -> PersistentBindingResolutionSnapshot {
        var claimedTabIDsBySessionID: [UUID: Set<UUID>] = [:]
        var conflictingTabIDsBySessionID: [UUID: Set<UUID>] = [:]
        for (tabID, sessionID) in liveClaimsByTabID {
            claimedTabIDsBySessionID[sessionID, default: []].insert(tabID)
        }
        for (tabID, persistedClaims) in workspaceClaimsByTabID {
            for sessionID in persistedClaims {
                claimedTabIDsBySessionID[sessionID, default: []].insert(tabID)
            }
            if persistedClaims.count > 1 || liveClaimsByTabID[tabID].map({ !persistedClaims.isEmpty && !persistedClaims.contains($0) }) == true {
                for sessionID in persistedClaims {
                    conflictingTabIDsBySessionID[sessionID, default: []].insert(tabID)
                }
                if let liveID = liveClaimsByTabID[tabID] {
                    conflictingTabIDsBySessionID[liveID, default: []].insert(tabID)
                }
            }
        }
        return PersistentBindingResolutionSnapshot(
            liveClaimsByTabID: liveClaimsByTabID, workspaceClaimsByTabID: workspaceClaimsByTabID,
            claimedTabIDsBySessionID: claimedTabIDsBySessionID, conflictingTabIDsBySessionID: conflictingTabIDsBySessionID,
            indexedTabIDBySessionID: indexedTabIDBySessionID, composeTabIDs: composeTabIDs
        )
    }

    private func makePersistentBindingResolutionSnapshot() -> PersistentBindingResolutionSnapshot {
        #if DEBUG
            test_persistentBindingResolutionSnapshotBuildCount &+= 1
        #endif
        let liveClaimsByTabID = Dictionary(uniqueKeysWithValues: sessions.values.compactMap { session in
            session.activeAgentSessionID.map { (session.tabID, $0) }
        })
        var workspaceClaimsByTabID: [UUID: Set<UUID>] = [:]
        var composeTabIDs = Set<UUID>()

        let workspaces = workspaceManager?.workspaces ?? lastKnownWorkspaceSnapshot.map { [$0] } ?? []
        for workspace in workspaces {
            for tab in workspace.composeTabs {
                if workspaceManager != nil {
                    composeTabIDs.insert(tab.id)
                }
                if let claimedSessionID = tab.activeAgentSessionID {
                    workspaceClaimsByTabID[tab.id, default: []].insert(claimedSessionID)
                }
            }
            for stashed in workspace.stashedTabs {
                if let claimedSessionID = stashed.tab.activeAgentSessionID {
                    workspaceClaimsByTabID[stashed.tab.id, default: []].insert(claimedSessionID)
                }
            }
        }

        return persistentBindingSnapshot(
            liveClaimsByTabID: liveClaimsByTabID,
            workspaceClaimsByTabID: workspaceClaimsByTabID,
            indexedTabIDBySessionID: ownerValidatedSessionIndex.mapValues(\.tabID),
            composeTabIDs: composeTabIDs
        )
    }

    private func persistentBindingResolution(
        for sessionID: UUID,
        using snapshot: PersistentBindingResolutionSnapshot,
        includeIndexFallback: Bool = true
    ) -> PersistentBindingResolution {
        let authoritativeCandidates = snapshot.claimedTabIDsBySessionID[sessionID] ?? []
        let conflictingTabIDs = snapshot.conflictingTabIDsBySessionID[sessionID] ?? []

        if !conflictingTabIDs.isEmpty || authoritativeCandidates.count > 1 {
            let candidates = authoritativeCandidates.union(conflictingTabIDs).sorted { $0.uuidString < $1.uuidString }
            #if DEBUG
                perfRecorder.event(
                    "mcp.routing.ambiguousAgentSession",
                    fields: [
                        "sessionID": sessionID.uuidString,
                        "candidateTabIDs": candidates.map(\.uuidString).joined(separator: ","),
                        "conflictingTabIDs": conflictingTabIDs.map(\.uuidString).sorted().joined(separator: ",")
                    ]
                )
            #endif
            return .ambiguous(tabIDs: candidates)
        }
        if let tabID = authoritativeCandidates.first {
            return .unique(tabID: tabID)
        }
        if includeIndexFallback,
           let indexedTabID = snapshot.indexedTabIDBySessionID[sessionID],
           snapshot.composeTabIDs.contains(indexedTabID),
           snapshot.liveClaimsByTabID[indexedTabID] == nil,
           snapshot.workspaceClaimsByTabID[indexedTabID]?.isEmpty != false
        {
            return .unique(tabID: indexedTabID)
        }
        return .notFound
    }

    private func persistentBindingResolution(
        for sessionID: UUID,
        includeIndexFallback: Bool = true
    ) -> PersistentBindingResolution {
        persistentBindingResolution(
            for: sessionID,
            using: makePersistentBindingResolutionSnapshot(for: [sessionID]),
            includeIndexFallback: includeIndexFallback
        )
    }

    private func ambiguousAgentSessionError() -> MCPError {
        MCPError.invalidParams(
            "ambiguous_agent_session: The requested agent session is bound to multiple tabs."
        )
    }

    func authoritativeLiveSession(for sessionID: UUID) throws -> TabSession? {
        try authoritativeLiveSession(for: sessionID, using: makePersistentBindingResolutionSnapshot(for: [sessionID]))
    }

    /// Fresh rich liveness values sharing one carrier census, for synchronous inventory projection.
    func authoritativeLiveSessions(for sessionIDs: Set<UUID>) -> [UUID: Result<TabSession?, Error>] {
        guard !sessionIDs.isEmpty else { return [:] }
        let snapshot = makePersistentBindingResolutionSnapshot(for: sessionIDs)
        return Dictionary(uniqueKeysWithValues: sessionIDs.map { id in
            (id, Result { try authoritativeLiveSession(for: id, using: snapshot) })
        })
    }

    /// Immutable observations from one synchronous binding census. Never retain these across an
    /// await or mutation as an authority proof; each operation must take a fresh census.
    enum AuthoritativeLiveSessionState: Equatable {
        case notFound
        case idle
        case running
        case ambiguous
    }

    func authoritativeLiveSessionStates(for sessionIDs: Set<UUID>) -> [UUID: AuthoritativeLiveSessionState] {
        authoritativeLiveSessionCensus(for: sessionIDs).states
    }

    /// Rich liveness values and their states observed from one binding census, for a read that needs
    /// both (runtime owners and liveness accounting) without building a second census in the same turn.
    struct AuthoritativeLiveSessionCensus {
        let sessions: [UUID: Result<TabSession?, Error>]
        /// Observed when the census is taken, never re-derived later from a mutated session.
        let states: [UUID: AuthoritativeLiveSessionState]
    }

    func authoritativeLiveSessionCensus(for sessionIDs: Set<UUID>) -> AuthoritativeLiveSessionCensus {
        let sessions = authoritativeLiveSessions(for: sessionIDs)
        return AuthoritativeLiveSessionCensus(sessions: sessions, states: sessions.mapValues { result in
            switch result {
            case let .success(session?): session.runState.isActive ? .running : .idle
            case .success(nil): .notFound
            case .failure: .ambiguous
            }
        })
    }

    private func authoritativeLiveSession(
        for sessionID: UUID,
        using snapshot: PersistentBindingResolutionSnapshot
    ) throws -> TabSession? {
        switch persistentBindingResolution(for: sessionID, using: snapshot) {
        case let .unique(tabID):
            guard let session = sessions[tabID], session.activeAgentSessionID == sessionID else { return nil }
            return session
        case .notFound:
            return nil
        case .ambiguous:
            throw ambiguousAgentSessionError()
        }
    }

    private func persistentBindingTransitionIsCurrent(_ token: PersistentBindingTransitionToken) -> Bool {
        guard let session = sessions[token.tabID] else { return false }
        return token.matches(session)
    }

    private func bindingHasSynchronousOwnership(_ session: TabSession) -> Bool {
        session.activeRunOwnership != nil
            || session.runState.isActive
            || session.mcpControlContext != nil
            || session.hasBindingBlockingInteraction
    }

    private func bindingHasOwnership(_ session: TabSession, sessionID: UUID?) async -> Bool {
        if bindingHasSynchronousOwnership(session) {
            return true
        }
        guard let sessionID else { return false }
        return await AgentRunSessionStore.hasActiveRegistration(sessionID: sessionID)
    }

    @discardableResult
    private func rebindPersistentSession(
        _ requestedSessionID: UUID,
        to targetSession: TabSession,
        expectedTransition: PersistentBindingTransitionToken? = nil,
        requiresHydration: Bool = false,
        workspaceLink: Bool = false,
        visitIntent: UUID? = nil
    ) async throws -> AgentPersistentSessionBindingIdentity {
        let owners = preparedSessionRuntimes
        let intent = visitIntent
        func visitIsCurrent() -> Bool {
            intent == nil || owners?.isRuntimeVisitIntentCurrent(requestedSessionID, intent: intent) == true
        }
        guard visitIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
        func checkPreparedOwner() throws {
            if workspaceLink, preparedSessionRuntimes?.hasPreparedRuntime(requestedSessionID) == true {
                throw PersistentBindingMutationError.blockedByOwnership
            }
        }
        try checkPreparedOwner()
        guard let targetMembership = runtimeSessionStore.membership(of: targetSession),
              targetMembership.permitsBindingPreparation else { throw PersistentBindingMutationError.staleTransition }
        if !workspaceLink, workspaceManager?.isSessionRuntimeProjection != true,
           let owners,
           await !(owners.releasePreparedOversightOwnerForVisit(sessionID: requestedSessionID, preparingReplacement: false))
        {
            if let workspace = workspaceManager?.activeWorkspace {
                let tabID = targetSession.tabID
                let expectedVisibleID = workspaceManager?.activeAgentSessionID(forTabID: tabID)
                owners.queuePreparedRuntimeVisit(requestedSessionID, intent: intent) { [weak self, weak targetSession] in
                    guard let self, let targetSession, !self.hasPreparedForWindowClose,
                          sessions[tabID] === targetSession,
                          workspaceManager?.activeWorkspaceID == workspace.id,
                          workspaceManager?.activeAgentSessionID(forTabID: tabID) == expectedVisibleID else { return }
                    _ = await activateRoutedAgentSession(tabID: tabID, sessionID: requestedSessionID, workspace: workspace, visitIntent: intent)
                }
            }
            throw PersistentBindingMutationError.blockedByOwnership
        }
        guard visitIsCurrent(), targetMembership.permitsBindingPreparation else { throw PersistentBindingMutationError.staleTransition }
        if targetSession.activeAgentSessionID == requestedSessionID,
           let binding = targetSession.persistentSessionBindingIdentity
        {
            return binding
        }
        guard await runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).awaitOracleBackgroundDrain(for: targetSession) else { throw PersistentBindingMutationError.blockedByOwnership }
        try checkPreparedOwner()
        guard targetMembership.permitsBindingPreparation else { throw PersistentBindingMutationError.staleTransition }

        let existingSourceTabID: UUID? = switch persistentBindingResolution(for: requestedSessionID) {
        case let .unique(tabID): tabID
        case .notFound: nil
        case .ambiguous: throw ambiguousAgentSessionError()
        }
        let sourceSession = existingSourceTabID.flatMap { sessions[$0] }
        let sourceMembership = sourceSession.flatMap { runtimeSessionStore.membership(of: $0) }
        @MainActor func preparationIsCurrent() -> Bool {
            visitIsCurrent() && targetMembership.permitsBindingPreparation
                && (sourceSession == nil || sourceMembership?.permitsBindingPreparation == true)
        }
        guard preparationIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
        if let sourceSession, sourceSession !== targetSession {
            guard await runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).awaitOracleBackgroundDrain(for: sourceSession) else { throw PersistentBindingMutationError.blockedByOwnership }
            try checkPreparedOwner()
        }
        guard preparationIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
        let targetCurrentSessionID = targetSession.activeAgentSessionID

        let targetToken: PersistentBindingTransitionToken
        if let expectedTransition {
            guard targetSession.bindingTransitionInProgress,
                  persistentBindingTransitionIsCurrent(expectedTransition)
            else {
                throw PersistentBindingMutationError.staleTransition
            }
            targetToken = expectedTransition
        } else {
            guard !targetSession.bindingTransitionInProgress else {
                throw PersistentBindingMutationError.blockedByOwnership
            }
            _ = targetSession.beginPersistentBindingTransition()
            targetToken = targetSession.persistentBindingTransitionToken()
        }
        var sourceToken: PersistentBindingTransitionToken?
        var sourceReadiness: AgentSessionRestorationReadiness?
        let sourceWorkspaceID = workspaceManager?.activeWorkspaceID
        defer {
            // Finish only the generations this operation began. Releasing that preparation
            // latch is not permission to restore a proof onto a reacquired membership.
            targetSession.finishPersistentBindingTransition(generation: targetToken.transitionGeneration)
            if let sourceSession, let sourceToken {
                sourceSession.finishPersistentBindingTransition(generation: sourceToken.transitionGeneration)
                // A refused move must not strand the unchanged source in pending restoration.
                // Requalify only its prior proof while this exact transition still owns its carrier.
                if let sourceReadiness, sourceReadiness.isAuthoritative,
                   sourceMembership?.isCurrent == true,
                   persistentBindingTransitionIsCurrent(sourceToken),
                   sourceSession.restorationReadiness == .unbound,
                   let sourceWorkspaceID,
                   workspaceManager?.activeWorkspaceID == sourceWorkspaceID,
                   workspaceManager?.activeAgentSessionID(forTabID: sourceSession.tabID, inWorkspaceID: sourceWorkspaceID)
                   == sourceToken.binding?.sessionID
                {
                    sourceSession.restoreReadinessAfterRefusedTransition(sourceReadiness, expectedTransition: sourceToken)
                }
            }
        }

        guard preparationIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
        if let sourceSession, sourceSession !== targetSession {
            guard !sourceSession.bindingTransitionInProgress else {
                throw PersistentBindingMutationError.blockedByOwnership
            }
            if sourceSession.permitsBoundOperationAndSave {
                sourceReadiness = sourceSession.qualifiedRestorationReadiness
            }
            _ = sourceSession.beginPersistentBindingTransition()
            sourceToken = sourceSession.persistentBindingTransitionToken()
        }
        guard preparationIsCurrent() else { throw PersistentBindingMutationError.staleTransition }

        if await bindingHasOwnership(targetSession, sessionID: targetCurrentSessionID) {
            throw PersistentBindingMutationError.blockedByOwnership
        }
        try checkPreparedOwner()
        guard preparationIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
        if let sourceSession, sourceSession !== targetSession,
           await bindingHasOwnership(sourceSession, sessionID: requestedSessionID)
        {
            throw PersistentBindingMutationError.blockedByOwnership
        }

        try checkPreparedOwner()
        guard preparationIsCurrent(), persistentBindingTransitionIsCurrent(targetToken) else {
            throw PersistentBindingMutationError.staleTransition
        }
        if let sourceToken, !persistentBindingTransitionIsCurrent(sourceToken) {
            throw PersistentBindingMutationError.staleTransition
        }
        let targetHasRegistration = await AgentRunSessionStore.hasActiveRegistration(
            sessionID: targetCurrentSessionID ?? requestedSessionID
        )
        try checkPreparedOwner()
        guard preparationIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
        guard !bindingHasSynchronousOwnership(targetSession),
              !targetHasRegistration
        else {
            throw PersistentBindingMutationError.blockedByOwnership
        }
        if let sourceSession, sourceSession !== targetSession {
            let sourceHasRegistration = await AgentRunSessionStore.hasActiveRegistration(
                sessionID: requestedSessionID
            )
            try checkPreparedOwner()
            guard preparationIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
            guard !bindingHasSynchronousOwnership(sourceSession),
                  !sourceHasRegistration
            else {
                throw PersistentBindingMutationError.blockedByOwnership
            }
        }

        #if DEBUG
            await test_afterRebindOwnershipChecks?()
        #endif
        func validateVisibleBindings() throws {
            guard let workspaceManager else { return }
            guard workspaceManager.activeAgentSessionID(forTabID: targetSession.tabID) == targetCurrentSessionID else {
                throw PersistentBindingMutationError.staleTransition
            }
            if let sourceSession, sourceSession !== targetSession {
                guard workspaceManager.activeAgentSessionID(forTabID: sourceSession.tabID) == requestedSessionID else {
                    throw PersistentBindingMutationError.staleTransition
                }
            }
        }
        func validateRebindCommit() throws {
            guard !Task.isCancelled, !hasPreparedForWindowClose, preparationIsCurrent(),
                  workspaceManager?.activeWorkspaceID == sourceWorkspaceID,
                  !workspaceLink || workspaceManager?.isSwitchingWorkspace == false,
                  persistentBindingTransitionIsCurrent(targetToken),
                  sourceToken.map({ persistentBindingTransitionIsCurrent($0) }) ?? true
            else { throw PersistentBindingMutationError.staleTransition }
            if workspaceLink || workspaceManager?.isSessionRuntimeProjection != true,
               preparedSessionRuntimes?.hasPreparedRuntime(requestedSessionID) == true
            {
                throw PersistentBindingMutationError.blockedByOwnership
            }
            guard !bindingHasSynchronousOwnership(targetSession),
                  sourceSession.map({ !bindingHasSynchronousOwnership($0) }) ?? true
            else { throw PersistentBindingMutationError.blockedByOwnership }
            try validateVisibleBindings()
        }
        try validateRebindCommit()
        if let targetCurrentSessionID, targetCurrentSessionID != requestedSessionID {
            await releaseSessionWorktreeOwnership(sessionID: targetCurrentSessionID)
            #if DEBUG
                await test_afterRebindWorktreeRelease?()
            #endif
            // Releasing the old worktree can suspend. Keep both bindings intact until the
            // original visit and both carriers are still current at the point of mutation.
            try validateRebindCommit()
        }

        if let sourceSession, sourceSession !== targetSession {
            _ = installPersistentSessionBindingUpdatingInferredWorkspace(
                sessionID: nil,
                on: sourceSession,
                invalidateAsyncWork: true
            )
            guard sourceSession.activeAgentSessionID == nil else {
                throw PersistentBindingMutationError.staleTransition
            }
        }

        if requiresHydration {
            targetSession.hasLoadedPersistedState = false
        }
        guard let binding = installPersistentSessionBindingUpdatingInferredWorkspace(
            sessionID: requestedSessionID,
            on: targetSession,
            invalidateAsyncWork: true
        ), binding.sessionID == requestedSessionID else {
            if let sourceSession, sourceSession !== targetSession {
                _ = installPersistentSessionBindingUpdatingInferredWorkspace(
                    sessionID: requestedSessionID,
                    on: sourceSession,
                    invalidateAsyncWork: true
                )
            }
            throw PersistentBindingMutationError.staleTransition
        }
        return binding
    }

    private func loadSessionFromDisk(
        for session: TabSession,
        admittedAttempt: AgentPersistedLoadAttempt? = nil
    ) async {
        if case .creating = session.qualifiedRestorationReadiness {
            return
        }
        #if DEBUG
            let loadStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let debugTabID = session.tabID
            let debugStartRevision = session.sourceItemsRevision
            let debugExpectedSessionID = explicitActiveSessionID(for: session.tabID)
            func logLoadTask(outcome: String) {
                restorePerfRecorder.event(
                    "agentSessionHydration.loadTask",
                    fields: [
                        "windowID": "\(windowID)",
                        "tabID": restorePerfRecorder.shortID(debugTabID),
                        "sessionID": restorePerfRecorder.shortID(debugExpectedSessionID),
                        "outcome": outcome,
                        "startRevision": "\(debugStartRevision)",
                        "duration": loadStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            }
        #endif
        if session.hasLoadedPersistedState {
            #if DEBUG
                logLoadTask(outcome: "alreadyLoaded")
            #endif
            return
        }
        if let persistedLoadTask = session.persistedLoadTask {
            Self.logCodexDebug("[AgentModeVM][PersistedLoad] join inflight tab=\(session.tabID)")
            await persistedLoadTask.value
            #if DEBUG
                logLoadTask(outcome: "joinedExistingTask")
            #endif
            return
        }
        // The current attempt's cancelled producer is still unwinding and will settle its own scope;
        // never mint an automatic successor for the same scope meanwhile (§4.3/§4.5).
        if isCurrentAttemptProducerUnwinding(session) {
            #if DEBUG
                logLoadTask(outcome: "currentAttemptUnwinding")
            #endif
            return
        }
        // A fully current cancelled saved outcome is retried only explicitly (§4.3); automatic loaders
        // never reload it, and never overwrite newer local content.
        if admittedAttempt == nil,
           session.qualifiedRestorationReadiness.isInterrupted || isCurrentCancelledSavedOutcome(session)
        {
            #if DEBUG
                logLoadTask(outcome: "currentCancelledOutcome")
            #endif
            return
        }
        let startRevision: Int
        let hydrationToken: AgentPersistedHydrationCommitToken?
        let hydration: AgentSessionHydrationRuntime.Attempt?
        let loadAttempt: AgentPersistedLoadAttempt?
        if let admittedAttempt {
            // Explicit Retry pre-admitted this attempt; adopt it (never mint twice) while still current.
            guard transcriptRestoration.record(for: session.tabID)?.phase == .loading(admittedAttempt),
                  admittedAttempt.scope == transcriptPresentationScope(for: session),
                  let commitToken = admittedAttempt.commitToken
            else { return }
            startRevision = admittedAttempt.sourceItemsRevision
            hydrationToken = commitToken
            guard let captured = AgentSessionHydrationRuntime.Attempt.capture(
                session, in: runtimeSessionStore, transition: commitToken.transition
            ) else {
                if !runtimeSessionStore.isRetiring {
                    settleCancelledSavedLoadAttempt(for: session, attempt: admittedAttempt)
                }
                return
            }
            hydration = captured
            loadAttempt = admittedAttempt
        } else {
            startRevision = session.sourceItemsRevision
            hydrationToken = session.persistentSessionBindingIdentity.map {
                AgentPersistedHydrationCommitToken(
                    transition: session.persistentBindingTransitionToken(),
                    requestedSessionID: $0.sessionID
                )
            }
            if let hydrationToken {
                guard let captured = AgentSessionHydrationRuntime.Attempt.capture(
                    session, in: runtimeSessionStore, transition: hydrationToken.transition
                ) else {
                    settleUnstartedPersistedLoadFailure(
                        for: session,
                        commitToken: hydrationToken,
                        startRevision: startRevision
                    )
                    #if DEBUG
                        logLoadTask(outcome: "captureUnavailable")
                    #endif
                    return
                }
                hydration = captured
            } else {
                hydration = nil
            }
            loadAttempt = hydrationToken.flatMap {
                admitSavedLoadAttempt(for: session, commitToken: $0, sourceItemsRevision: startRevision)
            }
        }
        let expectedSessionID = hydrationToken?.requestedSessionID
        let loadOperationID = UUID()
        session.activePersistedLoadID = loadOperationID
        let persistedLoadTask = Task { [weak self, loadAttempt] in
            guard let self else { return }
            #if DEBUG
                if hydration != nil { await test_beforePersistedHydrationExecution?() }
            #endif
            await performPersistedSessionLoad(
                for: session,
                hydrationToken: hydrationToken,
                hydration: hydration,
                startRevision: startRevision,
                attempt: loadAttempt,
                loadOperationID: loadOperationID
            )
        }
        session.persistedLoadTask = persistedLoadTask
        if let loadAttempt,
           sessions[session.tabID] === session,
           loadAttempt.scope == transcriptPresentationScope(for: session)
        {
            transcriptRestoration.trackProducer(persistedLoadTask, attempt: loadAttempt)
        }
        defer {
            // Attempt-owned cleanup: never clear a successor's task or producer entry (§4.3).
            if session.activePersistedLoadID == loadOperationID {
                session.activePersistedLoadID = nil
            }
            if session.persistedLoadTask == persistedLoadTask {
                session.persistedLoadTask = nil
            }
            transcriptRestoration.finishProducer(persistedLoadTask, tabID: session.tabID)
        }
        Self.logCodexDebug(
            "[AgentModeVM][PersistedLoad] start tab=\(session.tabID) revision=\(startRevision) sessionID=\(expectedSessionID?.uuidString ?? "nil")"
        )
        await persistedLoadTask.value
        #if DEBUG
            logLoadTask(outcome: "createdTaskComplete")
        #endif
    }

    // MARK: - Transcript restoration presentation (§4.1)

    let transcriptRestoration = AgentTranscriptRestorationStore()

    /// The presentation scope whose committed projection `activeTranscriptPresentation` currently
    /// holds; attached at each publish boundary, never re-derived from the selected session (§4.1).
    private(set) var activeTranscriptPresentationScope: AgentSessionPresentationScope?

    /// Projection ownership exists independently of classifier evidence. An unowned target
    /// authorizes no rows even though transcriptPaneInput deliberately supplies no content facts.
    func activeTranscriptContentScopeMismatches(_ target: AgentTranscriptPaneTarget) -> Bool {
        guard let contentScope = activeTranscriptPresentationScope else { return false }
        return contentScope != target.scope
    }

    /// The most recent active workspace ID emission observed from the workspace manager.
    private struct ActiveWorkspaceEmission {
        let workspaceID: UUID?
        /// Emitted while the manager was switching workspaces.
        let duringSwitch: Bool
        /// The workspace switch operation the ID was emitted inside, if any.
        let switchOperationID: UUID?
    }

    /// The workspace switch operation currently in flight, as last emitted by the manager.
    private var activeSwitchOperationID: UUID?

    /// An emitted workspace still expects owner adoption: its own switch is in flight, or a real
    /// listener queued adoption for it.
    private func expectsOwnerAdoption(_ emission: ActiveWorkspaceEmission) -> Bool {
        if emission.duringSwitch, let operationID = emission.switchOperationID, operationID == activeSwitchOperationID {
            return true
        }
        return hasPendingOwnerAdoption(forWorkspaceID: emission.workspaceID)
    }

    /// Whether `workspaceID`'s model has a selected tab with an explicit saved binding.
    private func workspaceHasSelectedSavedBinding(_ workspaceID: UUID) -> Bool {
        guard let workspace = workspaceManager?.workspace(withID: workspaceID),
              let selectedTabID = workspace.activeComposeTabID
        else { return false }
        return workspace.composeTabs.first { $0.id == selectedTabID }?.activeAgentSessionID != nil
    }

    private var emittedActiveWorkspace: ActiveWorkspaceEmission?

    /// The existing activation task spawned by `onTabChanged` that has not finished (observation only).
    private var liveActivationContinuation: (tabID: UUID, generation: Int)?

    /// The requested tab already has a current live activation continuation whose live loader task owns
    /// an attempt admitted for the complete current scope (owner, tab, object, binding incarnation,
    /// transition). Such a re-entry joins that work instead of abandoning it.
    private func isDuplicateActivationOfLiveTarget(_ tabID: UUID) -> Bool {
        guard isAgentModeActive,
              let continuation = liveActivationContinuation,
              continuation.tabID == tabID,
              continuation.generation == sessionActivationGeneration,
              let session = sessions[tabID]
        else { return false }
        // The current continuation has not taken its first turn yet: it will start this target's load,
        // so a resume queued ahead of it joins rather than abandoning it (§4.5).
        guard session.persistedLoadTask != nil || session.hasLoadedPersistedState
            || transcriptRestoration.producer(for: tabID) != nil
        else { return true }
        guard let liveTask = session.persistedLoadTask,
              let producer = transcriptRestoration.producer(for: tabID),
              producer.task == liveTask,
              !liveTask.isCancelled,
              transcriptRestoration.record(for: tabID)?.attempt == producer.attempt
        else { return false }
        return producer.attempt.scope == transcriptPresentationScope(for: session)
    }

    /// The current attempt's own producer was cancelled for this same live scope and has not
    /// finished unwinding.
    private func isCurrentAttemptProducerUnwinding(_ session: TabSession) -> Bool {
        guard let producer = transcriptRestoration.producer(for: session.tabID),
              producer.task.isCancelled,
              sessions[session.tabID] === session,
              transcriptRestoration.record(for: session.tabID)?.phase == .loading(producer.attempt)
        else { return false }
        return producer.attempt.scope == transcriptPresentationScope(for: session)
    }

    /// Existing source-superseded producer outcome: keep local items, record the existing proof and
    /// latch, build/synchronize the current local projection, then settle presentation.
    private func completeSourceSupersededLoad(
        _ session: TabSession,
        attempt: AgentPersistedLoadAttempt?,
        hydration: AgentSessionHydrationRuntime.Attempt
    ) {
        guard AgentSessionHydrationRuntime.settleTerminal(hydration, reason: .sourceRevisionSuperseded) else { return }
        if sessions[session.tabID] === session, session.tabID == currentTabID {
            applySessionToBindings(session)
        }
        settlePersistedLoadAttempt(attempt, exit: .sourceRevisionSuperseded)
    }

    /// Explicit Retry of an unavailable saved restoration (§4.6). Admits a replacement attempt for
    /// the existing loader atomically; never rebinds, clears, writes, or starts a provider.
    func retryTranscriptRestoration(_ target: AgentTranscriptRetryTarget) -> AgentTranscriptRetryResult {
        guard let tabID = target.target.tabID,
              tabID == currentTabID,
              let session = sessions[tabID],
              // The full current pane target: owner kind, tab, activation generation and scope.
              target.target == transcriptPaneInput(tabID: tabID, session: session).target,
              let scope = transcriptPresentationScope(for: session),
              let record = transcriptRestoration.record(for: tabID), record.scope == scope
        else { return .stale }
        // Safety is revalidated before any deduplication or admission.
        guard session.sourceItemsRevision == target.sourceItemsRevision,
              !suppressesAgentSessionPersistence,
              session.items.isEmpty,
              session.archivedTranscriptSnapshot.blocks.isEmpty,
              !session.runState.isActive,
              !session.hasBindingBlockingInteraction,
              let binding = session.persistentSessionBindingIdentity
        else { return .notRetryable }
        switch record.phase {
        case let .loading(attempt) where attempt.retriedAttemptID == target.attemptID:
            return .alreadyLoading
        case let .settled(attempt, exit) where attempt.attemptID == target.attemptID:
            guard exit == .missingPayload || exit == .loadFailed || exit == .cancelled else { return .notRetryable }
        default:
            return .stale
        }
        // Reset only the compatibility completion latch and interrupted readiness this admitted
        // load needs; terminal proof retention stays untouched.
        session.hasLoadedPersistedState = false
        session.resetInterruptedRestorationToPending()
        let commitToken = AgentPersistedHydrationCommitToken(
            transition: session.persistentBindingTransitionToken(),
            requestedSessionID: binding.sessionID
        )
        guard let replacement = admitSavedLoadAttempt(
            for: session,
            commitToken: commitToken,
            sourceItemsRevision: session.sourceItemsRevision,
            retriedAttemptID: target.attemptID
        ) else { return .stale }
        Task { [weak self] in
            await self?.loadSessionFromDisk(for: session, admittedAttempt: replacement)
        }
        return .started
    }

    /// Admits a saved persisted-load attempt for the live session's current scope (§4.1/§4.3).
    private func admitSavedLoadAttempt(
        for session: TabSession,
        commitToken: AgentPersistedHydrationCommitToken,
        sourceItemsRevision: Int,
        retriedAttemptID: UUID? = nil
    ) -> AgentPersistedLoadAttempt? {
        guard sessions[session.tabID] === session, let scope = transcriptPresentationScope(for: session) else {
            return nil
        }
        let attempt = transcriptRestoration.admit(
            in: scope, commitToken: commitToken, sourceItemsRevision: sourceItemsRevision,
            retriedAttemptID: retriedAttemptID
        )
        syncTranscriptUIState()
        return attempt
    }

    #if DEBUG
        /// Exercises a replaced presentation attempt independently of persistent writer rotation.
        /// Uses the real admission path; no producer, readiness proof or binding is manufactured.
        func test_replacePersistedLoadPresentationAttempt(for session: TabSession) -> AgentPersistedLoadAttempt? {
            guard let binding = session.persistentSessionBindingIdentity else { return nil }
            return admitSavedLoadAttempt(
                for: session,
                commitToken: .init(transition: session.persistentBindingTransitionToken(), requestedSessionID: binding.sessionID),
                sourceItemsRevision: session.sourceItemsRevision
            )
        }
    #endif

    /// The live session's current saved attempt settled cancelled for its full current scope.
    private func currentCancelledSavedAttempt(_ session: TabSession) -> AgentPersistedLoadAttempt? {
        guard sessions[session.tabID] === session,
              !session.hasLoadedPersistedState,
              let record = transcriptRestoration.record(for: session.tabID),
              case let .settled(attempt, .cancelled) = record.phase,
              attempt.scope == transcriptPresentationScope(for: session)
        else { return nil }
        return attempt
    }

    private func isCurrentCancelledSavedOutcome(_ session: TabSession) -> Bool {
        currentCancelledSavedAttempt(session) != nil
    }

    /// A cancelled saved load whose current scope has newer local source: local items own it.
    private func retainsCancelledLocalDrift(_ session: TabSession) -> Bool {
        guard let attempt = currentCancelledSavedAttempt(session) else { return false }
        return session.sourceItemsRevision != attempt.sourceItemsRevision
    }

    /// Publishes the current local projection for a retained cancelled-drift scope, without latching
    /// completion, recording proof or marking the binding hydrated. Revalidates synchronously right
    /// before publication. Returns whether this scope owns the local projection, including a no-op
    /// publication, so ordinary refreshes never replace its unchanged content with a loading frame.
    @discardableResult
    private func publishRetainedLocalProjection(_ session: TabSession) -> Bool {
        guard session.tabID == currentTabID,
              retainsCancelledLocalDrift(session),
              canPresentDerivedTranscript(for: session, requiringLoadedPersistedState: false)
        else { return false }
        guard retainsCancelledLocalDrift(session) else { return false }
        _ = publishTranscriptPresentation(from: session)
        return true
    }

    /// Cancelled current attempt whose source changed: project current local items without latching
    /// completion, recording proof or marking the binding hydrated, then settle `.cancelled`.
    private func synchronizeCancelledLocalProjection(_ session: TabSession, attempt: AgentPersistedLoadAttempt?) {
        if session.tabID == currentTabID,
           canPresentDerivedTranscript(for: session, requiringLoadedPersistedState: false)
        {
            refreshDerivedTranscriptState(for: session, reason: .liveMutation, publishActivePresentation: false)
            if let attempt, attempt.scope == transcriptPresentationScope(for: session) {
                _ = publishTranscriptPresentation(from: session)
            }
        }
        settleCancelledSavedLoadAttempt(for: session, attempt: attempt)
    }

    private func isPersistedLoadAttemptCurrent(
        _ attempt: AgentPersistedLoadAttempt?,
        for session: TabSession
    ) -> Bool {
        guard sessions[session.tabID] === session else { return false }
        if let attempt {
            return transcriptRestoration.record(for: session.tabID)?.phase == .loading(attempt)
                && attempt.scope == transcriptPresentationScope(for: session)
        }
        return transcriptRestoration.record(for: session.tabID)?.attempt == nil
    }

    /// A retained host keeps its own load operation when the presenter switches elsewhere.
    /// While still presented, the matching presentation attempt also has to remain current.
    private func isPersistedLoadOperationCurrent(
        _ operationID: UUID,
        for session: TabSession,
        attempt: AgentPersistedLoadAttempt?
    ) -> Bool {
        guard session.activePersistedLoadID == operationID, !session.bindingTransitionInProgress else { return false }
        return sessions[session.tabID] !== session || isPersistedLoadAttemptCurrent(attempt, for: session)
    }

    /// Settles an interrupted saved load only while it remains the active attempt for the
    /// unchanged pending binding, keeping presentation and readiness aligned.
    private func settleCancelledSavedLoadAttempt(
        for session: TabSession,
        attempt: AgentPersistedLoadAttempt?
    ) {
        guard !runtimeSessionStore.isRetiring,
              isPersistedLoadAttemptCurrent(attempt, for: session),
              !session.bindingTransitionInProgress
        else { return }
        session.recordRestorationInterrupted()
        settlePersistedLoadAttempt(attempt, exit: .cancelled)
    }

    /// Settles a bound session when no `AgentSessionHydrationRuntime.Attempt` is active (e.g.
    /// unscoped binding or conflicting/lost writer) without overriding a retiring scope or
    /// reacquired writer incarnation.
    private func settleTerminalWithoutHydrationAttempt(
        for session: TabSession,
        attempt: AgentPersistedLoadAttempt?,
        startRevision: Int,
        scope: AgentSessionRuntimeStore.Scope? = nil
    ) {
        guard !(scope ?? runtimeSessionStore).isRetiring else { return }
        if session.sourceItemsRevision != startRevision {
            session.recordRestorationTerminal(.sourceRevisionSuperseded)
            session.hasLoadedPersistedState = true
            if sessions[session.tabID] === session, session.tabID == currentTabID {
                applySessionToBindings(session)
            }
            settlePersistedLoadAttempt(attempt, exit: .sourceRevisionSuperseded)
            return
        }
        session.recordRestorationTerminal(.loadFailed)
        session.hasLoadedPersistedState = true
        settlePersistedLoadAttempt(attempt, exit: .loadFailed)
    }

    private func settleUnstartedPersistedLoadFailure(
        for session: TabSession,
        commitToken: AgentPersistedHydrationCommitToken,
        startRevision: Int
    ) {
        guard sessions[session.tabID] === session,
              !session.bindingTransitionInProgress,
              !runtimeSessionStore.isRetiring,
              session.persistentSessionBindingIdentity == commitToken.transition.binding,
              session.bindingTransitionGeneration == commitToken.transition.transitionGeneration
        else { return }
        if suppressesAgentSessionPersistence {
            let attempt = admitSavedLoadAttempt(
                for: session, commitToken: commitToken, sourceItemsRevision: startRevision
            )
            session.hasLoadedPersistedState = true
            settlePersistedLoadAttempt(attempt, exit: .persistenceSuppressed)
            return
        }
        guard !session.qualifiedRestorationReadiness.isCreating,
              !session.qualifiedRestorationReadiness.isAuthoritative
        else { return }
        let attempt = admitSavedLoadAttempt(
            for: session, commitToken: commitToken, sourceItemsRevision: startRevision
        )
        settleTerminalWithoutHydrationAttempt(for: session, attempt: attempt, startRevision: startRevision)
    }

    private func settleEarlyExitPersistedLoadIfUnreplaced(
        for session: TabSession,
        hydrationToken: AgentPersistedHydrationCommitToken?,
        hydration: AgentSessionHydrationRuntime.Attempt?,
        attempt: AgentPersistedLoadAttempt?,
        startRevision: Int,
        loadOperationID: UUID
    ) {
        guard isPersistedLoadOperationCurrent(loadOperationID, for: session, attempt: attempt),
              hydration != nil || sessions[session.tabID] === session
        else { return }
        if let hydrationToken {
            guard session.persistentSessionBindingIdentity == hydrationToken.transition.binding,
                  session.bindingTransitionGeneration == hydrationToken.transition.transitionGeneration
            else { return }
        }
        guard !session.qualifiedRestorationReadiness.isCreating,
              !session.qualifiedRestorationReadiness.isAuthoritative
        else { return }

        let scope = hydration?.writer.scope ?? runtimeSessionStore
        guard !scope.isRetiring else { return }
        let ownsBinding = hydration?.ownsBinding == true
        // A removed and reacquired session has a different writer incarnation.
        if let hydration, !ownsBinding {
            guard scope.holdsPresentationIncarnation(of: hydration.writer.identity, session: session) else { return }
        }
        if Task.isCancelled {
            if sessions[session.tabID] === session, session.sourceItemsRevision != startRevision {
                synchronizeCancelledLocalProjection(session, attempt: attempt)
            } else {
                session.recordRestorationInterrupted()
                settlePersistedLoadAttempt(attempt, exit: .cancelled)
            }
            return
        }
        if let hydration, ownsBinding {
            if session.sourceItemsRevision != startRevision {
                completeSourceSupersededLoad(session, attempt: attempt, hydration: hydration)
            } else if AgentSessionHydrationRuntime.settleTerminal(hydration, reason: .loadFailed) {
                settlePersistedLoadAttempt(attempt, exit: .loadFailed)
            }
            return
        }

        settleTerminalWithoutHydrationAttempt(
            for: session,
            attempt: attempt,
            startRevision: startRevision,
            scope: scope
        )
    }

    /// Records a terminal exit for `attempt` only while it is still the tab's current attempt and its
    /// scope still describes the live session.
    private func settlePersistedLoadAttempt(_ attempt: AgentPersistedLoadAttempt?, exit: AgentPersistedLoadExit) {
        guard let attempt, let liveSession = sessions[attempt.scope.tabID],
              transcriptPresentationScope(for: liveSession) == attempt.scope,
              transcriptRestoration.settle(attempt, exit: exit)
        else { return }
        syncTranscriptUIState()
    }

    /// Launch-configured session-persistence suppression; production reads the launch configuration.
    private var suppressesAgentSessionPersistence: Bool {
        #if DEBUG
            if let test_suppressesAgentSessionPersistenceOverride {
                return test_suppressesAgentSessionPersistenceOverride
            }
        #endif
        return AppLaunchConfiguration.current.suppressesAgentSessionPersistence
    }

    /// Drives the sidebar join's selected side from the same pane facts (§5.5). Follows only the
    /// initially selected restoration; explicit selection changes are settled by `onTabChanged`.
    func synchronizeSidebarRestoreSelectedSide() {
        // Inactive at installation is not a settlement: launch can install the owner before the Agent
        // view activates, and the selected restoration then proceeds on activation. Only an explicit
        // deactivation during the transaction settles not-presented (`setAgentModeActive(false)`).
        guard isAgentModeActive,
              let owner = currentPaneOwner,
              let join = sessionIndexStore.ownerValidatedSidebarRestoreJoin,
              !join.selected.isSettled
        else { return }
        let side: AgentSidebarRestoreJoin.SelectedSide = if currentTabID != join.initialTabID {
            // During the switch the selection lags owner installation; afterwards a different
            // selection is an explicit change and settles the initial barrier.
            workspaceManager?.isSwitchingWorkspace == true ? .discovering : .settled(.selectionChanged)
        } else if let boundID = activeSession?.activeAgentSessionID, boundID != join.initialBindingID,
                  join.initialBindingID != nil || agentSessionLinkDiscoveryState.isComplete
        {
            // Same-tab rebind. Only a binding arriving while an initially unbound target's discovery
            // is still pending is discovery (waits for its attempt); index entries never bind.
            .settled(.bindingChanged)
        } else {
            switch selectedRestorationSettlement() {
            case let .settled(reason): .settled(.restoration(reason))
            case .pending: agentSessionLinkDiscoveryState.isComplete ? .waiting : .discovering
            }
        }
        recordSidebarRestoreSelected(side, owner: owner)
    }

    /// An explicit selection of another tab settles the initial barrier as selection-changed; the new
    /// target's pane restores independently and startup freezing is not extended.
    func noteSidebarRestoreSelection(_ tabID: UUID?) {
        guard let owner = currentPaneOwner,
              let join = sessionIndexStore.ownerValidatedSidebarRestoreJoin,
              !join.selected.isSettled,
              tabID != join.initialTabID,
              workspaceManager?.isSwitchingWorkspace != true
        else { return }
        recordSidebarRestoreSelected(.settled(.selectionChanged), owner: owner)
    }

    private func recordSidebarRestoreSelected(_ side: AgentSidebarRestoreJoin.SelectedSide, owner: SessionIndexOwner) {
        #if DEBUG
            let before = sessionIndexStore.ownerValidatedSidebarRestoreJoin?.selected
        #endif
        sessionIndexStore.recordSidebarRestoreSelected(side, owner: owner)
        #if DEBUG
            if before != side, before?.isSettled == false {
                restorePerfRecorder.event(
                    "sidebarRestore.selectedSide",
                    fields: [
                        "windowID": "\(windowID)",
                        "activationEpoch": "\(owner.activationEpoch)",
                        "side": String(describing: side),
                        "released": "\(sessionIndexStore.sidebarRestoreBaseline == nil)"
                    ]
                )
            }
        #endif
    }

    /// Read-only fact for title/sidebar consumers: a real switch listener queued owner adoption for
    /// `workspaceID` that has not been installed yet. Presentation qualification, never owner authority.
    func hasPendingOwnerAdoption(forWorkspaceID workspaceID: UUID?) -> Bool {
        guard let queued = queuedWorkspaceSwitchOwner,
              queued.workspaceID == workspaceID,
              sessionIndexStore.latestSessionIndexOwner == queued,
              sessionIndexStore.sessionIndexOwner != queued
        else { return false }
        return activeWorkspaceIDForSessionIndexOwnership == workspaceID
    }

    /// Owner minted by the real switch listener whose existing adoption task has not finished.
    private var queuedWorkspaceSwitchOwner: SessionIndexOwner?

    /// Separate from presentation adoption: installation clears queuedWorkspaceSwitchOwner before
    /// teardown/discard. Readiness must stay withheld through that entire destructive slice.
    private var destructiveWorkspaceAdoptionOwner: SessionIndexOwner?
    private var fencedLegacyAdoptionScope: AgentSessionRuntimeStore.Scope?

    @MainActor
    private final class WorkspaceAdoption {
        enum Result {
            case ready(ObjectIdentifier)
            case refused
        }

        let owner: SessionIndexOwner
        let canJoin: Bool
        private(set) var result: Result?
        private var waiters: [UUID: CheckedContinuation<Result, Never>] = [:]

        init(owner: SessionIndexOwner, canJoin: Bool) {
            self.owner = owner
            self.canJoin = canJoin
        }

        func finish(_ result: Result) {
            guard self.result == nil else { return }
            self.result = result
            let pending = waiters
            waiters.removeAll()
            for waiter in pending.values {
                waiter.resume(returning: result)
            }
        }

        func wait() async -> Result {
            guard canJoin, !Task.isCancelled else { return .refused }
            let id = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(returning: .refused)
                    } else if let result {
                        continuation.resume(returning: result)
                    } else {
                        waiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor in
                    self.waiters.removeValue(forKey: id)?.resume(returning: .refused)
                }
            }
        }
    }

    private static let performingWorkspaceAdoptionFor = BoxedTaskLocal<ObjectIdentifier?>(nil)
    static let workspaceActivationLog = Logger(subsystem: "com.repoprompt.agents", category: "WorkspaceActivation")
    static let workspaceActivationFailureMessage = "Agent Mode could not start for this workspace. Retry to load Agent Mode."
    private var workspaceAdoption: WorkspaceAdoption?

    var refusedWorkspaceActivationOwner: SessionIndexOwner? {
        guard canonicalWorkspaceHostPreparation != nil || runtimeHost.workspaceActivation != nil,
              let adoption = workspaceAdoption, case .refused? = adoption.result,
              adoption.owner.workspaceID != nil, sessionIndexStore.isOwnerCurrent(adoption.owner)
        else { return nil }
        return adoption.owner
    }

    func retryWorkspaceActivation(_ owner: SessionIndexOwner) async {
        guard refusedWorkspaceActivationOwner == owner,
              !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
              let workspaceManager, !workspaceManager.isSwitchingWorkspace,
              let workspace = workspaceManager.activeWorkspace, workspace.id == owner.workspaceID
        else { return }
        await handleWorkspaceSwitch(workspace)
    }

    private func workspaceAdoptionMCPError(expectedWorkspaceID: UUID?) -> MCPError {
        if let owner = refusedWorkspaceActivationOwner,
           expectedWorkspaceID == nil || expectedWorkspaceID == owner.workspaceID
        {
            return .invalidParams("Agent Mode could not start for this workspace. Use Retry in Agent Mode, then run this command again.")
        }
        return .invalidParams(TabSession.loadingAdmissionFailureMessage)
    }

    func workspaceActivationRefusalMCPError(expectedWorkspaceID: UUID?) -> MCPError? {
        guard let refused = refusedWorkspaceActivationOwner,
              expectedWorkspaceID == nil || refused.workspaceID == expectedWorkspaceID
        else { return nil }
        return workspaceAdoptionMCPError(expectedWorkspaceID: expectedWorkspaceID)
    }

    var isAwaitingWorkspaceAdoption: Bool {
        if destructiveWorkspaceAdoptionOwner != nil || runtimeSessionStore.isAwaitingWorkspaceAdoption { return true }
        if canonicalWorkspaceHostPreparation != nil, let workspaceAdoption {
            guard case let .ready(host) = workspaceAdoption.result, host == ObjectIdentifier(runtimeHost),
                  sessionIndexStore.isOwnerCurrent(workspaceAdoption.owner) else { return true }
        }
        // A refused destination preparation leaves the last owner intact, not authorized to
        // serve the newly selected workspace through the old presenter.
        guard let activation = runtimeHost.workspaceActivation else {
            return canonicalWorkspaceHostPreparation != nil && activeWorkspaceIDForSessionIndexOwnership != nil
        }
        return activation.key.owner.workspaceID != activeWorkspaceIDForSessionIndexOwnership
    }

    private func beginDestructiveWorkspaceAdoption(_ owner: SessionIndexOwner) {
        if workspaceAdoption?.owner != owner {
            workspaceAdoption?.finish(.refused)
            // Legacy teardown can join a tool/provider that is itself asking for readiness.
            // Independent hosts aren't drained by presentation adoption.
            let needsLegacyDrain = runtimeHost.workspaceActivation == nil && sessions.values.contains { session in
                session.runState.isActive || session.oracleBackgroundOwner != nil
            }
            workspaceAdoption = WorkspaceAdoption(owner: owner, canJoin: !needsLegacyDrain)
        }
        destructiveWorkspaceAdoptionOwner = owner
        // Activation changes fence the presenter, not the independent owner's commands.
        if runtimeHost.workspaceActivation == nil {
            fencedLegacyAdoptionScope = runtimeSessionStore
            runtimeSessionStore.setWorkspaceAdoptionPending(true)
        }
    }

    private func finishDestructiveWorkspaceAdoption(_ owner: SessionIndexOwner) {
        guard destructiveWorkspaceAdoptionOwner == owner else { return }
        destructiveWorkspaceAdoptionOwner = nil
        let fencedScope = fencedLegacyAdoptionScope
        fencedLegacyAdoptionScope = nil
        fencedScope?.setWorkspaceAdoptionPending(false)
    }

    private func completeWorkspaceAdoption(_ owner: SessionIndexOwner) {
        guard workspaceAdoption?.owner == owner, sessionIndexStore.isOwnerCurrent(owner) else { return }
        workspaceAdoption?.finish(.ready(ObjectIdentifier(runtimeHost)))
    }

    /// Join one activation, never follow the window to a successor (even A → B → A).
    /// Ready means an exact host was installed, not merely that its pending flag was cleared.
    func awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: UUID? = nil) async -> Bool {
        let workspaceID = expectedWorkspaceID ?? activeWorkspaceIDForSessionIndexOwnership
        guard !Task.isCancelled, !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
              workspaceID == activeWorkspaceIDForSessionIndexOwnership else { return false }
        guard let adoption = workspaceAdoption else { return !isAwaitingWorkspaceAdoption }
        guard adoption.owner.workspaceID == workspaceID else { return false }
        let result: WorkspaceAdoption.Result
        if let settled = adoption.result {
            result = settled
        } else {
            guard Self.performingWorkspaceAdoptionFor.get() != ObjectIdentifier(self) else { return false }
            result = await adoption.wait()
        }
        guard case let .ready(host) = result else { return false }
        return !Task.isCancelled && !hasPreparedForWindowClose && !hasDetachedClosingPresentation
            && workspaceAdoption === adoption && sessionIndexStore.isOwnerCurrent(adoption.owner)
            && activeWorkspaceIDForSessionIndexOwnership == workspaceID
            && ObjectIdentifier(runtimeHost) == host && !isAwaitingWorkspaceAdoption
    }

    private func clearQueuedWorkspaceSwitchOwner(_ owner: SessionIndexOwner) {
        guard queuedWorkspaceSwitchOwner == owner else { return }
        queuedWorkspaceSwitchOwner = nil
        // Settling the queued adoption can settle an awaiting target; publish it (§4.5).
        if !isActiveUISyncSuppressed {
            syncTranscriptUIState()
        }
    }

    /// Installed session-index owner that is still current (excludes a same-workspace old epoch).
    var currentPaneOwner: SessionIndexOwner? {
        guard let owner = sessionIndexOwner, sessionIndexStore.isOwnerCurrent(owner) else { return nil }
        return owner
    }

    func transcriptPresentationScope(for session: TabSession) -> AgentSessionPresentationScope? {
        guard let owner = currentPaneOwner else { return nil }
        return AgentSessionPresentationScope(
            owner: owner,
            tabID: session.tabID,
            sessionIdentity: ObjectIdentifier(session),
            binding: session.persistentSessionBindingIdentity,
            bindingTransitionGeneration: session.bindingTransitionGeneration
        )
    }

    private func sessionIndexPresentationOwner() -> AgentTranscriptPaneTarget.Owner {
        let emitted = emittedActiveWorkspace
        return if let owner = currentPaneOwner,
                  emitted == nil || emitted?.workspaceID == owner.workspaceID
        {
            .owner(owner)
        } else if let emitted, let workspaceID = emitted.workspaceID, !expectsOwnerAdoption(emitted) {
            // Settled with no owner adoption pending (authority-only, finished or bailed switch).
            .settledUnowned(workspaceID: workspaceID, hasSelectedSavedBinding: workspaceHasSelectedSavedBinding(workspaceID))
        } else if let workspaceID = emitted.map(\.workspaceID) ?? workspaceManager?.activeWorkspaceID {
            .awaitingOwner(workspaceID: workspaceID)
        } else {
            .noWorkspace
        }
    }

    func transcriptPaneTargetOwner() -> AgentTranscriptPaneTarget.Owner {
        if let owner = refusedWorkspaceActivationOwner {
            return .activationFailed(owner)
        }
        if canonicalWorkspaceHostPreparation != nil, isAwaitingWorkspaceAdoption,
           let workspaceID = activeWorkspaceIDForSessionIndexOwnership
        {
            return .awaitingOwner(workspaceID: workspaceID)
        }
        return sessionIndexPresentationOwner()
    }

    private func isActivationTargetedPersistedHydration(for session: TabSession) -> Bool {
        if session.tabID == currentTabID {
            return true
        }
        return activeSessionLoadInProgressTabID == session.tabID
            && activeTranscriptPresentation.tabID == session.tabID
    }

    func persistedHydrationTranscriptViewportState(for session: TabSession) -> AgentTranscriptViewportState {
        guard isActivationTargetedPersistedHydration(for: session) else {
            return session.transcriptViewportState
        }
        // AgentModeView's activation restore target is always `.liveBottom`.
        // Cold hydration for an activation-targeted tab should build the initial
        // projection for that target instead of protecting a stale detached viewport
        // persisted from a prior activation. During deferred/workspace restore,
        // `currentTabID` may lag, so the active loading snapshot also declares the
        // activation target.
        return .liveBottom
    }

    private func performPersistedSessionLoad(
        for session: TabSession,
        hydrationToken: AgentPersistedHydrationCommitToken?,
        hydration: AgentSessionHydrationRuntime.Attempt?,
        startRevision: Int,
        attempt: AgentPersistedLoadAttempt?,
        loadOperationID: UUID
    ) async {
        let expectedSessionID = hydrationToken?.requestedSessionID
        #if DEBUG
            let performStartMS = restorePerfRecorder.timestampMSIfEnabled()
            var prepareDurationMS: Double?
            var applyDurationMS: Double?
            func logPerform(outcome: String, currentRevision: Int? = nil, error: Error? = nil) {
                var fields: [String: String] = [
                    "windowID": "\(windowID)",
                    "tabID": restorePerfRecorder.shortID(session.tabID),
                    "sessionID": restorePerfRecorder.shortID(expectedSessionID),
                    "outcome": outcome,
                    "startRevision": "\(startRevision)",
                    "currentRevision": "\(currentRevision ?? session.sourceItemsRevision)",
                    "prepareDuration": prepareDurationMS.map(restorePerfRecorder.formatMS) ?? "notRun",
                    "applyDuration": applyDurationMS.map(restorePerfRecorder.formatMS) ?? "notRun",
                    "total": performStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
                if let error {
                    fields["error"] = String(describing: error)
                }
                restorePerfRecorder.event("agentSessionHydration.perform", fields: fields)
            }
        #endif
        if let hydration, !hydration.ownsBinding {
            settleEarlyExitPersistedLoadIfUnreplaced(
                for: session,
                hydrationToken: hydrationToken,
                hydration: hydration,
                attempt: attempt,
                startRevision: startRevision,
                loadOperationID: loadOperationID
            )
            return
        }
        if suppressesAgentSessionPersistence {
            session.hasLoadedPersistedState = true
            settlePersistedLoadAttempt(attempt, exit: .persistenceSuppressed)
            #if DEBUG
                logPerform(outcome: "suppressedPersistence")
            #endif
            return
        }
        guard let workspace = workspaceManager?.activeWorkspace ?? lastKnownWorkspaceSnapshot else {
            if expectedSessionID == nil {
                session.hasLoadedPersistedState = true
            } else {
                settleEarlyExitPersistedLoadIfUnreplaced(
                    for: session,
                    hydrationToken: hydrationToken,
                    hydration: hydration,
                    attempt: attempt,
                    startRevision: startRevision,
                    loadOperationID: loadOperationID
                )
            }
            #if DEBUG
                logPerform(outcome: "noWorkspace")
            #endif
            return
        }
        guard let sessionID = expectedSessionID, let hydrationToken else {
            session.hasLoadedPersistedState = true
            #if DEBUG
                logPerform(outcome: "noExpectedSessionID")
            #endif
            return
        }

        guard let hydration, hydration.ownsBinding,
              workspace.id == hydration.writer.identity.workspaceID
        else {
            settleEarlyExitPersistedLoadIfUnreplaced(
                for: session,
                hydrationToken: hydrationToken,
                hydration: hydration,
                attempt: attempt,
                startRevision: startRevision,
                loadOperationID: loadOperationID
            )
            return
        }
        let request = AgentSessionHydrationRequest(
            workspace: workspace,
            tabID: session.tabID,
            sessionID: sessionID,
            resolvedDisplayName: resolvedSessionDisplayName(for: session.tabID),
            hasPendingQuestionUI: session.hasPendingQuestionUI,
            transcriptViewportState: persistedHydrationTranscriptViewportState(for: session),
            isCompressedHistoryRevealed: session.isCompressedHistoryRevealed,
            initialPerformanceSnapshot: session.transcriptPerformanceSnapshot
        )

        #if DEBUG
            let prepareStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let outcome = await AgentSessionHydrationRuntime.read(request, attempt: hydration, dataService: dataService)
        #if DEBUG
            if let prepareStartMS {
                prepareDurationMS = restorePerfRecorder.elapsedMS(since: prepareStartMS)
            }
        #endif
        guard isPersistedLoadOperationCurrent(loadOperationID, for: session, attempt: attempt) else { return }
        // Another loader can complete this writer while the presenter is reading. A
        // same-binding refresh retains its previous proof with the completion latch cleared.
        if session.hasLoadedPersistedState, session.qualifiedRestorationReadiness.isAuthoritative, hydration.ownsBinding {
            settlePersistedLoadAttempt(attempt, exit: .payloadApplied)
            return
        }
        switch outcome {
        case .obsolete:
            settleEarlyExitPersistedLoadIfUnreplaced(
                for: session,
                hydrationToken: hydrationToken,
                hydration: hydration,
                attempt: attempt,
                startRevision: startRevision,
                loadOperationID: loadOperationID
            )
            return
        case .sourceSuperseded:
            completeSourceSupersededLoad(session, attempt: attempt, hydration: hydration)
            #if DEBUG
                logPerform(outcome: "revisionSuperseded", currentRevision: session.sourceItemsRevision)
            #endif
        case let .localProjection(error):
            guard hydration.ownsBinding, session.sourceItemsRevision != startRevision else { return }
            if sessions[session.tabID] === session {
                synchronizeCancelledLocalProjection(session, attempt: attempt)
            } else {
                session.recordRestorationInterrupted()
            }
            #if DEBUG
                let label = error == nil ? "cancelledWithSourceDrift"
                    : (error is CancellationError || Task.isCancelled ? "cancelledDuringPrepare" : "error")
                logPerform(outcome: label, currentRevision: session.sourceItemsRevision, error: error)
            #endif
        case let .cancelled(error):
            guard hydration.isCurrent else { return }
            if error == nil {
                Self.logCodexDebug("[AgentModeVM][PersistedLoad] cancelled before hydrate tab=\(session.tabID)")
            }
            session.recordRestorationInterrupted()
            settlePersistedLoadAttempt(attempt, exit: .cancelled)
            #if DEBUG
                logPerform(outcome: error == nil ? "cancelledBeforeHydrate" : "cancelledDuringPrepare", error: error)
            #endif
        case .missing:
            guard AgentSessionHydrationRuntime.settleTerminal(hydration, reason: .missingPayload) else { return }
            settlePersistedLoadAttempt(attempt, exit: .missingPayload)
            #if DEBUG
                logPerform(outcome: "noPayload")
            #endif
        case let .failed(error):
            guard AgentSessionHydrationRuntime.settleTerminal(hydration, reason: .loadFailed) else { return }
            settlePersistedLoadAttempt(attempt, exit: .loadFailed)
            #if DEBUG
                logPerform(outcome: "error", error: error)
            #endif
        case let .payload(payload):
            guard !session.hasLoadedPersistedState else {
                Self.logCodexDebug("[AgentModeVM][PersistedLoad] skip already loaded tab=\(session.tabID)")
                #if DEBUG
                    logPerform(outcome: "alreadyLoaded")
                #endif
                return
            }
            let mayApply = !Task.isCancelled && sessions[session.tabID] === session
            if !mayApply, hydration.isCurrent {
                // Applying payload repairs requires the originating presenter. The retained
                // writer can report interruption and keep the same binding for explicit retry.
                session.recordRestorationInterrupted()
                settlePersistedLoadAttempt(attempt, exit: .cancelled)
                #if DEBUG
                    logPerform(outcome: "interruptedBeforeApply")
                #endif
                return
            }

            #if DEBUG
                let applyStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            guard mayApply,
                  applyPersistedHydration(payload, to: session, token: hydrationToken, hydration: hydration)
            else {
                settleEarlyExitPersistedLoadIfUnreplaced(
                    for: session,
                    hydrationToken: hydrationToken,
                    hydration: hydration,
                    attempt: attempt,
                    startRevision: startRevision,
                    loadOperationID: loadOperationID
                )
                #if DEBUG
                    logPerform(outcome: "staleBeforeApply")
                #endif
                return
            }
            settlePersistedLoadAttempt(attempt, exit: .payloadApplied)
            #if DEBUG
                if let applyStartMS {
                    applyDurationMS = restorePerfRecorder.elapsedMS(since: applyStartMS)
                }
                logPerform(outcome: "applied")
            #endif
        }
    }

    @discardableResult
    private func applyPersistedHydration(
        _ payload: AgentSessionHydrationPayload,
        to session: TabSession,
        token: AgentPersistedHydrationCommitToken,
        hydration: AgentSessionHydrationRuntime.Attempt
    ) -> Bool {
        guard hydration.writer.session === session, hydration.isCurrent,
              payload.sessionID == token.requestedSessionID,
              persistentBindingTransitionIsCurrent(token.transition)
        else {
            #if DEBUG
                perfRecorder.event(
                    "agentSessionHydration.rejected",
                    tabID: session.tabID,
                    fields: [
                        "requestedSessionID": token.requestedSessionID.uuidString,
                        "payloadSessionID": payload.sessionID.uuidString,
                        "reason": payload.sessionID == token.requestedSessionID ? "staleBinding" : "payloadMismatch"
                    ]
                )
            #endif
            return false
        }
        let selection = AgentSessionHydrationRuntime.selection(
            for: payload, availability: agentAvailabilityContext, codexDynamicModels: codexDynamicModels
        )
        // Install the existing app composition before entering the runtime transaction.
        // The cold saved-target loader supplies its own configuration and remains separate.
        _ = attachmentRuntime
        _ = persistenceRuntime
        return AgentSessionHydrationRuntime.commit(
            payload, attempt: hydration, selection: selection,
            codexPolicy: codexCoordinator.selectionPolicy(forModelRaw: selection.modelRaw, includeGlobalFallback: true),
            indexedPlacement: ownerValidatedSessionIndex[payload.sessionID],
            codex: codexCoordinator, claude: claudeCoordinator
        )
    }

    private func reconnectClaudeNativeSessionIfNeeded(_ session: TabSession) async {
        guard session.operationAdmissionFailureMessage == nil,
              session.selectedAgent.usesClaudeNativeRuntime,
              session.runState.isActive,
              session.activeRunOwnership == nil
        else {
            return
        }

        let currency = session.persistentBindingTransitionToken()
        let expectedRunID = session.runID
        let expectedProviderSessionID = session.providerSessionID
        guard let expectedRunID,
              let expectedProviderSessionID,
              !expectedProviderSessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            recoverOwnershiplessClaudeReconnectFailure(
                session,
                currency: currency,
                expectedRunID: expectedRunID,
                expectedProviderSessionID: expectedProviderSessionID,
                message: "Claude reconnect failed because the prior runtime identity is unavailable."
            )
            return
        }

        let outcome = await claudeCoordinator.ensureClaudeNativeSession(
            session: session,
            intent: .reconnect(
                runID: expectedRunID,
                providerSessionID: expectedProviderSessionID,
                currency: currency
            )
        )
        guard case let .failed(message) = outcome else { return }
        recoverOwnershiplessClaudeReconnectFailure(
            session,
            currency: currency,
            expectedRunID: expectedRunID,
            expectedProviderSessionID: expectedProviderSessionID,
            message: message
        )
    }

    private func recoverOwnershiplessClaudeReconnectFailure(
        _ session: TabSession,
        currency: PersistentBindingTransitionToken,
        expectedRunID: UUID?,
        expectedProviderSessionID: String?,
        message: String
    ) {
        guard session.operationAdmissionFailureMessage == nil,
              persistentBindingTransitionIsCurrent(currency),
              sessions[session.tabID] === session,
              session.selectedAgent.usesClaudeNativeRuntime,
              session.runState.isActive,
              session.activeRunOwnership == nil,
              session.runID == expectedRunID,
              session.providerSessionID == expectedProviderSessionID
        else {
            return
        }

        if session.items.last?.kind != .error || session.items.last?.text != message {
            session.appendItem(
                AgentChatItem.error(
                    message,
                    sequenceIndex: session.nextSequenceIndex
                )
            )
        }
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        session.waitingPrompt = nil
        session.runState = .idle
        session.isDirty = true
        setAgentRunActive(session, isActive: false)
        updateBindingsFromSession(session)
        requestUIRefresh(tabID: session.tabID, urgent: true)
        persistenceRuntime.scheduleSave(for: session)
        publishMCPStateChange(for: session)
    }

    private func unadmittedSession(tabID: UUID) -> TabSession {
        let session = TabSession(tabID: tabID)
        session.workspaceAdoptionPending = { true }
        return session
    }

    /// Ensures a session exists for the given tab ID and loads any persisted state.
    /// Used by MCP tool handlers to ensure session is ready before accessing it.
    func ensureSessionReady(
        tabID: UUID, reconnectActiveProviders: Bool = false, visitIntent: UUID? = nil, expectedWorkspaceID: UUID? = nil
    ) async -> TabSession {
        let activation = sessionIndexStore.latestSessionIndexOwner
        let requestedWorkspaceID = expectedWorkspaceID ?? activeWorkspaceIDForSessionIndexOwnership
        func requestedTabIsCurrent() -> Bool {
            guard requestedWorkspaceID == activeWorkspaceIDForSessionIndexOwnership,
                  sessionIndexStore.latestSessionIndexOwner == activation else { return false }
            guard canonicalWorkspaceHostPreparation != nil else { return true }
            // A stale tab from the previous workspace must not be materialized by the new host.
            return workspaceManager?.activeWorkspace?.composeTabs.contains { $0.id == tabID } == true
        }
        guard requestedTabIsCurrent() else { return unadmittedSession(tabID: tabID) }
        // A failed join must not materialize a writer in the departing or successor host.
        if isAwaitingWorkspaceAdoption, await !awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: requestedWorkspaceID) {
            return unadmittedSession(tabID: tabID)
        }
        let host = runtimeHost
        func activationIsCurrent() -> Bool {
            !Task.isCancelled && !isAwaitingWorkspaceAdoption && !hasPreparedForWindowClose && !hasDetachedClosingPresentation
                && requestedTabIsCurrent() && runtimeHost === host
        }
        guard activationIsCurrent() else { return unadmittedSession(tabID: tabID) }
        let owners = preparedSessionRuntimes
        let visibleSessionID = workspaceManager?.activeAgentSessionID(forTabID: tabID)
        let visibleWorkspaceID = workspaceManager?.activeWorkspaceID
        // Readiness can carry an explicit visit, but a passive tool probe cannot supersede one.
        let intent = visitIntent
        func visitIsCurrent() -> Bool {
            guard let intent else { return true }
            guard let visibleSessionID,
                  workspaceManager?.activeWorkspaceID == visibleWorkspaceID,
                  workspaceManager?.activeAgentSessionID(forTabID: tabID) == visibleSessionID
            else { return false }
            return owners?.isRuntimeVisitIntentCurrent(visibleSessionID, intent: intent) == true
        }
        guard visitIsCurrent() else { return session(for: tabID) }
        let preparedVisitID = workspaceManager?.isSessionRuntimeProjection != true
            ? visibleSessionID.flatMap { owners?.hasPreparedRuntime($0) == true ? $0 : nil } : nil
        if let preparedVisitID {
            // Only an explicit visit may take over a prepared owner and consume its queued visit.
            guard intent != nil, owners?.claimPreparedRuntimeVisit(preparedVisitID) == true else {
                return session(for: tabID)
            }
        }
        defer {
            if let preparedVisitID {
                owners?.finishPreparedRuntimeVisit(preparedVisitID)
            }
        }
        if let id = preparedVisitID, let owners,
           await !(owners.releasePreparedOversightOwnerForVisit(sessionID: id, preparingReplacement: false))
        {
            // Keep one writer while the run settles; the user's visit is resumed by the
            // owner's existing run-state observation, without a second click or polling timer.
            owners.queuePreparedRuntimeVisit(id, intent: intent) { [weak self] in
                guard let self, !self.hasPreparedForWindowClose,
                      workspaceManager?.activeWorkspaceID == visibleWorkspaceID,
                      workspaceManager?.activeAgentSessionID(forTabID: tabID) == id else { return }
                _ = await ensureSessionReady(
                    tabID: tabID, reconnectActiveProviders: reconnectActiveProviders, visitIntent: intent,
                    expectedWorkspaceID: visibleWorkspaceID
                )
            }
            return session(for: tabID)
        }
        guard activationIsCurrent(), visitIsCurrent() else { return unadmittedSession(tabID: tabID) }
        let session = session(for: tabID)

        // Load persisted session if we haven't already.
        if !session.hasLoadedPersistedState {
            await loadSessionFromDisk(for: session)
        }

        guard activationIsCurrent(), visitIsCurrent(), sessions[tabID] === session else { return unadmittedSession(tabID: tabID) }
        // Apply to bindings if this is the active tab
        if tabID == currentTabID {
            applySessionToBindings(session)
        }

        if reconnectActiveProviders, session.pendingHandoff.providerSwitchDelivery == nil,
           session.operationAdmissionFailureMessage == nil,
           sessions[tabID] === session, session.selectedAgent == .codexExec, session.runState.isActive
        {
            await codexCoordinator.ensureCodexNativeSession(session: session)
        }
        if activationIsCurrent(), visitIsCurrent(), reconnectActiveProviders, session.pendingHandoff.providerSwitchDelivery == nil,
           session.operationAdmissionFailureMessage == nil,
           sessions[tabID] === session, session.selectedAgent.usesClaudeNativeRuntime, session.runState.isActive
        {
            await reconnectClaudeNativeSessionIfNeeded(session)
        }

        return activationIsCurrent() && visitIsCurrent() && sessions[tabID] === session ? session : unadmittedSession(tabID: tabID)
    }

    func activateRoutedAgentSession(
        tabID: UUID,
        sessionID: UUID?,
        workspace: WorkspaceModel,
        workspaceLink: Bool = false,
        restoringStashedCarrier: Bool = false,
        visitIntent: UUID? = nil,
        resumePreparedVisit: (@MainActor (UUID) async -> Void)? = nil
    ) async -> AgentRouteSessionActivationResult {
        let owners = preparedSessionRuntimes
        let qualifiesForVisit = !workspaceLink && workspaceManager?.isSessionRuntimeProjection != true
        let visitSessionID = sessionID ?? workspaceManager?.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspace.id)
        let intent = qualifiesForVisit ? visitIntent ?? visitSessionID.flatMap { owners?.beginRuntimeVisitIntent($0) } : nil
        func visitIsCurrent() -> Bool {
            guard qualifiesForVisit, let visitSessionID, let owners else { return true }
            return owners.isRuntimeVisitIntentCurrent(visitSessionID, intent: intent)
        }
        if let adoption = workspaceAdoption, adoption.result == nil,
           await !awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
        {
            return .blockedByActiveDifferentSession
        }
        guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
        if workspaceLink, let sessionID, owners?.hasPreparedRuntime(sessionID) == true {
            return .blockedByActiveDifferentSession
        }
        let preparedVisitID = qualifiesForVisit
            ? visitSessionID.flatMap { owners?.hasPreparedRuntime($0) == true ? $0 : nil } : nil
        if let preparedVisitID, owners?.claimPreparedRuntimeVisit(preparedVisitID) != true {
            return .blockedByActiveDifferentSession
        }
        defer {
            if let preparedVisitID {
                owners?.finishPreparedRuntimeVisit(preparedVisitID)
            }
        }
        if let preparedVisitID, let owners,
           await !(owners.releasePreparedOversightOwnerForVisit(sessionID: preparedVisitID, preparingReplacement: false))
        {
            let expectedVisibleID = workspaceManager?.activeAgentSessionID(forTabID: tabID)
            let expectedActivation = sessionIndexStore.latestSessionIndexOwner
            owners.queuePreparedRuntimeVisit(preparedVisitID, intent: intent) { [weak self] in
                guard let self, !hasPreparedForWindowClose, !hasDetachedClosingPresentation, let intent,
                      sessionIndexStore.latestSessionIndexOwner == expectedActivation, workspaceManager?.activeWorkspaceID == workspace.id,
                      workspaceManager?.activeAgentSessionID(forTabID: tabID) == expectedVisibleID else { return }
                if let resumePreparedVisit {
                    await resumePreparedVisit(intent)
                } else {
                    _ = await activateRoutedAgentSession(tabID: tabID, sessionID: sessionID, workspace: workspace, visitIntent: intent)
                }
            }
            return .blockedByActiveDifferentSession
        }
        guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
        if qualifiesForVisit, canonicalWorkspaceHostPreparation != nil, isAwaitingWorkspaceAdoption,
           destructiveWorkspaceAdoptionOwner == nil, queuedWorkspaceSwitchOwner == nil,
           workspaceManager?.activeWorkspaceID == workspace.id,
           !hasPreparedForWindowClose, !hasDetachedClosingPresentation
        {
            // The initial activation could not adopt while an exact drain owned the writer.
            // The same explicit visit may now install the new host after durable release.
            await handleWorkspaceSwitch(workspace)
            guard visitIsCurrent(), !isAwaitingWorkspaceAdoption, !hasDetachedClosingPresentation,
                  !hasPreparedForWindowClose, workspaceManager?.activeWorkspaceID == workspace.id
            else { return .blockedByActiveDifferentSession }
        }
        let routeOwner = sessionIndexStore.latestSessionIndexOwner
        let routeHost = runtimeHost
        func routeActivationIsCurrent(requiresActiveCarrier: Bool = true) -> Bool {
            !Task.isCancelled && !isAwaitingWorkspaceAdoption && !hasPreparedForWindowClose && !hasDetachedClosingPresentation
                && workspaceManager?.activeWorkspaceID == workspace.id && workspaceManager?.isSwitchingWorkspace == false
                && sessionIndexStore.latestSessionIndexOwner == routeOwner && runtimeHost === routeHost
                && (
                    !requiresActiveCarrier || canonicalWorkspaceHostPreparation == nil
                        || workspaceManager?.activeWorkspace?.composeTabs.contains { $0.id == tabID } == true
                )
        }
        if restoringStashedCarrier, canonicalWorkspaceHostPreparation != nil, let sessionID {
            /// The router restores this carrier only after the old writer settles. This first
            /// check reads the durable binding but does not install a session in the active host.
            func stashedCarrierIsCurrent() -> Bool {
                guard routeActivationIsCurrent(requiresActiveCarrier: false), visitIsCurrent(),
                      owners?.hasPreparedRuntime(sessionID) != true,
                      !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
                      !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID),
                      let current = workspaceManager?.activeWorkspace, current.customStoragePath == workspace.customStoragePath,
                      !current.composeTabs.contains(where: { $0.id == tabID }),
                      current.stashedTabs.filter({ $0.tab.id == tabID }).map(\.tab.activeAgentSessionID) == [sessionID],
                      case .unavailable(.absent) = routeHost.scope.resolveWriter(sessionID: sessionID, expectedWorkspaceID: workspace.id)
                else { return false }
                return true
            }
            guard stashedCarrierIsCurrent() else { return .blockedByActiveDifferentSession }
            guard let saved = try? await dataService.loadAgentSession(id: sessionID, for: workspace),
                  saved.id == sessionID else { return .sessionNotFound }
            guard stashedCarrierIsCurrent() else { return .blockedByActiveDifferentSession }
            if let storedWorkspaceID = saved.workspaceID, storedWorkspaceID != workspace.id { return .sessionWorkspaceMismatch }
            if let storedTabID = saved.composeTabID, storedTabID != tabID { return .sessionTabMismatch }
            return .ready
        }
        guard routeActivationIsCurrent() else { return .blockedByActiveDifferentSession }
        guard let sessionID else {
            guard !workspaceLink else { return .sessionNotFound }
            let session = await ensureSessionReady(
                tabID: tabID, reconnectActiveProviders: true, visitIntent: intent, expectedWorkspaceID: workspace.id
            )
            guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
            return sessions[tabID] === session && session.operationAdmissionFailureMessage == nil
                ? .ready : .sessionNotFound
        }

        let currentBinding = sessions[tabID]?.activeAgentSessionID
            ?? workspaceManager?.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspace.id)
        func finishWorkspaceLink(_ session: TabSession) -> AgentRouteSessionActivationResult {
            guard preparedSessionRuntimes?.hasPreparedRuntime(sessionID) != true else { return .blockedByActiveDifferentSession }
            guard sessions[tabID] === session, session.activeAgentSessionID == sessionID,
                  session.permitsBoundOperationAndSave else { return .sessionNotFound }
            if tabID == currentTabID { applySessionToBindings(session) }
            return .ready
        }
        if currentBinding == sessionID, workspaceLink, let session = sessions[tabID], session.hasLoadedPersistedState {
            return finishWorkspaceLink(session)
        }
        if currentBinding == sessionID, !workspaceLink {
            let session = await ensureSessionReady(
                tabID: tabID, reconnectActiveProviders: true, visitIntent: intent, expectedWorkspaceID: workspace.id
            )
            guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
            return sessions[tabID] === session && session.activeAgentSessionID == sessionID
                && session.permitsBoundOperationAndSave ? .ready : .sessionNotFound
        }

        if let existing = sessions[tabID], existing.runState.isActive {
            return .blockedByActiveDifferentSession
        }

        let session = session(for: tabID)
        let previousReadiness = session.permitsBoundOperationAndSave ? session.qualifiedRestorationReadiness : nil
        let transitionGeneration = session.beginPersistentBindingTransition()
        let transitionToken = session.persistentBindingTransitionToken()
        defer {
            session.finishPersistentBindingTransition(generation: transitionGeneration)
            // A failed route has not replaced the visible payload. Preserve its earned readiness
            // only while this exact transition still owns the unchanged runtime and carrier.
            // The new endpoint remains a new incarnation; overseer activation is never restored.
            if let previousReadiness, previousReadiness.isAuthoritative,
               persistentBindingTransitionIsCurrent(transitionToken),
               session.restorationReadiness == .unbound,
               workspaceManager?.activeWorkspaceID == workspace.id,
               workspaceManager?.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspace.id)
               == transitionToken.binding?.sessionID
            {
                session.restoreReadinessAfterRefusedTransition(previousReadiness, expectedTransition: transitionToken)
            }
        }
        let hydrationRequest = AgentSessionHydrationRequest(
            workspace: workspace,
            tabID: tabID,
            sessionID: sessionID,
            resolvedDisplayName: resolvedSessionDisplayName(for: tabID),
            hasPendingQuestionUI: session.hasPendingQuestionUI,
            transcriptViewportState: persistedHydrationTranscriptViewportState(for: session),
            isCompressedHistoryRevealed: session.isCompressedHistoryRevealed,
            initialPerformanceSnapshot: session.transcriptPerformanceSnapshot
        )

        let payload: AgentSessionHydrationPayload
        #if DEBUG
            let routePrepareStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        do {
            guard let preparedPayload = try await dataService.preparePersistedHydration(hydrationRequest) else {
                #if DEBUG
                    restorePerfRecorder.event(
                        "agentSessionHydration.routeActivationPrepare",
                        fields: [
                            "windowID": "\(windowID)",
                            "tabID": restorePerfRecorder.shortID(tabID),
                            "sessionID": restorePerfRecorder.shortID(sessionID),
                            "outcome": "notFound",
                            "duration": routePrepareStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                #endif
                return .sessionNotFound
            }
            #if DEBUG
                restorePerfRecorder.event(
                    "agentSessionHydration.routeActivationPrepare",
                    fields: [
                        "windowID": "\(windowID)",
                        "tabID": restorePerfRecorder.shortID(tabID),
                        "sessionID": restorePerfRecorder.shortID(sessionID),
                        "outcome": "payload",
                        "duration": routePrepareStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            payload = preparedPayload
        } catch {
            #if DEBUG
                restorePerfRecorder.event(
                    "agentSessionHydration.routeActivationPrepare",
                    fields: [
                        "windowID": "\(windowID)",
                        "tabID": restorePerfRecorder.shortID(tabID),
                        "sessionID": restorePerfRecorder.shortID(sessionID),
                        "outcome": "error",
                        "duration": routePrepareStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured",
                        "error": String(describing: error)
                    ]
                )
            #endif
            return .sessionNotFound
        }

        guard routeActivationIsCurrent(), visitIsCurrent(), payload.sessionID == sessionID,
              persistentBindingTransitionIsCurrent(transitionToken)
        else {
            return .sessionNotFound
        }

        let persistedSession = payload.persistedSession
        if workspaceLink {
            guard preparedSessionRuntimes?.hasPreparedRuntime(sessionID) != true else { return .blockedByActiveDifferentSession }
            guard !Task.isCancelled, !hasPreparedForWindowClose, workspaceManager?.activeWorkspaceID == workspace.id,
                  workspaceManager?.isSwitchingWorkspace == false else { return .sessionNotFound }
            if currentBinding != sessionID, persistedSession.workspaceID == nil || persistedSession.composeTabID == nil {
                return .sessionNotFound
            }
        }
        if let persistedWorkspaceID = persistedSession.workspaceID,
           persistedWorkspaceID != workspace.id
        {
            return .sessionWorkspaceMismatch
        }
        if let persistedTabID = persistedSession.composeTabID,
           persistedTabID != tabID
        {
            return .sessionTabMismatch
        }

        do {
            _ = try await rebindPersistentSession(
                sessionID,
                to: session,
                expectedTransition: transitionToken,
                requiresHydration: true,
                workspaceLink: workspaceLink,
                visitIntent: intent
            )
        } catch PersistentBindingMutationError.blockedByOwnership {
            return .blockedByActiveDifferentSession
        } catch {
            return .sessionNotFound
        }

        guard routeActivationIsCurrent(), visitIsCurrent() else { return .blockedByActiveDifferentSession }
        if workspaceLink, preparedSessionRuntimes?.hasPreparedRuntime(sessionID) == true {
            return .blockedByActiveDifferentSession
        }
        prepareSessionForRouteActivation(session)
        guard let binding = session.persistentSessionBindingIdentity else {
            return .sessionNotFound
        }
        let hydrationToken = AgentPersistedHydrationCommitToken(
            transition: session.persistentBindingTransitionToken(),
            requestedSessionID: binding.sessionID
        )
        guard let hydration = AgentSessionHydrationRuntime.Attempt.capture(
            session, in: runtimeSessionStore, transition: hydrationToken.transition
        ) else { return .sessionNotFound }
        let routeAttempt = admitSavedLoadAttempt(
            for: session,
            commitToken: hydrationToken,
            sourceItemsRevision: session.sourceItemsRevision
        )
        guard applyPersistedHydration(payload, to: session, token: hydrationToken, hydration: hydration) else {
            return .sessionNotFound
        }
        settlePersistedLoadAttempt(routeAttempt, exit: .payloadApplied)
        if workspaceLink { return finishWorkspaceLink(session) }
        let hydrated = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: true, visitIntent: intent)
        guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
        return sessions[tabID] === hydrated && hydrated.activeAgentSessionID == sessionID
            && hydrated.permitsBoundOperationAndSave ? .ready : .sessionNotFound
    }

    private func prepareSessionForRouteActivation(_ session: TabSession) {
        cancelPersistedLoad(for: session)
        session.hasLoadedPersistedState = false
        session.parentSessionID = nil
        session.createdByOverseerSessionID = nil
        session.organizationalParentID = nil
        session.delegationScopeID = nil
        ui.transcript.clearDisclosureChoices(for: session.tabID)
        session.setItemsSilently([], reason: .routeActivation)
        session.clearDerivedTranscriptCaches()
        session.hasSentFirstMessage = false
        session.nextSequenceIndex = 0
        session.runState = .idle
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        session.activeAgentRunStartedAt = nil
        session.deferredActiveAgentRunTimerRollback = nil
        session.originWorkflowID = nil
        session.originWorkflowDisplayName = nil
        session.lastRunStartedAt = nil
        session.waitingPrompt = nil
        session.pendingAskUser = nil
        session.pendingUserInputRequest = nil
        session.pendingApproval = nil
        if session.hasActiveCodexHookGateOperation {
            session.resetCodexHookGateBinding()
        }
        session.pendingPermissionsRequest = nil
        session.pendingMCPElicitationRequest = nil
        session.pendingApplyEditsReview = nil
        interactionRuntime.cancelPendingWorktreeMergeReview(for: session, reason: "Session reset")
        session.queuedUserInputRequests.removeAll()
        session.queuedMCPElicitationRequests.removeAll()
        session.pendingInstructions.removeAll()
        session.pendingFileAttachments.removeAll()
        session.pendingTaggedFileAttachments.removeAll()
        session.pendingTurnRuntimeAnchors.removeAll()
        session.agentMessageRuntimeFootersByItemID.removeAll()
        session.providerSessionID = nil
        session.providerCleanupHandle = nil
        session.providerTokenUsageByTurn.removeAll()
        session.automationTurnAudit.removeAll()
        session.lastUserMessageAt = nil
        session.isDirty = false
    }

    // MARK: - MCP Control Plane

    // The methods below service the MCP agent control plane (agent_run / agent_manage tools).
    // They are grouped here to make the control-plane boundary explicit.
    //
    // Related:
    // - Tool service:  Services/MCP/Agent/AgentRunMCPToolService.swift
    // - Tool service:  Services/MCP/Agent/AgentManageMCPToolService.swift
    // - Session store: Services/MCP/Agent/AgentRunSessionStore.swift
    // - Snapshot:      Services/MCP/Agent/AgentRunMCPSnapshot.swift
    // - Shared helpers: Services/MCP/Agent/AgentMCPToolHelpers.swift

    private func teardownMCPControl(
        for session: TabSession,
        cleanupSessionStore: Bool,
        publishChanges: Bool = true,
        deactivateLiveControlContext: Bool = true
    ) async {
        codexCoordinator.handleMCPControlReset(
            for: session,
            reason: "Codex queued follow-up was cancelled because MCP control was torn down."
        )
        session.mcpControlActivationGeneration &+= 1
        let context = session.mcpControlContext
        // Detach observers and local cleanup before suspension; an activation installed while
        // exact external resources drain must not be cleared by the old teardown's continuation.
        // Defensive: ensure permission profile is reset even if deactivation
        // was skipped (e.g. context was already nil during tab close).
        session.permissionProfile = .userConfigured
        if publishChanges, session.tabID == currentTabID {
            updatePermissionBindingState(from: session)
        }
        session.mcpStateObservationCancellable?.cancel()
        session.mcpStateObservationCancellable = nil
        // The provider-permission listener belongs to the live target session, not MCP control.
        // Managed Codex logout tears MCP control down without removing the watched target.
        session.mcpControlCleanupTask?.cancel()
        session.mcpControlCleanupTask = nil
        session.mcpFollowUpRunPending = false
        if let context {
            if deactivateLiveControlContext {
                await mcpRuntime.deactivateControlContext(
                    session: session, expectedContext: context,
                    approvalStore: applyEditsApprovalStore, cleanupRegistration: cleanupSessionStore
                )
            } else if cleanupSessionStore {
                await AgentRunSessionStore.cleanup(registration: context.registration)
            }
        }
    }

    func publishMCPStateChange(for session: TabSession) {
        mcpRuntime.handleObservedMCPStateChange(for: session)
    }

    func signalCodexInstructionDelivered(for session: TabSession) async {
        await mcpRuntime.signalMCPInstructionDelivered(for: session)
    }

    private func makeTerminalPublicationEnvelope(
        for session: TabSession,
        ownership: AgentRunOwnership,
        terminalState: AgentSessionRunState,
        providerRunID: UUID?,
        failureReason: AgentRunMCPSnapshot.FailureReason?
    ) -> AgentRunTerminalPublicationEnvelope? {
        mcpRuntime.makeTerminalPublicationEnvelope(
            for: session,
            ownership: ownership,
            terminalState: terminalState,
            providerRunID: providerRunID,
            failureReason: failureReason
        )
    }

    private func wakeCurrentMCPWaitersForSteeringRequestFireAndForget(
        for session: TabSession,
        steeringMessage: String?,
        source: String
    ) {
        guard let snapshot = mcpRuntime.mcpSnapshot(for: session),
              let context = session.mcpControlContext
        else {
            Self.steeringDebugLog("[AgentRunSteeringWake] skip fire wake: missing snapshot/control context source=\(source) tab=\(session.tabID) runState=\(session.runState.rawValue)")
            return
        }
        let tabID = session.tabID
        let steeringOriginIdentity = activeRunSteeringOriginIdentity(for: session)
        Task { @MainActor [weak self, weak session] in
            guard let self,
                  let session,
                  mcpRuntime.mcpControlContextMatches(
                      tabID: tabID,
                      sessionID: snapshot.sessionID,
                      activationID: context.activationID,
                      registration: context.registration
                  )
            else {
                Self.steeringDebugLog("[AgentRunSteeringWake] skip fire wake: control context mismatch source=\(source) sessionID=\(snapshot.sessionID) tab=\(tabID)")
                return
            }
            let originRunID = steeringOriginIdentity.flatMap {
                self.validatedSteeringOriginRunID($0, session: session)
            }
            Self.steeringDebugLog("[AgentRunSteeringWake] fire wake current waiters source=\(source) sessionID=\(snapshot.sessionID) tab=\(tabID) status=\(snapshot.status.rawValue)")
            await AgentRunSessionStore.wakeCurrentWaiters(
                snapshot,
                cursor: .init(registration: context.registration, epoch: context.currentEpoch),
                reason: .steeringRequested,
                steeringMessage: steeringMessage,
                steeringOriginRunID: originRunID
            )
            await Task.yield()
            Self.steeringDebugLog("[AgentRunSteeringWake] fire wake yielded source=\(source) sessionID=\(snapshot.sessionID) tab=\(tabID)")
        }
    }

    private func wakeCurrentMCPWaitersForSteeringRequest(
        for session: TabSession,
        steeringMessage: String?,
        steeringOriginRunID: UUID?
    ) async {
        guard let (snapshot, context) = mcpRuntime.currentSteeringSnapshot(for: session, operation: "wake") else { return }
        Self.steeringDebugLog("[AgentRunSteeringWake] waking current agent_run waiters reason=steering_requested sessionID=\(snapshot.sessionID) tab=\(session.tabID) status=\(snapshot.status.rawValue) runState=\(session.runState.rawValue)")
        await AgentRunSessionStore.wakeCurrentWaiters(
            snapshot,
            cursor: .init(registration: context.registration, epoch: context.currentEpoch),
            reason: .steeringRequested,
            steeringMessage: steeringMessage,
            steeringOriginRunID: steeringOriginRunID
        )
    }

    /// Whether the given tab is currently MCP-controlled (reactive via `mcpControlledTabIDs`).
    func isMCPControlled(tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        return mcpControlledTabIDs.contains(tabID)
    }

    func mcpControlSessionID(for session: TabSession) -> UUID? {
        session.mcpControlContext?.sessionID
    }

    func withMCPRunEpochTransition<T>(
        sessionID: UUID,
        kind: AgentRunEpochTransitionKind,
        operation: () async throws -> T
    ) async throws -> T {
        guard let command = try runtimeCommand(sessionID: sessionID) else {
            throw MCPError.invalidParams("The requested agent run is no longer active.")
        }
        return try await command.writer.scope.mcp.withEpochTransition(command: command, kind: kind, operation: operation)
    }

    func mcpSnapshot(sessionID: UUID) -> AgentRunMCPSnapshot? {
        guard let session = mcpRuntime.controlRead(sessionID: sessionID).session else { return nil }
        return mcpRuntime.mcpReadSnapshot(for: session)
    }

    func mcpSnapshot(registration: AgentRunSessionStore.Registration) -> AgentRunMCPSnapshot? {
        guard let cursor = mcpRuntime.waitCursor(sessionID: registration.sessionID),
              cursor.registration == registration
        else {
            return nil
        }
        return mcpSnapshot(cursor: cursor)
    }

    func mcpSnapshot(cursor: AgentRunSessionStore.WaitCursor) -> AgentRunMCPSnapshot? {
        guard let session = mcpRuntime.controlRead(sessionID: cursor.registration.sessionID, registration: cursor.registration).session,
              let context = session.mcpControlContext,
              context.registration == cursor.registration,
              context.currentEpoch == cursor.epoch
        else {
            return nil
        }
        return mcpRuntime.mcpReadSnapshot(for: session)
    }

    /// Resolves a session reference (UUID string only) against live sessions first,
    /// then falls back to persisted lookup. Returns nil if not found.
    func mcpResolveSessionID(
        reference: String,
        workspace: WorkspaceModel
    ) async throws -> UUID? {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let parsedUUID = UUID(uuidString: trimmed) else { return nil }

        // Check live sessions
        if let liveSession = sessions.values.first(where: { $0.activeAgentSessionID == parsedUUID }) {
            if liveSession.mcpControlContext?.sessionID == parsedUUID
                || workspace.composeTabs.contains(where: {
                    $0.id == liveSession.tabID && $0.activeAgentSessionID == parsedUUID
                })
            {
                return parsedUUID
            }
        }
        // Check workspace compose tabs
        if workspace.composeTabs.contains(where: { $0.activeAgentSessionID == parsedUUID }) {
            return parsedUUID
        }
        // Check session index
        if ownerValidatedSessionIndex[parsedUUID] != nil,
           sessionIndexStore.sessionIndexOwner?.workspaceID == workspace.id
        {
            return parsedUUID
        }
        // Fall back to persisted
        let resolved = try await AgentSessionDataService.shared.resolveAgentSessionID(
            reference: trimmed,
            for: workspace
        )
        #if DEBUG
            await test_afterMCPPersistedSessionResolution?(workspace.id)
        #endif
        guard workspaceManager?.activeWorkspaceID == workspace.id else {
            throw MCPError.invalidParams(
                "The active workspace changed while the Agent session reference was resolved."
            )
        }
        return resolved
    }

    func requireCurrentMCPWorkspaceTarget(
        _ target: MCPSessionTarget,
        expectedWorkspaceID: UUID,
        allowMatchingControlledSession: Bool = false
    ) throws {
        guard workspaceManager?.activeWorkspaceID == expectedWorkspaceID,
              let sessionID = target.sessionID,
              let session = sessions[target.tabID],
              session.activeAgentSessionID == sessionID
        else {
            throw MCPError.invalidParams(
                "The active workspace or Agent session target changed before the operation completed."
            )
        }
        if let handle = target.creationHandle {
            guard handle.session === session, freshSessionCreationIsCurrent(handle) else {
                throw PersistentBindingMutationError.staleTransition
            }
        } else if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        if allowMatchingControlledSession,
           session.mcpControlContext?.sessionID == sessionID
        {
            return
        }
        guard workspaceManager?.workspaces.first(where: {
            $0.id == expectedWorkspaceID
        })?.composeTabs.contains(where: {
            $0.id == target.tabID && $0.activeAgentSessionID == sessionID
        }) == true else {
            throw MCPError.invalidParams(
                "The Agent session target is no longer owned by the expected workspace."
            )
        }
        try requireCurrentAgentSessionLifecycleAdmission(target)
    }

    struct MCPWorkspaceTargetAuthority {
        let target: MCPSessionTarget
        let expectedWorkspaceID: UUID
        let allowMatchingControlledSession: Bool
    }

    func mcpValidateAgentRunSpawnAllowed(
        sourceTabID: UUID?,
        isExploreOnly: Bool = false
    ) throws {
        guard let sourceTabID, let sourceSession = sessions[sourceTabID] else { return }
        if let message = sourceSession.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        guard let controlContext = sourceSession.mcpControlContext else { return }
        if isExploreOnly, controlContext.taskLabelKind == .explore {
            throw MCPError.invalidParams("Explore agents cannot start additional explore agents.")
        }
        // Top-level MCP sessions (no parent) may spawn sub-agents.
        guard sourceSession.parentSessionID != nil else {
            return
        }
        if isExploreOnly {
            return
        }
        throw MCPError.invalidParams(
            "Sub-agents cannot start additional agent runs. Only top-level MCP-started agent sessions may spawn sub-agents; sub-agents with an engineer, pair, or design task role may start read-only explore children with agent_explore."
        )
    }

    func mcpSpawnParentSessionID(sourceTabID: UUID?) -> UUID? {
        guard let sourceTabID, let sourceSession = sessions[sourceTabID],
              sourceSession.qualifiedRestorationReadiness.isAuthoritative,
              sourceSession.operationAdmissionFailureMessage == nil else { return nil }
        return sourceSession.activeAgentSessionID
    }

    func mcpReconcileRoutedSpawnWorktreeBindings(
        sourceTabID: UUID,
        expectedParentSessionID: UUID,
        target: MCPSessionTarget
    ) throws -> [AgentSessionWorktreeBinding] {
        guard let sourceSession = sessions[sourceTabID] else {
            throw MCPError.invalidParams(
                "agent_run.start could not find the routed source Agent session for worktree inheritance."
            )
        }
        guard sourceSession.activeAgentSessionID == expectedParentSessionID else {
            throw MCPError.invalidParams(
                "agent_run.start routed source Agent session identity changed before worktree inheritance."
            )
        }
        let expectedBindings = sourceSession.worktreeBindings
        if !expectedBindings.isEmpty,
           let controlContext = sourceSession.mcpControlContext
        {
            guard controlContext.sessionID == expectedParentSessionID else {
                throw MCPError.invalidParams(
                    "agent_run.start routed source MCP control context changed before worktree inheritance."
                )
            }
        }
        guard sourceSession.hasLoadedPersistedState else {
            throw MCPError.invalidParams(
                "agent_run.start cannot inherit worktree bindings before the routed source Agent session is hydrated."
            )
        }
        guard let targetSessionID = target.sessionID,
              let targetSession = sessions[target.tabID],
              targetSession.activeAgentSessionID == targetSessionID,
              targetSession.parentSessionID == expectedParentSessionID
        else {
            throw MCPError.invalidParams(
                "agent_run.start could not validate the routed child Agent session for worktree inheritance."
            )
        }

        if targetSession.worktreeBindings.isEmpty {
            _ = commitWorktreeBindings(expectedBindings, to: targetSession)
        } else if targetSession.worktreeBindings != expectedBindings {
            throw MCPError.invalidParams(
                "agent_run.start child worktree bindings conflict with the routed source session."
            )
        }
        return expectedBindings
    }

    func mcpRequireRoutedSpawnWorktreeBindings(
        _ expectedBindings: [AgentSessionWorktreeBinding],
        expectedParentSessionID: UUID,
        target: MCPSessionTarget
    ) throws {
        guard let targetSessionID = target.sessionID,
              let targetSession = sessions[target.tabID],
              targetSession.activeAgentSessionID == targetSessionID,
              targetSession.parentSessionID == expectedParentSessionID,
              targetSession.worktreeBindings == expectedBindings
        else {
            throw MCPError.invalidParams(
                "agent_run.start child worktree bindings changed before provider startup."
            )
        }
    }

    func mcpReconcileExplicitTabSpawnWorktreeBindings(
        sourceTabID: UUID,
        expectedSourceSessionID: UUID,
        expectedBindings: [AgentSessionWorktreeBinding],
        target: MCPSessionTarget
    ) throws {
        guard let sourceSession = sessions[sourceTabID],
              sourceSession.activeAgentSessionID == expectedSourceSessionID
        else {
            throw MCPError.invalidParams(
                "agent_run.start could not validate the explicit-tab source Agent session for worktree inheritance."
            )
        }
        guard sourceSession.hasLoadedPersistedState else {
            throw MCPError.invalidParams(
                "agent_run.start cannot inherit worktree bindings before the explicit-tab source Agent session is hydrated."
            )
        }
        guard sourceSession.worktreeBindings == expectedBindings else {
            throw MCPError.invalidParams(
                "agent_run.start explicit-tab source worktree bindings changed after launch capture."
            )
        }
        guard let targetSessionID = target.sessionID,
              let targetSession = sessions[target.tabID],
              targetSession.activeAgentSessionID == targetSessionID,
              targetSession.parentSessionID == nil
        else {
            throw MCPError.invalidParams(
                "agent_run.start could not validate the top-level target Agent session for explicit-tab worktree inheritance."
            )
        }

        if targetSession.worktreeBindings.isEmpty {
            _ = commitWorktreeBindings(expectedBindings, to: targetSession)
        } else if targetSession.worktreeBindings != expectedBindings {
            throw MCPError.invalidParams(
                "agent_run.start target worktree bindings conflict with the explicit-tab source session."
            )
        }
    }

    func mcpRequireExplicitTabSpawnWorktreeBindings(
        sourceTabID: UUID,
        expectedSourceSessionID: UUID,
        expectedBindings: [AgentSessionWorktreeBinding],
        target: MCPSessionTarget
    ) throws {
        guard let sourceSession = sessions[sourceTabID],
              sourceSession.activeAgentSessionID == expectedSourceSessionID,
              sourceSession.hasLoadedPersistedState,
              sourceSession.worktreeBindings == expectedBindings
        else {
            throw MCPError.invalidParams(
                "agent_run.start explicit-tab source Agent session or worktree bindings changed before provider startup."
            )
        }
        guard let targetSessionID = target.sessionID,
              let targetSession = sessions[target.tabID],
              targetSession.activeAgentSessionID == targetSessionID,
              targetSession.parentSessionID == nil,
              targetSession.worktreeBindings == expectedBindings
        else {
            throw MCPError.invalidParams(
                "agent_run.start top-level target worktree bindings changed before provider startup."
            )
        }
    }

    func applySpawnParentSessionID(
        _ parentSessionID: UUID?,
        to session: TabSession,
        inheritWorktreeBindings: Bool = true,
        creationHandle: AgentSessionCreationHandle? = nil
    ) {
        guard (try? requireSessionConfigurationAdmission(session, creationHandle: creationHandle)) != nil,
              let parentSessionID,
              let sessionID = session.activeAgentSessionID
        else {
            return
        }
        let assignedParent: Bool
        let effectiveParentSessionID: UUID
        if let existingParentSessionID = session.parentSessionID {
            effectiveParentSessionID = existingParentSessionID
            assignedParent = false
        } else {
            guard sessionID != parentSessionID else { return }
            session.parentSessionID = parentSessionID
            effectiveParentSessionID = parentSessionID
            assignedParent = true
        }
        guard sessionID != effectiveParentSessionID else { return }
        repairSpawnParentSessionIndex(
            for: session,
            sessionID: sessionID,
            parentSessionID: effectiveParentSessionID
        )
        rebuildAgentSessionLinkSubagentCensus()
        let didCopyParentWorktreeBindings = assignedParent
            && inheritWorktreeBindings
            && copyParentWorktreeBindingsIfNeeded(parentSessionID: effectiveParentSessionID, to: session)
        let didRefreshMCPPermissionProfile = assignedParent
            && refreshMCPPermissionProfileIfNeeded(for: session)
        #if DEBUG
            perfRecorder.event("mcp.routing.applySpawnParentSessionID", tabID: session.tabID, fields: [
                "sessionID": sessionID.uuidString,
                "parentSessionID": effectiveParentSessionID.uuidString,
                "assignedParent": String(assignedParent),
                "inheritWorktreeBindings": String(inheritWorktreeBindings),
                "copiedWorktreeBindings": String(didCopyParentWorktreeBindings),
                "refreshedPermissionProfile": String(didRefreshMCPPermissionProfile),
                "taskLabel": session.mcpControlContext?.taskLabelKind?.rawValue ?? "nil",
                "originatingConnectionID": session.mcpControlContext?.originatingConnectionID?.uuidString ?? "nil"
            ])
        #endif
        if session.tabID == currentTabID {
            updatePermissionBindingState(from: session)
        }
        if didCopyParentWorktreeBindings {
            syncComposerUIState(tabID: session.tabID)
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
        syncSidebarUIState(refresh: true, reason: .parentRepair)
        if assignedParent || didCopyParentWorktreeBindings || didRefreshMCPPermissionProfile {
            persistenceRuntime.scheduleSave(for: session.tabID)
        }
    }

    @discardableResult
    private func copyParentWorktreeBindingsIfNeeded(parentSessionID: UUID, to session: TabSession) -> Bool {
        guard session.worktreeBindings.isEmpty,
              let parentSession = try? authoritativeLiveSession(for: parentSessionID),
              !parentSession.worktreeBindings.isEmpty
        else {
            return false
        }
        session.worktreeBindings = parentSession.worktreeBindings
        session.isDirty = true
        updateWorktreeBindingSummariesInIndex(for: session)
        return true
    }

    private func worktreeBindingState(
        forAgentSessionID sessionID: UUID,
        tabID: UUID?,
        resolutionSnapshot: PersistentBindingResolutionSnapshot
    ) -> AgentSessionWorktreeBindingState {
        switch persistentBindingResolution(for: sessionID, using: resolutionSnapshot) {
        case let .unique(authoritativeTabID):
            if let live = sessions[authoritativeTabID], live.activeAgentSessionID == sessionID {
                return live.hasLoadedPersistedState ? .hydrated(live.worktreeBindings) : .unhydrated
            }
            // Retain the scalar API's explicit-tab compatibility for a unique
            // persisted claim whose live session has not yet joined the map.
            if let tabID, let live = sessions[tabID], live.activeAgentSessionID == sessionID {
                return live.hasLoadedPersistedState ? .hydrated(live.worktreeBindings) : .unhydrated
            }
            return .unhydrated
        case .notFound, .ambiguous:
            return .unavailable
        }
    }

    func worktreeBindingState(
        forAgentSessionID sessionID: UUID,
        tabID: UUID? = nil
    ) -> AgentSessionWorktreeBindingState {
        worktreeBindingState(
            forAgentSessionID: sessionID,
            tabID: tabID,
            resolutionSnapshot: makePersistentBindingResolutionSnapshot(for: [sessionID])
        )
    }

    /// Resolves a set of session IDs against one immutable authority snapshot.
    /// Callers that project many tabs must use this instead of repeating the
    /// scalar lookup, which would rebuild live and persisted claims per session.
    func worktreeBindingStates(
        forAgentSessionIDs sessionIDs: Set<UUID>
    ) -> [UUID: AgentSessionWorktreeBindingState] {
        guard !sessionIDs.isEmpty else { return [:] }
        let snapshot = makePersistentBindingResolutionSnapshot()
        return Dictionary(uniqueKeysWithValues: sessionIDs.map { sessionID in
            (
                sessionID,
                worktreeBindingState(
                    forAgentSessionID: sessionID,
                    tabID: nil,
                    resolutionSnapshot: snapshot
                )
            )
        })
    }

    func worktreeBindings(forAgentSessionID sessionID: UUID, tabID: UUID? = nil) -> [AgentSessionWorktreeBinding] {
        worktreeBindingState(forAgentSessionID: sessionID, tabID: tabID).bindings ?? []
    }

    private func releaseSessionWorktreeOwnership(sessionID: UUID?) async {
        guard let sessionID, let workspaceFileContextStore else { return }
        await WorkspaceRootBindingProjectionMaterializer(store: workspaceFileContextStore).release(sessionID: sessionID)
    }

    private func resolveWorktreeBindingStateEnsuringOwnership(
        sessionID: UUID,
        tabID: UUID?
    ) async -> AgentSessionWorktreeBindingState {
        guard let tabID else { return .unavailable }
        let session = await ensureSessionReady(tabID: tabID)
        guard session.activeAgentSessionID == sessionID,
              !session.worktreeBindingTransitionInProgress
        else { return .unavailable }
        let state = worktreeBindingState(forAgentSessionID: sessionID, tabID: tabID)
        guard case let .hydrated(bindings) = state else { return state }
        do {
            try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(bindings)
        } catch {
            return .unavailable
        }
        guard let store = promptManager?.workspaceFileContextStore else { return .unavailable }
        let materializer = WorkspaceRootBindingProjectionMaterializer(store: store)
        if bindings.isEmpty {
            await materializer.release(sessionID: sessionID)
            return state
        }
        guard let projection = await materializer.materialize(sessionID: sessionID, bindings: bindings),
              projection.isFullyMaterialized
        else {
            return .unavailable
        }
        return state
    }

    func requireLiveAgentSession(_ sessionID: UUID) throws {
        guard try authoritativeLiveSession(for: sessionID) != nil else {
            throw MCPError.invalidParams("The requested agent session is not currently available.")
        }
    }

    @discardableResult
    private func commitWorktreeBindings(
        _ bindings: [AgentSessionWorktreeBinding],
        to session: TabSession
    ) -> [AgentSessionWorktreeBinding] {
        let previous = session.worktreeBindings
        guard previous != bindings else { return previous }
        // Read before the mutation so the notification below can compare effective labels rather
        // than binding fields: this is the single mutation point for a session's worktree binding.
        let previousLocation = agentSessionLinkLocationProjection(forTabID: session.tabID)
        session.worktreeBindings = bindings
        publishWorktreeBindingChange(to: session, from: previousLocation)
        return previous
    }

    private func publishWorktreeBindingChange(
        to session: TabSession,
        from previousLocation: AgentSessionLinkLocationProjection?
    ) {
        session.isDirty = true
        persistenceRuntime.scheduleSave(for: session.tabID)
        presentWorktreeBindingChange(to: session, from: previousLocation)
    }

    private func presentWorktreeBindingChange(
        to session: TabSession, from previousLocation: AgentSessionLinkLocationProjection?
    ) {
        updateWorktreeBindingSummariesInIndex(for: session)
        syncComposerUIState(tabID: session.tabID)
        syncSidebarUIState(refresh: true, reason: .metadataUpdated)
        ui.statusPills.update(makeStatusPillsSnapshot())
        notifyAgentSessionLinkLocationChange(forTabID: session.tabID, from: previousLocation)
    }

    private func installWorktreeComposition(_ runtime: AgentSessionWorktreeRuntime) {
        runtime.captureResources = { [weak self] command in
            guard let self, workspaceManager?.activeWorkspaceID == command.identity.workspaceID,
                  let manager = workspaceManager else { return nil }
            let store = promptManager?.workspaceFileContextStore
            let paths = manager.activeWorkspace?.repoPaths
            let storageDirectory = manager.activeWorkspace?.customStoragePath
            let fallback = workspacePathProvider()
            return .init(store: store, fallbackWorkspacePath: fallback, declaredRepoPaths: paths ?? [], storageDirectory: storageDirectory, awaitRootReadiness: { [weak manager] in
                guard let manager else { throw AgentSessionWorktreeRuntime.TransitionError.stale }
                // Visible workspaces retain their existing partial-root command behavior. The cold
                // private projection is the one whose hydration can precede its initial root load.
                guard manager.isSessionRuntimeProjection else { return }
                guard manager.activeWorkspaceID == command.identity.workspaceID,
                      manager.activeWorkspace?.repoPaths == paths,
                      let ticket = manager.requestRootReconciliation(workspaceID: command.identity.workspaceID)
                else { throw AgentSessionWorktreeRuntime.TransitionError.stale }
                _ = try await manager.awaitRootReconciliationCompletion(ticket: ticket)
            }, isCurrent: { [weak self, weak manager] in
                guard let self, let manager else { return false }
                return workspaceManager === manager
                    && manager.activeWorkspaceID == command.identity.workspaceID
                    && manager.activeWorkspace?.repoPaths == paths
                    && manager.activeWorkspace?.customStoragePath == storageDirectory
                    && promptManager?.workspaceFileContextStore === store
                    && workspacePathProvider() == fallback
            })
        }
        runtime.presentation = .init(
            gateChanged: { [weak self] session in
                self?.syncComposerUIState(tabID: session.tabID)
                if let self { ui.statusPills.update(makeStatusPillsSnapshot()) }
            },
            location: { [weak self] session in self?.agentSessionLinkLocationProjection(forTabID: session.tabID) },
            bindingsChanged: { [weak self] session, previous in self?.presentWorktreeBindingChange(to: session, from: previous) },
            recoveryChanged: { [weak self] _ in self?.syncTranscriptUIState() }
        )
    }

    private typealias ExecutionLocationTransitionError = AgentSessionWorktreeRuntime.TransitionError

    private struct ExecutionLocationContext {
        let logicalRoot: WorkspaceRootRef
        let repo: GitRepoDescriptor
    }

    func availableExecutionWorktrees(for tabID: UUID) async throws -> [AgentExecutionWorktreeSelection] {
        guard executionLocationProps(tabID: tabID) != nil else {
            throw ExecutionLocationTransitionError.unavailable("Execution location is unavailable for this tab.")
        }
        let context = try await executionLocationContext()
        let localPath = CheckoutPathIdentity(context.logicalRoot.standardizedFullPath)
        let selections = try await VCSService.shared.listGitWorktrees(at: context.repo.rootURL)
            .filter { CheckoutPathIdentity($0.path) != localPath }
            .map(Self.executionWorktreeSelection(from:))
        return Self.dedupedExecutionWorktreeSelections(selections)
            .sorted { lhs, rhs in
                if lhs.isPrunable != rhs.isPrunable {
                    return !lhs.isPrunable
                }
                let labelOrder = lhs.label.localizedCaseInsensitiveCompare(rhs.label)
                return labelOrder == .orderedSame ? lhs.path < rhs.path : labelOrder == .orderedAscending
            }
    }

    func selectExecutionLocation(
        _ choice: InitialStartLocation,
        for tabID: UUID,
        confirmedChange: ExecutionLocationChangeConfirmation? = nil
    ) async -> ExecutionLocationChangeResult {
        if isEligibleForInitialStartLocation(tabID: tabID, session: sessions[tabID]) {
            selectInitialStartLocation(choice, for: tabID)
            return .applied
        }
        guard tabID == currentTabID,
              let presentingSession = sessions[tabID],
              let props = executionLocationProps(tabID: tabID),
              props.isEnabled,
              let sessionID = presentingSession.activeAgentSessionID
        else {
            return .blocked("This thread cannot change execution location right now.")
        }
        func presentationIsCurrent() -> Bool {
            tabID == currentTabID
                && sessions[tabID] === presentingSession
                && presentingSession.activeAgentSessionID == sessionID
                && executionLocationProps(tabID: tabID)?.isEnabled == true
        }
        let admission: AgentSessionWorktreeRuntime.Admission
        do {
            admission = try await admitWorktreeTransition(forSessionID: sessionID)
        } catch {
            guard presentationIsCurrent() else { return .blocked("This thread cannot change execution location right now.") }
            return .blocked((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        guard presentationIsCurrent() else {
            return .blocked("This thread cannot change execution location right now.")
        }
        let session = admission.session
        let previousPrimary = Self.primaryExecutionBinding(in: admission.bindings, fallbackWorkspacePath: admission.resources.fallbackWorkspacePath)
        switch choice {
        case .local where previousPrimary == nil:
            return .unchanged
        case let .existingWorktree(selection) where previousPrimary?.worktreeID == selection.worktreeID:
            return .unchanged
        default:
            break
        }
        let requiredConfirmation: ExecutionLocationChangeConfirmation = session.runState.isActive ? .activeRunStop : .startedThreadRestart
        guard confirmedChange == requiredConfirmation else {
            return .confirmationRequired(requiredConfirmation)
        }
        guard !session.isChangingExecutionLocation else {
            return .blocked("An execution-location change is already in progress.")
        }
        let gateOwner = UUID()
        session.isChangingExecutionLocation = true
        session.executionLocationChangeOwner = gateOwner
        syncComposerUIState(tabID: tabID)
        ui.statusPills.update(makeStatusPillsSnapshot())
        defer {
            if session.executionLocationChangeOwner == gateOwner {
                session.isChangingExecutionLocation = false
            }
            if sessions[tabID] === session, tabID == currentTabID {
                syncComposerUIState(tabID: tabID)
                ui.statusPills.update(makeStatusPillsSnapshot())
            }
        }
        var createdWorktree: GitWorktreeDescriptor?
        do {
            let desiredBindings: [AgentSessionWorktreeBinding]
            switch choice {
            case .local:
                desiredBindings = admission.bindings.filter { $0.id != previousPrimary?.id }
            case .newWorktree, .existingWorktree:
                let prepared = try await prepareStartedExecutionLocationBinding(
                    choice, admission: admission,
                    source: choice == .newWorktree ? "agent_ui.location_change_new" : "agent_ui.location_change_existing"
                )
                desiredBindings = prepared.bindings
                createdWorktree = prepared.created
            }
            _ = try await admission.command.writer.scope.worktrees.transition(
                desiredBindings, admission: admission,
                intent: .userExecutionLocationChange(confirmation: confirmedChange)
            )
            return .applied
        } catch let ExecutionLocationTransitionError.confirmationRequired(confirmation) {
            if let createdWorktree {
                return .blocked(ExecutionLocationTransitionError.retainedWorktree(path: createdWorktree.path, underlying: "The thread now requires \(confirmation) confirmation.").localizedDescription)
            }
            return .confirmationRequired(confirmation)
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if let createdWorktree {
                if let partial = error as? AgentSessionWorktreeRuntime.PartialTransition, partial.bindingsPublished {
                    return .blocked("\(detail) The created worktree remains at \(createdWorktree.path).")
                }
                return .blocked(ExecutionLocationTransitionError.retainedWorktree(path: createdWorktree.path, underlying: detail).localizedDescription)
            }
            return .blocked(detail)
        }
    }

    /// Canonical hosts borrow their own workspace activation; legacy presenters keep the synchronous
    /// adapter. Admission failures propagate so callers can report the canonical refusal; callers
    /// must revalidate their own presentation currency after the suspension.
    func admitWorktreeTransition(forSessionID sessionID: UUID) async throws -> AgentSessionWorktreeRuntime.Admission {
        guard let command = try runtimeCommand(sessionID: sessionID) else {
            throw AgentSessionWorktreeRuntime.TransitionError.unavailable("This thread has no available execution-location writer.")
        }
        let admission = try await command.writer.scope.worktrees.admitForExecution(command)
        guard admission.command.writer.scope === runtimeSessionStore else {
            throw AgentSessionWorktreeRuntime.TransitionError.stale
        }
        try admission.requireCurrent()
        return admission
    }

    @discardableResult
    func transitionWorktreeBindings(
        _ desiredBindings: [AgentSessionWorktreeBinding],
        forSessionID sessionID: UUID,
        intent: WorktreeBindingTransitionIntent,
        invocation: WorktreeBindingMutationInvocationIdentity? = nil,
        creationHandle: AgentSessionCreationHandle? = nil,
        startupContext: WorktreeStartupContext? = nil,
        initializationHintsByBindingID: [String: WorkspaceRootMaterializationHint] = [:],
        beforeCommit: (@MainActor () async throws -> Void)? = nil,
        revalidateAuthority: (@MainActor () async throws -> Void)? = nil,
        commitAuthority: (@MainActor (@MainActor () throws -> Void) throws -> Void)? = nil,
        afterCommit: (@MainActor () -> Void)? = nil
    ) async throws -> [AgentSessionWorktreeBinding] {
        let command: AgentSessionRuntimeStore.Command
        do {
            guard let admitted = try runtimeCommand(
                sessionID: sessionID, requirement: creationHandle.map { .creation($0) } ?? .restored
            ) else { throw MCPError.invalidParams("The requested agent session is not currently available.") }
            command = admitted
        } catch {
            throw MCPError.invalidParams("The requested agent session has no available restored or creation writer. \(error.localizedDescription)")
        }
        return try await command.writer.scope.worktrees.transition(
            desiredBindings, command: command, intent: intent,
            startupContext: startupContext, initializationHintsByBindingID: initializationHintsByBindingID,
            beforeCommit: beforeCommit, revalidateAuthority: revalidateAuthority,
            commitAuthority: commitAuthority, afterCommit: afterCommit
        )
    }

    /// Whether replacing `previous` with `desired` changes where the provider or MCP tools execute.
    /// Secondary bindings are execution authority too: changing only a secondary root must not
    /// reroute MCP tools beneath a still-running native provider.
    func worktreeBindingsChangeExecutionRoots(
        from previous: [AgentSessionWorktreeBinding],
        to desired: [AgentSessionWorktreeBinding]
    ) -> Bool {
        AgentSessionWorktreeRuntime.changesExecutionRoots(from: previous, to: desired, fallbackWorkspacePath: workspacePathProvider())
    }

    private static func executionRootMappings(_ bindings: [AgentSessionWorktreeBinding]) -> [String: ExecutionDestinationIdentity] {
        bindings.reduce(into: [:]) { mappings, binding in
            let logical = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.logicalRootPath) ?? binding.logicalRootPath
            mappings[logical] = ExecutionDestinationIdentity(
                repositoryID: binding.repositoryID,
                worktreeID: binding.worktreeID,
                path: AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.worktreeRootPath) ?? binding.worktreeRootPath
            )
        }
    }

    /// Internal (not private) so delegated `worktree_bind apply: next_boundary` can wait for exactly
    /// the boundary this transition admits; it never relaxes the gate.
    func requireIdleWorktreeBindingTransition(
        _ session: TabSession, ownsExecutionLocationGate: Bool = false
    ) throws {
        try AgentSessionWorktreeRuntime.requireIdle(session, ownsExecutionLocationGate: ownsExecutionLocationGate)
    }

    private struct ExecutionDestinationIdentity: Equatable {
        let repositoryID: String?
        let worktreeID: String?
        let path: String?
    }

    private func executionDestinationIdentity(in bindings: [AgentSessionWorktreeBinding]) -> ExecutionDestinationIdentity {
        let binding = Self.primaryExecutionBinding(in: bindings, fallbackWorkspacePath: workspacePathProvider())
        return ExecutionDestinationIdentity(
            repositoryID: binding?.repositoryID,
            worktreeID: binding?.worktreeID,
            path: AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding?.worktreeRootPath)
                ?? AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(workspacePathProvider())
        )
    }

    private func executionLocationContext(
        admission: AgentSessionWorktreeRuntime.Admission? = nil
    ) async throws -> ExecutionLocationContext {
        let primaryRoot: String
        let visibleRoots: [WorkspaceRootRef]
        if let admission {
            try admission.requireCurrent()
            guard let root = admission.resources.declaredRepoPaths.first else {
                throw ExecutionLocationTransitionError.unavailable("Execution location requires an active project workspace.")
            }
            primaryRoot = root
            visibleRoots = try await admission.resources.logicalRoots()
        } else {
            guard let workspace = workspaceManager?.activeWorkspace, !workspace.isSystemWorkspace,
                  let root = workspace.repoPaths.first, let promptManager
            else {
                throw ExecutionLocationTransitionError.unavailable("Execution location requires an active project workspace.")
            }
            primaryRoot = root
            visibleRoots = await promptManager.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace)
        }
        let primaryPath = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath((primaryRoot as NSString).expandingTildeInPath) ?? primaryRoot
        try admission?.requireCurrent()
        guard let logicalRoot = visibleRoots.first(where: {
            (AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath($0.standardizedFullPath) ?? $0.standardizedFullPath) == primaryPath
        }) else {
            throw ExecutionLocationTransitionError.unavailable("Load the primary workspace root before selecting an execution location.")
        }
        guard let resolvedRepo = await VCSService.shared.resolveRepo(from: URL(fileURLWithPath: primaryPath)),
              resolvedRepo.backendKind == .git
        else {
            throw ExecutionLocationTransitionError.unavailable("Existing and new worktrees require a Git-backed primary workspace root.")
        }
        try admission?.requireCurrent()
        return ExecutionLocationContext(logicalRoot: logicalRoot, repo: GitRepoDescriptor(rootURL: resolvedRepo.rootURL))
    }

    private func executionWorktreeVisualIdentity(_ worktree: GitWorktreeDescriptor, session: TabSession) throws -> WorktreeVisualIdentity {
        let label = GitWorktreeDisplayLabelHumanizer.seededVisualIdentityLabel(
            sessionName: resolvedSessionDisplayName(for: session.tabID),
            worktreeName: worktree.name, branch: worktree.branch, isMain: worktree.isMain
        )
        return try GlobalSettingsStore.shared.ensureWorktreeVisualIdentity(
            repositoryID: worktree.repository.repositoryID, worktreeID: worktree.worktreeID, label: label
        )
    }

    private func prepareStartedExecutionLocationBinding(
        _ choice: InitialStartLocation,
        admission: AgentSessionWorktreeRuntime.Admission,
        source: String
    ) async throws -> (bindings: [AgentSessionWorktreeBinding], created: GitWorktreeDescriptor?) {
        func validateOrigin() async throws {
            try admission.requireCurrent()
            try await admission.resources.validatePlacement?()
            try admission.requireCurrent()
        }
        try admission.requireCurrent()
        let session = admission.session
        let sessionID = admission.command.identity.sessionID
        let previousBindings = admission.bindings
        let context = try await executionLocationContext(admission: admission)
        let existingWorktrees = try await VCSService.shared.listGitWorktrees(at: context.repo.rootURL)
        try await validateOrigin()
        var createdWorktree: GitWorktreeDescriptor?
        let worktree: GitWorktreeDescriptor
        switch choice {
        case .local:
            return (previousBindings, nil)
        case .newWorktree:
            let plan = try GitWorktreeDefaultPathPlanner.planAgentStart(repoRoot: context.repo.rootPath, worktrees: existingWorktrees, sessionID: sessionID)
            worktree = try await VCSService.shared.createGitWorktree(
                request: plan.createRequest, at: context.repo.rootURL,
                beforeCommit: { @MainActor in try await validateOrigin() }
            )
            createdWorktree = worktree
        case let .existingWorktree(selection):
            guard let selected = existingWorktrees.first(where: {
                $0.repository.repositoryID == selection.repositoryID && $0.worktreeID == selection.worktreeID
            }), !selected.isPrunable else {
                throw ExecutionLocationTransitionError.unavailable("The selected existing worktree is no longer available.")
            }
            worktree = selected
        }
        do {
            try admission.requireCurrent()
            let identity = try executionWorktreeVisualIdentity(worktree, session: session)
            let previous = previousBindings.first { binding in
                AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.logicalRootPath) == AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(context.logicalRoot.standardizedFullPath)
            }
            let binding = AgentSessionWorktreeBinding(
                id: previous?.id ?? UUID().uuidString,
                worktree: worktree,
                logicalRootPath: context.logicalRoot.standardizedFullPath,
                logicalRootName: context.logicalRoot.name,
                visualLabel: identity.label,
                visualColorHex: identity.colorHex,
                source: source
            )
            var desiredBindings = previousBindings.filter {
                AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath($0.logicalRootPath) != AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.logicalRootPath)
            }
            desiredBindings.append(binding)
            try admission.requireCurrent()
            return (desiredBindings, createdWorktree)
        } catch {
            if let createdWorktree {
                throw ExecutionLocationTransitionError.retainedWorktree(
                    path: createdWorktree.path,
                    underlying: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                )
            }
            throw error
        }
    }

    func updateWorktreeBindingSummariesInIndex(for session: TabSession) {
        guard let sessionID = session.activeAgentSessionID,
              var entry = ownerValidatedSessionIndex[sessionID]
        else {
            return
        }
        entry.worktreeBindingSummaries = session.worktreeBindings.worktreeBindingSummaries
        applyLocalSessionIndexUpsert(entry)
    }

    func updateWorktreeMergeSummariesInIndex(for session: TabSession) {
        guard let sessionID = session.activeAgentSessionID,
              var entry = ownerValidatedSessionIndex[sessionID]
        else {
            return
        }
        entry.activeWorktreeMergeSummaries = session.worktreeMergeOperations.activeWorktreeMergeSummaries
        applyLocalSessionIndexUpsert(entry)
    }

    private func repairSpawnParentSessionIndex(
        for session: TabSession,
        sessionID: UUID,
        parentSessionID: UUID
    ) {
        if let existingEntry = ownerValidatedSessionIndex[sessionID] {
            let repairedEntry = AgentSessionIndexEntry(
                id: existingEntry.id,
                tabID: session.tabID,
                name: existingEntry.name,
                lastUserMessageAt: existingEntry.lastUserMessageAt,
                savedAt: existingEntry.savedAt,
                lastRunStateRaw: existingEntry.lastRunStateRaw,
                itemCount: existingEntry.itemCount,
                agentKindRaw: existingEntry.agentKindRaw,
                agentModelRaw: existingEntry.agentModelRaw,
                agentReasoningEffortRaw: existingEntry.agentReasoningEffortRaw,
                acpModelParameterSelections: existingEntry.acpModelParameterSelections,
                autoEditEnabled: existingEntry.autoEditEnabled,
                autoWakeOnOversightUpdates: existingEntry.autoWakeOnOversightUpdates,
                agentSessionLinkAutoWakeTargetSessionIDs: existingEntry.agentSessionLinkAutoWakeTargetSessionIDs,
                routineWakeIntervalEnabled: existingEntry.routineWakeIntervalEnabled,
                routineWakeIntervalSeconds: existingEntry.routineWakeIntervalSeconds,
                periodicIdleWakeEnabled: existingEntry.periodicIdleWakeEnabled,
                periodicIdleWakeIntervalSeconds: existingEntry.periodicIdleWakeIntervalSeconds,
                parentSessionID: parentSessionID,
                createdByOverseerSessionID: existingEntry.createdByOverseerSessionID,
                organizationalParentID: existingEntry.organizationalParentID,
                delegationScopeID: existingEntry.delegationScopeID,
                hasUnknownConversationContent: existingEntry.hasUnknownConversationContent,
                isMCPOriginated: existingEntry.isMCPOriginated || session.isMCPOriginated,
                worktreeBindingSummaries: existingEntry.worktreeBindingSummaries,
                activeWorktreeMergeSummaries: existingEntry.activeWorktreeMergeSummaries,
                originWorkflowID: existingEntry.originWorkflowID,
                originWorkflowDisplayName: existingEntry.originWorkflowDisplayName,
                lastRunStartedAt: existingEntry.lastRunStartedAt
            )
            guard repairedEntry != existingEntry else { return }
            applyLocalSessionIndexUpsert(repairedEntry)
            return
        }
        upsertSessionIndex(
            sessionID: sessionID,
            tabID: session.tabID,
            name: resolvedSessionDisplayName(for: session.tabID),
            lastUserMessageAt: session.lastUserMessageAt,
            savedAt: session.lastActivityAt,
            lastRunStateRaw: session.runState.rawValue,
            itemCount: max(session.transcriptCanonicalVisibleRowCount, session.items.count),
            agentKindRaw: session.selectedAgent.rawValue,
            agentModelRaw: session.selectedModelRaw,
            agentReasoningEffortRaw: session.persistedReasoningEffortRaw,
            autoEditEnabled: session.autoEditEnabled,
            autoWakeOnOversightUpdates: session.oversight.autoWakeOnUpdates,
            agentSessionLinkAutoWakeTargetSessionIDs: session.oversight.autoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: session.oversight.routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: session.oversight.routineWakeIntervalSeconds,
            periodicIdleWakeEnabled: session.oversight.periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: session.oversight.periodicIdleWakeIntervalSeconds,
            parentSessionID: parentSessionID,
            isMCPOriginated: session.isMCPOriginated
        )
    }

    enum MCPSessionTargetPurpose {
        case controlActivation
        case remoteCommand
    }

    func mcpResolveOrCreateSessionTarget(
        tabID: UUID?,
        sessionID: UUID?,
        createIfNeeded: Bool,
        sessionName: String?,
        parentSessionID: UUID? = nil,
        inheritWorktreeBindings: Bool = false,
        expectedWorkspaceID: UUID? = nil,
        creationKind: MCPSessionCreationKind = .mcpControlled,
        purpose: MCPSessionTargetPurpose = .controlActivation
    ) async throws -> MCPSessionTarget {
        if isAwaitingWorkspaceAdoption, await !awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: expectedWorkspaceID) {
            try Task.checkCancellation()
            throw workspaceAdoptionMCPError(expectedWorkspaceID: expectedWorkspaceID)
        }
        let activation = sessionIndexStore.latestSessionIndexOwner
        let host = runtimeHost
        let selector = try normalizeMCPSessionSelector(
            tabID: tabID,
            sessionID: sessionID,
            createIfNeeded: createIfNeeded,
            expectedWorkspaceID: expectedWorkspaceID
        )
        if creationKind.retainsPublishedSession {
            guard parentSessionID == nil, !inheritWorktreeBindings, case .fresh = selector else {
                throw MCPError.invalidParams("An oversight lane must be a new top-level session.")
            }
        }
        let discardAuthorityID = UUID()
        var reservedSessionID: UUID?
        var publishedLaneTarget: MCPSessionTarget?
        do {
            if let intendedSessionID = selector.intendedSessionID {
                guard let reservationWorkspaceID = expectedWorkspaceID ?? workspaceManager?.activeWorkspaceID else {
                    throw MCPError.internalError("Workspace unavailable during Agent session reservation.")
                }
                try await establishMCPSessionTargetDiscardAuthority(
                    discardAuthorityID,
                    sessionID: intendedSessionID,
                    workspaceID: reservationWorkspaceID
                )
                reservedSessionID = intendedSessionID
                // A published replica is not another payload owner. Preserve the provisional
                // reservation refusal above, then reject before local hydration can create a copy.
                try requireLocalMCPRuntimeWriter(sessionID: intendedSessionID, expectedWorkspaceID: reservationWorkspaceID)
            }
            triggerPendingMCPSessionTargetDiscardRetries()
            guard sessionIndexStore.latestSessionIndexOwner == activation, runtimeHost === host else {
                throw workspaceAdoptionMCPError(expectedWorkspaceID: expectedWorkspaceID)
            }
            try revalidateNormalizedMCPSessionSelector(
                selector,
                expectedWorkspaceID: expectedWorkspaceID
            )
            let target = try await mcpResolveOrCreateSessionTargetWithoutDiscardFence(
                selector: selector,
                discardAuthorityID: discardAuthorityID,
                createIfNeeded: createIfNeeded,
                sessionName: sessionName,
                parentSessionID: parentSessionID,
                inheritWorktreeBindings: inheritWorktreeBindings,
                expectedWorkspaceID: expectedWorkspaceID,
                creationKind: creationKind,
                purpose: purpose
            )
            if creationKind.retainsPublishedSession {
                publishedLaneTarget = target
            }
            guard let resolvedSessionID = target.sessionID else { return target }
            guard target.recoveryClaim != nil else {
                if reservedSessionID != nil {
                    try requireSettledClaimlessMCPSessionTarget(
                        target,
                        discardAuthorityID: discardAuthorityID
                    )
                    releaseMCPSessionTargetDiscardAuthority(
                        discardAuthorityID,
                        sessionID: resolvedSessionID
                    )
                    reservedSessionID = nil
                }
                return target
            }
            guard mcpSessionTargetDiscardAuthorityBySessionID[resolvedSessionID]?.authorityID == discardAuthorityID else {
                throw MCPError.invalidParams(
                    "The Agent session target was superseded before provider dispatch."
                )
            }
            let provisionalTarget = target.withDiscardAuthorityID(discardAuthorityID)
            registerOutstandingProvisionalMCPSessionTarget(provisionalTarget)
            guard outstandingProvisionalMCPSessionTargetMatches(provisionalTarget) else {
                throw MCPError.invalidParams(
                    "The Agent session recovery claim changed before provider dispatch."
                )
            }
            return provisionalTarget
        } catch {
            let propagatedError: Error
            if creationKind.retainsPublishedSession,
               let publishedLaneTarget,
               let sessionID = publishedLaneTarget.sessionID
               ?? publishedLaneTarget.recoveryClaim?.identity.sessionID
            {
                mcpAcceptSessionTarget(publishedLaneTarget)
                propagatedError = AgentSessionLanePublishedFailure(
                    sessionID: sessionID, tabID: publishedLaneTarget.tabID
                )
            } else {
                propagatedError = error
            }
            if let reservedSessionID {
                let recoveryRetainsAuthority = mcpRuntime.outstandingProvisionalTargets.values.contains { target in
                    target.sessionID == reservedSessionID
                        && target.discardAuthorityID == discardAuthorityID
                        && target.recoveryClaim?.state != .accepted
                        && target.recoveryClaim?.state != .complete
                }
                if !recoveryRetainsAuthority {
                    releaseMCPSessionTargetDiscardAuthority(
                        discardAuthorityID,
                        sessionID: reservedSessionID
                    )
                }
            }
            throw propagatedError
        }
    }

    private func normalizeMCPSessionSelector(
        tabID: UUID?,
        sessionID: UUID?,
        createIfNeeded: Bool,
        expectedWorkspaceID: UUID?
    ) throws -> NormalizedMCPSessionSelector {
        if let expectedWorkspaceID,
           workspaceManager?.activeWorkspaceID != expectedWorkspaceID
        {
            throw MCPError.invalidParams(
                "The active workspace changed before the Agent session target was resolved."
            )
        }
        if let tabID {
            guard let workspaceManager,
                  let workspaceID = expectedWorkspaceID ?? workspaceManager.activeWorkspaceID,
                  let tab = workspaceManager.workspaces.first(where: { $0.id == workspaceID })?
                  .composeTabs.first(where: { $0.id == tabID })
            else {
                throw MCPError.invalidParams("Tab '\(tabID.uuidString)' was not found in the expected workspace.")
            }
            let liveSessionID = sessions[tabID]?.activeAgentSessionID
            if let liveSessionID,
               let durableSessionID = tab.activeAgentSessionID,
               liveSessionID != durableSessionID
            {
                throw ambiguousAgentSessionError()
            }
            let boundSessionID = tab.activeAgentSessionID ?? liveSessionID
            if let sessionID {
                guard boundSessionID == sessionID else {
                    throw MCPError.invalidParams(
                        "The supplied tab and Agent session do not identify the same durable target."
                    )
                }
                return .exact(tabID: tabID, sessionID: sessionID)
            }
            if let boundSessionID {
                return .tab(tabID: tabID, sessionID: boundSessionID, creation: nil)
            }
            let creation = createIfNeeded ? AgentSessionCreationClaim(workspaceID: workspaceID) : nil
            return .tab(tabID: tabID, sessionID: creation?.sessionID, creation: creation)
        }
        if let sessionID {
            return .session(sessionID)
        }
        guard createIfNeeded else {
            throw MCPError.invalidParams("No target agent session was specified.")
        }
        guard let workspaceID = expectedWorkspaceID ?? workspaceManager?.activeWorkspaceID else {
            throw MCPError.invalidParams("Workspace unavailable during Agent session creation.")
        }
        return .fresh(AgentSessionCreationClaim(workspaceID: workspaceID))
    }

    private func revalidateNormalizedMCPSessionSelector(
        _ selector: NormalizedMCPSessionSelector,
        expectedWorkspaceID: UUID?
    ) throws {
        if let expectedWorkspaceID,
           workspaceManager?.activeWorkspaceID != expectedWorkspaceID
        {
            throw MCPError.invalidParams(
                "The active workspace changed after the Agent session selector was frozen."
            )
        }
        switch selector {
        case let .exact(tabID, sessionID), let .tab(tabID, sessionID?, nil):
            try requireFrozenMCPSessionBinding(
                tabID: tabID,
                sessionID: sessionID,
                expectedWorkspaceID: expectedWorkspaceID,
                requiresHydratedRuntime: false
            )
        case let .tab(tabID, _, .some(_)):
            guard let workspaceManager,
                  let workspaceID = expectedWorkspaceID ?? workspaceManager.activeWorkspaceID,
                  workspaceManager.workspaces.first(where: { $0.id == workspaceID })?
                  .composeTabs.first(where: { $0.id == tabID })?.activeAgentSessionID == nil,
                  sessions[tabID]?.activeAgentSessionID == nil
            else {
                throw MCPError.invalidParams(
                    "The target tab changed after the Agent session selector was frozen."
                )
            }
        case .session, .fresh, .tab:
            break
        }
    }

    private func requireFrozenMCPSessionBinding(
        tabID: UUID,
        sessionID: UUID,
        expectedWorkspaceID: UUID?,
        requiresHydratedRuntime: Bool
    ) throws {
        guard let workspaceManager,
              let workspaceID = workspaceManager.agentSessionLifecycleWorkspaceID(tabID: tabID, sessionID: sessionID),
              expectedWorkspaceID.map({ $0 == workspaceID }) ?? true
        else {
            throw MCPError.invalidParams(
                "The requested tab and Agent session binding changed after its selector was frozen."
            )
        }
        switch persistentBindingResolution(for: sessionID, includeIndexFallback: false) {
        case let .unique(authoritativeTabID) where authoritativeTabID == tabID:
            break
        case .ambiguous:
            throw ambiguousAgentSessionError()
        case .unique, .notFound:
            throw MCPError.invalidParams(
                "The requested tab and Agent session binding changed after its selector was frozen."
            )
        }
        if let liveSession = sessions[tabID] {
            guard liveSession.activeAgentSessionID == sessionID else {
                throw MCPError.invalidParams(
                    "The requested tab and Agent session runtime changed after its selector was frozen."
                )
            }
        } else if requiresHydratedRuntime {
            throw MCPError.invalidParams(
                "The requested Agent session runtime disappeared while its target was prepared."
            )
        }
    }

    private func mcpResolveOrCreateSessionTargetWithoutDiscardFence(
        selector: NormalizedMCPSessionSelector,
        discardAuthorityID: UUID,
        createIfNeeded: Bool,
        sessionName: String?,
        parentSessionID: UUID?,
        inheritWorktreeBindings: Bool,
        expectedWorkspaceID: UUID?,
        creationKind: MCPSessionCreationKind,
        purpose: MCPSessionTargetPurpose
    ) async throws -> MCPSessionTarget {
        guard !isAwaitingWorkspaceAdoption else {
            throw workspaceAdoptionMCPError(expectedWorkspaceID: expectedWorkspaceID)
        }
        if let expectedWorkspaceID,
           workspaceManager?.activeWorkspaceID != expectedWorkspaceID
        {
            throw MCPError.invalidParams(
                "The active workspace changed before the Agent session target was resolved."
            )
        }
        switch selector {
        case let .exact(tabID, sessionID):
            return try await mcpExistingSessionTarget(
                tabID: tabID,
                sessionID: sessionID,
                parentSessionID: parentSessionID,
                inheritWorktreeBindings: inheritWorktreeBindings,
                expectedWorkspaceID: expectedWorkspaceID,
                discardAuthorityID: discardAuthorityID,
                purpose: purpose
            )

        case let .session(sessionID):
            let discardRestoreIndexEntry = ownerValidatedSessionIndex[sessionID]
            let indexedParentSessionID = ownerValidatedSessionIndex[sessionID]?.parentSessionID
            let existingTabID: UUID? = switch persistentBindingResolution(
                for: sessionID,
                includeIndexFallback: false
            ) {
            case let .unique(tabID): tabID
            case .notFound: nil
            case .ambiguous: throw ambiguousAgentSessionError()
            }
            if let existingTabID {
                return try await mcpExistingSessionTarget(
                    tabID: existingTabID,
                    sessionID: sessionID,
                    parentSessionID: indexedParentSessionID ?? parentSessionID,
                    inheritWorktreeBindings: inheritWorktreeBindings,
                    expectedWorkspaceID: expectedWorkspaceID,
                    discardAuthorityID: discardAuthorityID,
                    purpose: purpose
                )
            }
            guard createIfNeeded else {
                throw MCPError.invalidParams("The requested agent session is not currently available.")
            }
            let effectiveParentSessionID = indexedParentSessionID ?? parentSessionID
            let parentWasLocallyRepresentedAtAdmissionStart = effectiveParentSessionID.map {
                sessionTreeNodes()[$0] != nil
            } ?? false
            let creation = try await mcpCreateBackgroundSessionTab(
                name: sessionName,
                sessionID: sessionID,
                parentSessionID: effectiveParentSessionID,
                expectedWorkspaceID: expectedWorkspaceID
            )
            let createdTabID = creation.tabID
            defer { provisionalParentSessionIDBySessionID.removeValue(forKey: sessionID) }
            // Durable publication transfers cleanup ownership to the claim before any later work can suspend or fail.
            var provisionalTarget = MCPSessionTarget(
                tabID: createdTabID,
                sessionID: sessionID,
                origin: .createdForSessionResume,
                recoveryClaim: creation.recoveryClaim,
                discardAuthorityID: discardAuthorityID,
                discardRestoreIndexEntry: discardRestoreIndexEntry
            )
            registerOutstandingProvisionalMCPSessionTarget(provisionalTarget)
            do {
                #if DEBUG
                    await test_afterDurableChildTabCreation?()
                #endif
                let hydrated = await ensureSessionReady(tabID: createdTabID)
                await loadSessionFromDisk(for: hydrated)
                guard sessions[createdTabID] === hydrated, hydrated.activeAgentSessionID == sessionID else {
                    throw MCPError.invalidParams("The resumed Agent session changed during restoration.")
                }
                if let message = hydrated.operationAdmissionFailureMessage {
                    throw MCPError.invalidParams(message)
                }
                provisionalTarget = MCPSessionTarget(
                    tabID: hydrated.tabID,
                    sessionID: sessionID,
                    origin: .createdForSessionResume,
                    lifecycleIdentity: agentSessionLifecycleIdentity(
                        tabID: hydrated.tabID,
                        expectedSessionID: sessionID
                    ),
                    recoveryClaim: creation.recoveryClaim,
                    discardAuthorityID: discardAuthorityID,
                    discardRestoreIndexEntry: discardRestoreIndexEntry
                )
                registerOutstandingProvisionalMCPSessionTarget(provisionalTarget)
                try Task.checkCancellation()
                try requireSpawnAdmissionStillCurrent(
                    childTabID: createdTabID,
                    parentSessionID: effectiveParentSessionID,
                    parentWasLocallyRepresentedAtAdmissionStart: parentWasLocallyRepresentedAtAdmissionStart
                )
                try requireCurrentAgentSessionLifecycleAdmission(provisionalTarget)
                if purpose == .controlActivation {
                    applySpawnParentSessionID(
                        effectiveParentSessionID,
                        to: hydrated,
                        inheritWorktreeBindings: inheritWorktreeBindings
                    )
                }
                return provisionalTarget
            } catch {
                _ = await mcpDiscardSessionTarget(provisionalTarget)
                throw error
            }

        case let .tab(tabID, resolvedSessionID, creation):
            let createsBinding = creation != nil
            guard let workspaceManager,
                  let expectedWorkspaceID = expectedWorkspaceID ?? workspaceManager.activeWorkspaceID,
                  workspaceManager.workspaces.first(where: {
                      $0.id == expectedWorkspaceID
                  })?.composeTabs.contains(where: { $0.id == tabID }) == true
            else {
                throw MCPError.invalidParams("Tab '\(tabID.uuidString)' was not found in the expected workspace.")
            }
            if let resolvedSessionID, !createsBinding {
                return try await mcpExistingSessionTarget(
                    tabID: tabID,
                    sessionID: resolvedSessionID,
                    parentSessionID: parentSessionID,
                    inheritWorktreeBindings: inheritWorktreeBindings,
                    expectedWorkspaceID: expectedWorkspaceID,
                    discardAuthorityID: discardAuthorityID,
                    purpose: purpose
                )
            }
            guard createsBinding, createIfNeeded, let intendedSessionID = resolvedSessionID else {
                let hydrated = await ensureSessionReady(tabID: tabID)
                #if DEBUG
                    await test_afterExplicitTabSessionReady?()
                #endif
                guard workspaceManager.activeAgentSessionID(
                    forTabID: tabID,
                    inWorkspaceID: expectedWorkspaceID
                ) == nil,
                    hydrated.activeAgentSessionID == nil
                else {
                    throw MCPError.invalidParams(
                        "The target tab acquired an Agent session while its selector was being resolved."
                    )
                }
                return .init(tabID: tabID, sessionID: nil, origin: .existingTab)
            }
            let identity = AgentProvisionalAdmissionIdentity(
                recoveryID: UUID(),
                workspaceID: expectedWorkspaceID,
                tabID: tabID,
                sessionID: intendedSessionID,
                replacementTabID: UUID()
            )
            let claim = AgentProvisionalAdmissionClaim(identity: identity)
            var provisionalTarget = MCPSessionTarget(
                tabID: tabID,
                sessionID: intendedSessionID,
                origin: .existingTab,
                recoveryClaim: claim,
                discardAuthorityID: discardAuthorityID,
                creationHandle: creation?.creationHandle
            )
            bindingOnlyMCPSessionTargetRecoveryIDs.insert(identity.recoveryID)
            registerOutstandingProvisionalMCPSessionTarget(provisionalTarget)
            do {
                let hydrated = await ensureSessionReady(tabID: tabID)
                #if DEBUG
                    await test_afterExplicitTabSessionReady?()
                #endif
                try Task.checkCancellation()
                let boundSessionID = try await durablyEnsureSessionBoundToTab(
                    hydrated,
                    intendedSessionID: intendedSessionID,
                    expectedWorkspaceID: expectedWorkspaceID,
                    freshCreation: creation
                )
                guard boundSessionID == intendedSessionID, sessions[tabID] === hydrated,
                      hydrated.activeAgentSessionID == intendedSessionID,
                      creation?.creationHandle.map({ hydrated.creationHandleIsCurrent($0) }) == true
                else {
                    throw MCPError.invalidParams("The target tab could not be bound to the intended Agent session.")
                }
                provisionalTarget = MCPSessionTarget(
                    tabID: tabID,
                    sessionID: intendedSessionID,
                    origin: .existingTab,
                    lifecycleIdentity: agentSessionLifecycleIdentity(
                        tabID: tabID,
                        expectedSessionID: intendedSessionID
                    ),
                    recoveryClaim: claim,
                    discardAuthorityID: discardAuthorityID,
                    creationHandle: creation?.creationHandle
                )
                registerOutstandingProvisionalMCPSessionTarget(provisionalTarget)
                #if DEBUG
                    await test_afterDurableExplicitTabSessionBinding?()
                #endif
                try Task.checkCancellation()
                try requireCurrentAgentSessionLifecycleAdmission(provisionalTarget)
                if parentSessionID != nil {
                    applySpawnParentSessionID(
                        parentSessionID,
                        to: hydrated,
                        inheritWorktreeBindings: inheritWorktreeBindings,
                        creationHandle: provisionalTarget.creationHandle
                    )
                }
                return provisionalTarget
            } catch {
                failSessionCreation(provisionalTarget.creationHandle ?? creation?.creationHandle, message: "Session creation did not finish: \(error.localizedDescription)")
                _ = await mcpDiscardSessionTarget(provisionalTarget)
                throw error
            }

        case let .fresh(freshCreation):
            let intendedSessionID = freshCreation.sessionID
            guard createIfNeeded else {
                throw MCPError.invalidParams("No target agent session was specified.")
            }
            let parentWasLocallyRepresentedAtAdmissionStart = parentSessionID.map {
                sessionTreeNodes()[$0] != nil
            } ?? false
            let creation = try await mcpCreateBackgroundSessionTab(
                name: sessionName,
                sessionID: intendedSessionID,
                parentSessionID: parentSessionID,
                expectedWorkspaceID: expectedWorkspaceID,
                freshCreation: freshCreation,
                creationKind: creationKind
            )
            let createdTabID = creation.tabID
            defer { provisionalParentSessionIDBySessionID.removeValue(forKey: intendedSessionID) }
            // Capture the published writer now, before a cancellable hydration wait. Recovery
            // must remove this incarnation and its artifacts, never a replacement binding.
            let publishedFreshSession = creation.freshSession
            let publishedLifecycleIdentity: AgentSessionLifecycleAuthority.Identity? = publishedFreshSession.flatMap { handle in
                guard freshSessionCreationIsCurrent(handle) else { return nil }
                return agentSessionLifecycleIdentity(tabID: createdTabID, expectedSessionID: intendedSessionID)
            }
            var provisionalTarget = MCPSessionTarget(
                tabID: createdTabID,
                sessionID: intendedSessionID,
                origin: .createdNewTab,
                lifecycleIdentity: publishedLifecycleIdentity,
                recoveryClaim: creation.recoveryClaim,
                discardAuthorityID: discardAuthorityID,
                creationHandle: publishedFreshSession
            )
            registerOutstandingProvisionalMCPSessionTarget(provisionalTarget)
            do {
                #if DEBUG
                    await test_afterDurableChildTabCreation?()
                #endif
                try Task.checkCancellation()
                guard let publishedFreshSession, freshSessionCreationIsCurrent(publishedFreshSession) else {
                    throw MCPError.invalidParams("The fresh Agent session binding changed during creation.")
                }
                let hydrated = await ensureSessionReady(tabID: createdTabID)
                try Task.checkCancellation()
                guard hydrated === publishedFreshSession.session,
                      freshSessionCreationIsCurrent(publishedFreshSession)
                else { throw MCPError.invalidParams("The fresh Agent session binding changed during hydration.") }
                if case let .oversightLane(creatorSessionID) = creationKind {
                    // Set provenance before configuration can dirty or save this fresh session.
                    hydrated.createdByOverseerSessionID = creatorSessionID
                }
                provisionalTarget = MCPSessionTarget(
                    tabID: hydrated.tabID,
                    sessionID: intendedSessionID,
                    origin: .createdNewTab,
                    lifecycleIdentity: agentSessionLifecycleIdentity(
                        tabID: hydrated.tabID,
                        expectedSessionID: intendedSessionID
                    ),
                    recoveryClaim: creation.recoveryClaim,
                    discardAuthorityID: discardAuthorityID,
                    creationHandle: creation.freshSession
                )
                registerOutstandingProvisionalMCPSessionTarget(provisionalTarget)
                try Task.checkCancellation()
                try requireSpawnAdmissionStillCurrent(
                    childTabID: createdTabID,
                    parentSessionID: parentSessionID,
                    parentWasLocallyRepresentedAtAdmissionStart: parentWasLocallyRepresentedAtAdmissionStart
                )
                guard hydrated.activeAgentSessionID == intendedSessionID else {
                    throw MCPError.invalidParams("The new tab could not be bound to an agent session.")
                }
                try requireCurrentAgentSessionLifecycleAdmission(provisionalTarget)
                applySpawnParentSessionID(
                    parentSessionID,
                    to: hydrated,
                    inheritWorktreeBindings: inheritWorktreeBindings,
                    creationHandle: provisionalTarget.creationHandle
                )
                return provisionalTarget
            } catch {
                failSessionCreation(provisionalTarget.creationHandle, message: "Session creation did not finish: \(error.localizedDescription)")
                if creationKind.retainsPublishedSession {
                    // A published lane remains an ordinary session even when hydration loses its
                    // exact binding; never route it through MCP's destructive discard recovery.
                    mcpAcceptSessionTarget(provisionalTarget)
                    throw AgentSessionLanePublishedFailure(
                        sessionID: intendedSessionID, tabID: createdTabID
                    )
                } else {
                    _ = await mcpDiscardSessionTarget(provisionalTarget)
                }
                throw error
            }
        }
    }

    private func mcpExistingSessionTarget(
        tabID: UUID,
        sessionID: UUID,
        parentSessionID: UUID?,
        inheritWorktreeBindings: Bool,
        expectedWorkspaceID: UUID?,
        discardAuthorityID: UUID,
        purpose: MCPSessionTargetPurpose
    ) async throws -> MCPSessionTarget {
        try requireFrozenMCPSessionBinding(
            tabID: tabID,
            sessionID: sessionID,
            expectedWorkspaceID: expectedWorkspaceID,
            requiresHydratedRuntime: false
        )
        let admittedWindow = WindowStatesManager.shared.window(withID: windowID)
        // Remote commands use the existing session writer. Only an ownership transfer needs the link fence.
        let residentActivationTarget: MCPResidentTarget? = if purpose == .controlActivation {
            try await mcpPreflightResidentActivation(sessionID: sessionID, admittedWindow: admittedWindow)
        } else {
            nil
        }
        try requireLocalMCPRuntimeWriter(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID)
        let hydrated = await ensureSessionReady(tabID: tabID)
        #if DEBUG
            await test_afterExplicitTabSessionReady?()
        #endif
        try Task.checkCancellation()
        try requireLocalMCPRuntimeWriter(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID)
        try requireFrozenMCPSessionBinding(
            tabID: tabID,
            sessionID: sessionID,
            expectedWorkspaceID: expectedWorkspaceID,
            requiresHydratedRuntime: true
        )
        guard sessions[tabID] === hydrated,
              hydrated.activeAgentSessionID == sessionID
        else {
            throw MCPError.invalidParams(
                "The requested Agent session runtime changed while its target was prepared."
            )
        }
        if purpose == .controlActivation {
            let hydratedActivationTarget: MCPResidentTarget? = if let residentActivationTarget {
                residentActivationTarget
            } else {
                try await mcpPreflightResidentActivation(sessionID: sessionID, admittedWindow: admittedWindow)
            }
            try mcpRequireActivationOwnerFence(hydratedActivationTarget, session: hydrated)
        }
        let resolvedSessionID = sessionID
        let target = MCPSessionTarget(
            tabID: hydrated.tabID,
            sessionID: resolvedSessionID,
            origin: .existingSession,
            lifecycleIdentity: agentSessionLifecycleIdentity(
                tabID: hydrated.tabID,
                expectedSessionID: resolvedSessionID
            )
        )
        guard mcpSessionTargetDiscardAuthorityBySessionID[sessionID]?.authorityID == discardAuthorityID else {
            throw MCPError.invalidParams("The Agent session target authority changed during resolution.")
        }
        guard let lifecycleIdentity = target.lifecycleIdentity else {
            throw MCPError.invalidParams(
                "The Agent session did not retain a durable lifecycle identity."
            )
        }
        _ = try requireCurrentAgentSessionLifecycleTarget(
            .init(tabID: target.tabID, identity: lifecycleIdentity),
            intent: .providerStart
        )
        if purpose == .controlActivation {
            let indexedParentSessionID = ownerValidatedSessionIndex[resolvedSessionID]?.parentSessionID
            applySpawnParentSessionID(
                hydrated.parentSessionID ?? indexedParentSessionID ?? parentSessionID,
                to: hydrated,
                inheritWorktreeBindings: inheritWorktreeBindings
            )
        }
        return target
    }

    private func requireSpawnAdmissionStillCurrent(
        childTabID: UUID,
        parentSessionID: UUID?,
        parentWasLocallyRepresentedAtAdmissionStart: Bool
    ) throws {
        guard workspaceManager?.composeTab(with: childTabID) != nil else {
            throw MCPError.invalidParams("The new child Agent session was removed before admission completed.")
        }
        if parentWasLocallyRepresentedAtAdmissionStart,
           let parentSessionID,
           sessionTreeNodes()[parentSessionID] == nil
        {
            throw MCPError.invalidParams("The parent Agent session was removed before child admission completed.")
        }
    }

    private struct BackgroundSessionTabCreation {
        let tabID: UUID
        let recoveryClaim: AgentProvisionalAdmissionClaim
        let freshSession: FreshSessionCreation?
    }

    private func mcpCreateBackgroundSessionTab(
        name: String?,
        sessionID: UUID,
        parentSessionID: UUID?,
        expectedWorkspaceID: UUID?,
        freshCreation: AgentSessionCreationClaim? = nil,
        creationKind: MCPSessionCreationKind = .mcpControlled
    ) async throws -> BackgroundSessionTabCreation {
        guard promptManager != nil else {
            throw MCPError.internalError("Prompt manager unavailable.")
        }
        if let parentSessionID, parentSessionID != sessionID {
            provisionalParentSessionIDBySessionID[sessionID] = parentSessionID
        }
        do {
            return try await createBackgroundSessionTab(
                name: name,
                sessionID: sessionID,
                expectedWorkspaceID: expectedWorkspaceID,
                freshCreation: freshCreation,
                creationKind: creationKind
            )
        } catch {
            provisionalParentSessionIDBySessionID.removeValue(forKey: sessionID)
            throw error
        }
    }

    private func createBackgroundSessionTab(
        name: String?,
        sessionID: UUID,
        expectedWorkspaceID: UUID?,
        freshCreation: AgentSessionCreationClaim? = nil,
        creationKind: MCPSessionCreationKind = .mcpControlled
    ) async throws -> BackgroundSessionTabCreation {
        guard let promptManager else {
            throw MCPError.internalError("Prompt manager unavailable.")
        }
        guard let expectedWorkspaceID = expectedWorkspaceID ?? workspaceManager?.activeWorkspaceID else {
            throw MCPError.internalError("Workspace unavailable during Agent session admission.")
        }
        let tentativeIdentity: AgentSessionLifecycleAuthority.Identity? = nil
        sessionLifecycleAuthority.record(.init(
            caller: .agentRunStart,
            intent: .createOrContinue,
            phase: .beforeBinding,
            decision: .unchanged,
            identity: tentativeIdentity,
            previousSessionID: nil,
            currentSessionID: sessionID,
            isPinned: false,
            isLive: false,
            isActive: false,
            isProtected: false,
            workspaceSaveResult: "pending",
            reason: "admission_requested"
        ))

        var capturedFreshSession: FreshSessionCreation?
        defer {
            // Tab admission can roll its projection back before it returns or throws. Retire
            // only the matching unpublished runtime; a successor or retained recovery tab owns
            // its own lifecycle and must survive this failed creation attempt.
            if let creation = capturedFreshSession,
               sessions[creation.session.tabID] === creation.session,
               creation.session.creationHandleIsCurrent(creation),
               let workspace = workspaceManager?.workspace(withID: creation.workspaceID),
               !workspace.composeTabs.contains(where: { $0.id == creation.session.tabID }),
               !workspace.stashedTabs.contains(where: { $0.tab.id == creation.session.tabID })
            {
                cancelPersistedLoad(for: creation.session)
                creation.session.saveDebounceTask?.cancel()
                creation.session.saveDebounceTask = nil
                creation.session.cancelEphemeralRuntimeState()
                sessions.removeValue(forKey: creation.session.tabID)
                transcriptRestoration.removeTab(creation.session.tabID)
                removePendingUIRefresh(for: creation.session.tabID)
            }
        }
        let admissionResult = try await promptManager.createDurableBackgroundAgentSessionTab(
            name: name,
            sessionID: sessionID,
            expectedWorkspaceID: expectedWorkspaceID,
            lifecycleAuthority: sessionLifecycleAuthority,
            onCreated: { [self] tab in
                if let freshCreation {
                    capturedFreshSession = captureFreshSessionCreation(tab: tab, claim: freshCreation)
                    return capturedFreshSession != nil
                }
                return true
            }
        )
        switch admissionResult {
        case let .created(createdTab, receipt, recoveryClaim):
            let identity = receipt.outcome.workspaceID.map {
                AgentSessionLifecycleAuthority.Identity(
                    workspaceID: $0,
                    tabID: createdTab.id,
                    sessionID: sessionID,
                    persistentBindingGeneration: nil,
                    bindingTransitionGeneration: 0
                )
            }
            sessionLifecycleAuthority.record(.init(
                caller: .agentRunStart,
                intent: .createOrContinue,
                phase: .bindingPersisted,
                decision: .admitted,
                identity: identity,
                previousSessionID: nil,
                currentSessionID: sessionID,
                isPinned: createdTab.isPinned,
                isLive: false,
                isActive: false,
                isProtected: true,
                workspaceSaveResult: receipt.outcome.diagnosticCategory,
                reason: "binding_persisted_before_provider"
            ))
            return BackgroundSessionTabCreation(
                tabID: createdTab.id,
                recoveryClaim: recoveryClaim,
                freshSession: capturedFreshSession
            )
        case let .rejected(receipt, reason), let .recoveryRequired(_, receipt, reason, _):
            let retainedAdmission: AgentSessionLaneAdmissionFailure.RetainedAdmission?
            if case let .recoveryRequired(identity, _, _, recovery) = admissionResult {
                let recoveryValue: AgentSessionLaneAdmissionFailure.RetainedAdmission.Recovery = switch recovery {
                case .recovered: .recovered
                case .alreadyRecovered: .alreadyRecovered
                case .localOnly: .localOnly
                case .ownershipChanged: .ownershipChanged
                case .retryablePartial: .retryablePartial
                case let .failed(category): .failed(category.rawValue)
                case let .blockedManual(category): .blockedManual(category.rawValue)
                }
                retainedAdmission = .init(identity: identity, recovery: recoveryValue)
            } else {
                retainedAdmission = nil
            }
            let retainedLifecycleIdentity = retainedAdmission.map {
                AgentSessionLifecycleAuthority.Identity(
                    workspaceID: $0.identity.workspaceID,
                    tabID: $0.identity.tabID,
                    sessionID: $0.identity.sessionID,
                    persistentBindingGeneration: nil,
                    bindingTransitionGeneration: 0
                )
            }
            sessionLifecycleAuthority.record(.init(
                caller: .agentRunStart,
                intent: .createOrContinue,
                phase: .beforeProviderStart,
                decision: .rejected,
                identity: retainedLifecycleIdentity ?? tentativeIdentity,
                previousSessionID: nil,
                currentSessionID: sessionID,
                isPinned: false,
                isLive: false,
                isActive: false,
                isProtected: retainedAdmission != nil,
                workspaceSaveResult: receipt.outcome.diagnosticCategory,
                reason: reason.rawValue
            ))
            if creationKind.retainsPublishedSession {
                throw AgentSessionLaneAdmissionFailure(
                    reason: reason.rawValue,
                    saveResult: receipt.outcome.diagnosticCategory,
                    category: receipt.outcome.normalizedFailureCategory?.rawValue ?? "none",
                    domainDiagnostic: receipt.outcome.domainDiagnostic,
                    domainErrorCode: receipt.outcome.domainErrorCode?.rawValue,
                    workingCommitted: receipt.outcome.workingCommitted || receipt.commitEvidence != .none,
                    retainedAdmission: retainedAdmission
                )
            }
            if retainedAdmission != nil, Task.isCancelled {
                throw CancellationError()
            }
            throw MCPError.internalError(
                "The Agent session could not be started because its workspace binding was not durably accepted (reason=\(reason.rawValue), save=\(receipt.outcome.diagnosticCategory), category=\(receipt.outcome.normalizedFailureCategory?.rawValue ?? "none")). No provider was started; inspect manage_workspaces {action:\"list\"}, resolve the reported workspace admission failure, and retry only after it changes."
            )
        }
    }

    func mcpCommitOversightLaneFirstSave(
        session: TabSession,
        sessionID: UUID,
        workspaceID: UUID,
        creationHandle: AgentSessionCreationHandle?
    ) async -> Bool {
        guard let creationHandle, creationHandle.session === session,
              creationHandle.bindingToken.bindingIdentity.sessionID == sessionID,
              creationHandle.workspaceID == workspaceID else { return false }
        return await commitConfiguredSessionCreation(handle: creationHandle)
    }

    private func durablyEnsureSessionBoundToTab(
        _ session: TabSession,
        intendedSessionID: UUID,
        expectedWorkspaceID: UUID,
        freshCreation: AgentSessionCreationClaim? = nil
    ) async throws -> UUID {
        if let existingSessionID = session.activeAgentSessionID {
            guard freshCreation == nil else {
                throw MCPError.invalidParams("The unbound target acquired an Agent session before creation.")
            }
            return existingSessionID
        }
        guard let workspaceManager,
              let owningWorkspaceID = workspaceManager.workspaces.first(where: {
                  $0.composeTabs.contains(where: { $0.id == session.tabID })
              })?.id,
              owningWorkspaceID == expectedWorkspaceID
        else {
            throw MCPError.invalidParams(
                "The target tab is not owned by the expected workspace."
            )
        }

        let timing = workspaceManager.makeAgentAdmissionTiming()
        return try await workspaceManager.withAgentSessionAdmission(
            workspaceID: owningWorkspaceID,
            admissionID: UUID(),
            refreshCanonicalState: true,
            kind: .existingTab,
            classifyError: { $0 is MCPError ? .rejected : .threw },
            timing: timing
        ) {
            let admissionWorkspace = workspaceManager.workspaces.first { $0.id == expectedWorkspaceID }
            let hasUnboundTargetTab: Bool = admissionWorkspace?.composeTabs.contains {
                $0.id == session.tabID && $0.activeAgentSessionID == nil
            } ?? false
            guard workspaceManager.activeWorkspaceID == expectedWorkspaceID,
                  hasUnboundTargetTab,
                  sessions[session.tabID] === session,
                  session.activeAgentSessionID == nil
            else {
                throw MCPError.invalidParams(
                    "The target tab changed before Agent session admission completed."
                )
            }
            guard let freshCreation, freshCreation.sessionID == intendedSessionID,
                  freshCreation.workspaceID == expectedWorkspaceID,
                  let installedBinding = installPersistentSessionBinding(
                      sessionID: intendedSessionID,
                      on: session,
                      mutationTarget: .compareAndSet(workspaceID: expectedWorkspaceID),
                      invalidateAsyncWork: true,
                      freshCreation: freshCreation
                  )
            else {
                throw MCPError.invalidParams(
                    "The target tab could not be bound to an agent session."
                )
            }

            let installedTransitionGeneration = session.bindingTransitionGeneration
            var shouldRollback = true
            defer {
                if shouldRollback {
                    rollbackProvisionalSessionBinding(
                        installedBinding,
                        transitionGeneration: installedTransitionGeneration,
                        session: session,
                        workspaceID: expectedWorkspaceID,
                        workspaceManager: workspaceManager
                    )
                }
            }

            try Task.checkCancellation()
            timing.begin(.save)
            timing.recordSaveAttempt()
            let persistence = await workspaceManager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: expectedWorkspaceID,
                source: WorkspaceSaveSource("agentSessionLifecycleExistingTabAdmission"),
                allowRetainedAgentAdmissionRecoveryRetry: false,
                publishWorkingCapture: false
            )
            timing.end()
            #if DEBUG
                await test_afterProvisionalExistingTabBindingInstalled?()
            #endif
            try Task.checkCancellation()
            let bindingStillCurrent = sessions[session.tabID] === session
                && workspaceManager.activeWorkspaceID == expectedWorkspaceID
                && session.persistentSessionBindingIdentity == installedBinding
                && session.bindingTransitionGeneration == installedTransitionGeneration
                && freshCreation.creationHandle.map { session.creationHandleIsCurrent($0) } == true
                && workspaceManager.workspaces.first(where: {
                    $0.id == expectedWorkspaceID
                })?.composeTabs.contains(where: {
                    $0.id == session.tabID && $0.activeAgentSessionID == installedBinding.sessionID
                }) == true
            let admissionDecision = sessionLifecycleAuthority.decideAdmission(
                persistence: persistence,
                targetWorkspaceID: expectedWorkspaceID,
                bindingStillCurrent: bindingStillCurrent
            )
            switch admissionDecision {
            case .commit:
                shouldRollback = false
                return installedBinding.sessionID
            case let .rollback(reason):
                sessionLifecycleAuthority.record(.init(
                    caller: .agentRunStart,
                    intent: .createOrContinue,
                    phase: .beforeProviderStart,
                    decision: .rejected,
                    identity: nil,
                    previousSessionID: nil,
                    currentSessionID: installedBinding.sessionID,
                    isPinned: workspaceManager.composeTab(with: session.tabID)?.isPinned ?? false,
                    isLive: true,
                    isActive: workspaceManager.activeWorkspace?.activeComposeTabID == session.tabID,
                    isProtected: false,
                    workspaceSaveResult: persistence.diagnosticCategory,
                    reason: reason.rawValue
                ))
                throw MCPError.internalError(
                    "The Agent session binding was rejected by workspace persistence. No provider was started."
                )
            }
        }
    }

    private func rollbackProvisionalSessionBinding(
        _ installedBinding: AgentPersistentSessionBindingIdentity,
        transitionGeneration: UInt64,
        session: TabSession,
        workspaceID: UUID,
        workspaceManager: WorkspaceManagerViewModel
    ) {
        guard sessions[session.tabID] === session,
              session.persistentSessionBindingIdentity == installedBinding,
              session.bindingTransitionGeneration == transitionGeneration,
              workspaceManager.activeAgentSessionID(
                  forTabID: session.tabID,
                  inWorkspaceID: workspaceID
              ) == installedBinding.sessionID,
              workspaceManager.compareAndSetActiveAgentSessionID(
                  expected: installedBinding.sessionID,
                  replacement: nil,
                  forTabID: session.tabID,
                  inWorkspaceID: workspaceID
              )
        else { return }

        _ = installPersistentSessionBinding(
            sessionID: nil,
            on: session,
            mutationTarget: .runtimeOnly,
            invalidateAsyncWork: true
        )
    }

    func remoteCodexToolBinding() -> (binding: AgentProviderControlsBinding, isMutable: Bool) {
        let binding = providerBindingService.topLevelSettingsControlsBinding(providerID: .codex)
        let hasActiveCodexRun = sessions.values.contains {
            $0.selectedAgent == .codexExec && $0.runState.isActive
        }
        return (binding, !hasActiveCodexRun)
    }

    func mcpApplyRemoteCodexToolMutation(
        settingID: String,
        enabled: Bool,
        expectedRevision: Int
    ) throws -> AgentProviderControlsBinding {
        let current = remoteCodexToolBinding()
        guard current.isMutable else {
            throw MCPError.invalidParams("Tool controls are locked during an active Codex run.")
        }
        guard current.binding.revision == expectedRevision else {
            throw MCPError.invalidParams("Tool settings changed on the Mac. Refresh and try again.")
        }
        let mutation: CodexToolSettingMutation
        switch settingID {
        case "bash": mutation = .bashTool(enabled: enabled)
        case "search": mutation = .searchTool(enabled: enabled)
        case "goals": mutation = .goalSupport(enabled: enabled)
        case "reasoning_summaries": mutation = .reasoningSummaries(enabled: enabled)
        default:
            guard settingID.hasPrefix("mcp:"),
                  let tools = current.binding.codexTools
            else { throw MCPError.invalidParams("Unknown Codex tool setting.") }
            let serverName = String(settingID.dropFirst(4))
            guard let entry = tools.mcpServerEntries.first(where: {
                $0.normalizedName.caseInsensitiveCompare(serverName) == .orderedSame
            }) else { throw MCPError.invalidParams("That MCP server is no longer available.") }
            guard entry.normalizedName.caseInsensitiveCompare(MCPIntegrationHelper.repoPromptMCPServerName) != .orderedSame else {
                throw MCPError.invalidParams("RepoPromptCE is required and cannot be disabled.")
            }
            mutation = .mcpServer(normalizedName: entry.normalizedName, enabled: enabled)
        }
        applyCodexToolSettingMutation(mutation)
        return providerBindingService.topLevelSettingsControlsBinding(providerID: .codex)
    }

    func remoteSelectableDiscoveryAgent(
        for agent: AgentProviderKind
    ) -> AgentModelCatalog.DiscoveryAgent? {
        guard availableAgents.contains(agent) else { return nil }
        let options = modelOptions(for: agent, includeClaudeEffortVariants: false)
        let visible = options.filter { !$0.isPlaceholderDefault }
        let selectable = visible.isEmpty ? options : visible
        guard !selectable.isEmpty else { return nil }

        return AgentModelCatalog.discoveryAgent(
            agent,
            availability: agentAvailabilityContext,
            modelOptions: selectable,
            preferredModelRaw: defaultModelRaw(for: agent)
        )
    }

    func remoteDiscoveryAgents() -> [AgentProviderKind: AgentModelCatalog.DiscoveryAgent] {
        availableAgents.reduce(into: [:]) { result, agent in
            result[agent] = remoteSelectableDiscoveryAgent(for: agent)
        }
    }

    func mcpSessionSelectionCapabilities(
        tabID: UUID,
        sessionID: UUID,
        discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]
    ) -> AgentSessionSelectionCapabilities? {
        guard let session = sessions[tabID], session.activeAgentSessionID == sessionID else { return nil }
        return remoteSessionSelectionCapabilities(
            discoveryAgent: discoveryAgents[session.selectedAgent],
            allowedAgents: availableAgents.filter { discoveryAgents[$0] != nil && canSelectAgent($0, for: session) },
            modelRaw: session.selectedModelRaw,
            reasoningEffortRaw: session.selectedAgent.usesClaudeNativeRuntime
                ? session.selectedClaudeEffortRaw : session.selectedReasoningEffortRaw,
            isMutable: !session.runState.isActive && !Self.hasBlockingInteraction(session)
                && session.pendingHandoff.providerSwitchDelivery == nil
        )
    }

    func mcpPersistedSessionSelectionCapabilities(
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String?,
        isMutable: Bool,
        discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]
    ) -> AgentSessionSelectionCapabilities? {
        guard let agentRaw,
              let agent = AgentProviderKind(rawValue: agentRaw),
              let modelRaw,
              !modelRaw.isEmpty
        else {
            return nil
        }
        return remoteSessionSelectionCapabilities(
            discoveryAgent: discoveryAgents[agent],
            allowedAgents: availableAgents.filter {
                discoveryAgents[$0] != nil && ($0 == agent || (agent.usesClaudeNativeRuntime && $0.usesClaudeNativeRuntime))
            },
            modelRaw: modelRaw,
            reasoningEffortRaw: reasoningEffortRaw,
            isMutable: isMutable
        )
    }

    private func remoteSessionSelectionCapabilities(
        discoveryAgent: AgentModelCatalog.DiscoveryAgent?,
        allowedAgents: [AgentProviderKind],
        modelRaw: String,
        reasoningEffortRaw: String?,
        isMutable: Bool
    ) -> AgentSessionSelectionCapabilities? {
        guard let discoveryAgent else { return nil }
        let discoveryModel = Self.discoveryModel(matching: modelRaw, in: discoveryAgent)
        let efforts = discoveryModel?.remoteReasoningEfforts(for: discoveryAgent.agent).map(\.id) ?? []
        let selectionReason = isMutable ? nil : "Model and reasoning controls are locked in the current chat state."
        return AgentSessionSelectionCapabilities(
            allowedAgentRawValues: allowedAgents.map(\.rawValue),
            allowedModelRawValues: discoveryAgent.models.filter(\.available).map(\.id),
            allowedReasoningEffortRawValues: efforts,
            resolvedModelRaw: discoveryModel?.id ?? modelRaw,
            resolvedReasoningEffortRaw: reasoningEffortRaw,
            isMutable: isMutable,
            agentUnavailableReason: allowedAgents.count > 1 ? selectionReason : "Start a new chat to switch providers.",
            selectionUnavailableReason: selectionReason
        )
    }

    static func resolveRemoteReasoningEffort(
        for model: AgentModelCatalog.DiscoveryModel,
        agent: AgentProviderKind,
        requestedEffort: String? = nil,
        currentEffort: String?
    ) throws -> String? {
        let allowed = model.remoteReasoningEfforts(for: agent).map(\.id)
        if let requestedEffort {
            let normalized = agent == .codexExec
                ? CodexReasoningEffort.parse(requestedEffort)?.rawValue
                : requestedEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let normalized, allowed.contains(normalized) else {
                throw MCPError.invalidParams("The requested reasoning effort is unavailable for \(model.name).")
            }
            return normalized
        }
        if let currentEffort, allowed.contains(currentEffort) { return currentEffort }
        return model.remoteDefaultReasoningEffort(for: agent)
    }

    func resolveRemoteLaunchSelection(
        tabID: UUID,
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String?
    ) async throws -> AgentSessionResolvedConfiguration {
        let session = await ensureSessionReady(tabID: tabID)
        let requestedAgent: AgentProviderKind
        if let agentRaw {
            guard let exactAgent = availableAgents.first(where: {
                $0.rawValue.caseInsensitiveCompare(agentRaw) == .orderedSame
            }) else {
                throw MCPError.invalidParams("The requested agent is unavailable on this Mac.")
            }
            requestedAgent = exactAgent
        } else {
            requestedAgent = session.selectedAgent
        }
        guard let discoveryAgent = remoteSelectableDiscoveryAgent(for: requestedAgent) else {
            throw MCPError.invalidParams("The requested agent is unavailable on this Mac.")
        }

        let currentModel = requestedAgent == session.selectedAgent
            ? Self.discoveryModel(matching: session.selectedModelRaw, in: discoveryAgent)
            : nil
        let requestedModel: AgentModelCatalog.DiscoveryModel
        if let modelRaw {
            guard let exactModel = Self.discoveryModel(matching: modelRaw, in: discoveryAgent),
                  exactModel.available
            else {
                throw MCPError.invalidParams("The requested model is unavailable for \(requestedAgent.displayName).")
            }
            requestedModel = exactModel
        } else if let currentModel {
            requestedModel = currentModel
        } else if let defaultModel = Self.defaultDiscoveryModel(in: discoveryAgent) {
            requestedModel = defaultModel
        } else {
            throw MCPError.invalidParams("No configurable model is available for \(requestedAgent.displayName).")
        }

        let currentEffort: String? = if requestedModel.id == currentModel?.id {
            requestedAgent.usesClaudeNativeRuntime ? session.selectedClaudeEffortRaw : session.selectedReasoningEffortRaw
        } else {
            nil
        }
        let requestedEffort = try Self.resolveRemoteReasoningEffort(
            for: requestedModel, agent: requestedAgent, requestedEffort: reasoningEffortRaw, currentEffort: currentEffort
        )

        return AgentSessionResolvedConfiguration(
            agentRaw: requestedAgent.rawValue,
            modelRaw: requestedModel.id,
            reasoningEffortRaw: requestedEffort
        )
    }

    func currentRemoteSelection(tabID: UUID, sessionID: UUID) -> AgentSessionResolvedConfiguration? {
        guard let session = sessions[tabID], session.activeAgentSessionID == sessionID else { return nil }
        let model = remoteSelectableDiscoveryAgent(for: session.selectedAgent).flatMap {
            Self.discoveryModel(matching: session.selectedModelRaw, in: $0)
        }
        return AgentSessionResolvedConfiguration(
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: model?.id ?? session.selectedModelRaw,
            reasoningEffortRaw: session.selectedAgent.usesClaudeNativeRuntime
                ? session.selectedClaudeEffortRaw : session.selectedReasoningEffortRaw
        )
    }

    func mcpConfigureRemoteSession(
        tabID: UUID,
        sessionID: UUID,
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String?,
        validateDispatch: (@MainActor () throws -> Void)? = nil,
        workspaceAuthority: MCPWorkspaceTargetAuthority? = nil
    ) async throws -> AgentSessionResolvedConfiguration {
        if let existing = sessions[tabID],
           existing.activeAgentSessionID == sessionID,
           existing.runState.isActive || Self.hasBlockingInteraction(existing)
        {
            throw MCPError.invalidParams("Model and effort controls are locked during an active run.")
        }
        let session = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: true)
        guard session.activeAgentSessionID == sessionID else {
            throw MCPError.invalidParams("The requested agent session is not currently available.")
        }
        guard !session.runState.isActive, !Self.hasBlockingInteraction(session) else {
            throw MCPError.invalidParams("Model and effort controls are locked during an active run.")
        }

        let requestedAgent: AgentProviderKind
        if let agentRaw {
            guard let exactAgent = availableAgents.first(where: {
                $0.rawValue.caseInsensitiveCompare(agentRaw) == .orderedSame
            }), canSelectAgent(exactAgent, for: session) else {
                throw MCPError.invalidParams("The provider is locked for this chat. Start a new chat to switch providers.")
            }
            requestedAgent = exactAgent
        } else {
            requestedAgent = session.selectedAgent
        }
        guard let discoveryAgent = remoteSelectableDiscoveryAgent(for: requestedAgent) else {
            throw MCPError.invalidParams("The requested agent is unavailable on this Mac.")
        }

        let currentModel = requestedAgent == session.selectedAgent
            ? Self.discoveryModel(matching: session.selectedModelRaw, in: discoveryAgent)
            : nil
        let requestedModel: AgentModelCatalog.DiscoveryModel
        if let modelRaw {
            guard let exactModel = Self.discoveryModel(matching: modelRaw, in: discoveryAgent),
                  exactModel.available
            else {
                throw MCPError.invalidParams("The requested model is unavailable for \(requestedAgent.displayName).")
            }
            requestedModel = exactModel
        } else if let currentModel {
            requestedModel = currentModel
        } else if let defaultModel = Self.defaultDiscoveryModel(in: discoveryAgent) {
            requestedModel = defaultModel
        } else {
            throw MCPError.invalidParams("No configurable model is available for \(requestedAgent.displayName).")
        }

        let currentEffort: String? = if requestedModel.id == currentModel?.id {
            requestedAgent.usesClaudeNativeRuntime ? session.selectedClaudeEffortRaw : session.selectedReasoningEffortRaw
        } else {
            nil
        }
        let requestedEffort = try Self.resolveRemoteReasoningEffort(
            for: requestedModel, agent: requestedAgent, requestedEffort: reasoningEffortRaw, currentEffort: currentEffort
        )

        try await mcpConfigureSession(
            tabID: tabID,
            agentRaw: requestedAgent.rawValue,
            modelRaw: requestedModel.id,
            reasoningEffortRaw: requestedEffort,
            requireInactiveRunState: true,
            validateDispatch: validateDispatch,
            workspaceAuthority: workspaceAuthority
        )
        let resolvedModel = Self.discoveryModel(matching: session.selectedModelRaw, in: discoveryAgent)
        return AgentSessionResolvedConfiguration(
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: resolvedModel?.id ?? session.selectedModelRaw,
            reasoningEffortRaw: session.selectedAgent.usesClaudeNativeRuntime
                ? session.selectedClaudeEffortRaw : session.selectedReasoningEffortRaw
        )
    }

    private static func discoveryModel(
        matching rawModel: String,
        in agent: AgentModelCatalog.DiscoveryAgent
    ) -> AgentModelCatalog.DiscoveryModel? {
        if let exact = agent.models.first(where: { $0.id.caseInsensitiveCompare(rawModel) == .orderedSame }) {
            return exact
        }
        if let targetMatch = agent.models.first(where: { model in
            model.startTargets.contains { $0.modelRaw.caseInsensitiveCompare(rawModel) == .orderedSame }
        }) {
            return targetMatch
        }
        guard agent.agent == .codexExec else { return nil }
        let requestedSlug = CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: rawModel)
        return agent.models.first { model in
            CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: model.id)
                .caseInsensitiveCompare(requestedSlug) == .orderedSame
        }
    }

    private static func defaultDiscoveryModel(
        in agent: AgentModelCatalog.DiscoveryAgent
    ) -> AgentModelCatalog.DiscoveryModel? {
        if let defaultTargetModel = agent.models.first(where: { $0.startTargets.contains(where: \.isDefault) }) {
            return defaultTargetModel
        }
        if let defaultRaw = agent.defaults.modelRaw,
           let match = discoveryModel(matching: defaultRaw, in: agent)
        {
            return match
        }
        return agent.models.first(where: \.available)
    }

    private static func hasBlockingInteraction(_ session: TabSession) -> Bool {
        session.pendingAskUser != nil
            || session.pendingUserInputRequest != nil
            || session.pendingMCPElicitationRequest != nil
            || session.pendingApproval != nil
            || session.pendingPermissionsRequest != nil
            || session.pendingCodexHookReview != nil
            || session.pendingWorktreeMergeReview != nil
            || session.pendingApplyEditsReview != nil
    }

    func mcpConfigureSession(
        tabID: UUID,
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String?,
        modelParameterSelections: [ACPModelParameterSelection] = [],
        requireInactiveRunState: Bool = false,
        expectedTarget: PersistentBindingTransitionToken? = nil,
        validateDispatch: (@MainActor () throws -> Void)? = nil,
        workspaceAuthority: MCPWorkspaceTargetAuthority? = nil,
        creationHandle: AgentSessionCreationHandle? = nil
    ) async throws {
        if let expectedTarget, !persistentBindingTransitionIsCurrent(expectedTarget) {
            throw MCPError.invalidParams("The agent session binding changed before model configuration.")
        }
        let session = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: creationHandle == nil)
        let expectedSessionID = session.activeAgentSessionID
        let configurationBindingToken = session.currentRestorationBindingToken
        func requireConfigurationAdmission() throws {
            try validateDispatch?()
            try requireSessionConfigurationAdmission(session, creationHandle: creationHandle)
            guard sessions[tabID] === session,
                  session.currentRestorationBindingToken == configurationBindingToken
            else {
                throw MCPError.invalidParams("The Agent session changed during model configuration.")
            }
            guard requireInactiveRunState || !modelParameterSelections.isEmpty else { return }
            guard sessions[tabID] === session,
                  session.activeAgentSessionID == expectedSessionID,
                  !session.bindingTransitionInProgress,
                  expectedTarget.map(persistentBindingTransitionIsCurrent) ?? true
            else {
                throw MCPError.invalidParams("The agent session binding changed before model configuration.")
            }
            guard !session.runState.isActive else {
                throw MCPError.invalidParams("Cannot change model settings while this session is actively running.")
            }
        }
        func requireConfigurationAuthority() throws {
            try requireConfigurationAdmission()
            if let workspaceAuthority {
                try requireCurrentMCPWorkspaceTarget(
                    workspaceAuthority.target,
                    expectedWorkspaceID: workspaceAuthority.expectedWorkspaceID,
                    allowMatchingControlledSession: workspaceAuthority.allowMatchingControlledSession
                )
            }
        }
        try requireConfigurationAuthority()
        let normalized = normalizedSelection(
            agentRaw: agentRaw ?? session.selectedAgent.rawValue,
            modelRaw: modelRaw ?? session.selectedModelRaw,
            preserveUnavailableAgent: true
        )
        let beforeCommit: (() async -> Void)?
        #if DEBUG
            beforeCommit = test_beforeMCPSelectionCommit
        #else
            beforeCommit = nil
        #endif
        let previousPermissionProfile = session.permissionProfile
        let previousParameters = session.acpModelParameterSelections
        try await runtimeHost.configureMCPModel(
            for: session, selection: normalized, reasoningEffortRaw: reasoningEffortRaw,
            parameters: modelParameterSelections, beforeCommit: beforeCommit,
            requireAdmission: requireConfigurationAuthority
        )
        if tabID == currentTabID {
            if session.permissionProfile != previousPermissionProfile {
                updatePermissionBindingState(from: session)
            }
            if session.acpModelParameterSelections != previousParameters {
                syncComposerUIState()
                syncRunInteractionUIState()
            }
        }
        if tabID == currentTabID {
            applySessionToBindings(session)
        }
        if session.activeAgentSessionID != nil {
            persistenceRuntime.scheduleSave(for: tabID)
        }
        mcpRuntime.handleObservedMCPStateChange(for: session)
    }

    private func usesSubagentPermissionPolicy(_ session: TabSession) -> Bool {
        session.parentSessionID != nil || session.mcpControlContext != nil || session.isMCPOriginated
    }

    private func permissionProfileForMCPActivation(session: TabSession) -> AgentPermissionProfile {
        providerBindingService.permissionProfileForMCPActivation(
            isSubagent: usesSubagentPermissionPolicy(session),
            provider: session.selectedAgent.providerBindingID
        )
    }

    @discardableResult
    private func refreshMCPPermissionProfileIfNeeded(for session: TabSession) -> Bool {
        guard session.mcpControlContext != nil else { return false }
        let nextProfile = permissionProfileForMCPActivation(session: session)
        guard session.permissionProfile != nextProfile else { return false }
        session.permissionProfile = nextProfile
        if session.tabID == currentTabID {
            updatePermissionBindingState(from: session)
        }
        return true
    }

    /// Stages a launching tab's immutable review snapshot for the exact current child activation.
    /// Source/target provenance failures are retained on the context so non-review Agent work may
    /// continue, but a later delegated review cannot silently package the child tab instead.
    func mcpStageAgentRunOracleReviewSource(
        _ source: AgentRunOracleReviewSource,
        targetTabID: UUID,
        targetSessionID: UUID,
        expectedParentSessionID: UUID?
    ) throws {
        guard let session = sessions[targetTabID],
              session.activeAgentSessionID == targetSessionID,
              session.mcpControlContext?.sessionID == targetSessionID
        else {
            throw AgentRunOracleReviewUnavailableReason.targetActivationMismatch
        }
        guard let targetWorkspaceID = workspaceManager?.activeWorkspace?.id else {
            throw AgentRunOracleReviewUnavailableReason.targetWorkspaceMismatch
        }

        try mcpRuntime.stageAgentRunOracleReviewSource(
            source, session: session, sessionID: targetSessionID,
            workspaceID: targetWorkspaceID, expectedParentSessionID: expectedParentSessionID
        )
    }

    /// Resolves only an exact child tab/workspace/session/run delegation. A pending, stale, or
    /// provenance-invalid delegation throws so callers cannot fall back to blank child packaging.
    func mcpDelegatedAgentRunOracleReviewContext(
        tabID: UUID,
        workspaceID: UUID,
        sessionID: UUID,
        runID: UUID
    ) throws -> DelegatedAgentRunOracleReviewContext? {
        let key = AgentRunOracleReviewKey(sessionID: sessionID, runID: runID)
        guard let delegated = delegatedAgentRunOracleReviewContextsByKey[key] else {
            if pendingAgentRunOracleReviewContextsBySessionID[sessionID] != nil {
                throw AgentRunOracleReviewUnavailableReason.targetActivationMismatch
            }
            if delegatedAgentRunOracleReviewContextsByKey.keys.contains(where: { $0.sessionID == sessionID }) {
                throw AgentRunOracleReviewUnavailableReason.pendingContextAlreadyConsumed
            }
            return nil
        }
        guard delegated.target.tabID == tabID,
              delegated.target.workspaceID == workspaceID,
              delegated.target.agentSessionID == sessionID,
              delegated.targetRunID == runID
        else {
            throw AgentRunOracleReviewUnavailableReason.targetActivationMismatch
        }
        guard let session = sessions[tabID],
              session.activeAgentSessionID == sessionID,
              session.parentSessionID == delegated.target.expectedParentSessionID,
              session.mcpControlContext?.sessionID == sessionID,
              session.mcpControlContext?.activationID == delegated.target.activationID
        else {
            throw AgentRunOracleReviewUnavailableReason.targetActivationMismatch
        }
        guard Self.agentRunOracleReviewBindingsMatch(
            source: delegated.target.worktreeBindings,
            target: session.worktreeBindings
        ) else {
            throw AgentRunOracleReviewUnavailableReason.targetBindingMismatch
        }
        if let reason = delegated.unavailableReason {
            throw reason
        }
        return delegated
    }

    func mcpHasAgentRunOracleReviewContextExpectation(tabID: UUID) -> Bool {
        guard let sessionID = sessions[tabID]?.activeAgentSessionID else { return false }
        return pendingAgentRunOracleReviewContextsBySessionID[sessionID] != nil
            || delegatedAgentRunOracleReviewContextsByKey.keys.contains { $0.sessionID == sessionID }
    }

    private static func agentRunOracleReviewBindingsMatch(
        source: [AgentSessionWorktreeBinding],
        target: [AgentSessionWorktreeBinding]
    ) -> Bool {
        func identities(_ bindings: [AgentSessionWorktreeBinding]) -> [String] {
            bindings.map { binding in
                [
                    binding.repositoryID,
                    binding.repoKey,
                    StandardizedPath.absolute((binding.logicalRootPath as NSString).expandingTildeInPath),
                    binding.worktreeID,
                    StandardizedPath.absolute((binding.worktreeRootPath as NSString).expandingTildeInPath),
                    binding.commonGitDir.map(StandardizedPath.absolute) ?? "",
                    binding.isMainWorktree.map { String($0) } ?? ""
                ].joined(separator: "\u{1F}")
            }.sorted()
        }
        return identities(source) == identities(target)
    }

    @discardableResult
    func mcpActivateControlContext(
        forTabID tabID: UUID,
        sessionID: UUID,
        originatingConnectionID: UUID?,
        taskLabelKind: AgentModelCatalog.TaskLabelKind? = nil,
        startPending: Bool = false,
        markSessionAsMCPOriginated: Bool = true,
        requireInactiveRunState: Bool = false,
        creationHandle: AgentSessionCreationHandle? = nil
    ) async throws -> AgentMCPControlContext {
        let admittedWindow = WindowStatesManager.shared.window(withID: windowID)
        var residentActivationTarget: MCPResidentTarget? = nil
        if creationHandle == nil {
            residentActivationTarget = try await mcpPreflightResidentActivation(sessionID: sessionID, admittedWindow: admittedWindow)
        }
        let session = await ensureSessionReady(tabID: tabID)
        guard sessions[tabID] === session,
              session.activeAgentSessionID == sessionID,
              !session.bindingTransitionInProgress
        else {
            throw MCPError.invalidParams("The requested agent session binding changed before MCP control activation.")
        }
        try requireSessionConfigurationAdmission(session, creationHandle: creationHandle)
        guard let activationCommand = try runtimeCommand(
            sessionID: sessionID, requirement: creationHandle.map { .creation($0) } ?? .restored
        ), activationCommand.writer.session === session else {
            throw PersistentBindingMutationError.staleTransition
        }
        let activationWriter = activationCommand.writer
        if requireInactiveRunState, session.runState.isActive {
            throw MCPError.invalidParams(
                "The requested agent session is already running and cannot be reactivated for inactive MCP control."
            )
        }
        if let residentActivationTarget {
            try mcpRequireResidentActivationFence(residentActivationTarget)
        }
        if creationHandle == nil, residentActivationTarget == nil, Self.isMCPResidentAppOwned(session) {
            residentActivationTarget = try await mcpPreflightResidentActivation(sessionID: sessionID, admittedWindow: admittedWindow)
            guard residentActivationTarget?.session === session else {
                throw MCPError.invalidParams(Self.mcpResidentTargetError)
            }
        }
        let activationBindingToken = session.currentRestorationBindingToken
        func requireActivationOwner() throws {
            guard activationCommand.isCurrent else {
                throw MCPError.invalidParams("The requested agent session writer changed during MCP control activation.")
            }
            guard sessions[tabID] === session,
                  session.currentRestorationBindingToken == activationBindingToken
            else {
                throw MCPError.invalidParams(Self.mcpResidentTargetError)
            }
            try requireSessionConfigurationAdmission(session, creationHandle: creationHandle)
            if creationHandle == nil {
                try mcpRequireActivationOwnerFence(
                    residentActivationTarget, session: session, ownership: .resident
                )
            }
        }
        try requireActivationOwner()
        // A new control activation owns a new launch lifecycle. Never retain review state from a
        // prior activation, including direct/source-equals-target starts that do not stage anew.
        mcpRuntime.mcpRemoveAgentRunOracleReviewContexts(sessionID: sessionID)
        let existingContext = session.mcpControlContext
        let activationID = UUID()
        if existingContext != nil {
            codexCoordinator.handleMCPControlReset(
                for: session,
                reason: "Codex queued follow-up was cancelled because MCP control was replaced."
            )
        }
        if let existingSessionID = existingContext?.sessionID,
           existingSessionID != sessionID
        {
            await mcpDeactivateControlContext(
                sessionID: existingSessionID,
                cleanupSessionStore: true
            )
        }
        try requireActivationOwner()
        let controlGenerationBeforeRetirement = session.mcpControlActivationGeneration
        await codexCoordinator.awaitCodexComputerUseRetirement(for: session.tabID)
        guard sessions[tabID] === session,
              session.activeAgentSessionID == sessionID,
              !session.bindingTransitionInProgress,
              session.mcpControlActivationGeneration == controlGenerationBeforeRetirement
        else {
            throw MCPError.invalidParams("The requested agent session binding changed before MCP control activation.")
        }
        if requireInactiveRunState, session.runState.isActive {
            throw MCPError.invalidParams(
                "The requested agent session became active before MCP control activation."
            )
        }
        try requireActivationOwner()
        return try await activationWriter.scope.mcp.activateControlContext(
            command: activationCommand, activationID: activationID,
            originatingConnectionID: originatingConnectionID, taskLabelKind: taskLabelKind,
            startPending: startPending, markSessionAsMCPOriginated: markSessionAsMCPOriginated,
            requireInactiveRunState: requireInactiveRunState,
            resources: .init(
                approvalStore: applyEditsApprovalStore,
                approvalScope: applyEditsScope(for: tabID),
                providerBindings: providerBindingService,
                perfRecorder: perfRecorder
            ),
            revalidateAdmission: { ownership in
                try self.requireSessionConfigurationAdmission(session, creationHandle: creationHandle)
                if creationHandle == nil {
                    try self.mcpRequireActivationOwnerFence(residentActivationTarget, session: session, ownership: ownership)
                }
            }
        )
    }

    /// Closes the provisional recovery claim once a target becomes externally real.
    func mcpAcceptSessionTarget(_ target: MCPSessionTarget) {
        target.recoveryClaim?.markAccepted()
        if let recoveryID = target.recoveryClaim?.identity.recoveryID {
            bindingOnlyMCPSessionTargetRecoveryIDs.remove(recoveryID)
        }
        releaseOutstandingProvisionalMCPSessionTarget(target)
    }

    /// Discard a session target created by `mcpResolveOrCreateSessionTarget` when a later step
    /// fails before its acceptance boundary. Claimed targets recover the exact workspace captured
    /// by durable admission; accepted targets retain their durable ownership.
    @discardableResult
    func mcpDiscardSessionTarget(_ target: MCPSessionTarget) async -> MCPSessionTargetDiscardResult {
        guard let claim = target.recoveryClaim else {
            switch target.origin {
            case .existingSession, .existingTab:
                return .complete
            case .createdNewTab, .createdForSessionResume:
                break
            }
            await mcpDiscardClaimlessSessionTarget(target)
            return .complete
        }
        switch claim.state {
        case .accepted, .complete:
            releaseOutstandingProvisionalMCPSessionTarget(target)
            return .complete
        case .provisional, .recoveringWorkspace, .workspaceRecovered, .blockedManual:
            break
        }
        guard mcpSessionTargetDiscardAuthorityIsCurrent(target) else {
            if case .blockedManual = claim.state {
                return .retainedForRetry
            }
            claim.markComplete()
            workspaceManager?.finishProvisionalAgentAdmissionRecovery(claim.identity)
            releaseOutstandingProvisionalMCPSessionTarget(target)
            return .complete
        }
        let recoveryID = claim.identity.recoveryID
        if pendingMCPSessionTargetDiscards[recoveryID] == nil {
            pendingMCPSessionTargetDiscards[recoveryID] = PendingMCPSessionTargetDiscard(
                target: target,
                provisionalIndexEntry: target.sessionID.flatMap { ownerValidatedSessionIndex[$0] }
            )
        }
        guard let task = launchPendingMCPSessionTargetDiscardAttempt(recoveryID: recoveryID) else {
            return claim.state == .complete ? .complete : .retainedForRetry
        }
        return await task.value
    }

    @discardableResult
    func mcpRetryPendingSessionTargetDiscards() async -> MCPSessionTargetDiscardResult {
        var aggregate = MCPSessionTargetDiscardResult.complete
        for recoveryID in pendingMCPSessionTargetDiscards.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let task = launchPendingMCPSessionTargetDiscardAttempt(recoveryID: recoveryID) else { continue }
            if await task.value == .retainedForRetry {
                aggregate = .retainedForRetry
            }
        }
        return aggregate
    }

    private func triggerPendingMCPSessionTargetDiscardRetries() {
        for recoveryID in pendingMCPSessionTargetDiscards.keys where
            pendingMCPSessionTargetDiscards[recoveryID]?.attempt == nil
        {
            _ = launchPendingMCPSessionTargetDiscardAttempt(recoveryID: recoveryID)
        }
    }

    private func launchPendingMCPSessionTargetDiscardAttempt(
        recoveryID: UUID,
        automatic: Bool = false
    ) -> Task<MCPSessionTargetDiscardResult, Never>? {
        guard var pending = pendingMCPSessionTargetDiscards[recoveryID] else { return nil }
        if let attempt = pending.attempt {
            return attempt.task
        }
        let attemptID = UUID()
        let task = Task<MCPSessionTargetDiscardResult, Never> { @MainActor [weak self] in
            guard let self else { return .retainedForRetry }
            #if DEBUG
                if automatic {
                    await test_beforeAutomaticMCPSessionTargetDiscardRetry?()
                }
            #endif
            let result = await performPendingMCPSessionTargetDiscard(recoveryID: recoveryID)
            finishPendingMCPSessionTargetDiscardAttempt(
                recoveryID: recoveryID,
                attemptID: attemptID,
                result: result
            )
            return result
        }
        pending.attempt = (attemptID, task)
        pendingMCPSessionTargetDiscards[recoveryID] = pending
        return task
    }

    private func finishPendingMCPSessionTargetDiscardAttempt(
        recoveryID: UUID,
        attemptID: UUID,
        result: MCPSessionTargetDiscardResult
    ) {
        guard var pending = pendingMCPSessionTargetDiscards[recoveryID],
              pending.attempt?.id == attemptID
        else { return }
        pending.attempt = nil
        if result == .complete {
            pendingMCPSessionTargetDiscards.removeValue(forKey: recoveryID)
            retiringMCPSessionTargetDiscardSessionIDByRecoveryID.removeValue(forKey: recoveryID)
            bindingOnlyMCPSessionTargetRecoveryIDs.remove(recoveryID)
            releaseOutstandingProvisionalMCPSessionTarget(pending.target)
            return
        }
        let shouldStartAutomaticRetry = !pending.automaticRetryStarted
        pending.automaticRetryStarted = true
        pendingMCPSessionTargetDiscards[recoveryID] = pending
        if shouldStartAutomaticRetry {
            _ = launchPendingMCPSessionTargetDiscardAttempt(
                recoveryID: recoveryID,
                automatic: true
            )
        }
    }

    private func performPendingMCPSessionTargetDiscard(
        recoveryID: UUID
    ) async -> MCPSessionTargetDiscardResult {
        guard let pending = pendingMCPSessionTargetDiscards[recoveryID],
              let claim = pending.target.recoveryClaim,
              let workspaceManager
        else { return .complete }
        let target = pending.target
        let identity = claim.identity
        guard pendingMCPSessionTargetDiscardIsCurrent(
            recoveryID: recoveryID,
            target: target,
            claim: claim
        ) else {
            claim.markComplete()
            return .complete
        }
        do {
            return try await workspaceManager.withAgentSessionAdmission(
                workspaceID: identity.workspaceID,
                admissionID: identity.recoveryID,
                kind: .discard,
                classifyOutcome: { (result: MCPSessionTargetDiscardResult) in
                    result == .complete ? .committed : .rejected
                }
            ) {
                switch claim.state {
                case .accepted, .complete:
                    return .complete
                case .provisional:
                    guard provisionalTargetStillOwnsCanonicalRecovery(target, claim: claim) else {
                        claim.markComplete()
                        return .complete
                    }
                    await capturePendingMCPSessionTargetDiscardArtifacts(recoveryID: recoveryID)
                    guard pendingMCPSessionTargetDiscards[recoveryID] != nil,
                          provisionalTargetStillOwnsCanonicalRecovery(target, claim: claim)
                    else {
                        claim.markComplete()
                        return .complete
                    }
                    guard claim.beginWorkspaceRecovery() else { return .retainedForRetry }
                    await detachProvisionalMCPSessionTarget(target)
                    guard pendingMCPSessionTargetDiscardIsCurrent(
                        recoveryID: recoveryID,
                        target: target,
                        claim: claim
                    ) else { return .complete }
                case .recoveringWorkspace:
                    break
                case .workspaceRecovered:
                    await detachProvisionalMCPSessionTarget(target)
                    guard pendingMCPSessionTargetDiscardIsCurrent(
                        recoveryID: recoveryID,
                        target: target,
                        claim: claim
                    ) else { return .complete }
                    return await finishProvisionalMCPSessionTargetArtifacts(
                        recoveryID: recoveryID,
                        target: target,
                        claim: claim
                    )
                case .blockedManual:
                    guard claim.resumeBlockedWorkspaceRecovery() else {
                        return .retainedForRetry
                    }
                }

                let outcome = if bindingOnlyMCPSessionTargetRecoveryIDs.contains(recoveryID) {
                    await workspaceManager.recoverProvisionalAgentSessionBinding(identity)
                } else {
                    await workspaceManager.recoverProvisionalAgentAdmission(identity)
                }
                guard pendingMCPSessionTargetDiscardIsCurrent(
                    recoveryID: recoveryID,
                    target: target,
                    claim: claim
                ) else { return .complete }
                switch outcome {
                case .recovered, .alreadyRecovered, .localOnly:
                    guard claim.markWorkspaceRecovered() else {
                        return claim.state == .complete ? .complete : .retainedForRetry
                    }
                case .ownershipChanged:
                    claim.markComplete()
                    return .complete
                case let .blockedManual(category):
                    claim.markBlockedForManualRecovery(category)
                    return .retainedForRetry
                case .retryablePartial, .failed:
                    return .retainedForRetry
                }
                await detachProvisionalMCPSessionTarget(target)
                guard pendingMCPSessionTargetDiscardIsCurrent(
                    recoveryID: recoveryID,
                    target: target,
                    claim: claim
                ) else { return .complete }
                return await finishProvisionalMCPSessionTargetArtifacts(
                    recoveryID: recoveryID,
                    target: target,
                    claim: claim
                )
            }
        } catch {
            return .retainedForRetry
        }
    }

    private func establishMCPSessionTargetDiscardAuthority(
        _ discardAuthorityID: UUID,
        sessionID: UUID,
        workspaceID: UUID
    ) async throws {
        #if DEBUG
            await test_beforeMCPSessionTargetDiscardAuthorityEstablishment?(sessionID)
        #endif
        let supersededRecoveryIDs = pendingMCPSessionTargetDiscards.compactMap { recoveryID, pending -> UUID? in
            guard pending.target.sessionID == sessionID,
                  pending.target.discardAuthorityID != discardAuthorityID
            else { return nil }
            return recoveryID
        }
        // Retirement keeps the older attempt's mutation authority while the successor waits.
        // Both paths acquire this boundary before the workspace lease, so neither can deadlock
        // by holding one lease while waiting for the other.
        for recoveryID in supersededRecoveryIDs {
            retiringMCPSessionTargetDiscardSessionIDByRecoveryID[recoveryID] = sessionID
        }

        for recoveryID in supersededRecoveryIDs {
            if pendingMCPSessionTargetDiscards[recoveryID]?.attempt == nil {
                _ = launchPendingMCPSessionTargetDiscardAttempt(recoveryID: recoveryID)
            }
            while let attempt = pendingMCPSessionTargetDiscards[recoveryID]?.attempt?.task {
                _ = await attempt.value
                try Task.checkCancellation()
            }
        }
        let unsettledRecoveryIDs = supersededRecoveryIDs.filter {
            pendingMCPSessionTargetDiscards[$0] != nil
        }
        for recoveryID in supersededRecoveryIDs where !unsettledRecoveryIDs.contains(recoveryID) {
            retiringMCPSessionTargetDiscardSessionIDByRecoveryID.removeValue(forKey: recoveryID)
        }
        guard unsettledRecoveryIDs.isEmpty else {
            throw MCPError.internalError(
                "The previous Agent session target is still retiring. Retry after cleanup settles."
            )
        }
        let outstandingRecoveryIDs: [UUID] = mcpRuntime.outstandingProvisionalTargets.compactMap { recoveryID, target in
            guard target.sessionID == sessionID,
                  target.discardAuthorityID != discardAuthorityID,
                  target.recoveryClaim?.state != .accepted,
                  target.recoveryClaim?.state != .complete
            else { return nil }
            return recoveryID
        }
        guard outstandingRecoveryIDs.isEmpty,
              mcpSessionTargetDiscardAuthorityBySessionID[sessionID] == nil
        else {
            throw MCPError.internalError(
                "The previous Agent session target is still provisional. Retry after it settles."
            )
        }
        guard workspaceManager?.reserveProvisionalAgentSession(
            workspaceID: workspaceID,
            sessionID: sessionID,
            ownerID: discardAuthorityID
        ) == true else {
            throw MCPError.internalError(
                "The Agent session target is still provisional in another window. Retry after it settles."
            )
        }
        mcpSessionTargetDiscardAuthorityBySessionID[sessionID] = MCPSessionTargetDiscardAuthority(
            authorityID: discardAuthorityID,
            workspaceID: workspaceID
        )
        #if DEBUG
            await test_afterMCPSessionTargetDiscardRetired?(sessionID)
        #endif
        do {
            try Task.checkCancellation()
        } catch {
            releaseMCPSessionTargetDiscardAuthority(discardAuthorityID, sessionID: sessionID)
            throw error
        }
    }

    private func registerOutstandingProvisionalMCPSessionTarget(_ target: MCPSessionTarget) {
        guard let recoveryID = target.recoveryClaim?.identity.recoveryID else { return }
        mcpRuntime.outstandingProvisionalTargets[recoveryID] = target
        if let lifecycleIdentity = target.lifecycleIdentity,
           let sessionID = target.sessionID,
           let session = sessions[target.tabID],
           agentSessionLifecycleIdentity(
               tabID: target.tabID,
               expectedSessionID: sessionID
           ) == lifecycleIdentity
        {
            provisionalRuntimeTargetIdentityByRecoveryID[recoveryID] = .init(
                sessionObjectIdentifier: ObjectIdentifier(session),
                lifecycleIdentity: lifecycleIdentity
            )
        }
    }

    private func outstandingProvisionalMCPSessionTargetMatches(_ target: MCPSessionTarget) -> Bool {
        guard let claim = target.recoveryClaim,
              claim.identity.tabID == target.tabID,
              claim.identity.sessionID == target.sessionID,
              let registered = mcpRuntime.outstandingProvisionalTargets[claim.identity.recoveryID]
        else { return false }
        return registered.tabID == target.tabID
            && registered.sessionID == target.sessionID
            && registered.origin == target.origin
            && registered.lifecycleIdentity == target.lifecycleIdentity
            && registered.discardAuthorityID == target.discardAuthorityID
            && registered.recoveryClaim === claim
    }

    private func requireSettledClaimlessMCPSessionTarget(
        _ target: MCPSessionTarget,
        discardAuthorityID: UUID?
    ) throws {
        guard let sessionID = target.sessionID else { return }
        if let discardAuthorityID {
            guard mcpSessionTargetDiscardAuthorityBySessionID[sessionID]?.authorityID == discardAuthorityID else {
                throw MCPError.invalidParams("The Agent session target authority changed during resolution.")
            }
        } else {
            guard mcpSessionTargetDiscardAuthorityBySessionID[sessionID] == nil else {
                throw MCPError.invalidParams("The Agent session target is still provisional.")
            }
        }
        guard !mcpRuntime.outstandingProvisionalTargets.values.contains(where: {
            $0.sessionID == sessionID
                && $0.recoveryClaim?.state != .accepted
                && $0.recoveryClaim?.state != .complete
        }),
            !pendingMCPSessionTargetDiscards.values.contains(where: { $0.target.sessionID == sessionID }),
            !retiringMCPSessionTargetDiscardSessionIDByRecoveryID.values.contains(sessionID)
        else {
            throw MCPError.invalidParams("The Agent session target is still provisional.")
        }
    }

    /// Stop is a control read, so it must not mutate a session whose recovery owner has not settled.
    func mcpSettledLiveSessionForStop(sessionID: UUID) throws -> TabSession? {
        guard let writer = try runtimeWriter(sessionID: sessionID), writer.scope === runtimeSessionStore else { return nil }
        let command = try writer.admitCommand().get()
        return mcpRuntime.settledSession(for: command.writer)
    }

    private func releaseOutstandingProvisionalMCPSessionTarget(_ target: MCPSessionTarget) {
        guard let recoveryID = target.recoveryClaim?.identity.recoveryID else { return }
        if outstandingProvisionalMCPSessionTargetMatches(target) {
            mcpRuntime.outstandingProvisionalTargets.removeValue(forKey: recoveryID)
            provisionalRuntimeTargetIdentityByRecoveryID.removeValue(forKey: recoveryID)
        }
        bindingOnlyMCPSessionTargetRecoveryIDs.remove(recoveryID)
        guard let sessionID = target.sessionID,
              let discardAuthorityID = target.discardAuthorityID
        else { return }
        releaseMCPSessionTargetDiscardAuthority(discardAuthorityID, sessionID: sessionID)
    }

    private func releaseMCPSessionTargetDiscardAuthority(
        _ discardAuthorityID: UUID,
        sessionID: UUID
    ) {
        guard mcpSessionTargetDiscardAuthorityBySessionID[sessionID]?.authorityID == discardAuthorityID,
              let authority = mcpSessionTargetDiscardAuthorityBySessionID.removeValue(forKey: sessionID)
        else { return }
        if let workspaceID = authority.workspaceID {
            workspaceManager?.releaseProvisionalAgentSession(
                workspaceID: workspaceID,
                sessionID: sessionID,
                ownerID: discardAuthorityID
            )
        }
    }

    private func mcpSessionTargetDiscardAuthorityIsCurrent(_ target: MCPSessionTarget) -> Bool {
        guard let sessionID = target.sessionID,
              let discardAuthorityID = target.discardAuthorityID
        else { return false }
        return mcpSessionTargetDiscardAuthorityBySessionID[sessionID]?.authorityID == discardAuthorityID
    }

    private func pendingMCPSessionTargetDiscardIsCurrent(
        recoveryID: UUID,
        target: MCPSessionTarget,
        claim: AgentProvisionalAdmissionClaim
    ) -> Bool {
        let ownsMutationBoundary = mcpSessionTargetDiscardAuthorityIsCurrent(target)
            || retiringMCPSessionTargetDiscardSessionIDByRecoveryID[recoveryID] == target.sessionID
        return pendingMCPSessionTargetDiscards[recoveryID]?.target.discardAuthorityID == target.discardAuthorityID
            && ownsMutationBoundary
            && claim.state != .complete
            && claim.state != .accepted
    }

    private func capturePendingMCPSessionTargetDiscardArtifacts(recoveryID: UUID) async {
        guard var pending = pendingMCPSessionTargetDiscards[recoveryID],
              let sessionID = pending.target.sessionID
        else { return }
        if let store = workspaceFileContextStore {
            pending.worktreeOwnershipToken = await store.currentSessionWorktreeOwnershipToken(ownerID: sessionID)
        }
        pendingMCPSessionTargetDiscards[recoveryID] = pending
    }

    private func provisionalTargetStillOwnsCanonicalRecovery(
        _ target: MCPSessionTarget,
        claim: AgentProvisionalAdmissionClaim
    ) -> Bool {
        let identity = claim.identity
        return claim.state == .provisional
            && identity.tabID == target.tabID
            && identity.sessionID == target.sessionID
            && mcpSessionTargetDiscardAuthorityIsCurrent(target)
            && outstandingProvisionalMCPSessionTargetMatches(target)
    }

    private func detachProvisionalMCPSessionTarget(_ target: MCPSessionTarget) async {
        guard let claim = target.recoveryClaim,
              let sessionID = target.sessionID,
              let runtimeIdentity = provisionalRuntimeTargetIdentityByRecoveryID[
                  claim.identity.recoveryID
              ],
              runtimeIdentity.lifecycleIdentity == target.lifecycleIdentity,
              let session = sessions[target.tabID],
              ObjectIdentifier(session) == runtimeIdentity.sessionObjectIdentifier,
              agentSessionLifecycleIdentity(
                  tabID: target.tabID,
                  expectedSessionID: sessionID
              ) == runtimeIdentity.lifecycleIdentity
        else { return }
        let originatingScope = runtimeSessionStore
        let originatingMCP = mcpRuntime
        let runAttempt = session.activeRunOwnership
        func stillOwnsRuntime() -> Bool {
            runtimeSessionStore === originatingScope && sessions[target.tabID] === session
                && agentSessionLifecycleIdentity(tabID: target.tabID, expectedSessionID: sessionID) == runtimeIdentity.lifecycleIdentity
                && (session.activeRunOwnership == nil || session.activeRunOwnership == runAttempt)
        }
        originatingMCP.mcpRemoveAgentRunOracleReviewContexts(sessionID: sessionID)
        if session.runState.isActive {
            await runService.cancelRun(
                tabID: target.tabID,
                session: session,
                intent: .runtimeShutdown,
                completion: .terminalTeardownCompleted
            )
            guard stillOwnsRuntime() else { return }
        }
        cancelPersistedLoad(for: session)
        session.cancelEphemeralRuntimeState()
        session.derivedTranscriptRefreshGeneration &+= 1
        session.derivedTranscriptRefreshTask?.cancel()
        session.derivedTranscriptRefreshTask = nil
        session.pendingDerivedTranscriptRefreshReason = nil
        guard stillOwnsRuntime() else { return }
        if let context = session.mcpControlContext, context.sessionID == sessionID {
            _ = await originatingMCP.deactivateControlContext(
                session: session, expectedContext: context,
                approvalStore: applyEditsApprovalStore, cleanupRegistration: true
            )
            guard stillOwnsRuntime() else { return }
        }
        await cleanupLegacyMCPRunRoutingIfPresent(
            boundSessionID: sessionID,
            liveSession: session,
            reason: "provisional_admission_recovery"
        )
        guard stillOwnsRuntime() else { return }
        sessions.removeValue(forKey: target.tabID)
        guard runtimeSessionStore === originatingScope, sessions[target.tabID] == nil else { return }
        if pendingTabIDForLoad == target.tabID {
            pendingTabIDForLoad = nil
        }
        if activeSessionLoadInProgressTabID == target.tabID {
            activeSessionLoadInProgressTabID = nil
        }
        removePendingUIRefresh(for: target.tabID)
        tabsWithActiveAgentRun.remove(target.tabID)
        mcpControlledTabIDs.remove(target.tabID)
        if provisionalParentSessionIDBySessionID[sessionID] != nil {
            provisionalParentSessionIDBySessionID.removeValue(forKey: sessionID)
        }
    }

    private func finishProvisionalMCPSessionTargetArtifacts(
        recoveryID: UUID,
        target: MCPSessionTarget,
        claim: AgentProvisionalAdmissionClaim
    ) async -> MCPSessionTargetDiscardResult {
        guard claim.state == .workspaceRecovered,
              let sessionID = target.sessionID,
              let workspaceManager,
              let workspace = workspaceManager.workspace(withID: claim.identity.workspaceID),
              let pending = pendingMCPSessionTargetDiscards[recoveryID]
        else { return claim.state == .complete ? .complete : .retainedForRetry }

        guard !provisionalArtifactsHaveSuccessor(pending, sessionID: sessionID) else {
            claim.markComplete()
            return .complete
        }

        @MainActor func recoveryStillOwnsArtifacts() -> Bool {
            guard pendingMCPSessionTargetDiscardIsCurrent(
                recoveryID: recoveryID,
                target: target,
                claim: claim
            ), let current = pendingMCPSessionTargetDiscards[recoveryID],
            !provisionalArtifactsHaveSuccessor(current, sessionID: sessionID)
            else {
                claim.markComplete()
                return false
            }
            return true
        }

        if bindingOnlyMCPSessionTargetRecoveryIDs.contains(recoveryID) {
            do {
                try await AgentSessionDeletionOrigin.currentTaskLocal.withValue(.automaticDiscard) {
                    try await agentSessionDeleter(sessionID, workspace)
                }
            } catch {
                return .retainedForRetry
            }
            guard recoveryStillOwnsArtifacts() else { return .complete }
        } else if target.origin == .createdNewTab {
            let failures = await AgentSessionDeletionOrigin.currentTaskLocal.withValue(.automaticDiscard) {
                await agentSessionsBatchDeleter([target.tabID], workspace)
            }
            guard failures[target.tabID] == nil else { return .retainedForRetry }
            guard recoveryStillOwnsArtifacts() else { return .complete }
        }

        if let token = pending.worktreeOwnershipToken,
           let store = workspaceFileContextStore
        {
            _ = await store.releaseSessionWorktreeOwnership(ifOwnedBy: token)
            guard recoveryStillOwnsArtifacts() else { return .complete }
        }

        if sessionIndexStore.sessionIndexOwner?.workspaceID == claim.identity.workspaceID,
           let provisionalIndexEntry = pending.provisionalIndexEntry,
           ownerValidatedSessionIndex[sessionID] == provisionalIndexEntry
        {
            if target.origin == .createdForSessionResume,
               let restoreEntry = target.discardRestoreIndexEntry
            {
                applyLocalSessionIndexUpsert(restoreEntry)
            } else {
                removeSessionIndex(sessionID: sessionID)
            }
        }
        claim.markComplete()
        if let discardAuthorityID = target.discardAuthorityID {
            releaseMCPSessionTargetDiscardAuthority(
                discardAuthorityID,
                sessionID: sessionID
            )
        }
        return .complete
    }

    private func provisionalArtifactsHaveSuccessor(
        _ pending: PendingMCPSessionTargetDiscard,
        sessionID: UUID
    ) -> Bool {
        if sessions.values.contains(where: { $0.activeAgentSessionID == sessionID }) {
            return true
        }
        let workspaces = workspaceManager?.workspaces
            ?? lastKnownWorkspaceSnapshot.map { [$0] }
            ?? []
        if workspaces.contains(where: { workspace in
            workspace.composeTabs.contains(where: { $0.activeAgentSessionID == sessionID })
                || workspace.stashedTabs.contains(where: { $0.tab.activeAgentSessionID == sessionID })
        }) {
            return true
        }
        if let currentIndexEntry = ownerValidatedSessionIndex[sessionID] {
            return currentIndexEntry != pending.provisionalIndexEntry
        }
        return false
    }

    private func mcpDiscardClaimlessSessionTarget(_ target: MCPSessionTarget) async {
        if let sessionID = target.sessionID {
            await releaseSessionWorktreeOwnership(sessionID: sessionID)
            mcpRuntime.mcpRemoveAgentRunOracleReviewContexts(sessionID: sessionID)
            await mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
            if let entry = ownerValidatedSessionIndex[sessionID], entry.tabID == target.tabID {
                if target.origin == .createdForSessionResume,
                   let restoreEntry = target.discardRestoreIndexEntry
                {
                    applyLocalSessionIndexUpsert(restoreEntry)
                } else {
                    removeSessionIndex(sessionID: sessionID)
                }
            }
        }
        sessions.removeValue(forKey: target.tabID)
        tabsWithActiveAgentRun.remove(target.tabID)
        mcpControlledTabIDs.remove(target.tabID)
        await AgentSessionDeletionOrigin.currentTaskLocal.withValue(.automaticDiscard) {
            await promptManager?.closeComposeTab(target.tabID)
        }
    }

    func mcpDeactivateControlContext(
        sessionID: UUID,
        cleanupSessionStore: Bool = false
    ) async {
        mcpRuntime.mcpRemoveAgentRunOracleReviewContexts(sessionID: sessionID)
        guard let session = mcpRuntime.controlSessionForTeardown(sessionID: sessionID),
              let context = session.mcpControlContext,
              context.sessionID == sessionID
        else {
            return
        }

        await mcpRuntime.deactivateControlContext(
            session: session, expectedContext: context,
            approvalStore: applyEditsApprovalStore, cleanupRegistration: cleanupSessionStore
        )
    }

    /// Failed resume attempts may release only the activation they created.
    /// Detach local ownership before suspension; later cleanup names the exact
    /// registration, so it cannot clear a successor installed while awaiting.
    func mcpDeactivateOwnedControlContext(
        sessionID: UUID,
        expectedContext: AgentMCPControlContext
    ) async -> Bool {
        guard let session = mcpRuntime.controlSessionForTeardown(sessionID: sessionID),
              let context = session.mcpControlContext,
              context.writerIdentity == expectedContext.writerIdentity,
              context.activationID == expectedContext.activationID,
              context.registration == expectedContext.registration,
              !session.runState.isActive
        else { return false }
        return await mcpRuntime.deactivateControlContext(
            session: session, expectedContext: context,
            approvalStore: applyEditsApprovalStore, cleanupRegistration: true, requireInactive: true
        )
    }

    @discardableResult
    func mcpCleanupReactivatedControlContextIfCurrent(
        sessionID: UUID,
        activationID: UUID,
        registration: AgentRunSessionStore.Registration,
        reactivatedTarget: MCPSessionTarget?
    ) async -> Bool {
        guard let session = mcpRuntime.controlSessionForTeardown(sessionID: sessionID),
              let context = session.mcpControlContext,
              context.sessionID == sessionID,
              context.activationID == activationID,
              context.registration == registration
        else {
            return false
        }
        await mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
        if let reactivatedTarget {
            await mcpDiscardSessionTarget(reactivatedTarget)
        }
        return true
    }

    private func withMCPWorkflowOverride<T>(
        session: TabSession,
        workflow: AgentWorkflowDefinition?,
        operation: () throws -> T
    ) rethrows -> T {
        let previousWorkflow = session.selectedWorkflow
        let previousSelectedWorkflow = selectedWorkflow
        session.selectedWorkflow = workflow
        if session.tabID == currentTabID {
            selectedWorkflow = workflow
        }
        defer {
            session.selectedWorkflow = previousWorkflow
            if session.tabID == currentTabID {
                selectedWorkflow = previousSelectedWorkflow
            }
        }
        return try operation()
    }

    /// Awaits the Codex send acknowledgement and either returns the resolved delivery type
    /// or throws an MCP error if the send was dropped, stale, cancelled, or timed out.
    private func awaitCodexSteerAck(
        session: TabSession,
        attemptID: UUID
    ) async throws -> MCPInstructionDispatch {
        let state = await session.codexSteerAckTracker.awaitTerminalState(attemptID: attemptID)
        switch state {
        case .durablyQueued:
            return .queuedFollowUp
        case .steerAccepted, .startAccepted, .controlAccepted:
            return .dispatchedCodexTurn
        case .cancelled:
            if Task.isCancelled {
                throw CancellationError()
            }
            throw MCPError.invalidParams(
                state.failureDescriptionForMCP ?? "Codex steer was cancelled before it reached the active run."
            )
        case .failed, .stale, .timedOut:
            throw MCPError.internalError(
                state.failureDescriptionForMCP ?? "Codex steer was not confirmed by the provider."
            )
        }
    }

    private struct ActiveRunSteeringOriginIdentity: Equatable {
        let tabID: UUID
        let runID: UUID
        let runAttemptID: UUID?
    }

    private func activeRunSteeringOriginIdentity(
        for session: TabSession
    ) -> ActiveRunSteeringOriginIdentity? {
        guard let runID = session.runID else { return nil }
        return ActiveRunSteeringOriginIdentity(
            tabID: session.tabID,
            runID: runID,
            runAttemptID: session.activeRunAttemptID
        )
    }

    private func validatedSteeringOriginRunID(
        _ identity: ActiveRunSteeringOriginIdentity,
        session: TabSession
    ) -> UUID? {
        guard sessions[identity.tabID] === session,
              session.runState.isActive,
              session.runID == identity.runID,
              session.activeRunAttemptID == identity.runAttemptID
        else { return nil }
        return identity.runID
    }

    private struct MCPActiveDispatchWakeIdentity: Equatable {
        let tabID: UUID
        let sessionID: UUID
        let activationID: UUID
        let registration: AgentRunSessionStore.Registration
        let runID: UUID?
        let runAttemptID: UUID?
        let codexControllerInstanceID: ObjectIdentifier?
        let codexControllerGeneration: UUID?
        let claudeControllerInstanceID: ObjectIdentifier?
        let acpControllerInstanceID: ObjectIdentifier?
    }

    private func mcpActiveDispatchWakeIdentity(
        for session: TabSession,
        sessionID: UUID
    ) -> MCPActiveDispatchWakeIdentity? {
        guard let context = session.mcpControlContext,
              context.sessionID == sessionID
        else { return nil }
        return MCPActiveDispatchWakeIdentity(
            tabID: session.tabID,
            sessionID: sessionID,
            activationID: context.activationID,
            registration: context.registration,
            runID: session.runID,
            runAttemptID: session.activeRunAttemptID,
            codexControllerInstanceID: session.codexController.map(ObjectIdentifier.init),
            codexControllerGeneration: session.codexControllerGeneration,
            claudeControllerInstanceID: session.claudeController.map(ObjectIdentifier.init),
            acpControllerInstanceID: session.acpController.map(ObjectIdentifier.init)
        )
    }

    private func mcpActiveDispatchWakeIdentityMatches(
        _ identity: MCPActiveDispatchWakeIdentity,
        session: TabSession
    ) -> Bool {
        guard sessions[identity.tabID] === session,
              session.runState.isActive,
              let context = session.mcpControlContext
        else { return false }
        return context.sessionID == identity.sessionID
            && context.activationID == identity.activationID
            && context.registration == identity.registration
            && session.runID == identity.runID
            && session.activeRunAttemptID == identity.runAttemptID
            && session.codexController.map(ObjectIdentifier.init) == identity.codexControllerInstanceID
            && session.codexControllerGeneration == identity.codexControllerGeneration
            && session.claudeController.map(ObjectIdentifier.init) == identity.claudeControllerInstanceID
            && session.acpController.map(ObjectIdentifier.init) == identity.acpControllerInstanceID
    }

    private func mcpActiveInstructionDispatchPlan(for session: TabSession) -> MCPActiveInstructionDispatchPlan {
        switch activeProviderSteeringRoute(for: session) {
        case .claudeNativeInterrupt:
            return MCPActiveInstructionDispatchPlan(
                delivery: .queuedClaudeInterrupt,
                codexAttemptID: nil,
                signalsDeliveryAfterDispatch: false
            )
        case .acpPrompt:
            return MCPActiveInstructionDispatchPlan(
                delivery: .queuedACPInterrupt,
                codexAttemptID: nil,
                signalsDeliveryAfterDispatch: false
            )
        case nil:
            break
        }
        if session.selectedAgent == .codexExec {
            return MCPActiveInstructionDispatchPlan(
                delivery: .dispatchedCodexTurn,
                codexAttemptID: session.codexSteerAckTracker.beginAttempt(),
                signalsDeliveryAfterDispatch: true
            )
        }
        return MCPActiveInstructionDispatchPlan(
            delivery: .queuedFollowUp,
            codexAttemptID: nil,
            signalsDeliveryAfterDispatch: true
        )
    }

    private func wakeMCPWaitersForActiveDispatch(
        delivery: MCPInstructionDispatch,
        session: TabSession,
        sessionID: UUID,
        steeringMessage: String,
        expectedIdentity: MCPActiveDispatchWakeIdentity? = nil
    ) async -> Bool {
        guard delivery.isActiveRunDispatch else { return false }
        let runIDToWake = expectedIdentity?.runID ?? session.runID
        if let runID = runIDToWake,
           let mcpServer
        {
            await mcpServer.wakeAgentRunWaitersOwnedByActiveRun(
                runID: runID,
                source: "mcp-dispatch-parent-run",
                steeringMessage: steeringMessage,
                steeringOriginRunID: { [weak self, weak session] in
                    guard let self,
                          let session,
                          let expectedIdentity,
                          mcpActiveDispatchWakeIdentityMatches(expectedIdentity, session: session)
                    else { return nil }
                    return expectedIdentity.runID
                },
                publicationForSessionID: { [publication = mcpRuntime] childSessionID in
                    publication.waitPublication(sessionID: childSessionID)
                }
            )
        }
        if let expectedIdentity,
           !mcpActiveDispatchWakeIdentityMatches(expectedIdentity, session: session)
        {
            Self.steeringDebugLog("[AgentRunSteeringWake] skip current wake: active dispatch identity changed after parent wake sessionID=\(sessionID)")
            return false
        }
        await wakeCurrentMCPWaitersForSteeringRequest(
            for: session,
            steeringMessage: steeringMessage,
            steeringOriginRunID: expectedIdentity?.runID
        )
        await Task.yield()
        Self.steeringDebugLog("[AgentRunSteeringWake] mcpDispatch yielded after steering wake sessionID=\(sessionID)")
        return true
    }

    #if DEBUG
        func test_wakeMCPWaitersForActiveDispatch(
            delivery: MCPInstructionDispatch,
            session: TabSession,
            sessionID: UUID,
            steeringMessage: String
        ) async -> Bool {
            let expectedIdentity = mcpActiveDispatchWakeIdentity(
                for: session,
                sessionID: sessionID
            )
            return await wakeMCPWaitersForActiveDispatch(
                delivery: delivery,
                session: session,
                sessionID: sessionID,
                steeringMessage: steeringMessage,
                expectedIdentity: expectedIdentity
            )
        }
    #endif

    private func signalMCPInstructionDeliveredIfIdentityMatches(
        for session: TabSession,
        expectedIdentity: MCPActiveDispatchWakeIdentity?
    ) async -> Bool {
        if let expectedIdentity,
           !mcpActiveDispatchWakeIdentityMatches(expectedIdentity, session: session)
        {
            Self.steeringDebugLog("[AgentRunSteeringWake] skip instruction-delivered signal: active dispatch identity changed sessionID=\(expectedIdentity.sessionID)")
            return false
        }
        await mcpRuntime.signalMCPInstructionDelivered(for: session)
        return true
    }

    private func startQueuedProviderSteeringForMCPDispatch(
        delivery: MCPInstructionDispatch,
        session: TabSession
    ) async throws {
        switch delivery {
        case .queuedClaudeInterrupt:
            let queueStarted = await runService.submitQueuedClaudeSteeringIfSupported(session: session)
            guard queueStarted else {
                throw MCPError.internalError(
                    "Claude steer could not be queued because the run is no longer ready for interruption."
                )
            }
        case .queuedACPInterrupt:
            let queueStarted = await runService.submitQueuedACPSteeringIfSupported(session: session)
            guard queueStarted else {
                throw MCPError.internalError(
                    "ACP steer could not be queued because the run is no longer ready for interruption."
                )
            }
        default:
            break
        }
    }

    func mcpDispatchInstruction(
        sessionID: UUID,
        text: String,
        allowStartingRun: Bool,
        workflow: AgentWorkflowDefinition? = nil,
        nativePreparedTurn: NativeSlashPreparedUserTurn? = nil,
        preserveRoutedInitialEffort: Bool = false,
        preserveRequestedReasoningEffort: Bool = false,
        remoteAttachments: [AgentFileAttachment]? = nil,
        remoteInterviewFirst: Bool? = nil,
        validateInitialStart: (@MainActor () throws -> Void)? = nil
    ) async throws -> MCPInstructionDispatch {
        guard let originalWriter = mcpRuntime.controlledWriter(sessionID: sessionID),
              originalWriter.ownsPersistentClaim, !originalWriter.scope.isRetiring
        else {
            throw MCPError.invalidParams("The requested agent run is no longer active.")
        }
        let session = originalWriter.session
        func requireOriginalDispatchWriter() throws {
            // Control registration may outlive a restoration retry on the same claim.
            // Keep that provenance, while the separate binding/admission checks qualify this turn.
            guard originalWriter.ownsPersistentClaim, !originalWriter.scope.isRetiring,
                  mcpRuntime.controlledWriter(sessionID: sessionID)?.identity == originalWriter.identity
            else { throw MCPError.invalidParams("The session changed while choosing effort. Retry the turn.") }
        }
        if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        try validateInitialStart?()
        try requireOriginalDispatchWriter()
        let dispatchBindingToken = session.currentRestorationBindingToken
        guard session.autoEffortJudgmentID == nil else {
            throw MCPError.invalidParams("Auto effort is already choosing effort for this session. Retry after that turn starts.")
        }
        try Task.checkCancellation()
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty || remoteAttachments?.isEmpty == false else {
            throw MCPError.invalidParams("message is required.")
        }
        if let interaction = mcpRuntime.mcpPendingInteraction(for: session),
           interaction.kind != .instruction
        {
            throw MCPError.invalidParams(
                "The run is waiting on \(interaction.kind.rawValue). Use agent_run.respond instead."
            )
        }

        // Preserve Model Router's effort on a router-owned first start. Auto effort may
        // judge other first starts and settled follow-ups; active steering keeps its effort.
        let judgesUserTurn = AutoEffortModelPolicy.shouldJudgeMCPUserTurn(
            isEnabled: !preserveRequestedReasoningEffort && modelRouterSettingsStore.autoEffortEnabled(),
            startsNewRun: allowStartingRun && !session.runState.isActive
                && !(session.runState == .waitingForUser && session.instructionContinuation != nil),
            hasPriorUserTurn: session.hasSentFirstMessage,
            isNativePreparedTurn: nativePreparedTurn != nil,
            preserveRoutedInitialEffort: preserveRoutedInitialEffort
        )
        let autoEffortChoice = judgesUserTurn
            ? await chooseAutoEffortForUserTurn(text: trimmedText, session: session, workflow: workflow, isCurrent: {
                originalWriter.ownsPersistentClaim && !originalWriter.scope.isRetiring
                    && mcpRuntime.controlledWriter(sessionID: sessionID)?.identity == originalWriter.identity
                    && session.currentRestorationBindingToken == dispatchBindingToken
            })
            : nil
        let autoEffortSelection = autoEffortChoice?.selection
        try Task.checkCancellation()
        try requireOriginalDispatchWriter()
        guard session.currentRestorationBindingToken == dispatchBindingToken
        else {
            throw MCPError.invalidParams("The session changed while choosing effort. Retry the turn.")
        }
        if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        try validateInitialStart?()
        try requireOriginalDispatchWriter()

        // Classify after the async judgment: a composer turn may have started the run
        // while Jev was deciding. In that case this MCP message is steering, not a
        // second start, and the now-stale effort choice is not applied.
        var delivery: MCPInstructionDispatch
        let codexAttemptID: UUID?
        let signalsDeliveryAfterDispatch: Bool
        if session.runState == .waitingForUser, session.instructionContinuation != nil {
            delivery = .deliveredIntoWaitingContinuation
            codexAttemptID = nil
            signalsDeliveryAfterDispatch = false
        } else if session.runState.isActive {
            let plan = mcpActiveInstructionDispatchPlan(for: session)
            delivery = plan.delivery
            codexAttemptID = plan.codexAttemptID
            signalsDeliveryAfterDispatch = plan.signalsDeliveryAfterDispatch
        } else {
            guard allowStartingRun else {
                throw MCPError.invalidParams("The run is not active. Use agent_run.start to begin a new run.")
            }
            delivery = .startedRun
            codexAttemptID = nil
            signalsDeliveryAfterDispatch = false
        }
        if remoteAttachments?.isEmpty == false, delivery != .startedRun {
            throw MCPError.invalidParams("Wait for the current run to finish before sending attachments.")
        }
        if remoteInterviewFirst == true, delivery != .startedRun {
            throw MCPError.invalidParams("Interview first is only available when starting a new chat.")
        }
        let submittedAutoEffortSelection = delivery == .startedRun ? autoEffortSelection : nil
        let submittedAutoEffortAudit = delivery == .startedRun
            ? autoEffortChoice?.audit
            : autoEffortChoice?.audit.discardedAfterMCPReclassification()

        let activeDispatchWakeIdentity = delivery.isActiveRunDispatch
            ? mcpActiveDispatchWakeIdentity(for: session, sessionID: sessionID)
            : nil
        let ackCancellationTarget = codexAttemptID.map {
            (tracker: session.codexSteerAckTracker, attemptID: $0)
        }
        return try await withTaskCancellationHandler {
            defer {
                if Task.isCancelled, let codexAttemptID {
                    session.codexSteerAckTracker.cancel(attemptID: codexAttemptID)
                }
            }

            var submission: UserTurnSubmissionResult
            var pendingSwitchSubmission: Task<UserTurnSubmissionResult, Never>?
            session.isMCPInstructionDispatchInProgress = true
            defer {
                session.isMCPInstructionDispatchInProgress = false
            }
            submission = withMCPWorkflowOverride(session: session, workflow: workflow) {
                if let nativePreparedTurn {
                    return submitPreparedUserTurn(
                        tabID: session.tabID,
                        session: session,
                        trimmedText: trimmedText,
                        attachmentsToSend: [],
                        taggedFilesToSend: [],
                        activeWorkflow: nativePreparedTurn.bubbleWorkflow,
                        nativePreparedTurn: nativePreparedTurn,
                        codexAttemptID: codexAttemptID,
                        autoEffortAudit: submittedAutoEffortAudit,
                        isLocalComposerInput: false,
                        remoteInterviewFirst: remoteInterviewFirst,
                        scheduledProviderSwitchSubmission: { pendingSwitchSubmission = $0 }
                    )
                }
                return submitUserTurn(
                    text: trimmedText,
                    tabID: session.tabID,
                    codexAttemptID: codexAttemptID,
                    autoEffortSelection: submittedAutoEffortSelection,
                    autoEffortAudit: submittedAutoEffortAudit,
                    isLocalComposerInput: false,
                    remoteAttachments: remoteAttachments,
                    remoteInterviewFirst: remoteInterviewFirst,
                    scheduledProviderSwitchSubmission: { pendingSwitchSubmission = $0 }
                )
            }
            if let pendingSwitchSubmission {
                submission = await withTaskCancellationHandler { await pendingSwitchSubmission.value } onCancel: { pendingSwitchSubmission.cancel() }
            }
            switch submission {
            case .submitted:
                if let submittedAutoEffortSelection {
                    recordSubmittedAutoEffort(submittedAutoEffortSelection, for: session)
                }
                Self.steeringDebugLog("[AgentRunSteeringWake] mcpDispatch submitted sessionID=\(sessionID) delivery=\(delivery.rawValue) runState=\(session.runState.rawValue) isActiveDispatch=\(delivery.isActiveRunDispatch) runID=\(String(describing: session.runID))")
                if let codexAttemptID {
                    try await startQueuedProviderSteeringForMCPDispatch(delivery: delivery, session: session)
                    session.codexSteerAckTracker.authorizeDispatch(attemptID: codexAttemptID)
                    delivery = try await awaitCodexSteerAck(session: session, attemptID: codexAttemptID)
                    let didWake: Bool
                    if let activeDispatchWakeIdentity {
                        didWake = await wakeMCPWaitersForActiveDispatch(
                            delivery: delivery,
                            session: session,
                            sessionID: sessionID,
                            steeringMessage: trimmedText,
                            expectedIdentity: activeDispatchWakeIdentity
                        )
                    } else {
                        Self.steeringDebugLog("[AgentRunSteeringWake] skip wake: active Codex dispatch had no captured identity sessionID=\(sessionID)")
                        didWake = false
                    }
                    if didWake, delivery.signalsMCPDeliveryAfterDispatch {
                        _ = await signalMCPInstructionDeliveredIfIdentityMatches(
                            for: session,
                            expectedIdentity: activeDispatchWakeIdentity
                        )
                    }
                } else {
                    if delivery == .queuedClaudeInterrupt {
                        _ = await wakeMCPWaitersForActiveDispatch(
                            delivery: delivery,
                            session: session,
                            sessionID: sessionID,
                            steeringMessage: trimmedText,
                            expectedIdentity: activeDispatchWakeIdentity
                        )
                    }
                    try await startQueuedProviderSteeringForMCPDispatch(delivery: delivery, session: session)
                    if delivery.isActiveRunDispatch, delivery != .queuedClaudeInterrupt {
                        _ = await wakeMCPWaitersForActiveDispatch(
                            delivery: delivery,
                            session: session,
                            sessionID: sessionID,
                            steeringMessage: trimmedText,
                            expectedIdentity: activeDispatchWakeIdentity
                        )
                    }
                    if signalsDeliveryAfterDispatch {
                        await mcpRuntime.signalMCPInstructionDelivered(for: session)
                    }
                }
                mcpRuntime.handleObservedMCPStateChange(for: session)
                return delivery
            case let .blocked(message):
                if let codexAttemptID {
                    session.codexSteerAckTracker.cancel(attemptID: codexAttemptID)
                }
                throw MCPError.invalidParams(message.isEmpty ? "Unable to deliver the instruction." : message)
            }
        } onCancel: {
            guard let ackCancellationTarget else { return }
            Task { @MainActor in
                ackCancellationTarget.tracker.cancel(attemptID: ackCancellationTarget.attemptID)
            }
        }
    }

    func applyBoundInteractionResponse(
        kind: AgentRunMCPSnapshot.Interaction.Kind,
        interactionID: UUID,
        payload: MCPInteractionResponsePayload,
        command: AgentSessionRuntimeStore.Command,
        validateResolution: ((AgentPendingInteractionResolution) throws -> Void)? = nil
    ) throws {
        let session = command.writer.session
        let resolution = try interactionRuntime.mcpPendingInteractionResolution(
            for: session, kind: kind, interactionID: interactionID, payload: payload
        )
        try validateResolution?(resolution)
        try interactionRuntime.applyPendingInteractionResolution(resolution, command: command)
        mcpRuntime.handleObservedMCPStateChange(for: session)
    }

    func mcpResolvePendingInteraction(
        sessionID: UUID,
        interactionID: UUID,
        payload: MCPInteractionResponsePayload,
        workflow: AgentWorkflowDefinition? = nil
    ) async throws -> MCPInstructionDispatch? {
        guard let session = mcpRuntime.controlledWriter(sessionID: sessionID)?.session,
              let command = try runtimeCommand(sessionID: sessionID), command.writer.session === session
        else {
            throw MCPError.invalidParams("The requested agent run is no longer active.")
        }

        return try await interactionRuntime.resolveMCPResponse(command: command, interactionID: interactionID, payload: payload) { text in
            try await mcpDispatchInstruction(sessionID: sessionID, text: text, allowStartingRun: false, workflow: workflow)
        }
    }

    typealias PendingInteractionResolution = AgentPendingInteractionResolution

    // MARK: - End MCP Control Plane

    private nonisolated static func transcriptPresentationMetadata(
        from visibleRows: [AgentChatItem],
        workingBlocks: [AgentTranscriptRenderBlock],
        transcript: AgentTranscript,
        runState: AgentSessionRunState
    ) -> AgentTranscriptPresentationMetadata {
        let (activeContextBuilderCallID, activeContextBuilderResultID) = activeContextBuilderItems(in: visibleRows)
        let mostRecentEditID = visibleRows.last(where: { item in
            guard item.kind == .toolResult,
                  let toolName = normalizedToolCardName(item.toolName)
            else {
                return false
            }
            return toolName == "apply_edits" || toolName == "apply_patch"
        })?.id
        var recentAssistantItemIDs = Set(
            visibleRows
                .filter { $0.kind == .assistant || $0.kind == .assistantInline }
                .suffix(2)
                .map(\.id)
        )
        if runState.isActive,
           let previousTurn = transcript.turns.dropLast().last
        {
            let previousTurnConclusionAssistantID = previousTurn.conclusionActivityID
                ?? previousTurn.allActivities.reversed().first(where: { activity in
                    activity.itemKind == .assistant || activity.itemKind == .assistantInline
                })?.id
            if let previousTurnConclusionAssistantID {
                recentAssistantItemIDs.insert(previousTurnConclusionAssistantID)
            }
        }
        let latestUserMessageID = visibleRows.last(where: { $0.kind == .user })?.id
        let dynamicSummaryLockTargetTurnID: UUID? = {
            guard runState.isActive,
                  let latestTurn = transcript.turns.last else { return nil }
            let hasToolActivity = latestTurn.allActivities.contains {
                $0.itemKind == .toolCall || $0.itemKind == .toolResult
            }
            let hasDynamicSummaryBlock = workingBlocks.contains {
                $0.turnID == latestTurn.id && ($0.kind == .activityCluster || $0.kind == .groupedHistory)
            }
            guard hasToolActivity || hasDynamicSummaryBlock else { return nil }
            return latestTurn.id
        }()
        return .init(
            latestUserMessageID: latestUserMessageID,
            latestTurnID: transcript.turns.last?.id,
            dynamicSummaryLockTargetTurnID: dynamicSummaryLockTargetTurnID,
            recentAssistantItemIDs: recentAssistantItemIDs,
            activeContextBuilderCallItemID: activeContextBuilderCallID,
            activeContextBuilderResultItemID: activeContextBuilderResultID,
            mostRecentEditItemID: mostRecentEditID
        )
    }

    private func transcriptPresentationSnapshot(
        from session: TabSession,
        revision: Int
    ) -> AgentTranscriptPresentationSnapshot {
        let visibleProjection = session.transcriptProjection
        let workingProjection = session.workingTranscriptProjection
        let archivedHistoryState = session.archivedTranscriptSnapshot.historyState
        let nextVisibleBlocks = visibleProjection.archivedBlocks + visibleProjection.workingBlocks
        let nextVisibleRows = visibleProjection.archivedRows + visibleProjection.workingRows
        let isCapped = archivedHistoryState.hasArchivedHistory && !session.isCompressedHistoryRevealed
        return .init(
            tabID: session.tabID,
            revision: revision,
            visibleBlocks: nextVisibleBlocks,
            workingBlocks: workingProjection.workingBlocks,
            visibleRows: nextVisibleRows,
            workingRows: workingProjection.workingRows,
            rowAnchorIndex: visibleProjection.rowAnchorIndex,
            anchorBlockIndex: visibleProjection.anchorBlockIndex,
            archivedHistoryState: archivedHistoryState,
            isCompressedHistoryRevealed: session.isCompressedHistoryRevealed,
            isTranscriptWindowExpanded: session.isTranscriptWindowExpanded,
            isWindowCappedWhileActive: isCapped,
            bindingsHydrated: session.authoritativeHydratedBindingTransitionGeneration != nil,
            hydratedPersistentBinding: session.authoritativeHydratedBinding,
            hydratedBindingTransitionGeneration: session.authoritativeHydratedBindingTransitionGeneration,
            performanceSnapshot: session.transcriptPerformanceSnapshot,
            metadata: Self.transcriptPresentationMetadata(
                from: nextVisibleRows,
                workingBlocks: workingProjection.workingBlocks,
                transcript: session.transcript,
                runState: session.runState
            ),
            rawToolResultPayloadRenderRevisionByItemID: session.rawToolResultPayloadRenderRevisionByItemID
        )
    }

    private func loadingTranscriptPresentationSnapshot(tabID: UUID?, revision: Int) -> AgentTranscriptPresentationSnapshot {
        AgentTranscriptPresentationSnapshot(
            tabID: tabID,
            revision: revision,
            bindingsHydrated: false
        )
    }

    private func publishLoadingTranscriptPresentation(tabID: UUID?) {
        let currentSnapshot = activeTranscriptPresentation
        let isDuplicateLoadingSnapshot = currentSnapshot.tabID == tabID
            && !currentSnapshot.bindingsHydrated
            && currentSnapshot.visibleBlocks.isEmpty
            && currentSnapshot.workingBlocks.isEmpty
            && currentSnapshot.visibleRows.isEmpty
            && currentSnapshot.workingRows.isEmpty
            && currentSnapshot.archivedHistoryState == .empty
        // A loading frame is no scope's committed projection (§4.1).
        let hadContentScope = activeTranscriptPresentationScope != nil
        activeTranscriptPresentationScope = nil
        guard !isDuplicateLoadingSnapshot else {
            if hadContentScope, !isActiveUISyncSuppressed {
                syncTranscriptUIState()
            }
            return
        }

        activeTranscriptPresentation = loadingTranscriptPresentationSnapshot(
            tabID: tabID,
            revision: currentSnapshot.revision &+ 1
        )
    }

    private var allowsHeadlessActiveTranscriptBindingPublication: Bool {
        #if DEBUG
            if test_currentTabIDOverride != nil {
                return false
            }
        #endif
        return promptManager == nil
    }

    /// Presentation eligibility is separate from runtime transcript materialization. A sidebar
    /// that has moved to another saved conversation must not display this writer's old rows.
    /// The loaded-state exception is reserved for cancelled local source-drift projection (§4.3).
    private func canPresentDerivedTranscript(
        for session: TabSession,
        requiringLoadedPersistedState: Bool = true
    ) -> Bool {
        guard runtimeSessionStore.observation.canSynchronizeDerivedTranscript(
            for: session, requiringLoadedPersistedState: requiringLoadedPersistedState
        ) else { return false }
        if let binding = session.persistentSessionBindingIdentity,
           let workspaceManager,
           workspaceManager.activeAgentSessionID(forTabID: session.tabID) != binding.sessionID
        { return false }
        return true
    }

    /// Shared ownership predicate for work that may build or publish active transcript bindings.
    ///
    /// A session is active-owned when it is the current tab for this view model/window.
    /// Headless/test harness contexts without a prompt manager may also keep publishing the
    /// already-owned transcript presentation, preserving the existing publication fallback.
    func canBuildOrPublishActiveTranscriptBindings(for session: TabSession) -> Bool {
        guard canPresentDerivedTranscript(for: session) else { return false }
        if currentTabID == session.tabID {
            return true
        }
        guard allowsHeadlessActiveTranscriptBindingPublication else {
            return false
        }
        return activeTranscriptPresentation.tabID == nil
            || activeTranscriptPresentation.tabID == session.tabID
    }

    @discardableResult
    private func publishTranscriptPresentation(from session: TabSession, forceRevision: Bool = false) -> Bool {
        let currentSnapshot = activeTranscriptPresentation
        let candidateSnapshot = transcriptPresentationSnapshot(
            from: session,
            revision: currentSnapshot.revision
        )
        let contentChanged = !candidateSnapshot.contentEqualsExcludingPerformance(currentSnapshot)
        #if DEBUG || EDIT_FLOW_PERF
            let performanceChanged = candidateSnapshot.performanceSnapshot != currentSnapshot.performanceSnapshot
        #else
            let performanceChanged = false
        #endif
        #if DEBUG
            if AgentTranscriptDebugInstrumentation.isEnabled {
                let candidateRowSemanticDigest = AgentTranscriptDebugInstrumentation.itemSemanticSignature(candidateSnapshot.visibleRows)
                let currentRowSemanticDigest = AgentTranscriptDebugInstrumentation.itemSemanticSignature(currentSnapshot.visibleRows)
                let candidateRowIdentityDigest = AgentTranscriptDebugInstrumentation.itemIdentitySignature(candidateSnapshot.visibleRows)
                let currentRowIdentityDigest = AgentTranscriptDebugInstrumentation.itemIdentitySignature(currentSnapshot.visibleRows)
                let candidateBlockSemanticDigest = AgentTranscriptDebugInstrumentation.blockSemanticSignature(candidateSnapshot.visibleBlocks)
                let currentBlockSemanticDigest = AgentTranscriptDebugInstrumentation.blockSemanticSignature(currentSnapshot.visibleBlocks)
                let candidateBlockIdentityDigest = AgentTranscriptDebugInstrumentation.blockIdentitySignature(candidateSnapshot.visibleBlocks)
                let currentBlockIdentityDigest = AgentTranscriptDebugInstrumentation.blockIdentitySignature(currentSnapshot.visibleBlocks)
                let candidateSemanticDigest = AgentTranscriptDebugInstrumentation.stableDigest([
                    candidateRowSemanticDigest,
                    candidateBlockSemanticDigest,
                    "archived=\(String(describing: candidateSnapshot.archivedHistoryState))",
                    "revealed=\(candidateSnapshot.isCompressedHistoryRevealed)",
                    "capped=\(candidateSnapshot.isWindowCappedWhileActive)",
                    "hydrated=\(candidateSnapshot.bindingsHydrated)",
                    "metadata=\(String(describing: candidateSnapshot.metadata))"
                ])
                let currentSemanticDigest = AgentTranscriptDebugInstrumentation.stableDigest([
                    currentRowSemanticDigest,
                    currentBlockSemanticDigest,
                    "archived=\(String(describing: currentSnapshot.archivedHistoryState))",
                    "revealed=\(currentSnapshot.isCompressedHistoryRevealed)",
                    "capped=\(currentSnapshot.isWindowCappedWhileActive)",
                    "hydrated=\(currentSnapshot.bindingsHydrated)",
                    "metadata=\(String(describing: currentSnapshot.metadata))"
                ])
                let candidateIdentityDigest = AgentTranscriptDebugInstrumentation.stableDigest([
                    candidateRowIdentityDigest,
                    candidateBlockIdentityDigest,
                    candidateSemanticDigest
                ])
                let currentIdentityDigest = AgentTranscriptDebugInstrumentation.stableDigest([
                    currentRowIdentityDigest,
                    currentBlockIdentityDigest,
                    currentSemanticDigest
                ])
                AgentTranscriptDebugInstrumentation.emitPresentationPublish(.init(
                    visibleRowCount: candidateSnapshot.visibleRows.count,
                    workingRowCount: candidateSnapshot.workingRows.count,
                    visibleBlockCount: candidateSnapshot.visibleBlocks.count,
                    workingBlockCount: candidateSnapshot.workingBlocks.count,
                    contentChanged: contentChanged,
                    performanceChanged: performanceChanged,
                    forceRevision: forceRevision,
                    willAssignSnapshot: contentChanged || performanceChanged || forceRevision,
                    willIncrementRevision: contentChanged || forceRevision,
                    semanticDigest: candidateSemanticDigest,
                    previousSemanticDigest: currentSemanticDigest,
                    identityDigest: candidateIdentityDigest,
                    previousIdentityDigest: currentIdentityDigest,
                    rowSemanticDigest: candidateRowSemanticDigest,
                    previousRowSemanticDigest: currentRowSemanticDigest,
                    rowIdentityDigest: candidateRowIdentityDigest,
                    previousRowIdentityDigest: currentRowIdentityDigest,
                    blockSemanticDigest: candidateBlockSemanticDigest,
                    previousBlockSemanticDigest: currentBlockSemanticDigest,
                    blockIdentityDigest: candidateBlockIdentityDigest,
                    previousBlockIdentityDigest: currentBlockIdentityDigest,
                    semanticNoOpPublishOpportunity: !contentChanged && (performanceChanged || forceRevision),
                    rowIdentityDrift: candidateRowSemanticDigest == currentRowSemanticDigest && candidateRowIdentityDigest != currentRowIdentityDigest,
                    blockIdentityDrift: candidateBlockSemanticDigest == currentBlockSemanticDigest && candidateBlockIdentityDigest != currentBlockIdentityDigest
                ))
            }
        #endif
        guard contentChanged || performanceChanged || forceRevision else {
            return false
        }
        #if DEBUG || EDIT_FLOW_PERF
            if contentChanged {
                session.transcriptPerformanceSnapshot.projectionPublishCount += 1
            }
        #endif
        let nextRevision = (contentChanged || forceRevision)
            ? currentSnapshot.revision &+ 1
            : currentSnapshot.revision
        activeTranscriptPresentationScope = sessions[session.tabID] === session ? transcriptPresentationScope(for: session) : nil
        activeTranscriptPresentation = transcriptPresentationSnapshot(
            from: session,
            revision: nextRevision
        )
        if !isActiveUISyncSuppressed {
            syncRuntimeMetricsUIState()
            syncRunInteractionUIState()
        }
        return contentChanged
    }

    #if DEBUG
        @discardableResult
        func test_publishTranscriptPresentation(tabID: UUID, forceRevision: Bool = false) -> Bool {
            guard let session = sessions[tabID] else { return false }
            return publishTranscriptPresentation(from: session, forceRevision: forceRevision)
        }

        func test_publishLoadingTranscriptPresentation(tabID: UUID?) {
            publishLoadingTranscriptPresentation(tabID: tabID)
        }
    #endif

    private func setActiveTranscriptBindingsHydrated(_ value: Bool) {
        if !value {
            if let tabID = activeTranscriptPresentation.tabID {
                sessions[tabID]?.clearCurrentBindingHydration()
            }
            publishLoadingTranscriptPresentation(tabID: activeTranscriptPresentation.tabID)
            return
        }
        let snapshot = activeTranscriptPresentation
        guard let tabID = snapshot.tabID,
              let session = sessions[tabID],
              session.hasLoadedPersistedState,
              !session.bindingTransitionInProgress
        else {
            return
        }
        session.markCurrentBindingHydrated()
        let hydratedBinding = session.authoritativeHydratedBinding
        let hydratedTransitionGeneration = session.authoritativeHydratedBindingTransitionGeneration
        guard !snapshot.bindingsHydrated
            || snapshot.hydratedPersistentBinding != hydratedBinding
            || snapshot.hydratedBindingTransitionGeneration != hydratedTransitionGeneration
        else {
            return
        }
        activeTranscriptPresentation = .init(
            tabID: snapshot.tabID,
            revision: snapshot.revision,
            visibleBlocks: snapshot.visibleBlocks,
            workingBlocks: snapshot.workingBlocks,
            visibleRows: snapshot.visibleRows,
            workingRows: snapshot.workingRows,
            rowAnchorIndex: snapshot.rowAnchorIndex,
            anchorBlockIndex: snapshot.anchorBlockIndex,
            archivedHistoryState: snapshot.archivedHistoryState,
            isCompressedHistoryRevealed: snapshot.isCompressedHistoryRevealed,
            isTranscriptWindowExpanded: snapshot.isTranscriptWindowExpanded,
            isWindowCappedWhileActive: snapshot.isWindowCappedWhileActive,
            bindingsHydrated: value,
            hydratedPersistentBinding: hydratedBinding,
            hydratedBindingTransitionGeneration: hydratedTransitionGeneration,
            performanceSnapshot: snapshot.performanceSnapshot,
            metadata: snapshot.metadata,
            rawToolResultPayloadRenderRevisionByItemID: snapshot.rawToolResultPayloadRenderRevisionByItemID
        )
    }

    func setCompressedHistoryVisibility(tabID: UUID, isRevealed: Bool) {
        guard let session = session(for: tabID, createIfNeeded: false) else { return }
        guard session.isCompressedHistoryRevealed != isRevealed else { return }
        session.isCompressedHistoryRevealed = isRevealed
        session.transcriptProjection = AgentSessionTranscriptRuntime.materializedProjection(for: session)
        guard canBuildOrPublishActiveTranscriptBindings(for: session) else { return }
        _ = publishTranscriptPresentation(from: session)
    }

    func setTranscriptWindowExpanded(tabID: UUID, isExpanded: Bool) {
        guard let session = session(for: tabID, createIfNeeded: false) else { return }
        guard session.isTranscriptWindowExpanded != isExpanded else { return }
        session.isTranscriptWindowExpanded = isExpanded
        session.transcriptProjection = AgentSessionTranscriptRuntime.materializedProjection(for: session)
        guard canBuildOrPublishActiveTranscriptBindings(for: session) else { return }
        _ = publishTranscriptPresentation(from: session)
    }

    private func makeActiveTranscriptFollowBindingState(
        from session: TabSession
    ) -> ActiveTranscriptFollowBindingState {
        ActiveTranscriptFollowBindingState(
            tabID: session.tabID,
            viewportState: session.transcriptViewportState,
            armingState: session.transcriptAutoFollowArmingState
        )
    }

    private func syncActiveTranscriptFollowBindings(from session: TabSession) {
        let nextState = makeActiveTranscriptFollowBindingState(from: session)
        guard activeTranscriptFollowBindingState != nextState else { return }
        activeTranscriptFollowBindingState = nextState
    }

    private func republishTranscriptPresentationForRunStateChangeIfNeeded(_ session: TabSession) {
        // Run facts are pane status even before the transcript is publishable (§4.4 row 3).
        if session.tabID == currentTabID, sessions[session.tabID] === session {
            syncTranscriptUIState()
        }
        guard canBuildOrPublishActiveTranscriptBindings(for: session) else { return }
        if currentTabID == session.tabID {
            updateBindingsFromSession(session)
        } else {
            catchUpDerivedTranscriptForActiveBindingIfNeeded(for: session, reason: .liveMutation)
            _ = publishTranscriptPresentation(from: session)
        }
    }

    private func permissionControlsExternallyManagedReason(for session: TabSession) -> String? {
        providerBindingService.externallyManagedPermissionReason(
            isSubagent: usesSubagentPermissionPolicy(session),
            isMCPControlled: session.mcpControlContext != nil,
            permissionProfile: session.permissionProfile
        )
    }

    @discardableResult
    func updatePermissionBindingState(from session: TabSession, syncUI: Bool = true) -> Bool {
        let externallyManagedReason = permissionControlsExternallyManagedReason(for: session)
        let usesSubagentPolicy = usesSubagentPermissionPolicy(session)
        let nextState = ActivePermissionChromeState(
            permissionProfile: session.permissionProfile,
            isSubagent: usesSubagentPolicy,
            externallyManagedReason: externallyManagedReason
        )
        var didChange = false
        if activePermissionChromeState != nextState {
            activePermissionChromeState = nextState
            didChange = true
        }

        let nextControlsBinding = providerBindingService.controlsBinding(
            selectedAgent: session.selectedAgent,
            selectedModelRaw: session.selectedModelRaw,
            claudeEffortLevel: session.selectedAgent.usesClaudeTooling
                ? claudeCoordinator.currentClaudeEffortLevel(for: session) : nil,
            permissionProfile: session.permissionProfile,
            isSubagent: usesSubagentPolicy,
            externallyManagedReason: externallyManagedReason
        )
        if activeProviderControlsBinding != nextControlsBinding {
            activeProviderControlsBinding = nextControlsBinding
            didChange = true
        }
        if didChange, syncUI {
            syncComposerUIState(tabID: session.tabID)
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
        return didChange
    }

    func applySessionToBindings(_ session: TabSession) {
        guard canBuildOrPublishActiveTranscriptBindings(for: session) else {
            if session.tabID == currentTabID, !publishRetainedLocalProjection(session) {
                publishLoadingTranscriptPresentation(tabID: session.tabID)
            }
            return
        }
        session.markCurrentBindingHydrated()
        runtimeSessionStore.presentation.withActiveUISyncSuppressed {
            isRestoringState = true
            defer { isRestoringState = false }

            catchUpDerivedTranscriptForActiveBindingIfNeeded(
                for: session,
                reason: .liveMutation,
                validateProjectionIntegrity: true
            )
            publishTranscriptPresentation(from: session, forceRevision: false)

            let nextLiveBashExecutionByItemID = session.bashLiveExecutionByTranscriptItemID
            if activeBashLiveExecutionByItemID != nextLiveBashExecutionByItemID {
                activeBashLiveExecutionByItemID = nextLiveBashExecutionByItemID
            }
            if runState != session.runState {
                runState = session.runState
            }
            if waitingPrompt != session.uiWaitingPrompt {
                waitingPrompt = session.uiWaitingPrompt
            }
            if runningStatusText != session.runningStatusText {
                runningStatusText = session.runningStatusText
            }
            if activeAgentRunStartedAt != session.activeAgentRunStartedAt {
                activeAgentRunStartedAt = session.activeAgentRunStartedAt
            }
            if pendingAskUser != session.uiPendingAskUser {
                pendingAskUser = session.uiPendingAskUser
            }
            if pendingApproval != session.uiPendingApproval {
                pendingApproval = session.uiPendingApproval
            }
            if pendingPermissionsRequest != session.uiPendingPermissionsRequest {
                pendingPermissionsRequest = session.uiPendingPermissionsRequest
            }
            if pendingMCPElicitationRequest != session.uiPendingMCPElicitationRequest {
                pendingMCPElicitationRequest = session.uiPendingMCPElicitationRequest
            }
            if pendingApplyEditsReview != session.uiPendingApplyEditsReview {
                pendingApplyEditsReview = session.uiPendingApplyEditsReview
            }
            if pendingWorktreeMergeReview != session.uiPendingWorktreeMergeReview {
                pendingWorktreeMergeReview = session.uiPendingWorktreeMergeReview
            }
            if autoEditEnabled != session.autoEditEnabled {
                autoEditEnabled = session.autoEditEnabled
            }
            updatePermissionBindingState(from: session, syncUI: false)
            if contextUsage != session.codexContextUsage {
                contextUsage = session.codexContextUsage
            }
            if contextUsageSnapshot != session.contextUsageSnapshot {
                contextUsageSnapshot = session.contextUsageSnapshot
            }
            syncActiveTranscriptFollowBindings(from: session)
            if pendingFileAttachments != session.pendingFileAttachments {
                pendingFileAttachments = session.pendingFileAttachments
            }
            if pendingTaggedFileAttachments != session.pendingTaggedFileAttachments {
                pendingTaggedFileAttachments = session.pendingTaggedFileAttachments
            }
            if selectedAgent != session.selectedAgent {
                selectedAgent = session.selectedAgent
            }
            if selectedModelRaw != session.selectedModelRaw {
                selectedModelRaw = session.selectedModelRaw
            }
            if selectedReasoningEffortRaw != session.selectedReasoningEffortRaw {
                selectedReasoningEffortRaw = session.selectedReasoningEffortRaw
            }
            if selectedWorkflow != session.selectedWorkflow {
                selectedWorkflow = session.selectedWorkflow
            }
            if autoEditPermissionGuidance != nil {
                autoEditPermissionGuidance = nil
            }
        }

        refreshAutoEditPermissionGuidanceForActiveSession(syncUI: false)
        updateDynamicModelPolling()
        syncAllActiveUIState(tabID: session.tabID)
    }

    func clearBindings() {
        runtimeSessionStore.presentation.withActiveUISyncSuppressed {
            activeSessionLoadInProgressTabID = nil
            isRestoringState = true
            defer { isRestoringState = false }

            activeTranscriptPresentationScope = nil
            activeTranscriptPresentation = .init(
                revision: activeTranscriptPresentation.revision &+ 1
            )
            activeTranscriptFollowBindingState = .init()
            activeBashLiveExecutionByItemID = [:]
            runState = .idle
            waitingPrompt = nil
            runningStatusText = nil
            activeAgentRunStartedAt = nil
            pendingAskUser = nil
            pendingApproval = nil
            pendingPermissionsRequest = nil
            pendingMCPElicitationRequest = nil
            pendingApplyEditsReview = nil
            pendingWorktreeMergeReview = nil
            autoEditEnabled = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()
            activePermissionChromeState = .userConfigured
            activeProviderControlsBinding = nil
            autoEditPermissionGuidance = nil
            contextUsage = nil
            contextUsageSnapshot = nil
            pendingFileAttachments = []
            pendingTaggedFileAttachments = []
            selectedWorkflow = nil
        }
        updateDynamicModelPolling()
        syncAllActiveUIState()
    }

    #if DEBUG
        private func recordAgentPerfSessionSnapshot(_ session: TabSession, source: String) {
            guard perfRecorder.isEnabled else { return }
            let projectionCacheRowCount = session.turnProjectionCaches.values.reduce(0) { partial, cache in
                partial + cache.workingRows.count + cache.archivedRows.count
            }
            let projectionCacheBlockCount = session.turnProjectionCaches.values.reduce(0) { partial, cache in
                partial + cache.workingBlocks.count + cache.archivedBlocks.count
            }
            let ephemeralPayloadBytes = session.ephemeralToolResultPayloadByItemID.values.reduce(0) { partial, payload in
                partial + payload.utf8.count
            }
            let bashLiveOutputBytes = session.bashLiveExecutionByKey.values.reduce(0) { partial, state in
                partial + (state.output?.utf8.count ?? 0)
            }
            let pendingCommandOutputBytes = session.pendingCommandRunningByKey.values.reduce(0) { partial, update in
                partial + (update.appendedOutput?.utf8.count ?? 0)
            }
            let codexReasoningBytes = session.codexReasoningSegmentsByKey.values.reduce(0) { partial, segment in
                partial + segment.summaryMarkdown.utf8.count + segment.bodyMarkdown.utf8.count
            }
            let claudeReasoningStatusBytes = session.claudeReasoningStatusBuffer.utf8.count
            let pendingClaudeReasoningStatusBytes = session.claudeReasoningStatusPendingText?.utf8.count ?? 0
            let pendingAssistantDeltaBytes = session.pendingAssistantDelta.utf8.count
            let reasoningBytes = codexReasoningBytes
                + claudeReasoningStatusBytes
                + pendingClaudeReasoningStatusBytes
                + pendingAssistantDeltaBytes
            let pendingInstructionBytes = session.pendingInstructions.reduce(0) { partial, instruction in
                partial + instruction.providerText.utf8.count
            }
            let ownership = session.activeRunOwnership
            let liveness = session.activeRunLiveness
            let nowUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
            let ageMilliseconds: (UInt64?) -> AgentPerfSnapshotValue = { timestamp in
                guard let timestamp, timestamp <= nowUptimeNanoseconds else { return .null }
                return .double(Double(nowUptimeNanoseconds - timestamp) / 1_000_000)
            }

            var snapshotFields: [String: AgentPerfSnapshotValue] = [:]
            snapshotFields["source"] = AgentPerfSnapshotValue(source)
            snapshotFields["agent"] = AgentPerfSnapshotValue(session.selectedAgent.rawValue)
            snapshotFields["runState"] = AgentPerfSnapshotValue(String(describing: session.runState))
            snapshotFields["runAttemptID"] = AgentPerfSnapshotValue(perfRecorder.shortID(ownership?.attemptID))
            snapshotFields["runBindingTabID"] = AgentPerfSnapshotValue(perfRecorder.shortID(ownership?.binding.tabID))
            snapshotFields["runBindingPersistentSessionID"] = AgentPerfSnapshotValue(perfRecorder.shortID(ownership?.binding.persistentSessionID))
            snapshotFields["runBindingGeneration"] = AgentPerfSnapshotValue(perfRecorder.shortID(ownership?.binding.generation))
            snapshotFields["runLifecycleStage"] = AgentPerfSnapshotValue(liveness?.stage.rawValue ?? "nil")
            snapshotFields["runRetryIntent"] = AgentPerfSnapshotValue(liveness?.retryIntent.rawValue ?? "nil")
            snapshotFields["runProgressSequence"] = AgentPerfSnapshotValue(liveness?.lastAcceptedSequence ?? 0)
            snapshotFields["runLastSignalAgeMS"] = ageMilliseconds(liveness?.lastSignalUptimeNanoseconds)
            snapshotFields["runLastRealProgressAgeMS"] = ageMilliseconds(liveness?.lastRealProgressUptimeNanoseconds)
            snapshotFields["runLastHeartbeatAgeMS"] = ageMilliseconds(liveness?.lastHeartbeatUptimeNanoseconds)
            snapshotFields["items"] = AgentPerfSnapshotValue(session.items.count)
            snapshotFields["turns"] = AgentPerfSnapshotValue(session.transcript.turns.count)
            snapshotFields["baseWorkingRows"] = AgentPerfSnapshotValue(session.baseTranscriptProjection.workingRows.count)
            snapshotFields["baseArchivedRows"] = AgentPerfSnapshotValue(session.baseTranscriptProjection.archivedRows.count)
            snapshotFields["fullWorkingRows"] = AgentPerfSnapshotValue(session.fullTranscriptProjection.workingRows.count)
            snapshotFields["fullArchivedRows"] = AgentPerfSnapshotValue(session.fullTranscriptProjection.archivedRows.count)
            snapshotFields["workingRows"] = AgentPerfSnapshotValue(session.workingTranscriptProjection.workingRows.count)
            snapshotFields["visibleRows"] = AgentPerfSnapshotValue(session.transcriptProjection.workingRows.count + session.transcriptProjection.archivedRows.count)
            snapshotFields["turnProjectionCaches"] = AgentPerfSnapshotValue(session.turnProjectionCaches.count)
            snapshotFields["projectionCacheRows"] = AgentPerfSnapshotValue(projectionCacheRowCount)
            snapshotFields["projectionCacheBlocks"] = AgentPerfSnapshotValue(projectionCacheBlockCount)
            snapshotFields["ephemeralPayloads"] = AgentPerfSnapshotValue(session.ephemeralToolResultPayloadByItemID.count)
            snapshotFields["ephemeralPayloadBytes"] = AgentPerfSnapshotValue(ephemeralPayloadBytes)
            snapshotFields["bashLiveExecutions"] = AgentPerfSnapshotValue(session.bashLiveExecutionByKey.count)
            snapshotFields["bashLiveOutputBytes"] = AgentPerfSnapshotValue(bashLiveOutputBytes)
            snapshotFields["pendingCommandRunning"] = AgentPerfSnapshotValue(session.pendingCommandRunningByKey.count)
            snapshotFields["pendingCommandOutputBytes"] = AgentPerfSnapshotValue(pendingCommandOutputBytes)
            snapshotFields["reasoningSegments"] = AgentPerfSnapshotValue(session.codexReasoningSegmentsByKey.count)
            snapshotFields["reasoningBytes"] = AgentPerfSnapshotValue(reasoningBytes)
            snapshotFields["runtimeFooters"] = AgentPerfSnapshotValue(session.agentMessageRuntimeFootersByItemID.count)
            snapshotFields["pendingInstructions"] = AgentPerfSnapshotValue(session.pendingInstructions.count)
            snapshotFields["pendingInstructionBytes"] = AgentPerfSnapshotValue(pendingInstructionBytes)
            snapshotFields["providerTokenUsageTurns"] = AgentPerfSnapshotValue(session.providerTokenUsageByTurn.count)
            snapshotFields["dirty"] = AgentPerfSnapshotValue(session.isDirty)
            perfRecorder.recordSessionSnapshot(tabID: session.tabID, fields: snapshotFields)
        }

        /// Diagnostic-only helper: record an `AgentModePerfDiagnostics` session snapshot for
        /// every live `TabSession`, or for the subset of tabs in `tabIDs` when provided.
        ///
        /// Used by the hidden `agent_perf_metrics` diagnostics op so scripted multi-window
        /// validation can populate `latest_session_snapshots` without forcing each Agent tab
        /// foreground. Does not invoke `updateBindingsFromSession`, `syncAllActiveUIState`,
        /// or any UI publish path — it only reads `sessions.values` and hands each session to
        /// the existing snapshot recorder.
        ///
        /// - Parameters:
        ///   - source: Source label written into each snapshot's `source` field.
        ///   - tabIDs: Optional allow-list. When non-nil, only tabs whose `TabSession.tabID`
        ///     is contained in the set are snapshotted.
        /// - Returns: The tab IDs for which snapshots were recorded.
        @discardableResult
        func test_recordPerfSessionSnapshotsForAllTabs(
            source: String,
            tabIDs: Set<UUID>? = nil
        ) -> [UUID] {
            guard perfRecorder.isEnabled else { return [] }
            var recorded: [UUID] = []
            recorded.reserveCapacity(sessions.count)
            for session in sessions.values {
                if let tabIDs, !tabIDs.contains(session.tabID) {
                    continue
                }
                recordAgentPerfSessionSnapshot(session, source: source)
                recorded.append(session.tabID)
            }
            return recorded
        }
    #endif

    func requestUIRefresh(
        tabID: UUID,
        urgent: Bool = false,
        scope: UIRefreshScope = .full
    ) {
        #if DEBUG
            if perfRecorder.isEnabled {
                perfRecorder.increment(urgent ? "ui.refresh.request.urgent" : "ui.refresh.request.coalesced", tabID: tabID)
                perfRecorder.increment("ui.refresh.request.scope.\(scope.rawValue)", tabID: tabID)
                perfRecorder.event(
                    "ui.refresh.request",
                    tabID: tabID,
                    fields: [
                        "urgent": String(urgent),
                        "scope": scope.rawValue,
                        "pendingBeforeInsert": String(pendingUIRefreshScopesByTabID.count),
                        "hasScheduledFlush": String(uiRefreshTask != nil)
                    ]
                )
            }
        #endif
        let existingScopes = pendingUIRefreshScopesByTabID[tabID] ?? []
        if scope == .full || existingScopes.contains(.full) {
            pendingUIRefreshScopesByTabID[tabID] = [.full]
            pendingAssistantPresentationByTabID.removeValue(forKey: tabID)
        } else {
            pendingUIRefreshScopesByTabID[tabID] = existingScopes.union([scope])
        }
        // Eagerly detect run-state transitions so background-tab sidebar rows
        // get their unseen badge even when the tab isn't the current one and
        // won't go through the active-tab-only `updateBindingsFromSession`.
        if let session = sessions[tabID] {
            observeSidebarRunStateTransition(for: session)
        }
        if urgent {
            flushPendingUIRefresh(cancelScheduled: true)
            return
        }
        scheduleUIRefreshFlushIfNeeded()
    }

    func requestAssistantPresentationRefresh(
        session: TabSession,
        sourceItemsRevision: Int,
        flushGeneration: UInt64
    ) {
        let request = AssistantPresentationRequest(
            tabID: session.tabID,
            sessionIdentity: ObjectIdentifier(session),
            persistentBinding: session.persistentSessionBindingIdentity,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            sourceItemsRevision: sourceItemsRevision,
            flushGeneration: flushGeneration
        )
        guard canAdmitAssistantPresentationRequest(request, session: session) else {
            #if DEBUG
                perfRecorder.increment("ui.assistantPresentation.rejectedBeforeAdmission", tabID: session.tabID)
            #endif
            return
        }
        pendingAssistantPresentationByTabID[session.tabID] = request
        #if DEBUG
            perfRecorder.increment("ui.assistantPresentation.admitted", tabID: session.tabID)
        #endif
        scheduleUIRefreshFlushIfNeeded()
    }

    private func canAdmitAssistantPresentationRequest(
        _ request: AssistantPresentationRequest,
        session: TabSession
    ) -> Bool {
        guard currentTabID == request.tabID,
              sessions[request.tabID] === session,
              ObjectIdentifier(session) == request.sessionIdentity,
              activeSessionLoadInProgressTabID != request.tabID,
              !session.bindingTransitionInProgress,
              session.hasLoadedPersistedState,
              session.persistentSessionBindingIdentity == request.persistentBinding,
              session.bindingTransitionGeneration == request.bindingTransitionGeneration,
              session.sourceItemsRevision == request.sourceItemsRevision,
              session.assistantDeltaFlushGeneration == request.flushGeneration,
              activeTranscriptPresentation.tabID == request.tabID,
              activeTranscriptPresentation.bindingsHydrated,
              activeTranscriptPresentation.hydratedPersistentBinding == request.persistentBinding,
              activeTranscriptPresentation.hydratedBindingTransitionGeneration == request.bindingTransitionGeneration,
              !(pendingUIRefreshScopesByTabID[request.tabID]?.contains(.full) ?? false)
        else {
            return false
        }
        return true
    }

    private func scheduleUIRefreshFlushIfNeeded() {
        guard uiRefreshTask == nil else { return }
        uiRefreshTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.uiRefreshCoalesceDelayNanos)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.flushPendingUIRefresh()
        }
    }

    private func flushPendingUIRefresh(cancelScheduled: Bool = false) {
        #if DEBUG
            let diagnosticsStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        if cancelScheduled {
            uiRefreshTask?.cancel()
        }
        uiRefreshTask = nil
        guard !pendingUIRefreshScopesByTabID.isEmpty || !pendingAssistantPresentationByTabID.isEmpty else {
            #if DEBUG
                perfRecorder.event("ui.refresh.flushSkipped", fields: ["reason": "empty", "cancelScheduled": String(cancelScheduled)])
            #endif
            return
        }
        let scopesByTabID = pendingUIRefreshScopesByTabID
        let assistantPresentationRequests = pendingAssistantPresentationByTabID
        pendingUIRefreshScopesByTabID.removeAll()
        pendingAssistantPresentationByTabID.removeAll()
        #if DEBUG
            perfRecorder.increment("ui.refresh.flush")
            perfRecorder.event(
                "ui.refresh.flushStart",
                fields: [
                    "tabCount": String(scopesByTabID.count),
                    "cancelScheduled": String(cancelScheduled)
                ]
            )
        #endif
        var didRequestFullRefresh = false
        for (tabID, scopes) in scopesByTabID {
            guard let session = sessions[tabID] else { continue }
            if scopes.contains(.full) {
                #if DEBUG
                    perfRecorder.increment("ui.refresh.flush.scope.full", tabID: tabID)
                #endif
                didRequestFullRefresh = true
                updateBindingsFromSession(session)
            } else {
                performScopedUIRefresh(session: session, scopes: scopes)
            }
        }
        // Sidebar revision is already bumped by dedicated publishers (sessions,
        // sessionIndex, sessionListSortDates, sessionListCacheReady, runState,
        // tabsWithActiveAgentRun, mcpControlledTabIDs, sidebar search, visible
        // count, session name updates). Syncing here without `refresh: true`
        // keeps the snapshot fresh without publishing a new revision on every
        // provider event flush.
        if didRequestFullRefresh {
            syncSidebarUIState()
        }
        for (tabID, request) in assistantPresentationRequests {
            guard let session = sessions[tabID] else { continue }
            performAssistantPresentationRefresh(session: session, request: request)
        }
        #if DEBUG
            if let diagnosticsStartMS {
                perfRecorder.event(
                    "ui.refresh.flushComplete",
                    fields: [
                        "tabCount": String(scopesByTabID.count),
                        "duration": perfRecorder.formatElapsedMS(since: diagnosticsStartMS)
                    ]
                )
            }
        #endif
    }

    func removePendingUIRefresh(for tabID: UUID) {
        pendingUIRefreshScopesByTabID.removeValue(forKey: tabID)
        pendingAssistantPresentationByTabID.removeValue(forKey: tabID)
        guard pendingUIRefreshScopesByTabID.isEmpty, pendingAssistantPresentationByTabID.isEmpty else { return }
        uiRefreshTask?.cancel()
        uiRefreshTask = nil
    }

    private func performAssistantPresentationRefresh(
        session: TabSession,
        request: AssistantPresentationRequest
    ) {
        guard canAdmitAssistantPresentationRequest(request, session: session) else {
            #if DEBUG
                perfRecorder.increment("ui.assistantPresentation.rejectedAtFlush", tabID: session.tabID)
            #endif
            return
        }

        let didRefreshDerivedTranscript = runtimeSessionStore.presentation.withActiveUISyncSuppressed {
            catchUpDerivedTranscriptForActiveBindingIfNeeded(for: session, reason: .liveMutation)
        }
        guard canAdmitAssistantPresentationRequest(request, session: session) else {
            #if DEBUG
                perfRecorder.increment("ui.assistantPresentation.rejectedAfterCatchUp", tabID: session.tabID)
            #endif
            return
        }

        if !didRefreshDerivedTranscript {
            runtimeSessionStore.presentation.withActiveUISyncSuppressed {
                _ = publishTranscriptPresentation(from: session)
            }
        }
        syncTranscriptUIState()
        #if DEBUG
            perfRecorder.increment("ui.assistantPresentation.published", tabID: session.tabID)
        #endif
    }

    private func performScopedUIRefresh(
        session: TabSession,
        scopes: Set<UIRefreshScope>
    ) {
        guard session.tabID == currentTabID else {
            #if DEBUG
                perfRecorder.event(
                    "ui.refresh.scopedSkipped",
                    tabID: session.tabID,
                    fields: [
                        "reason": "inactiveTab",
                        "currentTabID": perfRecorder.shortID(currentTabID),
                        "scopes": scopes.map(\.rawValue).sorted().joined(separator: ",")
                    ]
                )
            #endif
            return
        }

        if scopes.contains(.transcriptRuntime) {
            // Deferred owner-side catch-up, never on the ledger/mask callback stack.
            // In particular an occurrence can release staged rows without adding text.
            if !session.terminalCommitInProgress {
                _ = runtimeSessionStore.presentation.withActiveUISyncSuppressed {
                    catchUpDerivedTranscriptForActiveBindingIfNeeded(for: session, reason: .liveMutation)
                }
            }
            #if DEBUG
                perfRecorder.increment("ui.refresh.flush.scope.transcriptRuntime", tabID: session.tabID)
            #endif
            let nextLiveBashExecutionByItemID = session.bashLiveExecutionByTranscriptItemID
            if activeBashLiveExecutionByItemID != nextLiveBashExecutionByItemID {
                activeBashLiveExecutionByItemID = nextLiveBashExecutionByItemID
            } else {
                syncTranscriptUIState()
            }
        }

        if scopes.contains(.runtimeMetrics) {
            #if DEBUG
                perfRecorder.increment("ui.refresh.flush.scope.runtimeMetrics", tabID: session.tabID)
            #endif
            let didChangeUsage = contextUsage != session.codexContextUsage
            let didChangeSnapshot = contextUsageSnapshot != session.contextUsageSnapshot
            if didChangeSnapshot {
                contextUsageSnapshot = session.contextUsageSnapshot
            }
            if didChangeUsage {
                contextUsage = session.codexContextUsage
            } else if didChangeSnapshot {
                syncRuntimeMetricsUIState()
            }
        }

        #if DEBUG
            perfRecorder.event(
                "ui.refresh.scopedComplete",
                tabID: session.tabID,
                fields: [
                    "scopes": scopes.map(\.rawValue).sorted().joined(separator: ",")
                ]
            )
        #endif
    }

    func updateBindingsFromSession(_ session: TabSession) {
        providerSwitchPreviewDidChange(session)
        #if DEBUG
            test_updateBindingsCallCount += 1
            let diagnosticsStartMS = perfRecorder.timestampMSIfEnabled()
            perfRecorder.increment("ui.updateBindings.called", tabID: session.tabID)
        #endif
        // Run-state transition observation runs before the inactive-tab guard
        // so background sessions still raise sidebar attention badges when
        // providers call updateBindings directly (e.g. draft attachments).
        observeSidebarRunStateTransition(for: session)
        guard session.tabID == currentTabID else {
            #if DEBUG
                perfRecorder.increment("ui.updateBindings.skippedInactive", tabID: session.tabID)
                perfRecorder.event(
                    "ui.updateBindings.skipped",
                    tabID: session.tabID,
                    fields: [
                        "reason": "inactiveTab",
                        "currentTabID": perfRecorder.shortID(currentTabID)
                    ]
                )
            #endif
            return
        }
        guard canBuildOrPublishActiveTranscriptBindings(for: session) else {
            if !publishRetainedLocalProjection(session) {
                publishLoadingTranscriptPresentation(tabID: session.tabID)
            }
            return
        }

        var invalidation: ActiveUIInvalidation = []
        var shouldRefreshSidebarForRunState = false
        let previousTranscriptPresentation = activeTranscriptPresentation
        let previousTranscriptSnapshot = ui.transcript.snapshot
        let previousRunInteractionSnapshot = ui.runInteraction.snapshot

        if ui.composer.props.currentTabID != session.tabID {
            invalidation.insert(.composer)
        }
        if ui.statusPills.snapshot.currentTabID != session.tabID {
            invalidation.insert(.statusPills)
        }
        if previousTranscriptSnapshot.currentTabID != session.tabID {
            invalidation.insert(.transcript)
        }
        if previousRunInteractionSnapshot.currentTabID != session.tabID {
            invalidation.insert(.runInteraction)
        }

        runtimeSessionStore.presentation.withActiveUISyncSuppressed {
            isRestoringState = true
            defer { isRestoringState = false }

            catchUpDerivedTranscriptForActiveBindingIfNeeded(for: session, reason: .liveMutation)
            publishTranscriptPresentation(from: session)
            if activeTranscriptPresentation != previousTranscriptPresentation {
                invalidation.formUnion([.transcript, .runtimeMetrics, .runInteraction])
            }
            let nextLiveBashExecutionByItemID = session.bashLiveExecutionByTranscriptItemID
            if activeBashLiveExecutionByItemID != nextLiveBashExecutionByItemID {
                activeBashLiveExecutionByItemID = nextLiveBashExecutionByItemID
                invalidation.insert(.transcript)
            }
            if previousTranscriptSnapshot.runtimeFooterByItemID != session.agentMessageRuntimeFootersByItemID {
                invalidation.insert(.transcript)
            }
            if runState != session.runState {
                runState = session.runState
                invalidation.formUnion([.composer, .statusPills, .runInteraction])
                shouldRefreshSidebarForRunState = true
            }
            if waitingPrompt != session.uiWaitingPrompt {
                waitingPrompt = session.uiWaitingPrompt
                invalidation.formUnion([.composer, .runInteraction])
            }
            if runningStatusText != session.runningStatusText {
                runningStatusText = session.runningStatusText
                invalidation.insert(.runInteraction)
            }
            if activeAgentRunStartedAt != session.activeAgentRunStartedAt {
                activeAgentRunStartedAt = session.activeAgentRunStartedAt
                invalidation.insert(.runInteraction)
            }
            if pendingAskUser != session.uiPendingAskUser {
                pendingAskUser = session.uiPendingAskUser
                invalidation.insert(.runInteraction)
            }
            if previousRunInteractionSnapshot.pendingUserInputRequest != session.uiPendingUserInputRequest {
                invalidation.insert(.runInteraction)
            }
            if pendingApproval != session.uiPendingApproval {
                pendingApproval = session.uiPendingApproval
                invalidation.insert(.runInteraction)
            }
            if pendingPermissionsRequest != session.uiPendingPermissionsRequest {
                pendingPermissionsRequest = session.uiPendingPermissionsRequest
                invalidation.insert(.runInteraction)
            }
            if pendingApplyEditsReview != session.uiPendingApplyEditsReview {
                pendingApplyEditsReview = session.uiPendingApplyEditsReview
                invalidation.insert(.runInteraction)
            }
            if pendingWorktreeMergeReview != session.uiPendingWorktreeMergeReview {
                pendingWorktreeMergeReview = session.uiPendingWorktreeMergeReview
                invalidation.insert(.runInteraction)
            }
            if previousRunInteractionSnapshot.activeRunID != session.runID {
                invalidation.insert(.runInteraction)
            }
            let nextLatestUserSequenceIndex = session.items.last(where: { $0.kind == .user })?.sequenceIndex
            if previousRunInteractionSnapshot.latestUserSequenceIndex != nextLatestUserSequenceIndex {
                invalidation.insert(.runInteraction)
            }
            if previousRunInteractionSnapshot.canForkCurrentSession != canForkCurrentSession {
                invalidation.insert(.runInteraction)
            }
            if autoEditEnabled != session.autoEditEnabled {
                autoEditEnabled = session.autoEditEnabled
                invalidation.formUnion([.composer, .statusPills])
            }
            if updatePermissionBindingState(from: session, syncUI: false) {
                invalidation.formUnion([.composer, .statusPills])
            }
            if contextUsage != session.codexContextUsage {
                contextUsage = session.codexContextUsage
                invalidation.insert(.runtimeMetrics)
            }
            if contextUsageSnapshot != session.contextUsageSnapshot {
                contextUsageSnapshot = session.contextUsageSnapshot
                invalidation.insert(.runtimeMetrics)
            }
            let previousFollowBindingState = activeTranscriptFollowBindingState
            syncActiveTranscriptFollowBindings(from: session)
            if activeTranscriptFollowBindingState != previousFollowBindingState {
                invalidation.insert(.transcript)
            }
            if pendingFileAttachments != session.pendingFileAttachments {
                pendingFileAttachments = session.pendingFileAttachments
                invalidation.insert(.composer)
            }
            if pendingTaggedFileAttachments != session.pendingTaggedFileAttachments {
                pendingTaggedFileAttachments = session.pendingTaggedFileAttachments
                invalidation.insert(.composer)
            }
            if selectedAgent != session.selectedAgent {
                selectedAgent = session.selectedAgent
                invalidation.formUnion([.composer, .statusPills, .runtimeMetrics, .runInteraction])
            }
            if selectedModelRaw != session.selectedModelRaw {
                selectedModelRaw = session.selectedModelRaw
                invalidation.formUnion([.composer, .runtimeMetrics, .runInteraction])
            }
            if selectedReasoningEffortRaw != session.selectedReasoningEffortRaw {
                selectedReasoningEffortRaw = session.selectedReasoningEffortRaw
                invalidation.formUnion([.composer, .runInteraction])
            }
            if selectedWorkflow != session.selectedWorkflow {
                selectedWorkflow = session.selectedWorkflow
                invalidation.insert(.statusPills)
            }
        }
        if shouldRefreshSidebarForRunState {
            syncSidebarUIState(refresh: true, reason: .runState)
        }
        if refreshAutoEditPermissionGuidanceForActiveSession(syncUI: false) {
            invalidation.insert(.statusPills)
        }
        let runtimeSnapshot = ui.runtimeMetrics.runtimeVM.snapshot
        let analyticsSnapshot = session.transcriptAnalyticsSnapshot
        if runtimeSnapshot.estimatedTranscriptTokens != analyticsSnapshot.estimatedTranscriptTokens
            || runtimeSnapshot.observedReadFileCount != analyticsSnapshot.observedReadFiles.count
            || runtimeSnapshot.selectedAgent != session.selectedAgent
            || runtimeSnapshot.selectedModelRaw != session.selectedModelRaw
            || runtimeSnapshot.claudeWakePressure != .init(session: session)
        {
            invalidation.insert(.runtimeMetrics)
        }
        if contextUsage == nil,
           analyticsSnapshot.latestWorkspaceContextItem != nil
           || analyticsSnapshot.latestManageSelectionItem != nil
           || analyticsSnapshot.latestContextBuilderItem != nil,
           runtimeSnapshot.usageSource == .unavailable
        {
            invalidation.insert(.runtimeMetrics)
        }
        if !invalidation.contains(.composer), ui.composer.props != makeComposerProps(tabID: session.tabID) {
            invalidation.insert(.composer)
        }
        if invalidation.isEmpty {
            #if DEBUG
                perfRecorder.event("ui.updateBindings.noUISync", tabID: session.tabID)
            #endif
        } else {
            syncActiveUIState(tabID: session.tabID, invalidation: invalidation)
        }
        let visibleProjection = session.transcriptProjection
        let workingProjection = session.workingTranscriptProjection
        #if DEBUG
            if let diagnosticsStartMS {
                perfRecorder.event(
                    "ui.updateBindings.complete",
                    tabID: session.tabID,
                    fields: [
                        "duration": perfRecorder.formatElapsedMS(since: diagnosticsStartMS),
                        "runState": String(describing: session.runState),
                        "items": String(session.items.count),
                        "workingRows": String(workingProjection.workingRows.count),
                        "visibleRows": String(visibleProjection.archivedRows.count + visibleProjection.workingRows.count),
                        "pendingApproval": String(session.pendingApproval != nil),
                        "liveBash": String(session.bashLiveExecutionByKey.count),
                        "runtimeFooters": String(session.agentMessageRuntimeFootersByItemID.count),
                        "syncComposer": String(invalidation.contains(.composer)),
                        "syncStatus": String(invalidation.contains(.statusPills)),
                        "syncRuntime": String(invalidation.contains(.runtimeMetrics)),
                        "syncTranscript": String(invalidation.contains(.transcript)),
                        "syncRun": String(invalidation.contains(.runInteraction))
                    ]
                )
            }
            recordAgentPerfSessionSnapshot(session, source: "updateBindings")
        #endif
        Self.logCodexDebug("[AgentModeVM][Transcript] updateBindings tab=\(session.tabID) runState=\(session.runState) sourceItems=\(session.items.count) workingRows=\(workingProjection.workingRows.count) visibleRows=\(visibleProjection.archivedRows.count + visibleProjection.workingRows.count) archivedHidden=\(session.archivedTranscriptSnapshot.historyState.hasArchivedHistory && !session.isCompressedHistoryRevealed) pendingApproval=\(session.pendingApproval != nil)")
        Self.logCodexDebug(
            "[AgentModeVM][TranscriptOrder] updateBindings tab=\(session.tabID) sourceTail=\(AgentSessionTranscriptRefreshRuntime.transcriptRowDebugWindow(session.items)) workingRowTail=\(AgentSessionTranscriptRefreshRuntime.transcriptRowDebugWindow(workingProjection.workingRows)) workingBlockTail=\(AgentSessionTranscriptRefreshRuntime.transcriptBlockDebugWindow(workingProjection.workingBlocks))"
        )
    }

    func selectWorkflow(_ workflow: AgentWorkflowDefinition?, tabID requested: UUID? = nil) {
        guard let tabID = requested ?? currentTabID else { return }
        if tabID != currentTabID {
            guard let session = sessions[tabID], let id = session.activeAgentSessionID,
                  let command = try? runtimeCommand(sessionID: id), command.writer.session === session else { return }
        }
        let session = session(for: tabID)
        session.userWorkflowSelectionMutationGeneration &+= 1
        session.selectedWorkflow = workflow
        if tabID == currentTabID {
            selectedWorkflow = workflow
            syncComposerUIState(tabID: tabID)
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
        providerSwitchPreviewDidChange(session)
    }

    func normalizeTranscriptFollowStateForViewActivation(tabID: UUID?) {
        guard let tabID,
              let session = session(for: tabID, createIfNeeded: false)
        else {
            return
        }
        guard session.tabID == currentTabID || promptManager == nil else { return }
        applyTranscriptViewportBindingState(
            to: session,
            viewportState: .liveBottom,
            armingState: .armed
        )
        if session.tabID == currentTabID {
            syncActiveTranscriptFollowBindings(from: session)
        }
    }

    func setTranscriptAutoFollowArmingState(
        tabID: UUID,
        state: AgentTranscriptAutoFollowArmingState
    ) {
        let session = session(for: tabID)
        applyTranscriptViewportBindingState(
            to: session,
            viewportState: session.transcriptViewportState,
            armingState: state
        )
    }

    func setTranscriptDetachedFromLiveBottom(
        tabID: UUID,
        isDetached: Bool,
        armingState: AgentTranscriptAutoFollowArmingState? = nil
    ) {
        let session = session(for: tabID)
        if !isDetached {
            applyTranscriptViewportBindingState(
                to: session,
                viewportState: .liveBottom,
                armingState: .armed
            )
            return
        }

        applyTranscriptViewportBindingState(
            to: session,
            viewportState: AgentTranscriptViewportState(
                isDetachedFromLiveBottom: true,
                detachedAuthority: nil
            ),
            armingState: armingState
        )
    }

    func refreshDerivedTranscriptState(
        for session: TabSession,
        reason: DerivedTranscriptRefreshReason = .manualRefresh,
        publishActivePresentation: Bool = true
    ) {
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: reason)
        if publishActivePresentation { publishDerivedTranscriptState(for: session) }
    }

    private func publishDerivedTranscriptState(for session: TabSession) {
        if canBuildOrPublishActiveTranscriptBindings(for: session) {
            let publishSignpost = EditFlowPerf.begin(
                EditFlowPerf.Stage.Transcript.publish,
                EditFlowPerf.Dimensions(lineCount: session.transcriptCanonicalVisibleRowCount)
            )
            _ = publishTranscriptPresentation(from: session)
            EditFlowPerf.end(
                EditFlowPerf.Stage.Transcript.publish,
                publishSignpost,
                EditFlowPerf.Dimensions(lineCount: session.transcriptCanonicalVisibleRowCount)
            )
        } else {
            // Retained cancelled-drift scope: publish this already-built local projection (§4.3).
            publishRetainedLocalProjection(session)
        }
    }

    nonisolated static func rebuildEphemeralToolResultPayloadMap(
        from items: [AgentChatItem],
        context: AgentToolResultProcessingContext? = nil,
        diagnosticContext: String? = nil
    ) -> [UUID: String] {
        AgentSessionTranscriptBuilder.rebuildEphemeralToolResultPayloadMap(from: items, context: context, diagnosticContext: diagnosticContext)
    }

    static func makeDerivedTranscriptSyncState(
        for session: TabSession,
        projectionProtection: AgentTranscriptProjectionProtection
    ) -> DerivedTranscriptSyncState {
        AgentSessionTranscriptRuntime.syncState(for: session, projectionProtection: projectionProtection)
    }

    private func markDerivedTranscriptSynchronized(
        for session: TabSession,
        projectionProtection: AgentTranscriptProjectionProtection
    ) {
        session.derivedTranscriptSyncState = Self.makeDerivedTranscriptSyncState(
            for: session,
            projectionProtection: projectionProtection
        )
    }

    @discardableResult
    private func catchUpDerivedTranscriptIfNeeded(
        for session: TabSession,
        reason: DerivedTranscriptRefreshReason,
        validateProjectionIntegrity: Bool = false,
        publishActivePresentation: Bool = true
    ) -> Bool {
        runtimeSessionStore.observation.catchUpDerivedTranscriptIfNeeded(
            for: session, reason: reason,
            validateProjectionIntegrity: validateProjectionIntegrity,
            publishPresentation: publishActivePresentation
        )
    }

    @discardableResult
    private func catchUpDerivedTranscriptForActiveBindingIfNeeded(
        for session: TabSession,
        reason: DerivedTranscriptRefreshReason,
        validateProjectionIntegrity: Bool = false
    ) -> Bool {
        guard canBuildOrPublishActiveTranscriptBindings(for: session) else { return false }
        return catchUpDerivedTranscriptIfNeeded(
            for: session,
            reason: reason,
            validateProjectionIntegrity: validateProjectionIntegrity
        )
    }

    #if DEBUG
        /// W0 paired harness access to the existing live-refresh commit, not a new owner.
        func test_applyQuietW0ScalePresentation(_ presentation: BuiltTranscriptPresentation, to session: TabSession) {
            AgentSessionTranscriptRefreshRuntime.applyBuiltTranscriptPresentation(presentation, sourceItems: session.items, isLiveRefresh: true, to: session)
        }
    #endif

    @discardableResult
    private func hydrateSession(
        _ session: TabSession,
        withCanonicalItems canonicalItems: [AgentChatItem],
        transcript: AgentTranscript,
        reason: TabSession.SilentItemReplacementReason,
        isColdLoad: Bool = false,
        builtPresentation: BuiltTranscriptPresentation? = nil
    ) -> BuiltTranscriptPresentation {
        session.setItemsSilently(canonicalItems, reason: reason)
        if let builtPresentation {
            AgentSessionTranscriptRefreshRuntime.applyBuiltTranscriptPresentation(
                builtPresentation,
                sourceItems: canonicalItems,
                to: session
            )
            return builtPresentation
        }
        return AgentSessionTranscriptRefreshRuntime.applyTranscriptPresentation(
            transcript,
            sourceItems: canonicalItems,
            to: session,
            isColdLoad: isColdLoad
        )
    }

    func resolvedSessionDisplayName(for tabID: UUID) -> String {
        normalizedSessionTitle(workspaceManager?.composeTabName(with: tabID))
    }

    func codexThreadDisplayName(for tabID: UUID) -> String {
        let composeName = workspaceManager?.composeTabName(with: tabID)
        if let composeName,
           !composeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return AgentSession.validatedName(composeName)
        }
        if let sessionID = boundSessionID(for: tabID),
           let entry = ownerValidatedSessionIndex[sessionID]
        {
            return AgentSession.validatedName(entry.name)
        }
        return AgentSession.validatedName(normalizedSessionTitle(composeName))
    }

    private func normalizedSessionTitle(_ raw: String?) -> String {
        AgentSessionRestoreSupport.normalizedSessionTitle(raw)
    }

    func upsertSessionIndex(
        sessionID: UUID,
        tabID: UUID,
        name: String,
        lastUserMessageAt: Date?,
        savedAt: Date,
        lastRunStateRaw: String?,
        itemCount: Int,
        agentKindRaw: String?,
        agentModelRaw: String?,
        agentReasoningEffortRaw: String?,
        acpModelParameterSelections: [ACPModelParameterSelection] = [],
        autoEditEnabled: Bool,
        autoWakeOnOversightUpdates: Bool = false,
        agentSessionLinkAutoWakeTargetSessionIDs: Set<UUID> = [],
        routineWakeIntervalEnabled: Bool = false,
        routineWakeIntervalSeconds: Int = AgentSessionLinkRoutineWakeInterval.defaultSeconds,
        periodicIdleWakeEnabled: Bool = false,
        periodicIdleWakeIntervalSeconds: Int = AgentSessionLinkPeriodicWakeInterval.defaultSeconds,
        parentSessionID: UUID? = nil,
        createdByOverseerSessionID: UUID? = nil,
        organizationalParentID: UUID? = nil,
        delegationScopeID: UUID? = nil,
        hasUnknownConversationContent: Bool = false,
        isMCPOriginated: Bool = false,
        worktreeBindingSummaries: [AgentSessionWorktreeBindingSummary] = [],
        activeWorktreeMergeSummaries: [AgentSessionWorktreeMergeSummary] = [],
        originWorkflowID: String? = nil,
        originWorkflowDisplayName: String? = nil,
        lastRunStartedAt: Date? = nil
    ) {
        applyLocalSessionIndexUpsert(AgentSessionIndexEntry(
            id: sessionID,
            tabID: tabID,
            name: name,
            lastUserMessageAt: lastUserMessageAt,
            savedAt: savedAt,
            lastRunStateRaw: lastRunStateRaw,
            itemCount: itemCount,
            agentKindRaw: agentKindRaw,
            agentModelRaw: agentModelRaw,
            agentReasoningEffortRaw: agentReasoningEffortRaw,
            acpModelParameterSelections: acpModelParameterSelections,
            autoEditEnabled: autoEditEnabled,
            autoWakeOnOversightUpdates: autoWakeOnOversightUpdates,
            agentSessionLinkAutoWakeTargetSessionIDs: agentSessionLinkAutoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: AgentSessionLinkRoutineWakeInterval.normalized(routineWakeIntervalSeconds),
            periodicIdleWakeEnabled: periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: AgentSessionLinkPeriodicWakeInterval.normalized(periodicIdleWakeIntervalSeconds),
            parentSessionID: parentSessionID,
            createdByOverseerSessionID: createdByOverseerSessionID,
            organizationalParentID: organizationalParentID,
            delegationScopeID: delegationScopeID,
            hasUnknownConversationContent: hasUnknownConversationContent,
            isMCPOriginated: isMCPOriginated,
            worktreeBindingSummaries: worktreeBindingSummaries,
            activeWorktreeMergeSummaries: activeWorktreeMergeSummaries,
            originWorkflowID: originWorkflowID,
            originWorkflowDisplayName: originWorkflowDisplayName,
            lastRunStartedAt: lastRunStartedAt
        ))
    }

    private func cleanupLegacyMCPRunRoutingIfPresent(
        boundSessionID: UUID?,
        liveSession: TabSession?,
        explicitRunID: UUID? = nil,
        reason: String
    ) async {
        _ = boundSessionID
        let host = runtimeHost
        // Originating controllers or bootstrap rollback consume independent registrations. A late
        // presenter discard carries only a run ID and cannot clean an independent host or successor.
        guard host.route.identity.kind == .legacyWindow,
              let runID = explicitRunID ?? liveSession?.runID else { return }
        await host.cleanupRunRouting(.legacyWindow(runID: runID), reason: reason)
    }

    func removeSessionIndex(sessionID: UUID) {
        applyLocalSessionIndexRemoval(sessionID: sessionID)
    }

    private func removeSessionIndex(forTabID tabID: UUID) {
        let ids = ownerValidatedSessionIndex.values.filter { $0.tabID == tabID }.map(\.id)
        for id in ids {
            applyLocalSessionIndexRemoval(sessionID: id)
        }
    }

    var ownerValidatedSessionIndex: [UUID: AgentSessionIndexEntry] {
        sessionIndexStore.ownerValidatedSessionIndex
    }

    var ownerValidatedSessionListSortDates: [UUID: Date] {
        sessionIndexStore.ownerValidatedSessionListSortDates
    }

    var ownerValidatedSessionListCacheReady: Bool {
        sessionIndexStore.ownerValidatedSessionListCacheReady
    }

    var ownerValidatedSidebarRestoreBaseline: AgentSidebarRestoreBaseline? {
        sessionIndexStore.ownerValidatedSidebarRestoreBaseline
    }

    /// Sidebar rows need the current index owner. Execution host readiness gates the transcript.
    var isSidebarOwnerPending: Bool {
        if case .awaitingOwner = sessionIndexPresentationOwner() {
            true
        } else {
            false
        }
    }

    /// Positional restoration inputs every sidebar cache and fingerprint keys on (§5.6).
    var sidebarRestorePresentationKey: SidebarRestorePresentationKey {
        let baseline = ownerValidatedSidebarRestoreBaseline
        return SidebarRestorePresentationKey(
            baselineOwner: baseline?.owner,
            baselineRevision: baseline?.revision,
            isOwnerPending: isSidebarOwnerPending
        )
    }

    private func cancelSessionIndexRefresh() {
        if let token = activeSessionIndexRefreshToken,
           sessionIndexStore.isOwnerCurrent(token.owner)
        {
            publishSessionIndexReplacement(activeSessionIndexRefreshBaselineEntries, token: token)
        }
        sessionListCacheTask?.cancel()
        sessionListCacheTask = nil
        activeSessionIndexRefreshToken = nil
        activeSessionIndexRefreshWorkspace = nil
        activeSessionIndexRefreshValidTabIDs.removeAll()
        activeSessionIndexRefreshBoundSessionIDByTabID.removeAll()
        activeSessionIndexRefreshBaselineEntries.removeAll()
        activeSessionIndexRefreshPrioritizedEntries.removeAll()
        activeSessionIndexRefreshFullEntries.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
    }

    private func installSessionIndexOwner(
        _ owner: SessionIndexOwner,
        workspace: WorkspaceModel?
    ) {
        guard sessionIndexStore.isWorkspaceActivationCurrent(owner, workspace: workspace) else { return }
        cancelSessionIndexRefresh()
        sessionIndexStore.installOwner(owner, workspace: workspace)
        lastSidebarContentFingerprint = nil
        #if DEBUG
            if let baseline = sessionIndexStore.sidebarRestoreBaseline, baseline.owner == owner {
                restorePerfRecorder.event(
                    "sidebarRestore.baselineCaptured",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(owner.workspaceID),
                        "activationEpoch": "\(owner.activationEpoch)",
                        "revision": "\(baseline.revision)",
                        "coveredTabs": "\(baseline.entries.count)"
                    ]
                )
            }
        #endif
    }

    private func publishSessionIndexReplacement(
        _ base: [UUID: AgentSessionIndexEntry],
        token: SessionIndexRefreshToken
    ) {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return
        }
        let replacement = sessionIndexStore.sessionIndexEntriesApplyingLocalOverlay(to: base)
        sessionIndexStore.setSessionIndexAndRebuildSortDates(replacement)
    }

    private func applyLocalSessionIndexUpsert(_ entry: AgentSessionIndexEntry) {
        sessionIndexStore.applyLocalUpsert(entry)
    }

    private func applyLocalSessionIndexRemoval(sessionID: UUID) {
        sessionIndexStore.applyLocalRemoval(sessionID: sessionID)
    }

    private func currentWorkspaceSnapshot(for owner: SessionIndexOwner) -> WorkspaceModel? {
        if let workspace = workspaceManager?.activeWorkspace,
           workspace.id == owner.workspaceID
        {
            return workspace
        }
        if let workspace = lastKnownWorkspaceSnapshot,
           workspace.id == owner.workspaceID
        {
            return workspace
        }
        return nil
    }

    // MARK: - Workspace Handling

    /// First, prepare phase of workspace-switch discard: bookkeeping and
    /// cancellation preparation only. Provider/controller ownership is NOT
    /// captured here — the graceful `cancelAgentRun` loop that follows still
    /// needs the live session's provider state for interrupt, terminal
    /// publication, and provider-session capture. Ownership transfer happens in
    /// `finalizeWorkspaceSwitchSessionDiscard` after all cancellation awaits.
    private func prepareWorkspaceSwitchSessionDiscard(
        _ session: TabSession,
        reason: String
    ) -> WorkspaceSwitchSessionDiscardContext {
        let context = WorkspaceSwitchSessionDiscardContext(
            tabID: session.tabID,
            session: session,
            boundSessionID: boundSessionID(for: session.tabID),
            preparedRunID: session.runID
        )
        removePendingUIRefresh(for: session.tabID)
        cancelPersistedLoad(for: session)
        // cancelEphemeralRuntimeState() cancels and nils agentTask before the
        // graceful cancelAgentRun() call in handleWorkspaceSwitch. See
        // prepareSessionForWindowClose for why this ordering is safe.
        session.cancelEphemeralRuntimeState()
        streamRuntime.clearPendingAssistantDelta(session)
        interactionRuntime.cancelPendingQuestion(for: session)
        interactionRuntime.cancelPendingApproval(for: session)
        AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
        if let runID = session.runID {
            _ = mcpRunToolCanceller(runID, "workspace_switch")
        }
        return context
    }

    /// Assembles the finalize-phase cleanup targets from the prepared discard
    /// contexts plus the current authoritative contents of `sessions`. Runs
    /// inside the no-await ownership-transfer slice. `workspaceSwitchInFlight`
    /// is not a universal admission fence, so a session may have been inserted
    /// into `sessions` (new tab) or replaced (same tab, new object) while the
    /// sequential cancellation loop was suspended; every such session is about
    /// to be erased by `sessions.removeAll()` and must be finalized too, or its
    /// provider/controllers/run routing would leak. Late-admitted sessions get
    /// the synchronous prepare bookkeeping here and skip graceful cancellation
    /// — context-terminal semantics, equivalent to detached teardown of a run
    /// that started during the switch. Each session object is finalized exactly
    /// once (object identity), so nothing is cleaned up twice.
    ///
    /// Order matters: the authoritative map contents are finalized FIRST, so
    /// tabID-keyed coordinator state (Claude/Codex tool trackers, launch
    /// metadata) is captured into the handle of the object that currently owns
    /// the tab. Finalizing a stale same-tab predecessor first would hand that
    /// tab-keyed state to the wrong target. Stale prepared objects — removed or
    /// replaced during the cancellation awaits — are finalized afterwards; by
    /// then they hold only their own instance state, which is exactly what
    /// still needs retiring.
    private func assembleWorkspaceSwitchCleanupTargets(
        preparedContexts: [WorkspaceSwitchSessionDiscardContext],
        reason: String
    ) -> [WorkspaceSwitchSessionCleanupTarget] {
        var contextsBySessionIdentity: [ObjectIdentifier: WorkspaceSwitchSessionDiscardContext] = [:]
        for context in preparedContexts {
            contextsBySessionIdentity[ObjectIdentifier(context.session)] = context
        }
        var targets: [WorkspaceSwitchSessionCleanupTarget] = []
        var finalizedSessionIdentities = Set<ObjectIdentifier>()
        // Authoritative map contents first: use the matching prepared context
        // when the object identity matches; late-admitted or replacement
        // objects get synchronous prepare bookkeeping here.
        for session in sessions.values {
            let identity = ObjectIdentifier(session)
            let context = contextsBySessionIdentity[identity]
                ?? prepareWorkspaceSwitchSessionDiscard(session, reason: reason)
            targets.append(finalizeWorkspaceSwitchSessionDiscard(context))
            finalizedSessionIdentities.insert(identity)
        }
        // Then prepared contexts whose objects were removed or replaced during
        // the cancellation awaits — their instance handles still need retiring.
        for context in preparedContexts {
            let identity = ObjectIdentifier(context.session)
            guard !finalizedSessionIdentities.contains(identity) else { continue }
            targets.append(finalizeWorkspaceSwitchSessionDiscard(context))
            finalizedSessionIdentities.insert(identity)
        }
        return targets
    }

    /// Second, finalize phase of workspace-switch discard: the ownership-transfer
    /// point. Must run after every cancellation await and in the same
    /// uninterrupted main-actor slice as `sessions.removeAll()` — no suspension
    /// may separate finalize from discard, so a successor can never install or
    /// observe state on a session between ownership transfer and discard.
    /// Everything the background cleanup task needs is snapshotted here;
    /// afterwards the discarded session holds no provider, controller, or run
    /// identity.
    private func finalizeWorkspaceSwitchSessionDiscard(
        _ context: WorkspaceSwitchSessionDiscardContext
    ) -> WorkspaceSwitchSessionCleanupTarget {
        let session = context.session
        var runIDs: [UUID] = []
        if let preparedRunID = context.preparedRunID {
            runIDs.append(preparedRunID)
        }
        if let currentRunID = session.runID, !runIDs.contains(currentRunID) {
            // A successor run started during the cancellation awaits; its MCP
            // routing needs cleanup alongside the prepared run's.
            runIDs.append(currentRunID)
        }
        let detachedClaude = claudeCoordinator.detachForWorkspaceSwitchFinalizeSync(session)
        let detachedCodex = codexCoordinator.detachForWorkspaceSwitchFinalizeSync(
            session,
            runIDs: runIDs
        )
        let provider = session.provider
        session.provider = nil
        session.acpSteeringFlushTask?.cancel()
        session.acpSteeringFlushTask = nil
        session.acpSteeringFlushID = nil
        session.settlePendingManagedACPSteeringAsNotAccepted()
        session.pendingACPSteeringInstructions.removeAll()
        let acpController = session.acpController
        session.acpController = nil
        // Workspace switch is context-terminal for the discarded session: force
        // semantics are correct here, and this slice is provably pre-successor.
        AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        return WorkspaceSwitchSessionCleanupTarget(
            tabID: context.tabID,
            session: session,
            boundSessionID: context.boundSessionID,
            runIDs: runIDs,
            provider: provider,
            acpController: acpController,
            detachedClaude: detachedClaude,
            detachedCodex: detachedCodex
        )
    }

    private enum WorkspaceExecutionDestination {
        case unowned
        case blocked
        case retained(AgentSessionRuntimeStore.Writer, AgentSessionRuntimeHost)
    }

    /// The workspace document names the carrier, but only the store can resolve its writer.
    /// Conflict or incomplete ownership never authorizes a second writer.
    private func workspaceExecutionDestination(_ workspace: WorkspaceModel) -> WorkspaceExecutionDestination {
        guard let tabID = workspace.activeComposeTabID,
              let sessionID = workspace.composeTabs.first(where: { $0.id == tabID })?.activeAgentSessionID
        else { return .unowned }
        switch runtimeSessionStore.resolveWriter(sessionID: sessionID, expectedWorkspaceID: workspace.id) {
        case .unavailable(.absent): return .unowned
        case .unavailable, .conflicting: return .blocked
        case let .unique(writer):
            guard let host = writer.scope.executableHost, host.route.identity.kind == .independent else {
                return writer.scope === runtimeSessionStore ? .unowned : .blocked
            }
            let session = writer.session
            let readiness = session.qualifiedRestorationReadiness
            // The exact retained writer can present its recovery UI. Command and save
            // admission still require authoritative restoration.
            let canPresentRecovery = !session.bindingTransitionInProgress
                && !session.runState.isActive && session.activeRunOwnership == nil
                && (readiness.isInterrupted || readiness.terminalFailure != nil)
            guard writer.binding.tabID == tabID, writer.isCurrent,
                  (session.hasLoadedPersistedState && session.permitsBoundOperationAndSave) || canPresentRecovery,
                  !host.scope.isRetiring,
                  host.workspaceActivation?.key.owner.workspaceID == workspace.id,
                  host.workspaceActivation?.owns(scope: host.scope, route: host.route) == true,
                  host.route.hasCurrentModelCatalogRoute,
                  host === runtimeHost || !host.scope.sessions.values.contains(where: { host.scope.presentation.hasPresenter(for: $0) })
            else { return .blocked }
            return .retained(writer, host)
        }
    }

    func handleWorkspaceSwitch(_ workspace: WorkspaceModel?) async {
        let preservesDrafts = refusedWorkspaceActivationOwner?.workspaceID == workspace?.id && workspace != nil
        let owner = sessionIndexStore.receiveWorkspaceSwitchNotification(workspace)
        await handleWorkspaceSwitch(workspace, owner: owner, preservesDrafts: preservesDrafts)
    }

    private func handleWorkspaceSwitch(_ workspace: WorkspaceModel?, owner: SessionIndexOwner, preservesDrafts: Bool = false) async {
        await Self.performingWorkspaceAdoptionFor.withValue(ObjectIdentifier(self)) {
            await performWorkspaceAdoption(workspace, owner: owner, preservesDrafts: preservesDrafts)
        }
    }

    private func performWorkspaceAdoption(
        _ workspace: WorkspaceModel?,
        owner: SessionIndexOwner,
        preservesDrafts: Bool = false
    ) async {
        // A refused or superseded adoption must wake only its own waiters.
        defer {
            finishDestructiveWorkspaceAdoption(owner)
            if let adoption = workspaceAdoption, adoption.owner == owner, adoption.result == nil {
                adoption.finish(.refused)
                if refusedWorkspaceActivationOwner == owner, !hasPreparedForWindowClose, !hasDetachedClosingPresentation {
                    activeSessionLoadInProgressTabID = nil
                    if !isActiveUISyncSuppressed { syncComposerUIState() }
                }
            }
            clearQueuedWorkspaceSwitchOwner(owner)
        }
        logAgentSessionDiscoveryAdoption(owner: owner, workspace: workspace, stage: 1)
        guard sessionIndexStore.isWorkspaceActivationCurrent(owner, workspace: workspace) else { return }
        beginDestructiveWorkspaceAdoption(owner)
        ui.sessionSidebar.invalidateSelectionForWorkspaceChange()
        sessionSidebarArchivedVisibleSessionCount = Self.sessionSidebarArchivedPageSize
        lastKnownWorkspaceSnapshot = workspace
        installSessionIndexOwner(owner, workspace: workspace)
        clearQueuedWorkspaceSwitchOwner(owner)
        logAgentSessionDiscoveryAdoption(owner: owner, workspace: workspace, stage: 2)
        guard sessionIndexStore.isOwnerCurrent(owner) else { return }
        // One discovery level per activation that actually takes ownership. Opened *after* the
        // ownership guard, and before any suspension point, so an activation that bails without a
        // successor cannot leave a level open that nothing will ever settle — restoration would
        // wait on this window forever. Every exit below either completes this level (this
        // activation is still the owner) or leaves it to the successor that superseded it; a stale
        // owner can never settle a level it does not own.
        let discoveryEpoch = beginAgentSessionLinkDiscoveryEpoch(workspaceID: workspace?.id)
        // Synchronous: only schedules the delayed, low-priority sweep for this workspace's storage.
        scheduleSessionAttachmentSweepIfNeeded(for: workspace)
        #if DEBUG
            let workspaceSwitchStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let workspaceSwitchInitialSessions = sessions.count
            let workspaceSwitchInitialActiveTabID = workspace?.activeComposeTabID
            restorePerfRecorder.event(
                "agentMode.workspaceSwitch.begin",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace?.id),
                    "hasWorkspace": "\(workspace != nil)",
                    "sessionsBefore": "\(workspaceSwitchInitialSessions)",
                    "activeTabID": restorePerfRecorder.shortID(workspaceSwitchInitialActiveTabID),
                    "isSystemWorkspace": "\(workspace?.isSystemWorkspace ?? false)"
                ]
            )
        #endif
        if workspace?.isSystemWorkspace == false {
            finishInitialSystemWorkspaceSessionListRefreshDeferral(refreshIfStillSystem: false)
        }
        let initialActiveTabID = workspace?.activeComposeTabID
        workspaceSwitchInFlight = workspace != nil
        activeSessionLoadInProgressTabID = initialActiveTabID
        if workspace != nil {
            publishLoadingTranscriptPresentation(tabID: initialActiveTabID)
            if !isActiveUISyncSuppressed,
               isAgentModeActive || canonicalWorkspaceHostPreparation != nil || refusedWorkspaceActivationOwner != nil
            {
                syncComposerUIState(tabID: initialActiveTabID)
            }
        }
        stopOpenCodeModelsSubscription()
        stopCursorModelsSubscription()
        uiRefreshTask?.cancel()
        uiRefreshTask = nil
        pendingUIRefreshScopesByTabID.removeAll()
        pendingAssistantPresentationByTabID.removeAll()

        #if DEBUG
            let teardownStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let teardownSessionCount = sessions.count
        #endif
        let outgoing = runtimeHost
        let presenterWindowID = windowID
        let activityCoordinator = workspaceManager?.workspaceActivityCoordinator ?? WindowStatesManager.shared.workspaceActivityCoordinator
        let activationLease: WorkspaceActivityCoordinator.ActivationLease?
        if canonicalWorkspaceHostPreparation != nil, let workspace {
            guard let lease = activityCoordinator.beginActivation(workspaceID: workspace.id) else {
                Self.workspaceActivationLog.error("Activation refused by workspace activity coordinator. window=\(presenterWindowID) epoch=\(owner.activationEpoch)")
                workspaceSwitchInFlight = false
                activeSessionLoadInProgressTabID = nil
                completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
                return
            }
            activationLease = lease
        } else {
            activationLease = nil
        }
        defer { if let activationLease { activityCoordinator.endActivation(activationLease) } }
        // Even if an explicit drain has already claimed it, never send an independent
        // owner through the legacy presentation teardown.
        let preservesOrigin = outgoing.workspaceActivation != nil
        let originatingCleanup = outgoing.workspaceSwitchCleanup
        var prepared: AgentSessionRuntimeHost?
        var retainedWriter: AgentSessionRuntimeStore.Writer?
        var destination: AgentSessionRuntimeHost?
        func ownsCurrentPresentation() -> Bool {
            !hasPreparedForWindowClose && !hasDetachedClosingPresentation && runtimeHost === outgoing
                && sessionIndexStore.isOwnerCurrent(owner)
                && sessionIndexStore.isWorkspaceActivationCurrent(owner, workspace: workspace)
        }
        func adoptionIsCurrent() -> Bool {
            !Task.isCancelled && ownsCurrentPresentation()
        }
        func settleRefusedDestination(_ reason: String) {
            guard ownsCurrentPresentation() else { return }
            Self.workspaceActivationLog.error("Activation refused. window=\(presenterWindowID) epoch=\(owner.activationEpoch) reason=\(reason, privacy: .public)")
            workspaceSwitchInFlight = false
            activeSessionLoadInProgressTabID = nil
            completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
        }
        func abandonPreparedDestination() {
            // There are no admitted writers in an unpublished candidate. Release its exact
            // activation and execution lease through the normal drain, without blocking adoption.
            if let prepared, runtimeHost !== prepared { prepared.beginRetirement().startIfNeeded() }
        }
        if let workspace, let prepare = canonicalWorkspaceHostPreparation {
            switch workspaceExecutionDestination(workspace) {
            case let .retained(writer, host):
                retainedWriter = writer
                destination = host
            case .blocked:
                settleRefusedDestination("saved carrier writer unavailable for presentation")
                return
            case .unowned:
                do {
                    prepared = try await prepare(workspace, owner, sessionIndexStore)
                    destination = prepared
                    #if DEBUG
                        await test_afterPreparingWorkspaceHost?(owner)
                    #endif
                } catch {
                    settleRefusedDestination("host preparation failed (\(type(of: error)))")
                    return
                }
            }
        } else if preservesOrigin, workspace != nil {
            // A canonical host is never retargeted to cover for missing destination composition.
            settleRefusedDestination("missing host preparation")
            return
        }
        func destinationIsCurrent() -> Bool {
            guard let destination, let workspace else { return true }
            let visible = workspaceManager?.activeWorkspace ?? workspace
            guard visible.id == workspace.id else { return false }
            if let retainedWriter {
                guard case let .retained(currentWriter, currentHost) = workspaceExecutionDestination(visible) else { return false }
                return currentHost === destination && currentWriter.identity == retainedWriter.identity
            }
            guard case .unowned = workspaceExecutionDestination(visible) else { return false }
            return destination.workspaceActivation?.key.owner == owner
                && destination.workspaceActivation?.isPresenterCurrent == true
                && destination.route.hasCurrentModelCatalogRoute && destination.scope.sessions.isEmpty && !destination.scope.isRetiring
                && destination.scope.execution != nil && destination.scope.installedInteractions != nil
                && destination.scope.persistence.composition != nil
        }
        guard adoptionIsCurrent(), destinationIsCurrent() else {
            abandonPreparedDestination()
            settleRefusedDestination("prepared host failed adoption checks")
            return
        }
        let cleanupTargets: [WorkspaceSwitchSessionCleanupTarget]
        if preservesOrigin {
            cleanupTargets = []
        } else {
            let oracleDrains = sessions.values.compactMap {
                outgoing.scope.interactions(routeID: outgoing.routeID, approvalStore: applyEditsApprovalStore).closeOracleBackground(for: $0)
            }
            for drain in oracleDrains {
                await drain.value
            }
            guard adoptionIsCurrent() else {
                abandonPreparedDestination()
                settleRefusedDestination("adoption cancelled during legacy cleanup")
                return
            }
            let discardContexts = sessions.values.map {
                prepareWorkspaceSwitchSessionDiscard($0, reason: "Cancelled due to workspace switch")
            }
            for session in sessions.values where session.runState.isActive {
                guard adoptionIsCurrent() else {
                    abandonPreparedDestination()
                    settleRefusedDestination("adoption cancelled during legacy cleanup")
                    return
                }
                guard sessions[session.tabID] === session else { continue }
                await cancelAgentRun(tabID: session.tabID, origin: .internalLifecycle)
            }
            guard adoptionIsCurrent() else {
                abandonPreparedDestination()
                settleRefusedDestination("adoption cancelled during legacy cleanup")
                return
            }
            // Finalize and remove the legacy owner's sessions in the same actor turn.
            cleanupTargets = assembleWorkspaceSwitchCleanupTargets(
                preparedContexts: discardContexts, reason: "Cancelled due to workspace switch"
            )
            claudeCoordinator.detachAllClaudeToolTrackingHandlersForWorkspaceSwitch()
            codexCoordinator.stop()
            claudeCoordinator.stop()
        }
        #if DEBUG
            restorePerfRecorder.event(
                "agentMode.workspaceSwitch.discardPrepared",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace?.id),
                    "sessionCount": "\(teardownSessionCount)",
                    "duration": teardownStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
            let clearStateStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        func retryDrafts() -> [UUID: String] {
            guard preservesDrafts, let workspace else { return [:] }
            // Only move drafts for tabs still owned by this workspace. Capture after any
            // suspension during preparation so edits made while Retry runs are included.
            let current = workspaceManager?.activeWorkspace ?? workspace
            return Dictionary(uniqueKeysWithValues: current.composeTabs.compactMap { tab in
                let text = sessions[tab.id]?.draftText ?? tabDraftText[tab.id]
                return text.map { (tab.id, $0) }
            })
        }
        if !preservesOrigin {
            tabDraftText = retryDrafts()
            sessions.removeAll()
        }
        // Clear the departing presenter's projection, not the retained execution state.
        transcriptRestoration.removeAll()
        activeTranscriptPresentationScope = nil
        if workspace == nil {
            workspaceSwitchInFlight = false
            if !preservesOrigin { clearBindings() }
        }
        tabsWithActiveAgentRun.removeAll()
        mcpControlledTabIDs.removeAll()
        sidebarObservedRunStateByTabID.removeAll()
        if !preservesOrigin {
            draftRestorationLedger.removeAll()
            originatingCleanup.scheduleBackgroundCleanup(targets: cleanupTargets, reason: "workspace_switch")
        }
        // No session created after this point belongs to this adoption's discard. Release only
        // our fence; an adoption queued during cancellation owns its own, newer fence.
        if destination == nil { finishDestructiveWorkspaceAdoption(owner) }
        // End of the no-await ownership-transfer slice. The awaits below are
        // safe after discard: worktree release is keyed by session ID and does
        // not read `sessions`, and window-scope approval cleanup is
        // window-scoped.
        for sessionID in Set(cleanupTargets.compactMap(\.boundSessionID)) {
            await releaseSessionWorktreeOwnership(sessionID: sessionID)
        }
        if !preservesOrigin || outgoing.routeID != windowID {
            await applyEditsApprovalStore.cleanupWindowScopes(
                windowID: windowID,
                reason: "Cancelled due to workspace switch"
            )
        }
        logAgentSessionDiscoveryAdoption(owner: owner, workspace: workspace, stage: 3)
        guard adoptionIsCurrent(), destinationIsCurrent() else {
            abandonPreparedDestination()
            settleRefusedDestination("destination changed during workspace cleanup")
            return
        }
        if preservesOrigin {
            withdrawUnpublishedComposerSubmissionsForPresentationLoss()
            guard adoptionIsCurrent(), destinationIsCurrent() else {
                abandonPreparedDestination()
                settleRefusedDestination("destination changed while withdrawing unpublished input")
                return
            }
            // Deletion or explicit retirement may have taken the exact origin while preparation
            // or cleanup was suspended. Its drain owns release; never re-retain a retiring scope.
            if preservableExecutionHost() === outgoing { outgoing.scope.retainExecutableHost() }
            detachRunPresentation()
        }
        if let destination {
            if destination !== outgoing {
                for (tabID, text) in retryDrafts() {
                    destination.scope.drafts.write(tabID: tabID, text: text)
                }
            }
            destination.scope.retainExecutableHost()
            runtimeHost = destination
            if preservesOrigin, outgoing !== destination { retireEmptyDetachedHost(outgoing) }
            finishDestructiveWorkspaceAdoption(owner)
            synchronizeRunPresentationAttachments(previous: [:])
            agentSessionLinkProjectionDidChange()
            guard sessionIndexStore.isOwnerCurrent(owner), runtimeHost === destination,
                  !hasDetachedClosingPresentation, !hasPreparedForWindowClose
            else { return }
            destination.workspaceActivation?.recordLifecycleProjectionOwner(sessionIndexStore, owner: owner)
        }
        #if DEBUG
            restorePerfRecorder.event(
                "agentMode.workspaceSwitch.clearState",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace?.id),
                    "duration": clearStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        completeWorkspaceAdoption(owner)
        scheduleSkillCatalogRefresh()

        guard let workspace else {
            activeSessionLoadInProgressTabID = nil
            if preservesOrigin, !isActiveUISyncSuppressed {
                syncComposerUIState(tabID: nil)
            }
            // A window with no workspace has no bindings to describe, which is a settled answer
            // rather than an unfinished one. Not completing here would make restoration wait forever
            // on a window that will never register a binding.
            completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
            #if DEBUG
                restorePerfRecorder.event(
                    "agentMode.workspaceSwitch.end",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(nil),
                        "outcome": "noWorkspace",
                        "duration": workspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        refreshSessionListCache(for: workspace, owner: owner)
        #if DEBUG
            restorePerfRecorder.event(
                "agentMode.workspaceSwitch.refreshScheduled",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "activeTabID": restorePerfRecorder.shortID(workspace.activeComposeTabID),
                    "baselineTabs": "\(sidebarRestoreBaseline?.entries.count ?? 0)"
                ]
            )
        #endif
        let resolvedActiveTabID = workspaceManager?.activeWorkspace?.activeComposeTabID ?? workspace.activeComposeTabID
        if let resolvedActiveTabID {
            activeSessionLoadInProgressTabID = resolvedActiveTabID
            // The workspace's compose-tab bindings are installed by now, so this window can describe
            // them. Only the active tab hydrates; the rest stay lazy and are described, not loaded.
            completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
            onTabChanged(resolvedActiveTabID, allowDuringWorkspaceSwitch: true)
            #if DEBUG
                restorePerfRecorder.event(
                    "agentMode.workspaceSwitch.end",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "outcome": "activeTabChanged",
                        "duration": workspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        activeSessionLoadInProgressTabID = nil
        completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
        if workspace.composeTabs.isEmpty {
            workspaceSwitchInFlight = false
            clearBindings()
            #if DEBUG
                restorePerfRecorder.event(
                    "agentMode.workspaceSwitch.end",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "outcome": "emptyWorkspace",
                        "duration": workspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
        } else {
            setActiveTranscriptBindingsHydrated(true)
            #if DEBUG
                restorePerfRecorder.event(
                    "agentMode.workspaceSwitch.end",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "outcome": "bindingsHydrated",
                        "duration": workspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
        }
    }

    private func persistedSidebarTabs(for workspace: WorkspaceModel) -> [ComposeTabState] {
        let activeTabIDs = Set(workspace.composeTabs.map(\.id))
        return workspace.composeTabs + workspace.stashedTabs.map(\.tab)
            .filter { !activeTabIDs.contains($0.id) }
    }

    nonisolated static func shouldSkipSessionListCacheRefresh(
        for workspace: WorkspaceModel,
        isInitialSystemWorkspaceRefreshDeferred: Bool
    ) -> Bool {
        workspace.isSystemWorkspace && isInitialSystemWorkspaceRefreshDeferred
    }

    private func refreshSessionListCache(
        for workspace: WorkspaceModel,
        owner explicitOwner: SessionIndexOwner? = nil
    ) {
        guard let owner = explicitOwner ?? sessionIndexOwner,
              owner.workspaceID == workspace.id,
              sessionIndexStore.isOwnerCurrent(owner)
        else {
            return
        }

        #if DEBUG
            let requestBuildStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let persistedTabs = persistedSidebarTabs(for: workspace)
        var tabNameByID: [UUID: String] = [:]
        tabNameByID.reserveCapacity(persistedTabs.count)
        for tab in persistedTabs {
            tabNameByID[tab.id] = tab.name
        }
        let validTabIDs = Set(tabNameByID.keys)
        var boundSessionIDByTabID: [UUID: UUID] = [:]
        boundSessionIDByTabID.reserveCapacity(persistedTabs.count)
        for tab in persistedTabs {
            if let activeAgentSessionID = tab.activeAgentSessionID {
                boundSessionIDByTabID[tab.id] = activeAgentSessionID
            }
        }
        for session in sessions.values where validTabIDs.contains(session.tabID) {
            if let sessionID = session.activeAgentSessionID {
                boundSessionIDByTabID[session.tabID] = sessionID
            } else {
                boundSessionIDByTabID.removeValue(forKey: session.tabID)
            }
        }
        let prioritizedTabID = workspace.activeComposeTabID
        let fullRequest = AgentSessionSidebarBuildRequest(
            workspace: workspace,
            tabNameByID: tabNameByID,
            validTabIDs: validTabIDs,
            boundSessionIDByTabID: boundSessionIDByTabID,
            prioritizedTabID: nil
        )
        #if DEBUG
            restorePerfRecorder.event(
                "agentSessionIndex.requestBuilt",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "activationEpoch": "\(owner.activationEpoch)",
                    "duration": requestBuildStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured",
                    "persistedTabs": "\(persistedTabs.count)",
                    "validTabs": "\(validTabIDs.count)",
                    "boundSessions": "\(boundSessionIDByTabID.count)",
                    "baselineTabs": "\(ownerValidatedSidebarRestoreBaseline?.entries.count ?? 0)",
                    "hasPrioritizedTab": "\(prioritizedTabID != nil)",
                    "prioritizedTabID": restorePerfRecorder.shortID(prioritizedTabID),
                    "isSystemWorkspace": "\(workspace.isSystemWorkspace)",
                    "deferralArmed": "\(initialSystemWorkspaceSessionListRefreshDeferralReason != nil)"
                ]
            )
        #endif

        cancelSessionIndexRefresh()
        sessionListCacheGeneration &+= 1
        let token = SessionIndexRefreshToken(owner: owner, generation: sessionListCacheGeneration)
        activeSessionIndexRefreshToken = token
        // Pending, deferred or replaced index sides transfer to this token without release (§5.5).
        sessionIndexStore.beginSidebarRestoreIndex(generation: token.generation, owner: owner)
        activeSessionIndexRefreshWorkspace = workspace
        activeSessionIndexRefreshValidTabIDs = validTabIDs
        activeSessionIndexRefreshBoundSessionIDByTabID = boundSessionIDByTabID
        activeSessionIndexRefreshBaselineEntries = sessionIndex
        activeSessionIndexRefreshPrioritizedEntries.removeAll()
        activeSessionIndexRefreshFullEntries.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
        sessionIndexStore.setSessionListCacheReady(false, for: owner)

        if Self.shouldSkipSessionListCacheRefresh(
            for: workspace,
            isInitialSystemWorkspaceRefreshDeferred: initialSystemWorkspaceSessionListRefreshDeferralReason != nil
        ) {
            completeSkippedSessionListCacheRefresh(
                for: workspace,
                token: token,
                reason: initialSystemWorkspaceSessionListRefreshDeferralReason ?? "initialSystemWorkspaceDeferred"
            )
            return
        }

        let prioritizedBuilder = sidebarPrioritizedIndexBuilder
        let streamBuilder = sidebarIndexStreamBuilder
        let restoreBatchSize = Self.sessionSidebarRestoreBatchSize(forPersistedTabCount: persistedTabs.count)
        sessionListCacheTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            #if DEBUG
                let taskStartMS = restorePerfRecorder.timestampMSIfEnabled()
                var prioritizedDurationMS: Double?
                var streamDurationMS: Double?
                var streamBatchCount = 0
                var streamEntryCount = 0
            #endif
            do {
                if let prioritizedTabID, let prioritizedTabName = tabNameByID[prioritizedTabID] {
                    let prioritizedBoundSessionIDByTabID = boundSessionIDByTabID[prioritizedTabID]
                        .map { [prioritizedTabID: $0] } ?? [:]
                    #if DEBUG
                        let prioritizedStartMS = restorePerfRecorder.timestampMSIfEnabled()
                    #endif
                    let prioritizedResult = try await prioritizedBuilder(
                        AgentSessionSidebarBuildRequest(
                            workspace: workspace,
                            tabNameByID: [prioritizedTabID: prioritizedTabName],
                            validTabIDs: [prioritizedTabID],
                            boundSessionIDByTabID: prioritizedBoundSessionIDByTabID
                        )
                    )
                    #if DEBUG
                        if let prioritizedStartMS {
                            prioritizedDurationMS = restorePerfRecorder.elapsedMS(since: prioritizedStartMS)
                        }
                    #endif
                    guard !Task.isCancelled else { return }
                    await applySidebarIndexBatch(
                        AgentSessionSidebarBuildBatch(
                            entriesBySessionID: prioritizedResult.entriesBySessionID,
                            preferredSessionIDByTabID: prioritizedResult.preferredSessionIDByTabID
                        ),
                        token: token,
                        isFullRefresh: false
                    )
                }
                await Task.yield()
                guard await notePrioritizedActiveSessionRestoreStatus(
                    token: token,
                    prioritizedTabID: prioritizedTabID
                ) else {
                    return
                }

                var streamRetryCount = 0
                while true {
                    do {
                        #if DEBUG
                            let streamStartMS = restorePerfRecorder.timestampMSIfEnabled()
                        #endif
                        let stream = await streamBuilder(fullRequest, restoreBatchSize)
                        for try await batch in stream {
                            #if DEBUG
                                streamBatchCount += 1
                                streamEntryCount += batch.entriesBySessionID.count
                            #endif
                            guard !Task.isCancelled else { return }
                            await applySidebarIndexBatch(
                                batch,
                                token: token,
                                isFullRefresh: true
                            )
                        }
                        guard !Task.isCancelled else { return }
                        #if DEBUG
                            if let streamStartMS {
                                streamDurationMS = restorePerfRecorder.elapsedMS(since: streamStartMS)
                            }
                        #endif
                        break
                    } catch {
                        guard !Task.isCancelled else { return }
                        guard streamRetryCount < Self.sessionSidebarRestoreRetryLimit,
                              await prepareSidebarIndexStreamRetry(token: token)
                        else {
                            throw error
                        }
                        streamRetryCount += 1
                        #if DEBUG
                            restorePerfRecorder.log(
                                "agentSessionIndex.refreshRetry windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspace.id)) activationEpoch=\(owner.activationEpoch) generation=\(token.generation) retry=\(streamRetryCount) error=\(String(describing: error))"
                            )
                        #endif
                        await Task.yield()
                    }
                }
                #if DEBUG
                    if let taskStartMS {
                        restorePerfRecorder.log(
                            "agentSessionIndex.refreshComplete windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspace.id)) activationEpoch=\(owner.activationEpoch) generation=\(token.generation) batches=\(streamBatchCount) streamEntries=\(streamEntryCount) retries=\(streamRetryCount) prioritized=\(prioritizedDurationMS.map(restorePerfRecorder.formatMS) ?? "notRun") stream=\(streamDurationMS.map(restorePerfRecorder.formatMS) ?? "notMeasured") total=\(restorePerfRecorder.formatElapsedMS(since: taskStartMS))"
                        )
                    }
                #endif
                await applySidebarIndexCompletion(token: token)
            } catch {
                guard !Task.isCancelled else { return }
                #if DEBUG
                    if let taskStartMS {
                        restorePerfRecorder.log(
                            "agentSessionIndex.refreshFailure windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspace.id)) activationEpoch=\(owner.activationEpoch) generation=\(token.generation) batches=\(streamBatchCount) streamEntries=\(streamEntryCount) total=\(restorePerfRecorder.formatElapsedMS(since: taskStartMS)) error=\(String(describing: error))"
                        )
                    }
                #endif
                await applySidebarIndexFailure(token: token)
            }
        }
    }

    private func completeSkippedSessionListCacheRefresh(
        for workspace: WorkspaceModel,
        token: SessionIndexRefreshToken,
        reason: String
    ) {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner),
              workspace.id == token.owner.workspaceID
        else {
            return
        }
        activeSessionIndexRefreshBaselineEntries.removeAll()
        activeSessionIndexRefreshPrioritizedEntries.removeAll()
        activeSessionIndexRefreshFullEntries.removeAll()
        let joinIsActive = sessionIndexStore.ownerValidatedSidebarRestoreJoin != nil
        if joinIsActive {
            // Deliberate launch deferral, not a terminal skip: the scheduled real refresh adopts the
            // join; a declined deferral settles it explicitly (§5.5).
            sessionIndexStore.deferSidebarRestoreIndex(.initialSystemDeferral, owner: token.owner)
        } else {
            publishSessionIndexReplacement([:], token: token)
        }
        sessionListCacheTask = nil
        activeSessionIndexRefreshToken = nil
        activeSessionIndexRefreshWorkspace = nil
        activeSessionIndexRefreshValidTabIDs.removeAll()
        activeSessionIndexRefreshBoundSessionIDByTabID.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
        if !joinIsActive {
            sessionIndexStore.setSessionListCacheReady(true, for: token.owner)
        }
        #if DEBUG
            restorePerfRecorder.log(
                "agentSessionIndex.refreshSkipped windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspace.id)) activationEpoch=\(token.owner.activationEpoch) generation=\(token.generation) reason=\(reason) managerInitialized=\(workspaceManager?.isInitialized == true) managerSwitching=\(workspaceManager?.isSwitchingWorkspace == true)"
            )
        #endif
    }

    private func shouldAcceptSidebarIndexEntry(_ entry: AgentSessionIndexEntry) -> Bool {
        switch persistentBindingResolution(for: entry.id) {
        case let .unique(tabID):
            return tabID == entry.tabID
        case .ambiguous:
            return false
        case .notFound:
            if let liveBinding = sessions[entry.tabID]?.activeAgentSessionID {
                return liveBinding == entry.id
            }
            if let workspaceBinding = workspaceManager?.activeAgentSessionID(forTabID: entry.tabID) {
                return workspaceBinding == entry.id
            }
            return true
        }
    }

    private func shouldAcceptSidebarIndexEntry(
        _ entry: AgentSessionIndexEntry,
        token: SessionIndexRefreshToken
    ) -> Bool {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner),
              activeSessionIndexRefreshValidTabIDs.contains(entry.tabID)
        else {
            return false
        }
        if let explicitSessionID = activeSessionIndexRefreshBoundSessionIDByTabID[entry.tabID] {
            return explicitSessionID == entry.id
        }
        if activeSessionIndexRefreshBoundSessionIDByTabID.contains(where: { tabID, sessionID in
            sessionID == entry.id && tabID != entry.tabID
        }) {
            return false
        }
        if let liveBinding = sessions[entry.tabID]?.activeAgentSessionID {
            return liveBinding == entry.id
        }
        return true
    }

    private func applySidebarIndexBatch(
        _ batch: AgentSessionSidebarBuildBatch,
        token: SessionIndexRefreshToken,
        isFullRefresh: Bool
    ) {
        #if DEBUG
            let applyStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return
        }
        var acceptedEntries: [UUID: AgentSessionIndexEntry] = [:]
        var updatedTabIDs: Set<UUID> = []
        for (sessionID, entry) in batch.entriesBySessionID
            where shouldAcceptSidebarIndexEntry(entry, token: token)
        {
            acceptedEntries[sessionID] = entry
            updatedTabIDs.insert(entry.tabID)
        }
        for tabID in batch.preferredSessionIDByTabID.keys
            where activeSessionIndexRefreshValidTabIDs.contains(tabID)
        {
            updatedTabIDs.insert(tabID)
        }

        if isFullRefresh {
            activeSessionIndexRefreshFullEntries.merge(acceptedEntries) { _, new in new }
            activeSessionIndexRefreshHasPublishedFullBatch = true
            var provisional = activeSessionIndexRefreshBaselineEntries
            provisional.merge(activeSessionIndexRefreshPrioritizedEntries) { _, new in new }
            provisional.merge(activeSessionIndexRefreshFullEntries) { _, new in new }
            publishSessionIndexReplacement(provisional, token: token)
        } else if !activeSessionIndexRefreshHasPublishedFullBatch {
            activeSessionIndexRefreshPrioritizedEntries.merge(acceptedEntries) { _, new in new }
            var provisional = activeSessionIndexRefreshBaselineEntries
            provisional.merge(activeSessionIndexRefreshPrioritizedEntries) { _, new in new }
            publishSessionIndexReplacement(provisional, token: token)
        }
        let resumeTriggered = resumePendingActiveSessionLoadIfNeeded(updatedTabIDs: updatedTabIDs)
        #if DEBUG
            restorePerfRecorder.event(
                "agentSessionIndex.applyBatch",
                fields: [
                    "windowID": "\(windowID)",
                    "activationEpoch": "\(token.owner.activationEpoch)",
                    "generation": "\(token.generation)",
                    "isFullRefresh": "\(isFullRefresh)",
                    "entries": "\(batch.entriesBySessionID.count)",
                    "acceptedEntries": "\(acceptedEntries.count)",
                    "updatedTabs": "\(updatedTabIDs.count)",
                    "sessionIndexAfter": "\(sessionIndex.count)",
                    "resumeTriggered": "\(resumeTriggered)",
                    "total": applyStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
    }

    @discardableResult
    private func resumePendingActiveSessionLoadIfNeeded(updatedTabIDs: Set<UUID>) -> Bool {
        guard let targetTabID = activeSessionLoadInProgressTabID,
              updatedTabIDs.contains(targetTabID)
        else {
            return false
        }
        guard explicitActiveSessionID(for: targetTabID) != nil else {
            return false
        }
        guard workspaceManager?.isSwitchingWorkspace != true else {
            return false
        }
        onTabChanged(targetTabID)
        return true
    }

    private func prepareSidebarIndexStreamRetry(token: SessionIndexRefreshToken) -> Bool {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return false
        }

        activeSessionIndexRefreshFullEntries.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
        var provisional = activeSessionIndexRefreshBaselineEntries
        provisional.merge(activeSessionIndexRefreshPrioritizedEntries) { _, new in new }
        publishSessionIndexReplacement(provisional, token: token)
        return true
    }

    /// Terminal index outcome for the current token: staged into an active restoration join (released
    /// once the selected side settles), otherwise published directly as an ordinary metadata refresh.
    private func finishSessionIndexRefresh(
        token: SessionIndexRefreshToken,
        entries: [UUID: AgentSessionIndexEntry],
        outcome: AgentSidebarRestoreJoin.IndexOutcome,
        ready: Bool
    ) {
        // A released join no longer absorbs stale callbacks; readiness needs the same token fence
        // as replacement publication, even when the positional deadline has already expired.
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else { return }
        let staged = sessionIndexStore.recordSidebarRestoreIndexTerminal(
            generation: token.generation,
            owner: token.owner,
            outcome: outcome,
            entries: entries,
            ready: ready
        )
        #if DEBUG
            restorePerfRecorder.event(
                "sidebarRestore.indexTerminal",
                fields: [
                    "windowID": "\(windowID)",
                    "activationEpoch": "\(token.owner.activationEpoch)",
                    "generation": "\(token.generation)",
                    "outcome": String(describing: outcome),
                    "staged": "\(staged)",
                    "released": "\(sessionIndexStore.sidebarRestoreBaseline == nil)"
                ]
            )
        #endif
        guard !staged else { return }
        publishSessionIndexReplacement(entries, token: token)
        sessionIndexStore.setSessionListCacheReady(ready, for: token.owner)
    }

    private func applySidebarIndexCompletion(token: SessionIndexRefreshToken) {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return
        }
        finishSessionIndexRefresh(
            token: token,
            entries: activeSessionIndexRefreshFullEntries,
            outcome: .success,
            ready: true
        )
        sessionListCacheTask = nil
        activeSessionIndexRefreshToken = nil
        activeSessionIndexRefreshWorkspace = nil
        activeSessionIndexRefreshValidTabIDs.removeAll()
        activeSessionIndexRefreshBoundSessionIDByTabID.removeAll()
        activeSessionIndexRefreshBaselineEntries.removeAll()
        activeSessionIndexRefreshPrioritizedEntries.removeAll()
        activeSessionIndexRefreshFullEntries.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
    }

    private func applySidebarIndexFailure(token: SessionIndexRefreshToken) {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return
        }
        // Existing conservative rollback: partial reads never imply authoritative deletion.
        finishSessionIndexRefresh(
            token: token,
            entries: activeSessionIndexRefreshBaselineEntries,
            outcome: .failed,
            ready: false
        )
        sessionListCacheTask = nil
        activeSessionIndexRefreshToken = nil
        activeSessionIndexRefreshWorkspace = nil
        activeSessionIndexRefreshValidTabIDs.removeAll()
        activeSessionIndexRefreshBoundSessionIDByTabID.removeAll()
        activeSessionIndexRefreshBaselineEntries.removeAll()
        activeSessionIndexRefreshPrioritizedEntries.removeAll()
        activeSessionIndexRefreshFullEntries.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
    }

    private func notePrioritizedActiveSessionRestoreStatus(
        token: SessionIndexRefreshToken,
        prioritizedTabID: UUID?
    ) -> Bool {
        #if DEBUG
            let waitStartMS = restorePerfRecorder.timestampMSIfEnabled()
            func logActiveRestoreWait(outcome: String, waited: Bool) {
                restorePerfRecorder.event(
                    "agentSessionIndex.activeRestoreWait",
                    fields: [
                        "windowID": "\(windowID)",
                        "generation": "\(token.generation)",
                        "prioritizedTabID": restorePerfRecorder.shortID(prioritizedTabID),
                        "outcome": outcome,
                        "waited": "\(waited)",
                        "duration": waitStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            }
        #endif
        guard let prioritizedTabID else {
            let shouldContinue = activeSessionIndexRefreshToken == token
                && sessionIndexStore.isOwnerCurrent(token.owner)
            #if DEBUG
                logActiveRestoreWait(outcome: "noPrioritizedTab", waited: false)
            #endif
            return shouldContinue
        }
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            #if DEBUG
                logActiveRestoreWait(outcome: "generationChangedBeforeStatus", waited: false)
            #endif
            return false
        }
        guard activeSessionLoadInProgressTabID == prioritizedTabID else {
            #if DEBUG
                logActiveRestoreWait(outcome: "notActiveLoadingTarget", waited: false)
            #endif
            return true
        }
        guard sessions[prioritizedTabID]?.persistedLoadTask != nil else {
            let shouldContinue = activeSessionIndexRefreshToken == token
                && sessionIndexStore.isOwnerCurrent(token.owner)
            #if DEBUG
                logActiveRestoreWait(outcome: "notWaitingNoPersistedLoadTask", waited: false)
            #endif
            return shouldContinue
        }
        #if DEBUG
            logActiveRestoreWait(outcome: "notWaitingLoadInProgress", waited: false)
        #endif
        return true
    }

    func preflightComposeTabsRemoval(
        _ tabIDs: Set<UUID>,
        reason _: PromptViewModel.ComposeTabRemovalReason,
        workspaceID: UUID
    ) async -> PromptViewModel.ComposeTabRemovalDecision {
        guard workspaceManager?.workspaces.contains(where: { $0.id == workspaceID }) == true else {
            return .abort(.init(
                stage: .requiredSessionFlush,
                tabID: nil,
                message: "The owning workspace changed before required session persistence."
            ))
        }
        var flushedSessionClaims: [RemovalPreflightSessionClaim] = []
        var noSaveRequiredTabIDs: Set<UUID> = []
        for tabID in tabIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            if persistenceRuntime.canRemoveWithoutRequiredSave(for: tabID, workspaceID: workspaceID) {
                // No write or durability acknowledgement: removing this clean replica can
                // itself resolve a conflicting claim. Keep its snapshot in the final fence.
                noSaveRequiredTabIDs.insert(tabID)
                flushedSessionClaims.append(removalPreflightSessionClaim(for: tabID))
                continue
            }
            switch await persistenceRuntime.flushSaveRequired(for: tabID, workspaceID: workspaceID) {
            case .success:
                flushedSessionClaims.append(removalPreflightSessionClaim(for: tabID))
            case let .failure(failure):
                return .abort(.init(
                    stage: .requiredSessionFlush,
                    tabID: tabID,
                    message: failure.message
                ))
            }
        }
        guard flushedSessionClaims.allSatisfy({ removalPreflightSessionClaim(for: $0.tabID) == $0 }),
              noSaveRequiredTabIDs.allSatisfy({ persistenceRuntime.canRemoveWithoutRequiredSave(for: $0, workspaceID: workspaceID) })
        else {
            return .abort(.init(
                stage: .requiredSessionFlush,
                tabID: nil,
                message: "A target session changed after required persistence completed."
            ))
        }
        return .proceed
    }

    func handleComposeTabsDidRemove(
        _ tabIDs: Set<UUID>,
        reason: PromptViewModel.ComposeTabRemovalReason,
        workspaceID: UUID
    ) async -> [PromptViewModel.ComposeTabPostRemovalIssue] {
        let removalWorkspace = workspaceManager?.workspaces.first(where: { $0.id == workspaceID })
        var issues: [PromptViewModel.ComposeTabPostRemovalIssue] = []
        let orderedTabIDs = tabIDs.sorted(by: { $0.uuidString < $1.uuidString })

        func tabIsRemoved(_ tabID: UUID, from workspace: WorkspaceModel) -> Bool {
            !workspace.composeTabs.contains(where: { $0.id == tabID })
                && !workspace.stashedTabs.contains(where: { $0.tab.id == tabID })
        }

        let runtimeCleanupTabIDs: Set<UUID> = if workspaceManager == nil {
            tabIDs
        } else if let removalWorkspace {
            Set(tabIDs.filter { tabID in
                switch reason {
                case .stash:
                    !removalWorkspace.composeTabs.contains(where: { $0.id == tabID })
                case .close, .deleteStashed:
                    tabIsRemoved(tabID, from: removalWorkspace)
                }
            })
        } else {
            []
        }
        if removalWorkspace != nil {
            issues.append(contentsOf: tabIDs.subtracting(runtimeCleanupTabIDs).map { tabID in
                .init(
                    tabID: tabID,
                    reason: reason,
                    message: "The chat was recreated before runtime cleanup."
                )
            })
        }

        if workspaceManager != nil, workspaceManager?.activeWorkspaceID != workspaceID {
            if reason != .stash {
                if let removalWorkspace {
                    let durableTabIDs = Set(tabIDs.filter { tabIsRemoved($0, from: removalWorkspace) })
                    let reintroducedTabIDs = tabIDs.subtracting(durableTabIDs)
                    issues.append(contentsOf: reintroducedTabIDs.map { tabID in
                        .init(
                            tabID: tabID,
                            reason: reason,
                            message: "The chat was recreated before durable cleanup."
                        )
                    })
                    let failures = await agentSessionsBatchDeleter(durableTabIDs, removalWorkspace)
                    issues.append(contentsOf: failures.map { tabID, failure in
                        .init(tabID: tabID, reason: reason, message: failure.localizedDescription)
                    })
                } else {
                    issues.append(contentsOf: orderedTabIDs.map { tabID in
                        .init(
                            tabID: tabID,
                            reason: reason,
                            message: "The owning workspace is no longer available for durable cleanup."
                        )
                    })
                }
            }
            return issues
        }
        let orderedRuntimeCleanupTabIDs = orderedTabIDs.filter(runtimeCleanupTabIDs.contains)
        let capturedSessionsByTabID = Dictionary(
            uniqueKeysWithValues: orderedRuntimeCleanupTabIDs.map { ($0, sessions[$0]) }
        )
        let capturedBoundSessionIDByTabID = Dictionary(
            uniqueKeysWithValues: orderedRuntimeCleanupTabIDs.map { ($0, boundSessionID(for: $0)) }
        )
        for tabID in orderedRuntimeCleanupTabIDs {
            if let capturedSession = capturedSessionsByTabID[tabID] ?? nil,
               sessions[tabID] === capturedSession
            {
                sessions.removeValue(forKey: tabID)
                // Tab removal drops that tab's ephemeral presentation state (§4.1).
                transcriptRestoration.removeTab(tabID)
            }
        }
        // Drop any sidebar attention / observed run-state for tabs that are
        // going away so we don't leave dangling entries referring to dead IDs.
        if workspaceManager == nil || workspaceManager?.activeWorkspaceID == workspaceID {
            cleanupSidebarRunAttention(tabIDs: runtimeCleanupTabIDs)
        }
        for tabID in orderedRuntimeCleanupTabIDs {
            #if DEBUG
                if let test_composeTabRemovalTeardownObserver {
                    await test_composeTabRemovalTeardownObserver(tabID)
                }
            #endif
            let capturedSession = capturedSessionsByTabID[tabID] ?? nil
            let boundID = capturedBoundSessionIDByTabID[tabID] ?? nil
            if let session = capturedSession {
                if sessions[tabID] == nil {
                    removePendingUIRefresh(for: tabID)
                }
                cancelPersistedLoad(for: session)
                session.cancelEphemeralRuntimeState()
                // Cancel pending question
                interactionRuntime.cancelPendingQuestion(for: session)
                interactionRuntime.cancelPendingApproval(for: session)
                interactionRuntime.cancelPendingApplyEditsReview(for: session, reason: "Cancelled because tab is closing")
                await teardownApplyEditsApprovalSessionSync(for: session, cleanupScope: true)
                AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
                await teardownMCPControl(for: session, cleanupSessionStore: true)

                // Cancel agent run
                if session.runState.isActive {
                    await runService.cancelRun(tabID: tabID, session: session)
                }

                // All compose-tab removal reasons detach the live TabSession owner from `sessions`.
                // Release retained ACP runtimes before that controller handle can become unreachable.
                await cleanupACPStateForDeletedSession(session)
                await codexCoordinator.shutdownCodexSession(session)
                await claudeCoordinator.shutdownClaudeSession(session)
            }
            if sessions[tabID] == nil {
                await cleanupLegacyMCPRunRoutingIfPresent(
                    boundSessionID: boundID,
                    liveSession: capturedSession,
                    reason: "compose_tab_close"
                )
            }
            if sessions[tabID] == nil {
                await releaseSessionWorktreeOwnership(sessionID: boundID)
            }
            let currentRemovalWorkspace = workspaceManager?.workspaces.first(where: { $0.id == workspaceID })
            let projectionStillRemoved = currentRemovalWorkspace.map { workspace in
                switch reason {
                case .stash:
                    !workspace.composeTabs.contains(where: { $0.id == tabID })
                case .close, .deleteStashed:
                    tabIsRemoved(tabID, from: workspace)
                }
            } ?? false
            let tabCleanupIsStillOwned = sessions[tabID] == nil && (workspaceManager == nil || projectionStillRemoved)
            if tabCleanupIsStillOwned {
                tabsWithActiveAgentRun.remove(tabID)
            }
            if reason != .stash,
               workspaceManager == nil || workspaceManager?.activeWorkspaceID == workspaceID,
               tabCleanupIsStillOwned
            {
                removeSessionIndex(forTabID: tabID)
                tabDraftText.removeValue(forKey: tabID)
                draftRestorationLedger.remove(tabID: tabID)
                sessionIndexStore.removeSortDate(forTabID: tabID)
            }
            #if DEBUG
                perfRecorder.markSidebarDeleteAgentCleanupComplete(
                    tabID: tabID,
                    source: "AgentModeViewModel.handleComposeTabsDidRemove",
                    fields: ["reason": String(describing: reason)]
                )
            #endif
        }
        if reason != .stash {
            let durableWorkspace = workspaceManager?.workspaces.first(where: { $0.id == workspaceID }) ?? removalWorkspace
            if let durableWorkspace {
                let durableTabIDs = Set(tabIDs.filter { tabID in
                    tabIsRemoved(tabID, from: durableWorkspace) && sessions[tabID] == nil
                })
                let unsettledTabIDs = tabIDs.subtracting(durableTabIDs)
                issues.append(contentsOf: unsettledTabIDs.map { tabID in
                    .init(
                        tabID: tabID,
                        reason: reason,
                        message: "The chat was recreated before durable cleanup."
                    )
                })
                let failures = await agentSessionsBatchDeleter(durableTabIDs, durableWorkspace)
                for tabID in failures.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                    guard let failure = failures[tabID] else { continue }
                    print("[AgentModeVM] Failed to delete removed session data for \(tabID): \(failure)")
                    issues.append(.init(
                        tabID: tabID,
                        reason: reason,
                        message: failure.localizedDescription
                    ))
                }
            } else {
                issues.append(contentsOf: orderedTabIDs.map { tabID in
                    .init(
                        tabID: tabID,
                        reason: reason,
                        message: "The owning workspace is no longer available for durable cleanup."
                    )
                })
            }
        }
        #if DEBUG
            AgentTranscriptDebugInstrumentation.removeRefreshInputSignatures(for: tabIDs)
        #endif
        return issues
    }

    // MARK: - Persistence

    private func removalPreflightSessionClaim(for tabID: UUID) -> RemovalPreflightSessionClaim {
        guard let session = sessions[tabID] else {
            return RemovalPreflightSessionClaim(
                tabID: tabID,
                sessionIdentity: nil,
                activeAgentSessionID: nil,
                binding: nil,
                bindingTransitionGeneration: 0,
                sourceItemsRevision: 0,
                persistenceMutationGeneration: 0,
                saveRequestGeneration: 0
            )
        }
        return RemovalPreflightSessionClaim(
            tabID: tabID,
            sessionIdentity: ObjectIdentifier(session),
            activeAgentSessionID: session.activeAgentSessionID,
            binding: session.persistentSessionBindingIdentity,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            sourceItemsRevision: session.sourceItemsRevision,
            persistenceMutationGeneration: session.persistenceMutationGeneration,
            saveRequestGeneration: session.saveRequestGeneration
        )
    }

    var attachmentRuntime: AgentSessionAttachmentRuntime {
        let runtime = runtimeSessionStore.attachments
        guard runtime.configuration == nil else { return runtime }
        runtime.clearsConsumedFiles = clearConsumedAttachmentsAfterProviderConsumption
        runtime.limits = sessionAttachmentLimits
        runtime.configuration = .init(
            location: { [weak self] session in self?.attachmentLocation(for: session) },
            locationIsCurrent: { [weak self] location, session in
                guard let self, let current = attachmentLocation(for: session) else { return false }
                return current.retainedRoot == location.retainedRoot
            }
        )
        runtime.invalidatePreviews = { paths in
            guard !paths.isEmpty else { return }
            AttachmentTilePreviewCache.shared.retainedImages.invalidate(paths: paths)
        }
        // Both services share the same scope; the persistence adapter is installed before a
        // retention completion can schedule its canonical-path repair.
        _ = persistenceRuntime
        return runtime
    }

    var persistenceRuntime: AgentSessionPersistenceRuntime {
        let runtime = runtimeSessionStore.persistence
        if runtime.composition == nil { installPersistenceComposition(runtime) }
        return runtime
    }

    private func installPersistenceComposition(_ runtime: AgentSessionPersistenceRuntime) {
        runtime.perfRecorder = perfRecorder
        runtime.saver = agentSessionSaver
        runtime.composition = .init(
            workspace: { [weak self] in self?.workspaceManager?.activeWorkspace },
            workspaceWithID: { [weak self] id in self?.workspaceManager?.workspace(withID: id) },
            displayName: { [weak self] id in self?.resolvedSessionDisplayName(for: id) ?? AgentSessionRestoreSupport.normalizedSessionTitle(nil) },
            isSuppressed: { [weak self] in self?.suppressesAgentSessionPersistence ?? false },
            bypassesSuppression: { [weak self] in self?.bypassesAgentSessionPersistenceSuppressionForTesting ?? false },
            isPreparedSavedHost: { [weak self] in self?.workspaceManager?.isSessionRuntimeProjection == true },
            creationIsCurrent: { [weak self] handle in self?.freshSessionCreationIsCurrent(handle) == true },
            admitBinding: { [weak self] session in
                guard let self else { return nil }
                var creation: AgentSessionCreationHandle?
                guard let id = ensureSessionBoundToTab(session, onCreated: { creation = $0 }) else { return nil }
                return .init(sessionID: id, creation: creation)
            },
            isRestoringConfiguration: { [weak self] in self?.isRestoringState ?? false }
        )
        runtime.presentation = .init(
            currentTabID: { [weak self] in self?.currentTabID },
            isActivelyPresenting: { [weak self] in self?.canBuildOrPublishActiveTranscriptBindings(for: $0) == true },
            didRefreshDerivedState: { [weak self] in self?.publishDerivedTranscriptState(for: $0) },
            requestRefresh: { [weak self] in self?.requestUIRefresh(tabID: $0.tabID) },
            didCommit: { [weak self] session, receipt, count in
                self?.publishSessionSave(session, receipt: receipt, canonicalItemCount: count)
            }
        )
    }

    private typealias SessionCreationSave = AgentSessionCreationSave
    private func publishSessionSave(_ session: TabSession, receipt: AgentSessionSaveRuntime.Receipt, canonicalItemCount: Int) {
        let tabID = session.tabID
        let agentSession = receipt.payload
        let sessionID = agentSession.id
        let sessionName = agentSession.name
        let lastUserMessageAt = agentSession.lastUserMessageAt
        if receipt.acknowledgedCreation, sessions[tabID] === session, currentTabID == tabID {
            // A zero-link new session needs a repaint at its configured-save boundary.
            syncStatusPillsUIStateIfMonitorStale()
        }
        if let lastUserMessageAt {
            sessionIndexStore.setSortDate(lastUserMessageAt, forTabID: tabID)
        } else {
            sessionIndexStore.removeSortDate(forTabID: tabID)
        }
        upsertSessionIndex(
            sessionID: sessionID,
            tabID: tabID,
            name: sessionName,
            lastUserMessageAt: lastUserMessageAt,
            savedAt: agentSession.savedAt,
            lastRunStateRaw: agentSession.lastRunState,
            itemCount: canonicalItemCount,
            agentKindRaw: agentSession.agentKind,
            agentModelRaw: agentSession.agentModel,
            agentReasoningEffortRaw: agentSession.agentReasoningEffort,
            acpModelParameterSelections: agentSession.acpModelParameterSelections,
            autoEditEnabled: agentSession.autoEditEnabled,
            autoWakeOnOversightUpdates: agentSession.autoWakeOnOversightUpdates,
            agentSessionLinkAutoWakeTargetSessionIDs: agentSession.agentSessionLinkAutoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: agentSession.routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: agentSession.routineWakeIntervalSeconds,
            periodicIdleWakeEnabled: agentSession.periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: agentSession.periodicIdleWakeIntervalSeconds,
            parentSessionID: agentSession.parentSessionID,
            createdByOverseerSessionID: agentSession.createdByOverseerSessionID,
            organizationalParentID: agentSession.organizationalParentID,
            delegationScopeID: agentSession.delegationScopeID,
            isMCPOriginated: agentSession.isMCPOriginated,
            worktreeBindingSummaries: agentSession.worktreeBindings.worktreeBindingSummaries,
            activeWorktreeMergeSummaries: agentSession.worktreeMergeOperations.activeWorktreeMergeSummaries,
            originWorkflowID: agentSession.originWorkflowID,
            originWorkflowDisplayName: agentSession.originWorkflowDisplayName,
            lastRunStartedAt: agentSession.lastRunStartedAt
        )
    }

    private func persistCurrentSession() {
        guard !suppressesAgentSessionPersistence else { return }
        guard let tabID = currentTabID else { return }
        let requestID = UUID()
        workspaceSaveFlushTasks[requestID] = Task {
            defer { workspaceSaveFlushTasks.removeValue(forKey: requestID) }
            await persistenceRuntime.flushSave(for: tabID)
        }
    }

    // MARK: - User Interaction

    func hasCurrentRunCatalogRouteTokenInCurrentMCPServer(
        _ token: AgentSessionLinkRunCatalogRouteToken,
        tabID: UUID
    ) -> Bool {
        mcpRuntime.hasCurrentRunCatalogRouteToken(token, tabID: tabID)
    }

    /// Submit a user message to the agent
    func submitUserMessage(_ text: String) {
        _ = submitUserTurn(text: text)
    }

    @discardableResult
    func submitUserTurn(text: String) -> UserTurnSubmissionResult {
        guard let tabID = currentTabID else {
            return .blocked(message: "")
        }
        return submitUserTurn(text: text, tabID: tabID)
    }

    @discardableResult
    func submitUserTurnCreatingSessionIfNeeded(text: String) async -> UserTurnSubmissionResult {
        guard let sourceTabID = currentTabID else {
            return .blocked(message: "")
        }
        guard let target = makeComposerSubmitTarget(tabID: sourceTabID, session: sessions[sourceTabID]) else {
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        return await submitUserTurnCreatingSessionIfNeeded(text: text, target: target)
    }

    @discardableResult
    func submitUserTurnCreatingSessionIfNeeded(
        text: String,
        target: AgentComposerSubmitTarget,
        createAndActivateSessionTab: (() async -> UUID?)? = nil
    ) async -> UserTurnSubmissionResult {
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: text
        )
        switch claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) {
        case let .claimed(claim):
            return await executeComposerSubmitAttempt(
                text: text,
                claim: claim,
                createAndActivateSessionTab: createAndActivateSessionTab
            )
        case .rejected:
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
    }

    @discardableResult
    func executeComposerSubmitAttempt(
        text: String,
        claim: AgentComposerSubmitClaim,
        createAndActivateSessionTab: (() async -> UUID?)? = nil
    ) async -> UserTurnSubmissionResult {
        // The reviewed composer is the fresh claim snapshot; command/workflow classification
        // still belongs to the original pre-rewrite message, never to generated slash-like text.
        let text = repromptDispatchOriginals[claim.attempt.id] ?? text
        let target = claim.attempt.target
        let claimedSourceSession = claim.sourceSession
        let repromptRecoveryID = repromptUIStore.recoveries[target.tabID]?.id
        // A presented handoff owns restoration even if it is cancelled while this executor awaits.
        let presentedHandoffOwnsRecovery = ui.composer.pendingSubmissions[claim.attempt.id] != nil
        var approvedBriefForRecovery: String?
        var submittedApprovedBrief = false
        // Even a late, already-withdrawn executor must acknowledge its original producer.
        defer { releaseComposerSubmitClaim(claim) }
        guard claim.cancellation.beginExecution(), claim.scope.submissions.isCurrent(claim) else {
            clearRepromptSubmissionState(claimID: claim.attempt.id)
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        defer {
            if !presentedHandoffOwnsRecovery, let approvedBriefForRecovery, !submittedApprovedBrief {
                repromptUIStore.recoveries[target.tabID] = .init(
                    text: approvedBriefForRecovery, originalDraft: repromptDispatchOriginals[claim.attempt.id] ?? claim.attempt.rawDraftSnapshot,
                    reason: "The approved turn could not be submitted.",
                    draftAtInvalidation: draftRuntime.text(for: target.tabID), requiresDecision: true
                )
            }
            if submittedApprovedBrief, repromptUIStore.recoveries[target.tabID]?.id == repromptRecoveryID {
                repromptUIStore.recoveries[target.tabID]?.requiresDecision = false
                repromptUIStore.recoveries[target.tabID]?.bypassesPreparation = false
            }
            clearRepromptSubmissionState(claimID: claim.attempt.id)
        }

        switch target.route {
        case .existingAgentSession:
            // A canonical command already proved that its writer is restored. Going back
            // through the active window here could adopt a successor or refuse on detach.
            let preparedSession = if claim.canonicalHost != nil {
                claimedSourceSession
            } else {
                await ensureSessionReady(tabID: target.tabID)
            }
            guard preparedSession === claimedSourceSession, claim.ownsInput(to: preparedSession)
            else {
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            if let host = claim.canonicalHost {
                do {
                    try await host.requireComposerWorkspace(claim)
                } catch {
                    if claim.cancellation.isWithdrawn { return .blocked(message: "") }
                    return .blocked(message: (error as? LocalizedError)?.errorDescription ?? Self.staleComposerSubmitTargetMessage)
                }
            }
            if let message = preparedSession.operationAdmissionFailureMessage {
                return .blocked(message: message)
            }
            if claim.canonicalHost == nil, let rejectionReason = submitTargetRejectionReason(
                target,
                session: preparedSession,
                validateSubmissionToken: false
            ) {
                logRejectedSubmitTarget(target, session: preparedSession, reason: rejectionReason)
                resyncAfterRejectedSubmitTarget(target)
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            if repromptDispatchTexts[claim.attempt.id] != nil, let blocked = preflightInitialUserTurn(text: text, session: preparedSession) {
                return blocked
            }
            let repromptedText = repromptDispatchTexts[claim.attempt.id]
            approvedBriefForRecovery = repromptedText
            let pendingState = Self.pendingUserTurnState(from: preparedSession)
            guard let initialLocation = target.expectedInitialStartLocation,
                  initialLocation != .local,
                  pendingState.initialStartLocation == initialLocation
            else {
                let result = await submitClaimedComposerUserTurn(
                    text: text,
                    claim: claim,
                    session: preparedSession,
                    destinationTabID: target.tabID,
                    repromptedText: repromptedText
                )
                if result == .submitted {
                    submittedApprovedBrief = true
                    clearComposerDraftIfUnchanged(for: claim)
                }
                return result
            }
            let sourceSnapshot = FirstSendSourceSnapshot(
                session: preparedSession,
                fallbackSelectedAgent: selectedAgent,
                fallbackSelectedModelRaw: selectedModelRaw,
                fallbackSelectedReasoningEffortRaw: selectedReasoningEffortRaw,
                fallbackAutoEditEnabled: autoEditEnabled
            )
            claim.cancellation.ownsInitialPreparation(on: preparedSession)
            preparedSession.isPreparingInitialWorktree = true
            syncComposerUIState(tabID: target.tabID)
            ui.statusPills.update(makeStatusPillsSnapshot())
            defer {
                preparedSession.isPreparingInitialWorktree = false
                if target.tabID == currentTabID {
                    syncComposerUIState(tabID: target.tabID)
                    ui.statusPills.update(makeStatusPillsSnapshot())
                }
            }
            if let blocked = preflightInitialUserTurn(text: text, session: preparedSession) {
                return blocked
            }
            do {
                try await prepareInitialExecutionLocation(initialLocation, for: preparedSession) {
                    !Task.isCancelled
                        && self.composerSubmitRuntime.isCurrent(claim)
                        && self.sessions[target.tabID] === preparedSession
                        && self.composerSourceAgentSessionID(
                            tabID: target.tabID,
                            session: preparedSession
                        ) == target.expectedSourceAgentSessionID
                        && sourceSnapshot.matches(self.sessions[target.tabID])
                        && Self.pendingUserTurnState(from: preparedSession) == pendingState
                }
            } catch {
                return .blocked(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
            guard composerSourceAgentSessionID(tabID: target.tabID, session: preparedSession)
                == target.expectedSourceAgentSessionID
            else {
                logRejectedSubmitTarget(target, session: preparedSession, reason: "agent_session_id_mismatch")
                resyncAfterRejectedSubmitTarget(target)
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            guard !Task.isCancelled,
                  composerSubmitRuntime.isCurrent(claim),
                  sessions[target.tabID] === preparedSession,
                  sourceSnapshot.matches(sessions[target.tabID]),
                  Self.pendingUserTurnState(from: preparedSession) == pendingState
            else {
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            if let blocked = preflightInitialUserTurn(text: text, session: preparedSession) {
                return blocked
            }
            preparedSession.pendingInitialStartLocation = .local
            if target.tabID == currentTabID {
                applySessionToBindings(preparedSession)
            }
            let result = await submitClaimedComposerUserTurn(
                text: text,
                claim: claim,
                session: preparedSession,
                destinationTabID: target.tabID,
                repromptedText: repromptedText
            )
            if result == .submitted {
                submittedApprovedBrief = true
                clearComposerDraftIfUnchanged(for: claim)
            }
            return result
        case .createAgentSessionFromSourceTab:
            let sourceSession = claimedSourceSession
            if repromptDispatchTexts[claim.attempt.id] != nil, let blocked = preflightInitialUserTurn(text: text, session: sourceSession) {
                return blocked
            }
            let repromptedText = repromptDispatchTexts[claim.attempt.id]
            approvedBriefForRecovery = repromptedText
            if createAndActivateSessionTab == nil, let draft = claim.foregroundDraftCarrier, let host = claim.canonicalHost {
                let result = await sendFromForegroundDraft(text, repromptedText: repromptedText, claim: claim, host: host, draft: draft)
                if result == .submitted {
                    submittedApprovedBrief = true
                    clearComposerDraftIfUnchanged(for: claim)
                }
                return result
            }
            let sourceSnapshot = FirstSendSourceSnapshot(
                session: sourceSession,
                fallbackSelectedAgent: selectedAgent,
                fallbackSelectedModelRaw: selectedModelRaw,
                fallbackSelectedReasoningEffortRaw: selectedReasoningEffortRaw,
                fallbackAutoEditEnabled: autoEditEnabled
            )
            let pendingState = Self.pendingUserTurnState(from: sourceSession)
            let preparesExecutionLocation = pendingState.initialStartLocation != .local
            if preparesExecutionLocation {
                claim.cancellation.ownsInitialPreparation(on: sourceSession)
                sourceSession.isPreparingInitialWorktree = true
                syncComposerUIState(tabID: target.tabID)
                ui.statusPills.update(makeStatusPillsSnapshot())
            }
            defer {
                if preparesExecutionLocation {
                    sourceSession.isPreparingInitialWorktree = false
                    if target.tabID == currentTabID {
                        syncComposerUIState(tabID: target.tabID)
                        ui.statusPills.update(makeStatusPillsSnapshot())
                    }
                }
            }
            let newTabID = if let createAndActivateSessionTab {
                await createAndActivateSessionTab()
            } else {
                await self.createAndActivateSessionTab(composerClaim: claim)
            }
            guard let destinationTabID = newTabID else {
                return .blocked(message: "Failed to create a new agent session.")
            }
            guard !Task.isCancelled,
                  composerSubmitRuntime.isCurrent(claim)
            else {
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            guard sessions[target.tabID] === sourceSession else {
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            if let rejectionReason = submitTargetRejectionReason(
                target,
                session: sourceSession,
                validateSubmissionToken: false
            ) {
                logRejectedSubmitTarget(target, session: sessions[target.tabID], reason: rejectionReason)
                resyncAfterRejectedSubmitTarget(target)
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            guard composerSubmitRuntime.isCurrent(claim),
                  sourceSnapshot.matches(sessions[target.tabID])
            else {
                logRejectedSubmitTarget(target, session: sessions[target.tabID], reason: "source_pending_state_changed")
                resyncAfterRejectedSubmitTarget(target)
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            guard destinationTabID != target.tabID else {
                logRejectedSubmitTarget(target, session: sessions[target.tabID], reason: "invalid_first_send_destination")
                resyncAfterRejectedSubmitTarget(target)
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return .blocked(message: "Failed to create a new agent session.")
            }
            let destinationSession = session(for: destinationTabID)
            guard isFreshFirstSendDestination(destinationSession),
                  claim.cancellation.destination === destinationSession || composerSubmitRuntime.alias(claim, to: destinationSession)
            else {
                logRejectedSubmitTarget(target, session: sessions[target.tabID], reason: "invalid_first_send_destination")
                resyncAfterRejectedSubmitTarget(target)
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return .blocked(message: "Failed to create a new agent session.")
            }
            movePendingComposerSubmission(claim, to: destinationTabID)
            if preparesExecutionLocation {
                claim.cancellation.ownsInitialPreparation(on: destinationSession)
                destinationSession.isPreparingInitialWorktree = true
                syncComposerUIState(tabID: destinationTabID)
            }
            defer {
                if preparesExecutionLocation {
                    destinationSession.isPreparingInitialWorktree = false
                    if destinationTabID == currentTabID {
                        syncComposerUIState(tabID: destinationTabID)
                    }
                }
            }
            sourceSnapshot.applySessionSettings(to: destinationSession)
            if !pendingState.isEmpty {
                installPendingUserTurnState(pendingState, on: destinationSession)
            }
            if let blocked = preflightInitialUserTurn(text: text, session: destinationSession) {
                clearPendingUserTurnState(on: destinationSession)
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return blocked
            }
            if preparesExecutionLocation {
                do {
                    try await prepareInitialExecutionLocation(pendingState.initialStartLocation, for: destinationSession) {
                        !Task.isCancelled
                            && self.composerSubmitRuntime.isCurrent(claim)
                            && self.sessions[destinationTabID] === destinationSession
                            && self.sessions[target.tabID] === sourceSession
                            && sourceSnapshot.matches(self.sessions[target.tabID])
                            && Self.pendingUserTurnState(from: destinationSession) == pendingState
                    }
                } catch {
                    clearPendingUserTurnState(on: destinationSession)
                    await discardFreshFirstSendDestinationIfPossible(
                        destinationTabID,
                        claim: claim
                    )
                    return .blocked(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                }
            }
            guard !Task.isCancelled,
                  composerSubmitRuntime.isCurrent(claim),
                  sessions[destinationTabID] === destinationSession,
                  sessions[target.tabID] === sourceSession,
                  sourceSnapshot.matches(sessions[target.tabID]),
                  Self.pendingUserTurnState(from: destinationSession) == pendingState
            else {
                clearPendingUserTurnState(on: destinationSession)
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            if let blocked = preflightInitialUserTurn(text: text, session: destinationSession) {
                clearPendingUserTurnState(on: destinationSession)
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return blocked
            }
            destinationSession.pendingInitialStartLocation = .local
            if destinationTabID == currentTabID {
                applySessionToBindings(destinationSession)
            }
            let result = await submitClaimedComposerUserTurn(
                text: text,
                claim: claim,
                session: destinationSession,
                destinationTabID: destinationTabID,
                repromptedText: repromptedText
            )
            guard result == .submitted else {
                clearPendingUserTurnState(on: destinationSession)
                await discardFreshFirstSendDestinationIfPossible(
                    destinationTabID, claim: claim
                )
                return result
            }
            submittedApprovedBrief = true
            clearPendingUserTurnState(on: sourceSession)
            clearComposerDraftIfUnchanged(for: claim)
            return result
        }
    }

    /// Local consent belongs to the validated destination, not the source tab that
    /// supplied the draft. Raw MCP/delivered submissions never pass through this seam.
    private func submitClaimedComposerUserTurn(
        text: String,
        claim: AgentComposerSubmitClaim,
        session: TabSession,
        destinationTabID: UUID,
        repromptedText: String? = nil
    ) async -> UserTurnSubmissionResult {
        movePendingComposerSubmission(claim, to: destinationTabID)
        guard claim.ownsInput(to: session) else {
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        if let invocation = resolvedNativeSlashCommand(in: text, session: session),
           invocation.command == .computerUse,
           !CodexComputerUseWorkflow.isOffCommand(argumentsText: invocation.argumentsText)
        {
            if let message = await armComputerUseForLocalUser(session: session) {
                return .blocked(message: message)
            }
            guard claim.ownsInput(to: session) else {
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
        }
        if session.pendingHandoff.providerSwitchDelivery != nil {
            // Routing already excludes pending handoffs. Keep ordinary effort policy, then await
            // pending-switch composition while the existing composer owner retains its draft.
            let judgingText = Self.automationJudgingText(original: text, reprompted: repromptedText)
            let effortPolicy = autoEffortTurnPolicy(for: claim.canonicalHost)
            let choice = modelRouterSettingsStore.autoEffortEnabled()
                ? await effortPolicy.chooseAutoEffortForUserTurn(text: judgingText, session: session, workflow: session.selectedWorkflow, isRepromptReplacement: repromptedText != nil, isCurrent: {
                    claim.ownsInput(to: session)
                }) : nil
            guard claim.ownsInput(to: session) else {
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            var pending: Task<UserTurnSubmissionResult, Never>?
            let immediate = submitUserTurn(
                text: text, tabID: destinationTabID, rawDraftText: claim.attempt.rawDraftSnapshot,
                composerOrigin: .localComposer, autoEffortSelection: choice?.selection, autoEffortAudit: choice?.audit,
                repromptedText: repromptedText,
                repromptAudit: repromptAuditForClaim(
                    claim,
                    judgedText: choice?.audit.judgmentRequested == true
                        ? (repromptedText.map { $0.count <= 4000 } == true ? .approved : .originalFallback) : nil
                ),
                providerSwitchClaim: claim, scheduledProviderSwitchSubmission: { pending = $0 }
            )
            let result: UserTurnSubmissionResult = if let pending {
                await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
            } else {
                immediate
            }
            if result == .submitted, let selection = choice?.selection {
                effortPolicy.recordSubmittedAutoEffort(selection, for: session)
            }
            return result
        }
        let original = repromptDispatchOriginals[claim.attempt.id] ?? claim.attempt.rawDraftSnapshot
        let autoWorkflow = original.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/")
            ? nil
            : await chooseAutoWorkflow(
                text: Self.automationJudgingText(original: original, reprompted: repromptedText),
                claim: claim, session: session
            )
        guard !Task.isCancelled, claim.ownsInput(to: session) else {
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        return await submitUserTurnAfterFreshTaskRouting(
            text: text,
            claim: claim,
            session: session,
            destinationTabID: destinationTabID,
            autoWorkflow: autoWorkflow,
            repromptedText: repromptedText,
            precomputedRouting: repromptSpeculations[claim.attempt.id]
        )
    }

    @discardableResult
    func submitUserTurnCreatingSessionIfNeeded(
        text: String,
        sourceTabID: UUID,
        createAndActivateSessionTab: @escaping () async -> UUID?
    ) async -> UserTurnSubmissionResult {
        guard let target = makeComposerSubmitTarget(tabID: sourceTabID, session: sessions[sourceTabID]) else {
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        return await submitUserTurnCreatingSessionIfNeeded(
            text: text,
            target: target,
            createAndActivateSessionTab: createAndActivateSessionTab
        )
    }

    @MainActor
    private struct FirstSendSourceSnapshot {
        let sourceSessionExisted: Bool
        let selectedAgent: AgentProviderKind
        let selectedModelRaw: String
        let selectedReasoningEffortRaw: String?
        let acpModelParameterSelections: [ACPModelParameterSelection]
        let autoEditEnabled: Bool
        let selectedWorkflow: AgentWorkflowDefinition?
        let attachments: [AgentFileAttachment]
        let taggedFileAttachments: [AgentTaggedFileAttachment]
        let initialStartLocation: InitialStartLocation

        init(
            session: TabSession?,
            fallbackSelectedAgent: AgentProviderKind,
            fallbackSelectedModelRaw: String,
            fallbackSelectedReasoningEffortRaw: String?,
            fallbackAutoEditEnabled: Bool
        ) {
            sourceSessionExisted = session != nil
            selectedAgent = session?.selectedAgent ?? fallbackSelectedAgent
            selectedModelRaw = session?.selectedModelRaw ?? fallbackSelectedModelRaw
            selectedReasoningEffortRaw = session?.selectedReasoningEffortRaw ?? fallbackSelectedReasoningEffortRaw
            acpModelParameterSelections = session?.acpModelParameterSelections ?? []
            autoEditEnabled = session?.autoEditEnabled ?? fallbackAutoEditEnabled
            selectedWorkflow = session?.selectedWorkflow
            attachments = session?.pendingFileAttachments ?? []
            taggedFileAttachments = session?.pendingTaggedFileAttachments ?? []
            initialStartLocation = session?.pendingInitialStartLocation ?? .local
        }

        func matches(_ session: TabSession?) -> Bool {
            guard let session else { return !sourceSessionExisted }
            guard sourceSessionExisted else { return false }
            return selectedAgent == session.selectedAgent
                && selectedModelRaw == session.selectedModelRaw
                && selectedReasoningEffortRaw == session.selectedReasoningEffortRaw
                && acpModelParameterSelections == session.acpModelParameterSelections
                && autoEditEnabled == session.autoEditEnabled
                && selectedWorkflow == session.selectedWorkflow
                && attachments == session.pendingFileAttachments
                && taggedFileAttachments == session.pendingTaggedFileAttachments
                && initialStartLocation == session.pendingInitialStartLocation
        }

        func applySessionSettings(to session: TabSession) {
            session.selectedAgent = selectedAgent
            session.selectedModelRaw = selectedModelRaw
            session.selectedReasoningEffortRaw = selectedReasoningEffortRaw
            session.acpModelParameterSelections = acpModelParameterSelections
            session.autoEditEnabled = autoEditEnabled
        }
    }

    func isFreshFirstSendDestination(_ session: TabSession) -> Bool {
        session.isEmptyFirstSendDestination
            && session.selectedWorkflow == nil
    }

    private func preflightInitialUserTurn(text: String, session: TabSession) -> UserTurnSubmissionResult? {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = session.pendingFileAttachments
        let taggedFiles = session.pendingTaggedFileAttachments
        guard !trimmedText.isEmpty || !attachments.isEmpty || !taggedFiles.isEmpty else {
            return .blocked(message: "")
        }
        if let message = session.operationAdmissionFailureMessage {
            return .blocked(message: message)
        }
        guard AgentModelCatalog.isAgentAvailable(session.selectedAgent, availability: agentAvailabilityContext) else {
            return .blocked(message: unavailableAgentMessage(for: session.selectedAgent))
        }
        let workflow = session.selectedWorkflow
        if let nativeSlashCommand = resolvedNativeSlashCommand(in: trimmedText, session: session),
           let validationFailure = validateNativeSlashCommandUsage(
               nativeSlashCommand,
               session: session,
               attachments: attachments,
               taggedFiles: taggedFiles,
               activeWorkflow: workflow,
               deferComputerUseRuntimeCheckUntilArming: true
           )
        {
            return validationFailure
        }
        if resolvedNativeSlashCommand(in: trimmedText, session: session) == nil,
           let validationFailure = validateSlashSkillUsage(in: trimmedText, activeWorkflow: workflow, agentKind: session.selectedAgent)
        {
            return validationFailure
        }
        return nil
    }

    private typealias InitialNewWorktreePreparationError = AgentSessionWorktreeRuntime.InitialPreparationError

    private func prepareInitialExecutionLocation(
        _ choice: InitialStartLocation,
        for session: TabSession,
        validating operationIsCurrent: @escaping @MainActor () -> Bool
    ) async throws {
        guard let sessionID = session.activeAgentSessionID,
              let workspaceManager,
              let workspace = workspaceManager.activeWorkspace,
              !workspace.isSystemWorkspace,
              workspace.repoPaths.first != nil,
              promptManager != nil
        else {
            throw InitialNewWorktreePreparationError.unavailable(
                "Execution location requires an active Git-backed project workspace. Select Work locally or open a Git workspace."
            )
        }
        guard !Task.isCancelled,
              isReadyForInitialNewWorktreeCommit(session),
              operationIsCurrent()
        else {
            throw InitialNewWorktreePreparationError.unavailable(Self.staleComposerSubmitTargetMessage)
        }
        func originIsCurrent() -> Bool {
            !Task.isCancelled && isReadyForInitialNewWorktreeCommit(session) && operationIsCurrent()
        }
        let admission: AgentSessionWorktreeRuntime.Admission
        do {
            admission = try await admitWorktreeTransition(forSessionID: sessionID)
        } catch {
            guard originIsCurrent() else {
                throw InitialNewWorktreePreparationError.unavailable(Self.staleComposerSubmitTargetMessage)
            }
            throw error
        }
        guard originIsCurrent() else {
            throw InitialNewWorktreePreparationError.unavailable(Self.staleComposerSubmitTargetMessage)
        }
        try await admission.command.writer.scope.worktrees.prepareInitialExecutionLocation(
            choice, admission: admission, sessionName: resolvedSessionDisplayName(for: session.tabID),
            operationIsCurrent: operationIsCurrent,
            revalidateResources: { try await admission.resources.validatePlacement?() }
        )
    }

    private func isReadyForInitialNewWorktreeCommit(_ session: TabSession) -> Bool {
        AgentSessionWorktreeRuntime.isReadyForInitialWorktreeCommit(session)
    }

    private func discardFreshFirstSendDestinationIfPossible(
        _ tabID: UUID, claim: AgentComposerSubmitClaim
    ) async {
        let sourceTabID = claim.attempt.sourceTabID
        guard claim.scope === runtimeSessionStore, tabID != sourceTabID, let session = sessions[tabID],
              claim.cancellation.destination == nil || claim.cancellation.destination === session
        else { return }
        func ownsDiscard() -> Bool {
            claim.scope === runtimeSessionStore && sessions[tabID] === session && isFreshFirstSendDestination(session)
                && session.draftText.isEmpty && workspaceManager?.composeTab(with: tabID)?.isPinned != true
        }
        guard ownsDiscard() else { return }
        let wasPresented = currentTabID == tabID
        if promptManager?.currentComposeTabs.contains(where: { $0.id == tabID }) == true {
            await promptManager?.closeComposeTab(tabID, deletionOrigin: .automaticDiscard, isMutationContextCurrent: ownsDiscard)
        } else {
            sessions.removeValue(forKey: tabID)
            sessionIndexStore.removeSortDate(forTabID: tabID)
            removePendingUIRefresh(for: tabID)
        }
        if wasPresented, claim.scope === runtimeSessionStore, sessions[sourceTabID] === claim.sourceSession {
            await promptManager?.switchComposeTab(sourceTabID, focusIntent: .preservesLiveText)
        }
    }

    @discardableResult
    func submitUserTurn(
        text: String,
        tabID: UUID,
        codexAttemptID: UUID? = nil,
        rawDraftText: String? = nil,
        composerOrigin: AgentUserInputOrigin? = nil,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        autoEffortAudit: AgentAutomationTurnAudit.Feature? = nil,
        routerAudit: AgentAutomationTurnAudit.Feature? = nil,
        autoWorkflow: AutoWorkflowTurnSelection? = nil,
        repromptedText: String? = nil,
        repromptAudit: AgentAutomationTurnAudit.Reprompt? = nil,
        isLocalComposerInput: Bool = true,
        providerSwitchClaim: AgentComposerSubmitClaim? = nil,
        remoteAttachments: [AgentFileAttachment]? = nil,
        remoteInterviewFirst: Bool? = nil,
        scheduledProviderSwitchSubmission: ((Task<UserTurnSubmissionResult, Never>) -> Void)? = nil
    ) -> UserTurnSubmissionResult {
        let originatingHost = providerSwitchClaim?.canonicalHost
        let session: TabSession
        let availability: AgentModelCatalog.AvailabilityContext
        if let claim = providerSwitchClaim, let originatingHost {
            guard let target = claim.cancellation.runTarget, target.tabID == tabID, claim.ownsInput(to: target),
                  let originatingAvailability = originatingHost.workspaceActivation?.modelAvailability
            else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
            session = target
            availability = originatingAvailability
        } else {
            session = self.session(for: tabID)
            availability = agentAvailabilityContext
        }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard repromptedText == nil || isLocalComposerInput else { return .blocked(message: "Re-prompt is local composer input only.") }
        let attachmentsToSend = remoteAttachments ?? session.pendingFileAttachments
        let taggedFilesToSend = remoteAttachments == nil ? session.pendingTaggedFileAttachments : []
        if AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session) {
            return .blocked(message: AgentSessionLinkSendFailure.providerSwitchUnconfirmed.message)
        }
        guard !trimmedText.isEmpty || !attachmentsToSend.isEmpty || !taggedFilesToSend.isEmpty else {
            return .blocked(message: "")
        }
        let nativeSlashCommand = resolvedNativeSlashCommand(in: trimmedText, session: session)
        if remoteInterviewFirst == true, nativeSlashCommand?.command.behavior == .controlPlane {
            return .blocked(message: "Interview first requires a message that starts an agent turn.")
        }
        if let nativeSlashCommand,
           nativeSlashCommand.command == .computerUse,
           CodexComputerUseWorkflow.isOffCommand(argumentsText: nativeSlashCommand.argumentsText)
        {
            guard isLocalComposerInput, codexAttemptID == nil else {
                return .blocked(message: "Computer Use accepts only local-user input.")
            }
            guard attachmentsToSend.isEmpty, taggedFilesToSend.isEmpty else {
                return .blocked(message: "/computer-use off does not accept attachments or tagged files.")
            }
            session.codexController?.revokeComputerUseAutoApproval()
            // Off is local control: no hydration, provider input, or companion availability
            // is required. Fence immediately, including while native startup is suspended.
            let releaseAdmission = session.holdCodexComputerUseAdmission()
            Task { @MainActor [weak self] in
                defer { releaseAdmission() }
                guard let self else { return }
                await codexCoordinator.revokeCodexComputerUse(session: session, reason: "user-off")
                guard sessions[tabID] === session,
                      session.operationAdmissionFailureMessage == nil else { return }
                session.appendItem(AgentChatItem.system("Computer Use is off for this chat.", sequenceIndex: session.nextSequenceIndex))
                requestUIRefresh(tabID: tabID, urgent: true)
                persistenceRuntime.scheduleSave(for: tabID)
            }
            return .submitted
        }
        if let message = session.operationAdmissionFailureMessage {
            return .blocked(message: message)
        }
        guard AgentModelCatalog.isAgentAvailable(session.selectedAgent, availability: availability) else {
            return .blocked(message: unavailableAgentMessage(for: session.selectedAgent))
        }
        if session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
           !retireTimedOutManagedStopIfEligible(session)
        {
            return .blocked(message: "Stopping this run…")
        }
        if session.selectedAgent == .codexExec, CodexManagedSessionFence.shared.isFenced {
            return .blocked(message: CodexManagedSessionFence.blockedMessage)
        }

        if originatingHost == nil || originatingHost === runtimeHost {
            scheduleSkillCatalogRefresh()
        }

        let restorationSelectedWorkflow = session.selectedWorkflow
        let activeWorkflow = effectiveWorkflow(session: session, autoWorkflow: autoWorkflow)
        let restorationSelectedWorkflowMutationGeneration = session.userWorkflowSelectionMutationGeneration
        let nativePreparedTurn: NativeSlashPreparedUserTurn?
        if let nativeSlashCommand {
            if let validationFailure = validateNativeSlashCommandUsage(
                nativeSlashCommand,
                session: session,
                attachments: attachmentsToSend,
                taggedFiles: taggedFilesToSend,
                activeWorkflow: activeWorkflow
            ) {
                return validationFailure
            }
            switch nativeSlashCommand.command.behavior {
            case .controlPlane:
                let goalAction: CodexAgentModeCoordinator.GoalSlashAction? = nativeSlashCommand.command == .goal
                    ? CodexAgentModeCoordinator.goalSlashAction(from: nativeSlashCommand.argumentsText)
                    : nil
                let progressRestoreState = beginNativeSlashControlProgressIfNeeded(
                    command: nativeSlashCommand.command,
                    action: goalAction,
                    session: session
                )
                agentSelfCompactCancelForAcceptedLocalInput(session)
                appendOptimisticGoalObjectiveUserBubbleIfNeeded(
                    action: goalAction,
                    session: session,
                    workflow: activeWorkflow,
                    composerOrigin: isLocalComposerInput && codexAttemptID == nil ? composerOrigin : nil
                )
                Task { [weak self] in
                    guard let self else { return }
                    if let codexAttemptID {
                        guard await session.codexSteerAckTracker.awaitDispatchAuthorization(
                            attemptID: codexAttemptID
                        ) else { return }
                    }
                    let result = await submitNativeSlashCommandAfterHydration(
                        tabID: tabID,
                        invocation: nativeSlashCommand,
                        selectedWorkflowForGoal: activeWorkflow,
                        progressRestoreState: progressRestoreState
                    )
                    guard let codexAttemptID else { return }
                    let state: CodexSteerAckTracker.TerminalState = switch result {
                    case .succeeded:
                        .controlAccepted
                    case let .failed(message):
                        .failed(message: message)
                    case nil:
                        .stale(reason: "Native Codex slash command could not be delivered because the session changed before execution.")
                    }
                    session.codexSteerAckTracker.resolve(attemptID: codexAttemptID, state: state)
                }
                return .submitted
            case .userTurnWrapper:
                nativePreparedTurn = prepareNativeSlashPreparedUserTurn(nativeSlashCommand)
            }
        } else {
            nativePreparedTurn = nil
        }
        if nativePreparedTurn == nil,
           let validationFailure = validateSlashSkillUsage(in: trimmedText, activeWorkflow: activeWorkflow, agentKind: session.selectedAgent)
        {
            return validationFailure
        }

        // If no explicit workflow but a slash-skill is present, create a display-only
        // workflow for the chat bubble so the user sees which skill was used.
        // template is nil → wrapUserText is a no-op; actual expansion happens later
        // via expandSlashSkillInvocationIfNeeded in the augmentation path.
        let bubbleWorkflow: AgentWorkflowDefinition? = {
            if let nativePreparedTurn {
                return nativePreparedTurn.bubbleWorkflow
            }
            if activeWorkflow != nil {
                return activeWorkflow
            }
            let input = originatingHost?.scope.installedProviderInput ?? providerInputRuntime
            guard let invocation = input.resolvedSlashSkillInvocations(in: trimmedText, agentKind: session.selectedAgent).first else { return nil }
            return invocation.definition.asBubbleWorkflowDefinition()
        }()

        // An unloaded payload may restore a pending switch. Its composer remains untouched until
        // hydration and actual input admission finish.
        if originatingHost == nil, remoteAttachments == nil, session.pendingHandoff.providerSwitchDelivery == nil,
           !(isLocalComposerInput && codexAttemptID == nil && !taggedFilesToSend.isEmpty),
           session.activeAgentSessionID == nil || session.hasLoadedPersistedState
        {
            session.selectedWorkflow = nil
            selectedWorkflow = nil
            session.pendingFileAttachments.removeAll()
            session.pendingTaggedFileAttachments.removeAll()
        }

        if session.activeAgentSessionID != nil, !session.hasLoadedPersistedState {
            Self.logCodexDebug("[AgentModeVM][RunID] deferring send until hydration completes for tab \(tabID)")
            guard let sessionID = session.activeAgentSessionID,
                  let originalWriter = try? runtimeWriter(sessionID: sessionID),
                  originalWriter.scope === runtimeSessionStore, originalWriter.session === session,
                  originalWriter.isCurrent, !originalWriter.scope.isRetiring
            else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
            agentSelfCompactCancelForAcceptedLocalInput(session)
            let stopFence = AgentRunStartStopFence(session: session)
            // This operation-local task retains its original owner until hydration settles;
            // do not store it as a persistent session-owned task.
            let deferred = Task<UserTurnSubmissionResult, Never> { [weak self] in
                guard let self else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                return await submitUserTurnAfterHydration(
                    tabID: tabID,
                    originalWriter: originalWriter,
                    trimmedText: trimmedText,
                    attachmentsToSend: attachmentsToSend,
                    taggedFilesToSend: taggedFilesToSend,
                    activeWorkflow: bubbleWorkflow,
                    nativePreparedTurn: nativePreparedTurn,
                    codexAttemptID: codexAttemptID,
                    rawDraftText: rawDraftText,
                    composerOrigin: composerOrigin,
                    autoEffortSelection: autoEffortSelection,
                    autoEffortAudit: autoEffortAudit,
                    routerAudit: routerAudit,
                    repromptedText: repromptedText,
                    repromptAudit: repromptAudit,
                    restorationSelectedWorkflow: restorationSelectedWorkflow,
                    restorationSelectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                    stopFence: stopFence,
                    isLocalComposerInput: isLocalComposerInput,
                    remoteInterviewFirst: remoteInterviewFirst,
                    providerSwitchClaim: providerSwitchClaim
                )
            }
            scheduledProviderSwitchSubmission?(deferred)
            return .submitted
        }

        return submitPreparedUserTurn(
            tabID: tabID,
            session: session,
            trimmedText: trimmedText,
            attachmentsToSend: attachmentsToSend,
            taggedFilesToSend: taggedFilesToSend,
            activeWorkflow: bubbleWorkflow,
            nativePreparedTurn: nativePreparedTurn,
            codexAttemptID: codexAttemptID,
            rawDraftText: rawDraftText,
            composerOrigin: composerOrigin,
            autoEffortSelection: autoEffortSelection,
            autoEffortAudit: autoEffortAudit,
            routerAudit: routerAudit,
            repromptedText: repromptedText,
            repromptAudit: repromptAudit,
            restorationSelectedWorkflow: restorationSelectedWorkflow,
            restorationSelectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
            isLocalComposerInput: isLocalComposerInput,
            remoteInterviewFirst: remoteInterviewFirst,
            providerSwitchClaim: providerSwitchClaim,
            scheduledProviderSwitchSubmission: scheduledProviderSwitchSubmission
        )
    }

    #if DEBUG
        func test_replaceSessionForDeferredHydration(tabID: UUID, with replacement: TabSession) {
            sessions[tabID] = replacement
        }
    #endif

    @discardableResult
    func submitUserTurnAfterHydration(
        tabID: UUID,
        originalWriter: AgentSessionRuntimeStore.Writer,
        trimmedText: String,
        attachmentsToSend: [AgentFileAttachment],
        taggedFilesToSend: [AgentTaggedFileAttachment],
        activeWorkflow: AgentWorkflowDefinition?,
        nativePreparedTurn: NativeSlashPreparedUserTurn? = nil,
        codexAttemptID: UUID? = nil,
        rawDraftText: String? = nil,
        composerOrigin: AgentUserInputOrigin? = nil,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        autoEffortAudit: AgentAutomationTurnAudit.Feature? = nil,
        routerAudit: AgentAutomationTurnAudit.Feature? = nil,
        repromptedText: String? = nil,
        repromptAudit: AgentAutomationTurnAudit.Reprompt? = nil,
        restorationSelectedWorkflow: AgentWorkflowDefinition? = nil,
        restorationSelectedWorkflowMutationGeneration: UInt64? = nil,
        stopFence: AgentRunStartStopFence,
        isLocalComposerInput: Bool = true,
        remoteInterviewFirst: Bool? = nil,
        providerSwitchClaim: AgentComposerSubmitClaim? = nil
    ) async -> UserTurnSubmissionResult {
        let session = originalWriter.session
        guard originalWriter.scope === runtimeSessionStore, sessions[tabID] === session,
              originalWriter.ownsPersistentClaim
        else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
        func rejected(_ message: String) -> UserTurnSubmissionResult {
            if isLocalComposerInput, originalWriter.ownsPersistentClaim {
                let submittedDraft = rawDraftText ?? trimmedText
                restoreRejectedManualSubmissionComposerState(
                    repromptedText: repromptedText,
                    tabID: tabID, session: session,
                    draftText: draftRuntime.text(for: tabID) == submittedDraft ? "" : submittedDraft,
                    attachments: attachmentsToSend, taggedFiles: taggedFilesToSend,
                    selectedWorkflow: restorationSelectedWorkflow,
                    selectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                    message: message
                )
            }
            return .blocked(message: message)
        }
        guard originalWriter.isCurrent, !originalWriter.scope.isRetiring else {
            return rejected(Self.staleComposerSubmitTargetMessage)
        }
        guard !Task.isCancelled, stopFence.permitsStart(of: session) else {
            return rejected("This scheduled run was cancelled by Stop.")
        }
        if session.selectedAgent == .codexExec, CodexManagedSessionFence.shared.isFenced {
            return rejected(CodexManagedSessionFence.blockedMessage)
        }
        await prepareSessionForRunStart(tabID: tabID, session: session)
        guard originalWriter.isCurrent, sessions[tabID] === session else {
            return rejected(Self.staleComposerSubmitTargetMessage)
        }
        let hydratedSession = session
        guard !Task.isCancelled, stopFence.permitsStart(of: hydratedSession)
        else { return rejected("This scheduled run was cancelled by Stop.") }
        if let message = hydratedSession.operationAdmissionFailureMessage { return rejected(message) }
        guard case .success = originalWriter.admitCommand() else {
            return rejected(Self.staleComposerSubmitTargetMessage)
        }
        let carriedSwitch = hydratedSession.pendingHandoff.providerSwitchDelivery != nil
        var pending: Task<UserTurnSubmissionResult, Never>?
        let immediate = submitPreparedUserTurn(
            tabID: tabID,
            session: hydratedSession,
            trimmedText: trimmedText,
            attachmentsToSend: attachmentsToSend,
            taggedFilesToSend: taggedFilesToSend,
            activeWorkflow: activeWorkflow,
            nativePreparedTurn: nativePreparedTurn,
            codexAttemptID: codexAttemptID,
            rawDraftText: rawDraftText,
            composerOrigin: composerOrigin,
            autoEffortSelection: autoEffortSelection,
            autoEffortAudit: autoEffortAudit,
            routerAudit: routerAudit,
            repromptedText: repromptedText,
            repromptAudit: repromptAudit,
            restorationSelectedWorkflow: restorationSelectedWorkflow,
            restorationSelectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
            stopFence: stopFence,
            isLocalComposerInput: isLocalComposerInput,
            remoteInterviewFirst: remoteInterviewFirst,
            providerSwitchClaim: providerSwitchClaim,
            scheduledProviderSwitchSubmission: { pending = $0 }
        )
        let result: UserTurnSubmissionResult = if let pending {
            await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
        } else { immediate }
        if case let .blocked(message) = result { return rejected(message) }
        guard result == .submitted else { return result }
        guard originalWriter.ownsPersistentClaim else { return result }
        if !carriedSwitch {
            // Consume only the submitted snapshot, never B/W2 added while A/W1 was hydrating.
            if isLocalComposerInput, hydratedSession.userWorkflowSelectionMutationGeneration == restorationSelectedWorkflowMutationGeneration,
               hydratedSession.selectedWorkflow == restorationSelectedWorkflow
            {
                hydratedSession.selectedWorkflow = nil
                if currentTabID == tabID { selectedWorkflow = nil }
            }
            let imageIDs = Set(attachmentsToSend.map(\.id))
            let fileIDs = Set(taggedFilesToSend.map(\.id))
            hydratedSession.pendingFileAttachments.removeAll { imageIDs.contains($0.id) }
            hydratedSession.pendingTaggedFileAttachments.removeAll { fileIDs.contains($0.id) }
        }
        return result
    }

    private static func validatedSteeringOriginRunID(
        capturedRunID: UUID?,
        currentRunID: UUID?
    ) -> UUID? {
        guard let capturedRunID, capturedRunID == currentRunID else { return nil }
        return capturedRunID
    }

    private static func shouldWakeParentAgentRunWaitersForActiveSubmit(
        selectedAgent: AgentProviderKind,
        codexCompactionInFlight: Bool
    ) -> Bool {
        selectedAgent != .codexExec || codexCompactionInFlight
    }

    #if DEBUG
        static func test_validatedSteeringOriginRunID(
            capturedRunID: UUID?,
            currentRunID: UUID?
        ) -> UUID? {
            validatedSteeringOriginRunID(
                capturedRunID: capturedRunID,
                currentRunID: currentRunID
            )
        }

        static func test_shouldWakeParentAgentRunWaitersForActiveSubmit(
            selectedAgent: AgentProviderKind,
            codexCompactionInFlight: Bool
        ) -> Bool {
            shouldWakeParentAgentRunWaitersForActiveSubmit(
                selectedAgent: selectedAgent,
                codexCompactionInFlight: codexCompactionInFlight
            )
        }
    #endif

    private func removeUnconfirmedOptimisticCodexUserItem(
        session: TabSession,
        tabID: UUID,
        itemID: UUID?,
        reason: String
    ) {
        guard let itemID,
              let index = session.items.firstIndex(where: { $0.id == itemID })
        else { return }
        guard session.removeItem(at: index) != nil else { return }
        Self.steeringDebugLog(
            "[AgentRunSteeringWake] removed unconfirmed Codex optimistic item tab=\(tabID) itemID=\(itemID) reason=\(reason)"
        )
        requestUIRefresh(tabID: tabID, urgent: true)
        persistenceRuntime.scheduleSave(for: tabID)
    }

    // MARK: - Managed cross-session steer

    private var runtimeInputEnvironmentSource: @MainActor () -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment {
        let hadWorkspaceOwner = workspaceManager != nil
        return { [weak manager = workspaceManager, settings = modelRouterSettingsStore, tools = runtimeHost.route.toolExecutionRuntime] in
            let workspaceID = manager?.activeWorkspaceID
            return .init(
                workspaceID: workspaceID,
                resourcesAreCurrent: { [weak manager] in
                    if let manager { return manager.activeWorkspaceID == workspaceID }
                    return !hadWorkspaceOwner && workspaceID == nil
                }, settings: settings, tools: tools
            )
        }
    }

    func managedInputEnvironment() -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment {
        runtimeInputEnvironmentSource()
    }

    /// The provider route a managed cross-session steer would take right now, following
    /// `submitPreparedUserTurn`'s own branch order, or `nil` when no managed route exists.
    ///
    /// It lives beside submission because classification happens before the attributed row exists.
    /// An idle target uses the durable send transaction. ACP's serialized queue carries managed
    /// context through flush and follow-up, and only local draft text can return to the composer.
    func agentSessionLinkManagedSteerRoute(for session: TabSession) -> AgentSessionLinkManagedSteerRoute? {
        linkExecutionRuntime.agentSessionLinkManagedSteerRoute(for: session)
    }

    /// Withdraws a managed turn whose live state no longer matches the route it was classified onto.
    ///
    /// Classification and submission share one main-actor pass, so this is a drift guard rather than
    /// an expected path. It never starts a run, never queues a follow-up, and never restores a
    /// composer draft: it removes the attributed row it just appended and reports `notAccepted`.
    private func withdrawAgentSessionLinkManagedTurn(
        _ managedTurn: AgentNoncomposerTurn,
        userItemID: UUID,
        session: TabSession,
        tabID: UUID,
        anchorRollback: AgentTurnUserAnchorRollbackState
    ) {
        if let index = session.items.firstIndex(where: { $0.id == userItemID }) {
            _ = session.removeItem(at: index)
        }
        rollbackAgentTurnUserAnchor(anchorRollback, session: session)
        updateBindingsFromSession(session)
        requestUIRefresh(tabID: tabID, urgent: true)
        persistenceRuntime.scheduleSave(for: session)
        managedTurn.sink.resolve(.notAccepted(
            message: "The session changed state before the steer could be routed. Nothing was delivered."
        ))
    }

    /// Appends one attributed managed-steer row and hands its framed text to the provider route,
    /// synchronously, exactly as a local composer submission would — minus every piece of composer
    /// state. The caller has already won the authority fence and classified `route` in this same
    /// main-actor pass; the provider-level outcome arrives on `turn.sink`.
    ///
    /// - Returns: `false` when the submission path refused before appending anything.
    @discardableResult
    func submitAgentSessionLinkManagedSteer(
        tabID: UUID,
        session: TabSession,
        displayText: String,
        turn: AgentSessionLinkManagedTurn,
        route: AgentSessionLinkManagedSteerRoute
    ) -> Bool {
        submitNoncomposerSteer(
            tabID: tabID, session: session, displayText: displayText,
            turn: AgentNoncomposerTurn(managed: turn), route: route
        )
    }

    /// App-authored scope decisions use ordinary noncomposer submission, never the user's draft,
    /// attachments, workflow, or interview preference. Busy sessions retain the notice at its owner.
    func submitDelegationDecision(
        _ batch: AgentDelegationDecisionBatch, tabID: UUID, expectedSessionID: UUID, stopFence: AgentRunStartStopFence,
        resuming persisted: AgentSessionLinkSendDelivery? = nil
    ) async -> DelegationDecisionDeliveryOutcome {
        let text = batch.text
        let deletion = AgentSessionDeletionRegistry.shared
        guard !WindowStatesManager.shared.isTerminating,
              !deletion.isPermanentlyDeleted(sessionID: expectedSessionID),
              !deletion.isDeletionInProgress(sessionID: expectedSessionID) else { return .retry }
        guard let session = sessions[tabID], session.activeAgentSessionID == expectedSessionID,
              stopFence.permitsQueuedDelivery(to: session),
              let endpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID) else { return .retry }
        var readiness = AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: session, endpointMatchesGrant: true, isClosing: false
        )
        if session.runState == .waitingForUser, session.instructionContinuation != nil {
            readiness.runStateIsActive = false
            readiness.hasWaitingPrompt = false
        }
        guard AgentSessionLinkDeliveryReadiness.evaluate(snapshot: readiness).isReady else { return .retry }
        if persisted != nil, session.runState.isActive {
            return .retry
        }
        if let persisted, !session.items.contains(where: { $0.id == persisted.targetItemID && $0.kind == .user && $0.text == text }) {
            return .indeterminate // Never recreate an accepted row whose identity can no longer be proved.
        }
        // An app-authored decision resumes an idle requester; it is not an active managed steer.
        // The steer path deliberately withdraws idle input, so use the existing claimed, durable
        // noncomposer start instead. No draft, workflow, provider permission or link is borrowed.
        if !session.runState.isActive {
            guard let target = makeComposerSubmitTarget(tabID: tabID, session: session),
                  target.route == .existingAgentSession, target.expectedSourceAgentSessionID == expectedSessionID
            else { return .retry }
            let attempt = AgentComposerSubmitAttempt(
                id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""
            )
            guard case let .claimed(claim) = claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else { return .retry }
            let isCurrent: @MainActor () -> Bool = {
                !WindowStatesManager.shared.isTerminating
                    && WindowStatesManager.shared.allWindows.contains { $0.windowID == endpoint.windowID && !$0.isClosing && $0.agentModeViewModel === self }
                    && self.sessions[tabID] === session && stopFence.permitsStart(of: session)
                    && self.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID) == endpoint
                    && self.composerSubmitRuntime.isCurrent(claim)
                    && !deletion.isPermanentlyDeleted(sessionID: expectedSessionID)
                    && !deletion.isDeletionInProgress(sessionID: expectedSessionID)
                    && AgentSessionLinkDeliveryReadiness.failure(snapshot: AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
                        session: session, endpointMatchesGrant: true, isClosing: false, ignoresComposerSubmissionInFlight: true,
                        ignoresProviderSwitchStalenessAfterAcceptance: true
                    )) == nil
            }
            let outcome: AgentSessionLinkSendTransactionOutcome = if let persisted {
                await linkExecutionRuntime.startPersistedNoncomposerTurn(
                    session: session, tabID: tabID, claim: claim, savedItemID: persisted.targetItemID,
                    acceptedAt: persisted.acceptedAt, providerMessage: text, stopFence: stopFence,
                    dispatchIsCurrent: isCurrent
                )
            } else {
                await linkExecutionRuntime.persistAndStartNoncomposerTurn(
                    session: session, tabID: tabID, workspaceID: endpoint.workspaceID,
                    claim: claim, displayText: text, providerMessage: text, workflow: nil,
                    attribution: nil, delegationDecisionBatch: batch, stopFence: stopFence, dispatchIsCurrent: isCurrent
                )
            }
            let result = Self.delegationDecisionOutcome(outcome)
            if case .indeterminate = result {
                session.appendItem(.error("The approval notice's save is unconfirmed. It may already be on disk; it will not be duplicated or claimed delivered. Check this session before retrying.", sequenceIndex: session.nextSequenceIndex))
            }
            return result
        }
        let submission = submitPreparedUserTurn(
            tabID: tabID, session: session, trimmedText: text,
            attachmentsToSend: [], taggedFilesToSend: [], activeWorkflow: nil,
            managedTurn: AgentNoncomposerTurn(
                endpoint: endpoint, providerText: text, sink: AgentSessionLinkManagedSteerSink()
            ),
            delegationDecisionBatch: batch,
            stopFence: AgentRunStartStopFence(session: session), isLocalComposerInput: false
        )
        if case .submitted = submission {
            return .submitted
        }
        return .retry
    }

    static func delegationDecisionOutcome(_ outcome: AgentSessionLinkSendTransactionOutcome) -> DelegationDecisionDeliveryOutcome {
        switch outcome {
        case .blocked(.persistenceIndeterminate): .indeterminate
        case .blocked: .retry
        case let .delivered(delivery) where delivery.deliveryState == .persisted || delivery.deliveryState == .runStartFailed: .persisted(delivery)
        case .delivered: .submitted
        }
    }

    /// Shares prepared submission and provider settlement without borrowing link authority.
    @discardableResult
    func submitNoncomposerSteer(
        tabID: UUID,
        session: TabSession,
        displayText: String,
        turn: AgentNoncomposerTurn,
        route: AgentSessionLinkManagedSteerRoute,
        workflow: AgentWorkflowDefinition? = nil
    ) -> Bool {
        linkExecutionRuntime.submitNoncomposerSteer(
            tabID: tabID, session: session, displayText: displayText,
            turn: turn, route: route, workflow: workflow, environment: managedInputEnvironment()
        )
    }

    static func agentSessionLinkManagedSteerOutcome(
        for state: CodexSteerAckTracker.TerminalState
    ) -> AgentSessionLinkManagedSteerOutcome {
        AgentSessionLinkExecutionRuntime.agentSessionLinkManagedSteerOutcome(for: state)
    }

    /// Non-mutating ordinary text composition, shared by submission and destination preview.
    func composeOrdinaryUserTurnText(
        _ text: String,
        computerUseArmed: Bool,
        includesInterview: Bool,
        workflow: AgentWorkflowDefinition?,
        includeBuiltInCleanupGuidance: Bool
    ) -> String {
        var effectiveUserText = text
        if computerUseArmed {
            effectiveUserText = CodexComputerUseWorkflow.renderProviderPrompt(userInstructions: effectiveUserText)
        }
        if includesInterview {
            effectiveUserText = """
            <interview_first>
            Before starting this task, interview me to make sure you fully understand what I need. Follow these rules exactly:
            \("")
            1. Ask ONE question at a time using the `ask_user` tool. Always include an `options` array with 2–4 concrete multiple-choice answers so I can respond quickly. Add a final option like "Other (I'll explain)" when my answer might not be listed.
            2. After each answer, adapt your next question based on what I told you. Narrow in on specifics — don't repeat what you already know.
            3. Ask 1–3 questions total. Stop early if the task is already clear enough.
            4. After the interview, briefly summarize what you learned and how it shapes your approach, then proceed with the task.
            \("")
            Example flow:
            - Q1: "What's the main goal?" → options: ["Add new feature", "Fix a bug", "Refactor existing code", "Other (I'll explain)"]
            - User picks "Add new feature"
            - Q2 (adapted): "Where should this feature live?" → options: ["Extend FooView", "New standalone view", "Backend service layer", "Other (I'll explain)"]
            - ...and so on, each question building on previous answers.
            </interview_first>
            \("")
            \(effectiveUserText)
            """
        }

        return workflow?.wrapUserText(
            effectiveUserText,
            includeBuiltInSessionCleanupGuidance: includeBuiltInCleanupGuidance
        ) ?? effectiveUserText
    }

    @discardableResult
    private func submitPreparedUserTurn(
        tabID: UUID,
        session: TabSession,
        trimmedText originalText: String,
        attachmentsToSend: [AgentFileAttachment],
        taggedFilesToSend: [AgentTaggedFileAttachment],
        activeWorkflow: AgentWorkflowDefinition?,
        nativePreparedTurn: NativeSlashPreparedUserTurn? = nil,
        codexAttemptID: UUID? = nil,
        rawDraftText: String? = nil,
        composerOrigin: AgentUserInputOrigin? = nil,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        autoEffortAudit: AgentAutomationTurnAudit.Feature? = nil,
        routerAudit: AgentAutomationTurnAudit.Feature? = nil,
        repromptedText: String? = nil,
        repromptAudit: AgentAutomationTurnAudit.Reprompt? = nil,
        restorationSelectedWorkflow: AgentWorkflowDefinition? = nil,
        restorationSelectedWorkflowMutationGeneration: UInt64? = nil,
        managedTurn: AgentNoncomposerTurn? = nil,
        delegationDecisionBatch: AgentDelegationDecisionBatch? = nil,
        stopFence: AgentRunStartStopFence? = nil,
        isLocalComposerInput: Bool = true,
        remoteInterviewFirst: Bool? = nil,
        providerSwitchPreparation: ProviderSwitchSendPreparation? = nil,
        providerSwitchClaim: AgentComposerSubmitClaim? = nil,
        preparedTaggedInput: String? = nil,
        scheduledProviderSwitchSubmission: ((Task<UserTurnSubmissionResult, Never>) -> Void)? = nil
    ) -> UserTurnSubmissionResult {
        guard repromptedText == nil || (isLocalComposerInput && managedTurn == nil) else { return .blocked(message: "Re-prompt is local composer input only.") }
        let trimmedText = repromptedText ?? originalText
        let canonicalHost = providerSwitchClaim?.canonicalHost
        let canonicalLocalDispatch = (canonicalHost != nil || runtimeHost.workspaceActivation != nil)
            && isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
        if canonicalLocalDispatch {
            guard let claim = providerSwitchClaim, canonicalHost != nil,
                  claim.scope.submissions.dispatchCommand(for: claim, on: session) != nil
            else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
        }
        if let message = session.operationAdmissionFailureMessage {
            return .blocked(message: message)
        }
        guard stopFence?.permitsStart(of: session) ?? true else {
            return .blocked(message: "This scheduled run was cancelled by Stop.")
        }
        if nativePreparedTurn?.shouldEnableCodexComputerUse == true, !session.isCodexComputerUseArmed {
            return .blocked(message: "Enable Computer Use in this tab before submitting /computer-use.")
        }
        if nativePreparedTurn?.shouldEnableCodexComputerUse == true {
            guard isLocalComposerInput, managedTurn == nil, codexAttemptID == nil else {
                return .blocked(message: "Enable Computer Use in this tab before submitting /computer-use.")
            }
        }
        Self.logCodexDebug("[AgentModeVM] submitUserTurn: tabID=\(tabID), selectedAgent=\(session.selectedAgent), attachments=\(attachmentsToSend.count), taggedFiles=\(taggedFilesToSend.count), workflow=\(activeWorkflow?.displayName ?? "none")")
        // Composer claims preserve the exact raw snapshot separately from provider-normalized text.
        // A managed cross-session steer has no composer draft and must never restore one: an empty
        // restoration draft keeps every rollback path from writing the overseer's words into the
        // target user's composer.
        let restorationDraftText = managedTurn == nil ? (rawDraftText ?? originalText) : ""

        let bubbleText: String
        if !trimmedText.isEmpty {
            // When a slash-skill is active, strip the `/skillname` prefix from the bubble
            // so the user sees only their arguments (the skill pill shows the command name).
            if repromptedText == nil, let workflow = activeWorkflow, workflow.displayName.hasPrefix("/") {
                let tokens = AgentSessionProviderInputRuntime.extractSlashSkillTokens(from: trimmedText)
                if let token = tokens.first {
                    let argsText = (trimmedText as NSString)
                        .substring(with: token.argumentsRange)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    bubbleText = argsText.isEmpty ? trimmedText : argsText
                } else {
                    bubbleText = trimmedText
                }
            } else {
                bubbleText = trimmedText
            }
        } else if !attachmentsToSend.isEmpty {
            bubbleText = "Sent \(attachmentsToSend.count) attachment\(attachmentsToSend.count == 1 ? "" : "s")"
        } else {
            bubbleText = "Included \(taggedFilesToSend.count) file\(taggedFilesToSend.count == 1 ? "" : "s")"
        }
        // Prepend interview instruction to the user message if enabled (first message only).
        // A managed steer carries its own RepoPrompt-framed provider text and never consumes the
        // target user's interview preference.
        let computerUseArmedAtComposition = session.isCodexComputerUseArmed
        let unexpandedWrappedText = composeOrdinaryUserTurnText(
            managedTurn?.providerText ?? nativePreparedTurn?.providerText ?? trimmedText,
            computerUseArmed: nativePreparedTurn == nil && computerUseArmedAtComposition,
            includesInterview: managedTurn == nil && (remoteInterviewFirst ?? interviewFirst)
                && (session.items.isEmpty || !session.items.contains(where: { $0.kind == .assistant })),
            workflow: activeWorkflow,
            includeBuiltInCleanupGuidance: GlobalSettingsStore.shared.showBuiltInWorkflowCleanupGuidance()
        )
        let wrappedText = providerSwitchPreparation?.rawInput ?? preparedTaggedInput ?? unexpandedWrappedText
        // Once the .sending dispatch is owned by a live run (ACP keeps the marker until the turn's
        // physical acceptance), ordinary input is steering or continuation on that same run, not a
        // new handover decision. Routing it through switch admission would refuse it — including the
        // turn's own waiting-continuation reply, which would deadlock the turn.
        // Steers would cancel the ACP prompt carrying the handover (cancel + re-send), so only a
        // waiting-continuation reply may pass through while the bound dispatch is in flight;
        // everything else keeps the busy refusal until physical acceptance clears the marker.
        let switchInFlightOnActiveRun = session.pendingHandoff.providerSwitchDelivery == .sending
            && session.runState == .waitingForUser && session.instructionContinuation != nil
            && AgentSessionLinkExecutionRuntime.providerSwitchHasOwnedCarryingAttempt(session)
            && session.pendingHandoff.providerSwitchDispatch?.dispatchID != nil
        let requiresAttachmentAdmission = isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
            && !taggedFilesToSend.isEmpty && preparedTaggedInput == nil
        if (session.pendingHandoff.providerSwitchDelivery != nil && providerSwitchPreparation == nil && !switchInFlightOnActiveRun)
            || requiresAttachmentAdmission
        {
            let claim: AgentComposerSubmitClaim
            let ownsClaim = providerSwitchClaim == nil
            if let providerSwitchClaim {
                guard providerSwitchClaim.ownsInput(to: session) else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                claim = providerSwitchClaim
            } else {
                guard let target = makeComposerSubmitTarget(tabID: tabID, session: session) else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: rawDraftText ?? trimmedText)
                guard case let .claimed(acquired) = claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                claim = acquired
            }
            let capturedHandoff = session.pendingHandoff
            let capturedBinding = session.currentRestorationBindingToken
            let capturedWorkspaceID = workspaceManager?.activeWorkspaceID
            let canonicalCommand: AgentSessionRuntimeStore.Command?
            let originatingInput: AgentSessionProviderInputRuntime
            let originatingLinks: AgentSessionLinkExecutionRuntime
            if let canonicalHost {
                guard let command = canonicalHost.scope.submissions.dispatchCommand(for: claim, on: session),
                      let input = canonicalHost.scope.installedProviderInput, let links = canonicalHost.scope.linkExecution
                else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                canonicalCommand = command
                originatingInput = input
                originatingLinks = links
            } else {
                canonicalCommand = nil
                originatingInput = providerInputRuntime
                originatingLinks = linkExecutionRuntime
            }
            let capturedAgent = session.selectedAgent
            let capturedModel = session.selectedModelRaw
            let capturedStop = stopFence ?? claim.cancellation.pendingStartFence(for: session)
                ?? AgentRunStartStopFence(session: session)
            let task = Task<UserTurnSubmissionResult, Never> { @MainActor [self] in
                defer { if ownsClaim { releaseComposerSubmitClaim(claim) } }
                #if DEBUG
                    await test_beforeProviderSwitchScheduledAdmission?(session)
                #endif
                guard session.isCodexComputerUseArmed == computerUseArmedAtComposition else {
                    return .blocked(message: Self.staleComposerSubmitTargetMessage)
                }
                @MainActor func inputIsCurrent() -> Bool {
                    let workspaceIsCurrent = if let canonicalHost {
                        canonicalCommand?.isCurrent == true && canonicalHost.workspaceActivation?.isCurrent == true
                    } else {
                        workspaceManager?.activeWorkspaceID == capturedWorkspaceID
                    }
                    return claim.ownsInput(to: session) && capturedStop.permitsStart(of: session)
                        && workspaceIsCurrent && !Task.isCancelled
                        && session.currentRestorationBindingToken == capturedBinding
                        && session.pendingHandoff == capturedHandoff
                        && session.selectedAgent == capturedAgent && session.selectedModelRaw == capturedModel
                        && session.isCodexComputerUseArmed == computerUseArmedAtComposition
                }
                guard inputIsCurrent() else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                var preparedInput = preparedTaggedInput
                if requiresAttachmentAdmission {
                    let result: AgentSessionProviderInputRuntime.TaggedFileAugmentation
                    do {
                        result = try await originatingInput.prepareUserInput(
                            wrappedText, taggedFileAttachments: taggedFilesToSend, agent: capturedAgent,
                            workspacePaths: canonicalHost == nil ? currentWorkspacePaths() : [],
                            workspace: {
                                if let canonicalHost {
                                    return try await canonicalHost.captureCanonicalInput(session: session, command: canonicalCommand).workspace
                                }
                                return self.providerWorkspaceSource(tabID: tabID, session: session)
                            },
                            workspaceCaptureOrder: canonicalHost == nil ? .afterSkillExpansion : .beforeSkillExpansion,
                            skipsSlashExpansion: repromptedText != nil, isCurrent: inputIsCurrent
                        )
                    } catch {
                        return .blocked(message: "The originating workspace changed while reading the attachments.")
                    }
                    guard inputIsCurrent() else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                    if let failure = result.failureMessage {
                        let message = failure + "\nRemove the attachment(s) or retry before sending."
                        if ownsClaim, scheduledProviderSwitchSubmission == nil {
                            let submittedDraft = claim.attempt.rawDraftSnapshot
                            restoreRejectedManualSubmissionComposerState(
                                repromptedText: repromptedText,
                                tabID: tabID, session: session,
                                draftText: draftRuntime.text(for: tabID) == submittedDraft ? "" : submittedDraft,
                                attachments: attachmentsToSend, taggedFiles: taggedFilesToSend,
                                selectedWorkflow: restorationSelectedWorkflow,
                                selectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                                message: message
                            )
                        }
                        return .blocked(message: message)
                    }
                    preparedInput = result.text
                    #if DEBUG
                        await test_afterExplicitTaggedFilePreparation?(session)
                    #endif
                    guard inputIsCurrent() else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                }
                let admission: Result<ProviderSwitchSendPreparation?, AgentSessionLinkSendFailure> = if switchInFlightOnActiveRun || capturedHandoff.providerSwitchDelivery == nil {
                    .success(nil)
                } else {
                    await originatingLinks.providerSwitchSendAdmission(
                        session: session, input: preparedInput ?? wrappedText, attachments: attachmentsToSend,
                        taggedFiles: preparedInput == nil ? taggedFilesToSend : [],
                        skipsSlashExpansion: preparedInput != nil || repromptedText != nil,
                        isCurrent: inputIsCurrent
                    )
                }
                switch admission {
                case let .failure(failure):
                    let message = failure == .providerHandoverDoesNotFit && isLocalComposerInput
                        ? "Too long to send with the handover." : failure.message
                    // A managed steer has no caller awaiting this task; resolve its sink now or
                    // the overseer would wait out the outcome timeout for a turn never sent.
                    managedTurn?.sink.resolve(.notAccepted(message: message))
                    return .blocked(message: message)
                case let .success(preparation):
                    guard inputIsCurrent() else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                    guard capturedHandoff.providerSwitchDelivery == nil || switchInFlightOnActiveRun || preparation != nil
                    else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                    let result = submitPreparedUserTurn(
                        tabID: tabID, session: session, trimmedText: originalText,
                        attachmentsToSend: attachmentsToSend, taggedFilesToSend: taggedFilesToSend,
                        activeWorkflow: activeWorkflow, nativePreparedTurn: nativePreparedTurn,
                        codexAttemptID: codexAttemptID, rawDraftText: rawDraftText, composerOrigin: composerOrigin,
                        autoEffortSelection: autoEffortSelection, autoEffortAudit: autoEffortAudit, routerAudit: routerAudit,
                        repromptedText: repromptedText, repromptAudit: repromptAudit,
                        restorationSelectedWorkflow: restorationSelectedWorkflow,
                        restorationSelectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                        managedTurn: managedTurn, stopFence: capturedStop, isLocalComposerInput: isLocalComposerInput,
                        remoteInterviewFirst: remoteInterviewFirst,
                        providerSwitchPreparation: preparation, providerSwitchClaim: claim,
                        preparedTaggedInput: preparedInput
                    )
                    if result == .submitted, ownsClaim, isLocalComposerInput { clearComposerDraftIfUnchanged(for: claim) }
                    return result
                }
            }
            scheduledProviderSwitchSubmission?(task)
            return .submitted // Existing sync ingress means scheduled; claimed/MCP callers await it.
        }
        // Original attachments remain on the row and in every recovery snapshot. Only the
        // provider-facing list is consumed: prepared bytes must not be read a second time.
        let providerTaggedFiles = preparedTaggedInput == nil ? taggedFilesToSend : []
        let providerSkipsSlashExpansion = preparedTaggedInput != nil || repromptedText != nil
        if !canonicalLocalDispatch, let providerSwitchPreparation {
            guard linkExecutionRuntime.providerSwitchPreparationIsCurrent(providerSwitchPreparation, session: session)
            else {
                return .blocked(message: AgentSessionLinkSendFailure.providerHandoverNeedsReview.message)
            }
        }
        if !canonicalLocalDispatch, providerSwitchPreparation != nil || preparedTaggedInput != nil {
            if isLocalComposerInput {
                if session.userWorkflowSelectionMutationGeneration == restorationSelectedWorkflowMutationGeneration {
                    session.selectedWorkflow = nil
                    if currentTabID == tabID { selectedWorkflow = nil }
                }
                let imageIDs = Set(attachmentsToSend.map(\.id))
                let fileIDs = Set(taggedFilesToSend.map(\.id))
                session.pendingFileAttachments.removeAll { imageIDs.contains($0.id) }
                session.pendingTaggedFileAttachments.removeAll { fileIDs.contains($0.id) }
            }
        }
        if managedTurn == nil, remoteInterviewFirst == nil, interviewFirst, nativePreparedTurn == nil,
           isLocalComposerInput || providerSwitchPreparation != nil,
           session.items.isEmpty || !session.items.contains(where: { $0.kind == .assistant }) { interviewFirst = false }
        let codexCompactionInFlight = session.selectedAgent == .codexExec
            && codexCoordinator.isCodexCompactionInFlight(session: session)

        // Mentions in an overseer's words must not change the target user's file selection.
        if managedTurn == nil, canonicalHost == nil || canonicalHost === runtimeHost {
            autoSelectTaggedFilesForTurn(
                tabID: tabID,
                text: originalText,
                taggedFileAttachments: taggedFilesToSend
            )
        }

        var userItem = AgentChatItem.user(
            bubbleText,
            attachments: attachmentsToSend,
            taggedFileAttachments: taggedFilesToSend,
            sequenceIndex: session.nextSequenceIndex,
            workflow: activeWorkflow,
            crossSessionAttribution: managedTurn?.attribution,
            dispatchedProviderText: managedTurn != nil || repromptedText != nil ? unexpandedWrappedText : nil
        )
        userItem.delegationDecisionBatch = delegationDecisionBatch
        let registersLocalComposerOrigin = composerOrigin == .localComposer && isLocalComposerInput
            && managedTurn == nil && codexAttemptID == nil && !trimmedText.isEmpty
        let steeringMessage = trimmedText.isEmpty ? nil : (repromptedText == nil ? trimmedText : unexpandedWrappedText)
        if canonicalLocalDispatch, let originalHost = canonicalHost, let claim = providerSwitchClaim {
            let afterRestartStop: (@MainActor () async -> Void)?
            let attachmentRestartFinished: (@MainActor () -> Void)?
            #if DEBUG
                afterRestartStop = test_afterClaudeAttachmentSelfCancel
                attachmentRestartFinished = test_claudeAttachmentRestartFinished
            #else
                afterRestartStop = nil
                attachmentRestartFinished = nil
            #endif
            let result = originalHost.scope.submissions.acceptCanonicalInput(
                .init(
                    row: userItem, message: wrappedText, providerTaggedFiles: providerTaggedFiles,
                    restorationDraftText: restorationDraftText,
                    followUpDraftText: preparedTaggedInput == nil && repromptedText == nil ? wrappedText : restorationDraftText,
                    steeringDraftText: repromptedText == nil ? trimmedText : restorationDraftText,
                    workflow: restorationSelectedWorkflow, workflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                    autoEffortSelection: autoEffortSelection, routerAudit: routerAudit, autoEffortAudit: autoEffortAudit,
                    repromptAudit: repromptAudit, steeringMessage: steeringMessage, skipsSlashExpansion: providerSkipsSlashExpansion,
                    registersLocalComposerOrigin: registersLocalComposerOrigin,
                    consumesPreparedAttachments: true,
                    stopFence: stopFence, providerSwitchPreparation: providerSwitchPreparation
                ),
                claim: claim, host: originalHost,
                rejectedPresentation: { [weak self] message in
                    guard let self, runtimeHost === originalHost, sessions[tabID] === session else { return }
                    if currentTabID == tabID { selectedWorkflow = session.selectedWorkflow }
                    if let repromptedText {
                        repromptUIStore.recoveries[tabID] = .init(
                            text: repromptedText, originalDraft: restorationDraftText, reason: message,
                            draftAtInvalidation: originalHost.scope.drafts.text(for: tabID)
                        )
                    }
                },
                afterAttachmentRestartStop: afterRestartStop, attachmentRestartFinished: attachmentRestartFinished
            )
            switch result {
            case .queued: return .submitted
            case let .refused(message): return .blocked(message: message)
            }
        }

        if session.runState.isActive, session.runState != .waitingForUser {
            streamRuntime.flushPendingAssistantDelta(session)
        }
        agentSelfCompactCancelForAcceptedLocalInput(session)
        session.noteAcceptedTaskInput()
        userItem.sequenceIndex = session.nextSequenceIndex
        let acceptedSwitchPreparation = providerSwitchPreparation?.accepting(userItem.id, session: session)
        let turnRuntimeAnchorRollback = recordAgentTurnUserAnchor(for: session, userItem: userItem)
        session.appendItem(userItem)
        if isLocalComposerInput, managedTurn == nil, codexAttemptID == nil {
            session.composerStartCancellation?.recordOptimisticInput(userItem.id, on: session)
        }
        let localComposerCandidate: UUID? = if registersLocalComposerOrigin, let index = session.items.indices.last {
            session.registerLocalComposerCandidate(itemID: userItem.id, at: index)
        } else { nil }
        if managedTurn == nil, isLocalComposerInput,
           let endpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID)
        {
            session.observerWaitRelease = (
                session.runID, session.activeRunAttemptID,
                AgentSessionLinkRuntimeBridge.shared.acceptLocalInput(for: endpoint)
            )
        }
        managedTurn?.sink.noteAppended(itemID: userItem.id)
        let routerConfiguration = modelRouterSettingsStore.modelRouterConfiguration()
        let defaultRouterAudit = AgentAutomationTurnAudit.Feature(
            configured: routerConfiguration.enabled,
            eligible: false,
            judgmentRequested: false,
            decision: routerConfiguration.enabled ? .ineligible : .disabled
        )
        let autoEffortEnabled = modelRouterSettingsStore.autoEffortEnabled()
        let defaultAutoAudit = AgentAutomationTurnAudit.Feature(
            configured: autoEffortEnabled,
            eligible: false,
            judgmentRequested: false,
            decision: autoEffortEnabled ? .ineligible : .disabled
        )
        session.appendAutomationAudit(
            AgentAutomationTurnAudit(
                turnID: userItem.id,
                createdAt: userItem.timestamp,
                router: routerAudit ?? defaultRouterAudit,
                autoEffort: autoEffortAudit ?? defaultAutoAudit,
                acceptedProviderRaw: session.selectedAgent.rawValue,
                acceptedModelRaw: session.selectedModelRaw,
                acceptedEffortRaw: session.selectedReasoningEffortRaw,
                reprompt: repromptAudit
            )
        )
        session.clearAgentSessionLinkWaitingOnAfterAcceptedTurn()
        // This is the single acceptance point for every local user turn, including waiting-instruction
        // continuations, and deliberately so: it is where the local user takes the submission gate.
        // A wake that has not yet reached its own dispatch boundary loses here and is released with
        // no provider call and no row — its queued content simply rides this turn instead. A wake
        // that already owns the gate is left alone: its physical call may be in flight, so the user's
        // turn queues behind it as the next accepted successor rather than racing it.
        if let observerEndpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID) {
            linkExecutionRuntime.cancelAgentSessionLinkAutoWake(for: observerEndpoint, reason: .localUserWon)
        }
        updateBindingsFromSession(session)
        persistenceRuntime.scheduleSave(for: session)

        if session.runState == .running,
           !session.isMCPInstructionDispatchInProgress
        {
            Self.steeringDebugLog("[AgentRunSteeringWake] manual active submit accepted tab=\(tabID) runState=\(session.runState.rawValue) agent=\(session.selectedAgent.displayName) runID=\(String(describing: session.runID)) hasMCPContext=\(session.mcpControlContext != nil)")
            if let steeringOriginIdentity = activeRunSteeringOriginIdentity(for: session),
               Self.shouldWakeParentAgentRunWaitersForActiveSubmit(
                   selectedAgent: session.selectedAgent,
                   codexCompactionInFlight: codexCompactionInFlight
               )
            {
                Task { @MainActor [weak self, weak session] in
                    guard let self, let session, let mcpServer else { return }
                    await mcpServer.wakeAgentRunWaitersOwnedByActiveRun(
                        runID: steeringOriginIdentity.runID,
                        source: "manual-active-submit-parent-run",
                        steeringMessage: steeringMessage,
                        steeringOriginRunID: { [weak self, weak session] in
                            guard let self, let session else { return nil }
                            return validatedSteeringOriginRunID(
                                steeringOriginIdentity,
                                session: session
                            )
                        },
                        publicationForSessionID: { [publication = mcpRuntime] childSessionID in
                            publication.waitPublication(sessionID: childSessionID)
                        }
                    )
                }
            }
            if session.mcpControlContext != nil {
                wakeCurrentMCPWaitersForSteeringRequestFireAndForget(
                    for: session,
                    steeringMessage: steeringMessage,
                    source: "manual-active-submit-controlled-session"
                )
            }
        }

        if shouldSignalMCPInstructionDeliveredAfterOptimisticSubmit(for: session) {
            mcpRuntime.signalMCPInstructionDeliveredFireAndForget(for: session)
        }

        @MainActor func dispatchWaitingInstruction() {
            let originalLinks = linkExecutionRuntime
            originalLinks.dispatchLocalWaitingInstruction(
                session: session, text: wrappedText, row: userItem, providerTaggedFiles: providerTaggedFiles ?? taggedFilesToSend,
                rollback: turnRuntimeAnchorRollback, draftText: restorationDraftText,
                workflow: restorationSelectedWorkflow, workflowGeneration: restorationSelectedWorkflowMutationGeneration, localComposerCandidate: localComposerCandidate,
                skipsSlashExpansion: providerSkipsSlashExpansion, managedTurn: managedTurn,
                rejectedPresentation: { [weak self] message in
                    guard let self, linkExecutionRuntime === originalLinks else { return }
                    if currentTabID == tabID { selectedWorkflow = session.selectedWorkflow }
                    if let repromptedText {
                        repromptUIStore.recoveries[tabID] = .init(
                            text: repromptedText, originalDraft: restorationDraftText, reason: message,
                            draftAtInvalidation: draftRuntime.text(for: tabID)
                        )
                    }
                }
            )
        }

        let route = linkExecutionRuntime.inputRouting(for: session, hasImages: !attachmentsToSend.isEmpty).composer
        if route == .waitingInstruction, session.selectedAgent == .codexExec {
            dispatchWaitingInstruction()
            return .submitted
        }

        if route == .codex {
            let dispatchTicket = session.codexDispatchSerialGate.issueTicket()
            let producerStopFence = stopFence ?? session.composerStartCancellation?.pendingStartFence(for: session)
                ?? AgentRunStartStopFence(session: session)
            let fallbackContext = TabSession.CodexFallbackSubmissionContext(
                queueID: UUID(),
                providerText: wrappedText,
                attachments: attachmentsToSend,
                taggedFileAttachments: taggedFilesToSend,
                draftText: restorationDraftText,
                optimisticUserItemID: userItem.id,
                origin: codexAttemptID.map(TabSession.CodexFallbackOrigin.mcp) ?? .manual,
                dispatchTicket: dispatchTicket,
                stopFence: producerStopFence,
                isLocalUserInput: isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
            )
            // The exact run a managed steer was classified to steer. If it settles before dispatch,
            // the steer is withdrawn rather than becoming a new turn outside the durable idle path.
            let managedSteerRunID = session.runID
            let managedSteerAttemptID = session.activeRunAttemptID
            let composerStart = isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
                ? session.composerStartCancellation : nil
            composerStart?.retainProducer()
            Task {
                defer { composerStart?.releaseProducer() }
                // This producer owns every rollback decision. Close only after those decisions,
                // including serial-gate cancellation that deliberately retains the row.
                defer { session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained) }
                var handedOffToSerialDispatch = false
                defer {
                    if !handedOffToSerialDispatch {
                        session.codexDispatchSerialGate.cancel(dispatchTicket)
                    }
                }
                if let codexAttemptID {
                    guard await session.codexSteerAckTracker.awaitDispatchAuthorization(
                        attemptID: codexAttemptID
                    ) else {
                        self.removeUnconfirmedOptimisticCodexUserItem(
                            session: session,
                            tabID: tabID,
                            itemID: userItem.id,
                            reason: "dispatch authorization did not complete"
                        )
                        return
                    }
                }
                handedOffToSerialDispatch = true
                guard await session.codexDispatchSerialGate.awaitTurn(dispatchTicket) else {
                    return
                }
                defer {
                    session.codexDispatchSerialGate.finish(dispatchTicket)
                }
                // A managed steer additionally re-proves its exact endpoint and the exact active run
                // at dispatch: this task runs after the serial gate, an in-place rebind in between
                // must not receive direction the grant never covered, and a run that settled in
                // between must not be restarted from here. Either refusal withdraws the row below.
                let dispatchIsCurrent = self.sessions[tabID] === session
                    && producerStopFence.permitsStart(of: session)
                    && managedTurn.map { turn in
                        self.agentSessionLifecycleIdentity(
                            tabID: tabID, expectedSessionID: turn.endpoint.sessionID
                        )?.monitorEndpoint(windowID: self.windowID) == turn.endpoint
                            && session.runState.isActive
                            && session.runID == managedSteerRunID
                            && session.activeRunAttemptID == managedSteerAttemptID
                    } ?? true
                let sendOutcome: CodexAgentModeCoordinator.NativeSendOutcome? = if dispatchIsCurrent {
                    await self.startAgentRun(
                        tabID: tabID,
                        initialMessage: wrappedText,
                        attachments: attachmentsToSend,
                        taggedFileAttachments: providerTaggedFiles,
                        codexFallbackContext: fallbackContext,
                        appliedWorkflow: activeWorkflow,
                        autoEffortSelection: autoEffortSelection,
                        directStartOptions: AgentDirectRunStartOptions(skipsSlashExpansion: providerSkipsSlashExpansion, stopFence: producerStopFence),
                        providerSwitchPreparation: acceptedSwitchPreparation
                    )
                } else {
                    .preDispatchRejected(
                        message: "Codex did not send because the tab session changed before provider dispatch."
                    )
                }
                if sendOutcome?.didSend != true {
                    if codexAttemptID != nil {
                        self.removeUnconfirmedOptimisticCodexUserItem(
                            session: session,
                            tabID: tabID,
                            itemID: userItem.id,
                            reason: "send outcome was not accepted or durably queued"
                        )
                    }
                }
                let rejectedManualSubmissionMessage: String? = switch sendOutcome {
                case let .preDispatchRejected(message)?:
                    message
                case .cancelled?:
                    "Codex send was cancelled before provider dispatch."
                default:
                    nil
                }
                if let rejectedManualSubmissionMessage,
                   codexAttemptID == nil
                {
                    // The dispatch ticket remains held through this synchronous
                    // rollback/restore, so the next queued send cannot observe
                    // partially restored state.
                    self.removeUnconfirmedOptimisticCodexUserItem(
                        session: session,
                        tabID: tabID,
                        itemID: userItem.id,
                        reason: "manual send was rejected before provider dispatch"
                    )
                    self.rollbackAgentTurnUserAnchor(turnRuntimeAnchorRollback, session: session)
                    if let authoritativeSession = self.sessions[tabID] {
                        self.restoreRejectedManualSubmissionComposerState(
                            repromptedText: repromptedText,
                            tabID: tabID,
                            session: authoritativeSession,
                            draftText: composerStart?.didRestoreDraft == true ? "" : fallbackContext.draftText,
                            attachments: attachmentsToSend,
                            taggedFiles: taggedFilesToSend,
                            selectedWorkflow: restorationSelectedWorkflow,
                            selectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                            message: rejectedManualSubmissionMessage
                        )
                    }
                } else {
                    // Any retained or durably accepted optimistic submission is
                    // the new timer baseline for later rollback.
                    session.deferredActiveAgentRunTimerRollback = nil
                }
                guard let codexAttemptID else { return }
                let terminalState: CodexSteerAckTracker.TerminalState = switch sendOutcome {
                case .sent:
                    .steerAccepted
                case let .queuedFallback(queueID, _):
                    .durablyQueued(queueID: queueID)
                case let .preDispatchRejected(message):
                    .failed(message: message)
                case let .stale(reason):
                    .stale(reason: reason)
                case .cancelled:
                    .cancelled
                case let .failed(message):
                    .failed(message: message)
                case nil:
                    .stale(reason: "Codex steer could not be delivered because the runtime changed before send started.")
                }
                session.codexSteerAckTracker.resolve(
                    attemptID: codexAttemptID,
                    state: terminalState
                )
            }
            return UserTurnSubmissionResult.submitted
        }

        if route == .restartClaudeForImages {
            let producerStopFence = stopFence ?? session.composerStartCancellation?.pendingStartFence(for: session)
                ?? AgentRunStartStopFence(session: session)
            Task { [weak self, weak session] in
                guard let self, let session else { return }
                defer { session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained) }
                #if DEBUG
                    defer { test_claudeAttachmentRestartFinished?() }
                #endif
                @MainActor func restoreIfStopped() {
                    guard sessions[tabID] === session,
                          session.persistentSessionBindingIdentity == producerStopFence.binding
                    else { return }
                    if let index = session.items.firstIndex(where: { $0.id == userItem.id }) {
                        _ = session.removeItem(at: index)
                    }
                    restoreRejectedManualSubmissionComposerState(
                        repromptedText: repromptedText,
                        tabID: tabID,
                        session: session,
                        draftText: restorationDraftText,
                        attachments: attachmentsToSend,
                        taggedFiles: taggedFilesToSend,
                        selectedWorkflow: restorationSelectedWorkflow,
                        selectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                        message: "This scheduled run was cancelled by Stop."
                    )
                }
                guard sessions[tabID] === session, producerStopFence.permitsStart(of: session) else {
                    restoreIfStopped()
                    return
                }
                await cancelAgentRun(tabID: tabID, origin: .internalLifecycle)
                #if DEBUG
                    await test_afterClaudeAttachmentSelfCancel?()
                #endif
                // This submission itself issued one Stop; any additional Stop invalidates it.
                guard sessions[tabID] === session,
                      session.persistentSessionBindingIdentity == producerStopFence.binding,
                      session.stopState.cancellationCount == producerStopFence.cancellationCount + 1
                else {
                    restoreIfStopped()
                    return
                }
                let resumedFence = AgentRunStartStopFence(session: session)
                await startAgentRun(
                    tabID: tabID,
                    initialMessage: wrappedText,
                    attachments: attachmentsToSend,
                    taggedFileAttachments: providerTaggedFiles,
                    appliedWorkflow: activeWorkflow,
                    autoEffortSelection: autoEffortSelection,
                    directStartOptions: AgentDirectRunStartOptions(skipsSlashExpansion: providerSkipsSlashExpansion, stopFence: resumedFence, localComposerCandidate: localComposerCandidate, initialUserItemID: userItem.id, restorationDraftText: restorationDraftText),
                    providerSwitchPreparation: acceptedSwitchPreparation
                )
            }
            return UserTurnSubmissionResult.submitted
        }
        if route == .waitingInstruction {
            dispatchWaitingInstruction()
            return .submitted
        }

        // Managed steering must remain tied to its original live provider path.
        if let managedTurn, route != .steer(.claudeNativeInterrupt), route != .steer(.acpPrompt) {
            withdrawAgentSessionLinkManagedTurn(
                managedTurn,
                userItemID: userItem.id,
                session: session,
                tabID: tabID,
                anchorRollback: turnRuntimeAnchorRollback
            )
            return .submitted
        }

        if route == .start {
            let producerStopFence = stopFence ?? session.composerStartCancellation?.pendingStartFence(for: session)
                ?? AgentRunStartStopFence(session: session)
            let composerStart = isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
                ? session.composerStartCancellation : nil
            composerStart?.retainProducer()
            Task {
                defer { composerStart?.releaseProducer() }
                await startAgentRun(
                    tabID: tabID,
                    initialMessage: wrappedText,
                    attachments: attachmentsToSend,
                    taggedFileAttachments: providerTaggedFiles,
                    appliedWorkflow: activeWorkflow,
                    autoEffortSelection: autoEffortSelection,
                    directStartOptions: AgentDirectRunStartOptions(skipsSlashExpansion: providerSkipsSlashExpansion, stopFence: producerStopFence, localComposerCandidate: localComposerCandidate, initialUserItemID: userItem.id, restorationDraftText: restorationDraftText),
                    providerSwitchPreparation: acceptedSwitchPreparation
                )
            }
        } else if case let .steer(steering) = route {
            if runtimeHost.workspaceActivation == nil { _ = runService }
            let accepted = linkExecutionRuntime.submitActiveProviderSteering(
                steering,
                session: session,
                wrappedText: wrappedText,
                attachmentsToSend: attachmentsToSend,
                taggedFilesToSend: taggedFilesToSend,
                trimmedText: repromptedText == nil ? trimmedText : restorationDraftText,
                userItem: userItem,
                managedTurn: managedTurn,
                localComposerCandidate: localComposerCandidate,
                skipsSlashExpansion: providerSkipsSlashExpansion,
                providerTaggedFiles: providerTaggedFiles
            )
            if accepted {
                usageRuntime.enqueueUserTurnEstimate(message: wrappedText, attachments: attachmentsToSend, for: session)
            } else {
                session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained)
                if let managedTurn {
                    withdrawAgentSessionLinkManagedTurn(
                        managedTurn, userItemID: userItem.id, session: session, tabID: tabID,
                        anchorRollback: turnRuntimeAnchorRollback
                    )
                }
            }
        } else {
            usageRuntime.enqueueUserTurnEstimate(message: wrappedText, attachments: attachmentsToSend, for: session)
            // Shared follow-up queue for providers that consume queued instructions at the next turn boundary.
            session.pendingInstructions.append(.init(
                providerText: wrappedText,
                localDraftText: managedTurn == nil ? (preparedTaggedInput == nil && repromptedText == nil ? wrappedText : restorationDraftText) : nil,
                skipsSlashExpansion: providerSkipsSlashExpansion
            ))
            // Accepted retained follow-up ownership: later Stop/provider failure restores drafts,
            // not this local user row. This is not the optimistic append boundary.
            session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained)
        }
        return UserTurnSubmissionResult.submitted
    }

    private func activeProviderSteeringRoute(
        for session: TabSession,
        attachments: [AgentFileAttachment] = []
    ) -> ActiveProviderSteeringRoute? {
        linkExecutionRuntime.inputRouting(for: session, hasImages: !attachments.isEmpty).activeSteering
    }

    private struct NativeControlProgressRestoreState {
        let id: UUID
        let tabID: UUID
        let previousRunState: AgentSessionRunState
        let previousRunningStatusText: String?
        let previousRunningStatusSource: TabSession.RunningStatusSource?
        let previousActiveAgentRunStartedAt: Date?
        let wasMarkedActiveInTabs: Bool
        let progressStatusText: String
    }

    private func appendOptimisticGoalObjectiveUserBubbleIfNeeded(
        action: CodexAgentModeCoordinator.GoalSlashAction?,
        session: TabSession,
        workflow: AgentWorkflowDefinition?,
        composerOrigin: AgentUserInputOrigin? = nil
    ) {
        guard case let .setObjective(objective) = action else { return }
        session.noteAcceptedTaskInput()
        let userItem = AgentChatItem.user(
            objective,
            sequenceIndex: session.nextSequenceIndex,
            workflow: workflow,
            codexGoalMode: AgentCodexGoalModeMetadata(action: .setObjective),
            isLocalControlPlaneEcho: true
        )
        session.appendItem(userItem)
        if composerOrigin == .localComposer, !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let token = session.registerLocalComposerCandidate(itemID: userItem.id, at: session.items.count - 1)
            // This control-plane echo is deliberately retained even when the native command fails.
            session.settleLocalComposerOrigin(token, disposition: .retained)
        }
        updateBindingsFromSession(session)
        persistenceRuntime.scheduleSave(for: session.tabID)
        requestUIRefresh(tabID: session.tabID, urgent: true)
    }

    private func beginNativeSlashControlProgressIfNeeded(
        command: CodexAgentModeCoordinator.NativeSlashCommand,
        action: CodexAgentModeCoordinator.GoalSlashAction?,
        session: TabSession
    ) -> NativeControlProgressRestoreState? {
        guard command == .goal else { return nil }
        let progressText = switch action ?? .show {
        case .setObjective:
            "Setting Codex goal…"
        case .show:
            "Loading Codex goal…"
        case .pause:
            "Pausing Codex goal…"
        case .resume:
            "Resuming Codex goal…"
        case .clear:
            "Clearing Codex goal…"
        }
        let id = UUID()
        let restoreState = NativeControlProgressRestoreState(
            id: id,
            tabID: session.tabID,
            previousRunState: session.runState,
            previousRunningStatusText: session.runningStatusText,
            previousRunningStatusSource: session.runningStatusSource,
            previousActiveAgentRunStartedAt: session.activeAgentRunStartedAt,
            wasMarkedActiveInTabs: tabsWithActiveAgentRun.contains(session.tabID),
            progressStatusText: progressText
        )
        session.nativeControlProgressID = id
        session.runState = .running
        session.setRunningStatus(progressText, source: .transport)
        setAgentRunActive(session.tabID, isActive: true)
        requestUIRefresh(tabID: session.tabID, urgent: true)
        return restoreState
    }

    private func finishNativeSlashControlProgress(
        _ restoreState: NativeControlProgressRestoreState?,
        session: TabSession?
    ) {
        guard let restoreState,
              let session,
              session.nativeControlProgressID == restoreState.id
        else { return }
        let progressStillDisplayed = session.runningStatusText == restoreState.progressStatusText
            && session.runningStatusSource == .transport
        session.nativeControlProgressID = nil
        guard progressStillDisplayed else {
            requestUIRefresh(tabID: restoreState.tabID, urgent: true)
            return
        }
        session.setRunningStatus(
            restoreState.previousRunningStatusText,
            source: restoreState.previousRunningStatusSource
        )
        if session.runState == .running {
            session.runState = restoreState.previousRunState
        }
        if restoreState.wasMarkedActiveInTabs {
            session.activeAgentRunStartedAt = restoreState.previousActiveAgentRunStartedAt
            publishActiveAgentRunStartedAt(for: restoreState.tabID, session: session)
        } else {
            setAgentRunActive(restoreState.tabID, isActive: false)
        }
        requestUIRefresh(tabID: restoreState.tabID, urgent: true)
    }

    private func submitNativeSlashCommandAfterHydration(
        tabID: UUID,
        invocation: ResolvedNativeSlashCommand,
        selectedWorkflowForGoal: AgentWorkflowDefinition?,
        progressRestoreState: NativeControlProgressRestoreState?
    ) async -> CodexAgentModeCoordinator.NativeSlashCommandExecutionResult? {
        guard let session = sessions[tabID] else { return nil }
        let bindingToken = session.currentRestorationBindingToken
        let semanticRunState = progressRestoreState?.previousRunState ?? session.runState
        if !semanticRunState.isActive || (session.activeAgentSessionID != nil && !session.hasLoadedPersistedState) {
            await prepareSessionForRunStart(tabID: tabID, session: session)
        }
        guard let hydratedSession = sessions[tabID], hydratedSession === session,
              hydratedSession.currentRestorationBindingToken == bindingToken
        else {
            finishNativeSlashControlProgress(progressRestoreState, session: sessions[tabID])
            return nil
        }
        if let message = hydratedSession.operationAdmissionFailureMessage {
            finishNativeSlashControlProgress(progressRestoreState, session: hydratedSession)
            return .failed(message)
        }
        if invocation.command == .compact { _ = runService }
        let result = await codexCoordinator.executeNativeSlashCommand(
            invocation.command,
            argumentsText: invocation.argumentsText,
            session: hydratedSession,
            selectedWorkflowForGoal: selectedWorkflowForGoal,
            semanticRunStateForControlCommand: progressRestoreState?.previousRunState
        )
        guard sessions[tabID] === hydratedSession,
              hydratedSession.currentRestorationBindingToken == bindingToken,
              hydratedSession.operationAdmissionFailureMessage == nil else { return nil }
        switch result {
        case let .succeeded(message):
            let item = AgentChatItem.system(message, sequenceIndex: hydratedSession.nextSequenceIndex)
            hydratedSession.appendItem(item)
        case let .failed(message):
            let item = AgentChatItem.error(message, sequenceIndex: hydratedSession.nextSequenceIndex)
            hydratedSession.appendItem(item)
        }
        updateBindingsFromSession(hydratedSession)
        persistenceRuntime.scheduleSave(for: tabID)
        finishNativeSlashControlProgress(progressRestoreState, session: hydratedSession)
        return result
    }

    private func resolvedNativeSlashCommand(
        in text: String,
        session: TabSession,
        destination: AgentProviderKind? = nil
    ) -> ResolvedNativeSlashCommand? {
        guard (destination ?? session.selectedAgent) == .codexExec,
              let token = AgentSessionProviderInputRuntime.extractSlashSkillTokens(from: text).first,
              !token.name.lowercased().hasPrefix("skill:"),
              let command = CodexAgentModeCoordinator.NativeSlashCommand(rawValue: token.name.lowercased())
        else {
            return nil
        }
        let argumentsText = (text as NSString)
            .substring(with: token.argumentsRange)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ResolvedNativeSlashCommand(command: command, token: token, argumentsText: argumentsText)
    }

    func composeProviderSwitchPreviewDraft(_ composition: ProviderSwitchComposition, destination: AgentProviderKind, session: TabSession) -> String {
        let invocation = resolvedNativeSlashCommand(in: composition.draft, session: session, destination: destination)
        let native = invocation.flatMap { $0.command.behavior == .userTurnWrapper ? prepareNativeSlashPreparedUserTurn($0) : nil }
        return composeOrdinaryUserTurnText(
            native?.providerText ?? composition.draft,
            computerUseArmed: native == nil && composition.computerUseArmed,
            includesInterview: composition.includesInterview,
            workflow: composition.workflow, includeBuiltInCleanupGuidance: composition.includeCleanupGuidance
        )
    }

    private func prepareNativeSlashPreparedUserTurn(
        _ invocation: ResolvedNativeSlashCommand
    ) -> NativeSlashPreparedUserTurn {
        switch invocation.command {
        case .computerUse:
            NativeSlashPreparedUserTurn(
                command: invocation.command,
                argumentsText: invocation.argumentsText,
                providerText: CodexComputerUseWorkflow.renderProviderPrompt(userInstructions: invocation.argumentsText),
                bubbleWorkflow: CodexComputerUseWorkflow.bubbleWorkflowDefinition(),
                shouldEnableCodexComputerUse: true
            )
        case .compact, .goal:
            NativeSlashPreparedUserTurn(
                command: invocation.command,
                argumentsText: invocation.argumentsText,
                providerText: invocation.argumentsText,
                bubbleWorkflow: nil,
                shouldEnableCodexComputerUse: false
            )
        }
    }

    private func validateNativeSlashCommandUsage(
        _ invocation: ResolvedNativeSlashCommand,
        session: TabSession,
        attachments: [AgentFileAttachment],
        taggedFiles: [AgentTaggedFileAttachment],
        activeWorkflow: AgentWorkflowDefinition?,
        deferComputerUseRuntimeCheckUntilArming: Bool = false
    ) -> UserTurnSubmissionResult? {
        let argumentsText = invocation.argumentsText
        if activeWorkflow != nil,
           invocation.command.behavior == .userTurnWrapper
        {
            return .blocked(message: "/\(invocation.command.rawValue) is a Codex native workflow that starts its own provider turn. Clear the selected prompt workflow before using it.")
        }
        if !attachments.isEmpty || !taggedFiles.isEmpty {
            let suffix = invocation.command == .computerUse ? " yet" : ""
            return .blocked(message: "The /\(invocation.command.rawValue) command cannot be used with attachments or tagged files\(suffix).")
        }
        switch invocation.command {
        case .compact:
            if !argumentsText.isEmpty {
                return .blocked(message: "/compact does not take arguments.")
            }
        case .goal:
            if case let .setObjective(objective) = CodexAgentModeCoordinator.goalSlashAction(from: argumentsText) {
                if let message = CodexAgentModeCoordinator.goalObjectiveValidationMessage(objective) {
                    return .blocked(message: message)
                }
                if let activeWorkflow {
                    let includeBuiltInCleanupGuidance = GlobalSettingsStore.shared.showBuiltInWorkflowCleanupGuidance()
                    switch CodexAgentModeCoordinator.composeGoalObjective(
                        rawObjective: objective,
                        selectedWorkflow: activeWorkflow,
                        includeBuiltInSessionCleanupGuidance: includeBuiltInCleanupGuidance
                    ) {
                    case .success:
                        break
                    case let .failure(message):
                        return .blocked(message: message)
                    }
                }
            }
        case .computerUse:
            break
        }
        let shouldCheckAvailability = invocation.command == .computerUse
            || session.activeAgentSessionID == nil
            || session.hasLoadedPersistedState
        if shouldCheckAvailability,
           let availabilityMessage = codexCoordinator.nativeSlashCommandAvailabilityMessage(
               invocation.command,
               argumentsText: argumentsText,
               session: session,
               deferComputerUseRuntimeCheckUntilArming: deferComputerUseRuntimeCheckUntilArming
           )
        {
            return .blocked(message: availabilityMessage)
        }
        return nil
    }

    private func validateSlashSkillUsage(
        in text: String,
        activeWorkflow: AgentWorkflowDefinition?,
        agentKind: AgentProviderKind
    ) -> UserTurnSubmissionResult? {
        let invocations = providerInputRuntime.resolvedSlashSkillInvocations(in: text, agentKind: agentKind)
        guard !invocations.isEmpty else {
            return nil
        }
        if invocations.count > 1 {
            return .blocked(message: "Only one /skill can be used per message.")
        }
        if activeWorkflow != nil {
            return .blocked(message: "Use either a selected workflow or a /skill, not both.")
        }
        return nil
    }

    private func shouldSignalMCPInstructionDeliveredAfterOptimisticSubmit(for session: TabSession) -> Bool {
        guard session.mcpControlContext != nil,
              session.runState == .running,
              !session.isMCPInstructionDispatchInProgress
        else {
            return false
        }
        return mcpActiveInstructionDeliverySignalTiming(for: session) == .afterOptimisticSubmit
    }

    private func mcpActiveInstructionDeliverySignalTiming(
        for session: TabSession
    ) -> MCPActiveInstructionDeliverySignalTiming {
        switch activeProviderSteeringRoute(for: session) {
        case .claudeNativeInterrupt, .acpPrompt:
            .afterProviderSend
        case nil:
            session.selectedAgent == .codexExec
                ? .afterProviderSend
                : .afterOptimisticSubmit
        }
    }

    #if DEBUG
        static func test_mcpActiveInstructionDeliverySignalTiming(
            selectedAgent: AgentProviderKind,
            hasNativeSteeringRoute: Bool
        ) -> MCPActiveInstructionDeliverySignalTiming {
            if hasNativeSteeringRoute {
                return .afterProviderSend
            }
            return selectedAgent == .codexExec
                ? .afterProviderSend
                : .afterOptimisticSubmit
        }
    #endif

    static let attachmentPathNoteHeader = AgentSessionProviderInputRuntime.attachmentPathNoteHeader

    @MainActor
    private func autoSelectTaggedFilesForTurn(
        tabID: UUID,
        text: String,
        taggedFileAttachments: [AgentTaggedFileAttachment]
    ) {
        guard Self.shouldAttemptTaggedFileAutoSelection(
            text: text,
            taggedFileAttachments: taggedFileAttachments
        ) else {
            return
        }

        Task { @MainActor [weak self] in
            await self?.promoteSelectionPathsToFullContext(
                tabID: tabID,
                rawPaths: Self.taggedSelectionRawPaths(text: text, taggedFileAttachments: taggedFileAttachments)
            )
        }
    }

    private static func taggedSelectionRawPaths(
        text: String,
        taggedFileAttachments: [AgentTaggedFileAttachment]
    ) -> [String] {
        var rawPaths: [String] = []
        rawPaths.reserveCapacity(AgentSessionProviderInputRuntime.extractTaggedPaths(from: text).count + taggedFileAttachments.count)
        rawPaths.append(contentsOf: AgentSessionProviderInputRuntime.extractTaggedPaths(from: text))
        rawPaths.append(contentsOf: taggedFileAttachments.map(\.relativePath))
        return rawPaths
    }

    @MainActor
    func promoteSelectionPathsToFullContext(
        tabID: UUID,
        rawPaths: [String]
    ) async {
        guard !rawPaths.isEmpty,
              let promptManager,
              let workspaceManager
        else {
            return
        }

        let store = promptManager.workspaceFileContextStore
        let lookupContext = await agentWorkspaceLookupContext(tabID: tabID, session: session(for: tabID, createIfNeeded: false))
        let resolvedPaths = await resolvedWorkspaceTaggedSelectionPaths(
            rawPaths: rawPaths,
            store: store,
            lookupContext: lookupContext
        )
        guard !resolvedPaths.isEmpty else { return }

        if promptManager.activeComposeTabID == tabID {
            workspaceManager.publishActiveComposeTabSnapshot(commitToMemory: true)
        }
        guard var tab = workspaceManager.composeTab(with: tabID) else { return }
        let updatedSelection = Self.selectionByPromotingPathsToFullSelection(
            tab.selection,
            paths: resolvedPaths,
            lookupContext: lookupContext
        )
        guard updatedSelection != tab.selection else { return }
        tab.selection = updatedSelection
        workspaceManager.updateComposeTabStoredOnly(tab)
    }

    static func shouldAttemptTaggedFileAutoSelection(
        text: String,
        taggedFileAttachments: [AgentTaggedFileAttachment]
    ) -> Bool {
        !taggedFileAttachments.isEmpty || !AgentSessionProviderInputRuntime.extractTaggedPaths(from: text).isEmpty
    }

    private func resolvedWorkspaceTaggedSelectionPaths(
        rawPaths: [String],
        store: WorkspaceFileContextStore,
        lookupContext: WorkspaceLookupContext
    ) async -> [String] {
        var normalizedPaths: [String] = []
        normalizedPaths.reserveCapacity(rawPaths.count)
        var seenInputs = Set<String>()
        for rawPath in rawPaths {
            let normalizedPath = AgentSessionProviderInputRuntime.unescapeTaggedPath(rawPath)
            guard !normalizedPath.isEmpty, seenInputs.insert(normalizedPath).inserted else { continue }
            normalizedPaths.append(normalizedPath)
        }
        guard !normalizedPaths.isEmpty else { return [] }

        let translatedPaths = normalizedPaths.map { lookupContext.translateInputPath($0) }
        let requests = translatedPaths.map {
            WorkspacePathLookupRequest(userPath: $0, profile: .mcpRead, rootScope: lookupContext.rootScope)
        }
        let lookupResults = await store.lookupPaths(requests)
        var resolvedPaths: [String] = []
        resolvedPaths.reserveCapacity(normalizedPaths.count)
        var seenResolved = Set<String>()
        for translatedPath in translatedPaths {
            guard let file = lookupResults[translatedPath]?.file else { continue }
            let physicalPath = file.standardizedFullPath
            guard seenResolved.insert(physicalPath).inserted else { continue }
            resolvedPaths.append(lookupContext.displayPath(forPhysicalPath: physicalPath, display: .full))
        }
        return resolvedPaths
    }

    nonisolated static func selectionByPromotingPathsToFullSelection(
        _ selection: StoredSelection,
        paths: [String],
        lookupContext: WorkspaceLookupContext = .visibleWorkspace
    ) -> StoredSelection {
        let logicalSelection = lookupContext.logicalizeSelection(selection)
        let promotedPaths = StoredSelectionPathNormalization.standardizedPaths(paths)
        guard !promotedPaths.isEmpty else { return logicalSelection == selection ? selection : logicalSelection }

        let existingPaths = StoredSelectionPathNormalization.standardizedPaths(logicalSelection.selectedPaths)
        let existingSlices = StoredSelectionPathNormalization.standardizedSlices(logicalSelection.slices)
        let promotedKeys = Set(promotedPaths.map { physicalizedSelectionKey($0, lookupContext: lookupContext) })

        var mergedPaths = existingPaths
        var seen = Set(existingPaths.map { physicalizedSelectionKey($0, lookupContext: lookupContext) })
        for path in promotedPaths where seen.insert(physicalizedSelectionKey(path, lookupContext: lookupContext)).inserted {
            mergedPaths.append(path)
        }

        let filteredSlices = existingSlices.filter {
            !promotedKeys.contains(physicalizedSelectionKey($0.key, lookupContext: lookupContext))
        }

        let normalizedSelection = StoredSelection(
            selectedPaths: existingPaths,
            manualCodemapPaths: logicalSelection.manualCodemapPaths,
            slices: existingSlices,
            codemapAutoEnabled: selection.codemapAutoEnabled
        )
        let updatedSelection = StoredSelection(
            selectedPaths: mergedPaths,
            manualCodemapPaths: logicalSelection.manualCodemapPaths.filter {
                !promotedKeys.contains(physicalizedSelectionKey($0, lookupContext: lookupContext))
            },
            slices: filteredSlices,
            codemapAutoEnabled: selection.codemapAutoEnabled
        )
        return updatedSelection == normalizedSelection && logicalSelection == selection ? selection : updatedSelection
    }

    private nonisolated static func physicalizedSelectionKey(
        _ path: String,
        lookupContext: WorkspaceLookupContext
    ) -> String {
        let translated = lookupContext.translateInputPath(path)
        let expanded = (translated as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return StandardizedPath.absolute(expanded)
        }
        return StandardizedPath.relative(expanded)
    }

    /// - Parameter ignoresPendingHandoff: when `true`, a staged handoff payload is neither prepended
    ///   nor marked staged. Used only by direct starts that must not spend the target's next local
    ///   send; every ordinary caller keeps the default.
    @MainActor
    func augmentUserMessageForProviderSend(
        _ text: String,
        attachments: [AgentFileAttachment] = [],
        taggedFileAttachments: [AgentTaggedFileAttachment] = [],
        agent: AgentProviderKind? = nil,
        session: TabSession? = nil,
        ignoresPendingHandoff: Bool = false,
        skipsSlashExpansion: Bool = false,
        onTaggedFileFailures: ([AgentSessionProviderInputRuntime.ExplicitFileFailure]) -> Void = { _ in },
        shouldPublishCatalog: @MainActor () -> Bool = { true }
    ) async -> String {
        var taggedFileFailures: [AgentSessionProviderInputRuntime.ExplicitFileFailure] = []
        let effectiveAgent = agent ?? session?.selectedAgent ?? activeSession?.selectedAgent ?? selectedAgent
        let providerText = await providerInputRuntime.augmentUserMessage(
            text,
            attachments: attachments,
            taggedFileAttachments: taggedFileAttachments,
            agent: effectiveAgent,
            workspacePaths: currentWorkspacePaths(),
            workspace: { self.providerWorkspaceSource(tabID: session?.tabID ?? self.currentTabID, session: session) },
            session: session,
            handoff: handoffRuntime,
            ignoresPendingHandoff: ignoresPendingHandoff,
            skipsSlashExpansion: skipsSlashExpansion,
            isCurrent: shouldPublishCatalog,
            onTaggedFileFailures: { taggedFileFailures = $0 }
        )
        guard shouldPublishCatalog() else { return providerText }
        if shouldPublishCatalog(), !Task.isCancelled { onTaggedFileFailures(taggedFileFailures) }
        return providerText
    }

    var providerInputRuntime: AgentSessionProviderInputRuntime {
        if runtimeHost.workspaceActivation != nil {
            guard let input = runtimeSessionStore.installedProviderInput else {
                preconditionFailure("Compose canonical provider input before attaching presentation.")
            }
            return input
        }
        return runtimeSessionStore.providerInput(skillCatalog: skillCatalog, perfRecorder: perfRecorder)
    }

    var handoffRuntime: AgentSessionHandoffRuntime {
        _ = persistenceRuntime
        return runtimeSessionStore.handoff
    }

    /// The host supplies workspace context; exact-incarnation staging and consumption belong
    /// to the runtime. Capture before the context read, not after its suspension.
    private func prepareResumeRecoveryHandoff(for session: TabSession, command: AgentSessionRuntimeStore.Command? = nil) async -> AgentSessionHandoffRuntime.RecoveryResult {
        await linkExecutionRuntime.prepareResumeRecoveryHandoff(
            for: session,
            sourceTitle: normalizedSessionTitle(workspaceManager?.composeTabName(with: session.tabID)),
            environment: managedInputEnvironment(), command: command
        )
    }

    @MainActor
    func stageClaudeResumeRecoveryHandoffIfNeeded(for session: TabSession) async -> Bool {
        await prepareResumeRecoveryHandoff(for: session).permitsFreshSession
    }

    // MARK: - Agent Run Lifecycle

    /// Start an agent run for the given tab.
    @discardableResult
    func startAgentRun(
        tabID: UUID,
        initialMessage: String,
        attachments: [AgentFileAttachment] = [],
        taggedFileAttachments: [AgentTaggedFileAttachment] = [],
        codexFallbackContext: TabSession.CodexFallbackSubmissionContext? = nil,
        appliedWorkflow: AgentWorkflowDefinition? = nil,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        directStartOptions: AgentDirectRunStartOptions = .default,
        startOutcome: AgentRunStartOutcomeRecorder? = nil,
        providerSwitchPreparation: ProviderSwitchSendPreparation? = nil
    ) async -> CodexAgentModeCoordinator.NativeSendOutcome? {
        let host = runtimeHost
        guard !isAwaitingWorkspaceAdoption else {
            startOutcome?.recordStartFailure(message: Self.staleComposerSubmitTargetMessage)
            return .preDispatchRejected(message: Self.staleComposerSubmitTargetMessage)
        }
        if let activation = host.workspaceActivation {
            guard let session = host.scope.sessions[tabID],
                  let command = try? host.scope.admit(session: session, expectedWorkspaceID: activation.key.owner.workspaceID)
            else {
                startOutcome?.recordStartFailure(message: Self.staleComposerSubmitTargetMessage)
                return .preDispatchRejected(message: Self.staleComposerSubmitTargetMessage)
            }
            return await host.startCanonicalRequest(
                command: command, message: initialMessage, attachments: attachments, taggedFileAttachments: taggedFileAttachments,
                codexFallbackContext: codexFallbackContext, autoEffortSelection: autoEffortSelection,
                options: directStartOptions, outcome: startOutcome, providerSwitchPreparation: providerSwitchPreparation
            )
        }
        let session: TabSession
        if directStartOptions.periodicWakeID != nil {
            guard let existing = sessions[tabID] else { return nil }
            session = existing
        } else {
            session = self.session(for: tabID)
        }
        return await runtimeSessionStore.startup.start(
            session: session, initialMessage: initialMessage, attachments: attachments,
            taggedFileAttachments: taggedFileAttachments, codexFallbackContext: codexFallbackContext,
            appliedWorkflow: appliedWorkflow, autoEffortSelection: autoEffortSelection,
            directStartOptions: directStartOptions, startOutcome: startOutcome,
            providerSwitchPreparation: providerSwitchPreparation,
            claudeCoordinator: claudeCoordinator, links: linkExecutionRuntime, environment: makeRunStartEnvironment()
        )
    }

    /// A runtime start supplies the exact bound session. Sidebar selection is not lookup authority.
    /// The environment's workspace fence still protects this mutable host content store.
    private func runtimeInputWorkspacePaths() -> [String] {
        guard workspaceManager?.activeWorkspaceID != nil else { return [] }
        return currentWorkspacePaths()
    }

    private func runtimeInputWorkspaceSource(session: TabSession) -> AgentSessionProviderInputRuntime.WorkspaceSource? {
        guard workspaceManager?.activeWorkspaceID != nil,
              let store = promptManager?.workspaceFileContextStore else { return nil }
        let lookupSource: AgentWorkspaceLookupContextSource? = session.worktreeBindingTransitionInProgress ? nil : .init(
            activeAgentSessionID: session.activeAgentSessionID, worktreeBindings: session.worktreeBindings
        )
        return .init(store: store, lookupSource: lookupSource)
    }

    private func makeRunStartEnvironment() -> AgentSessionRunStartRuntime.Environment {
        _ = persistenceRuntime
        var environment = AgentSessionRunStartRuntime.Environment(
            currentWorkspaceID: { self.workspaceManager?.activeWorkspaceID },
            prepareSession: { await self.prepareSessionForRunStart(tabID: $0.tabID, session: $0) },
            availabilityFailure: { agent in
                AgentModelCatalog.isAgentAvailable(agent, availability: self.agentAvailabilityContext)
                    ? nil : self.unavailableAgentMessage(for: agent)
            },
            bindSession: { session in
                var creation: AgentSessionCreationHandle?
                guard let id = self.ensureSessionBoundToTab(session, onCreated: { creation = $0 }) else { return nil }
                return .init(sessionID: id, creation: creation)
            },
            providerSwitchRefusal: { AgentSessionLinkExecutionRuntime.providerSwitchStartRefusal($0).message },
            input: providerInputRuntime,
            workspacePaths: { self.runtimeInputWorkspacePaths() },
            inputWorkspace: { self.runtimeInputWorkspaceSource(session: $0) },
            initialThreadInput: { session in
                self.captureInitialThreadInput(tabID: session.tabID, workspace: self.runtimeInputWorkspaceSource(session: session))
            },
            composition: { self.runComposition },
            workspaceCaptureOrder: .afterSkillExpansion
        )
        #if DEBUG
            environment.test_startOverride = { session, user, initial in
                guard let hook = self.test_providerSwitchStart else { return false }
                await hook(session, user, initial)
                return true
            }
        #endif
        return environment
    }

    #if DEBUG
        func test_handleStreamResult(
            _ result: AIStreamResult,
            session: TabSession,
            runID: UUID,
            runAttemptID: UUID
        ) async {
            await handleStreamResult(result, session: session, runID: runID, runAttemptID: runAttemptID)
        }

        static func test_claudeReasoningStatusPreview(from rawBuffer: String) -> String? {
            AgentSessionStreamRuntime.claudeReasoningStatusPreview(from: rawBuffer)
        }
    #endif

    private func handleStreamResult(_ result: AIStreamResult, session: TabSession, runID: UUID, runAttemptID: UUID) async {
        if result.type == "tool_call" || result.type == "tool_result" { _ = runService }
        await streamRuntime.handleStreamResult(result, session: session, runID: runID, runAttemptID: runAttemptID)
    }

    // MARK: - Tool Event Filtering

    static func isRepoPromptTool(_ name: String) -> Bool {
        MCPIntegrationHelper.isRepoPromptToolName(name)
    }

    static func isExplicitRepoPromptTool(_ name: String) -> Bool {
        MCPIntegrationHelper.isRepoPromptToolNameWithServerPrefix(name)
    }

    func makeRunCancelTarget(
        tabID: UUID,
        session: TabSession,
        expectedPendingUserInputReceipt: CodexServerRequestReceipt? = nil
    ) -> AgentRunCancelTarget {
        AgentRunCancelTarget(
            tabID: tabID,
            expectedRunID: session.runID,
            expectedActiveAgentSessionID: session.activeAgentSessionID,
            expectedRunAttemptID: session.activeRunAttemptID,
            expectedPendingUserInputReceipt: expectedPendingUserInputReceipt,
            expectedPendingComposerAttemptID: session.composerStartCancellation?.canWithdraw(on: session) == true
                ? session.composerStartCancellation?.attemptID : nil,
            expectedPendingComposerSession: session.composerStartCancellation?.canWithdraw(on: session) == true
                ? ObjectIdentifier(session) : nil
        )
    }

    /// Cancel the agent run for a tab.
    ///
    /// Terminal publication and synchronous provider detachment are the default return point.
    /// Callers that destroy provider-owned infrastructure can explicitly await terminal teardown.
    func cancelAgentRun(
        tabID: UUID,
        completion: AgentModeRunService.CancellationCompletion = .terminalPublished,
        origin: AgentModeRunService.CancellationOrigin = .explicitStop
    ) async {
        guard let session = sessions[tabID] else { return }
        if origin == .explicitStop, let start = session.composerStartCancellation, start.canWithdraw(on: session) {
            prepareAgentRunCancellation(session: session, intent: .userStop, origin: origin)
            runService.withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
            if completion == .terminalTeardownCompleted { _ = await start.awaitFinalization() }
            _ = await runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).awaitOracleBackgroundDrain(for: session)
            return
        }
        if let operation = repromptOperations[tabID] {
            operation.invalidate(reason: "The run was stopped.")
            if !session.runState.isActive {
                if origin == .explicitStop { _ = await runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).awaitOracleBackgroundDrain(for: session) }
                return
            }
        }
        retireTimedOutManagedStopIfEligible(session)
        await runService.cancelRun(tabID: tabID, session: session, completion: completion, origin: origin)
    }

    /// Releases a managed-Stop gate whose cleanup never started, or whose started teardown
    /// outlived its deadline after the run already settled. Never retires an executing
    /// cleanup inside its deadline. Shared by every local Stop surface and local submission,
    /// because a settled run no longer shows a Stop control.
    @discardableResult
    func retireTimedOutManagedStopIfEligible(_ session: TabSession) -> Bool {
        guard !session.runState.isActive,
              session.stopState.forceRetireUnclaimedStop(
                  binding: session.persistentSessionBindingIdentity,
                  runIsTerminal: session.runState.isTerminalForCommit
              )
        else { return false }
        session.noteMonitorObservationInputsChanged()
        requestUIRefresh(tabID: session.tabID, urgent: true)
        return true
    }

    /// Cancel a render-time run target, refusing if the live tab no longer matches that target.
    /// - Returns: `true` when cancellation was routed to the guarded target; `false` when refused.
    @discardableResult
    func cancelAgentRun(
        target: AgentRunCancelTarget,
        completion: AgentModeRunService.CancellationCompletion = .terminalPublished
    ) async -> Bool {
        guard let session = sessions[target.tabID] else {
            logRejectedCancelTarget(target, session: nil, reason: "missing_session")
            resyncAfterRejectedCancelTarget(target)
            return false
        }
        if let attemptID = target.expectedPendingComposerAttemptID {
            guard ObjectIdentifier(session) == target.expectedPendingComposerSession,
                  target.expectedActiveAgentSessionID == session.activeAgentSessionID,
                  let start = session.composerStartCancellation, start.attemptID == attemptID,
                  start.canWithdraw(on: session)
            else {
                resyncAfterRejectedCancelTarget(target)
                return false
            }
            await cancelAgentRun(tabID: target.tabID, completion: completion, origin: .explicitStop)
            return true
        }
        retireTimedOutManagedStopIfEligible(session)
        if !session.runState.isActive,
           target.expectedActiveAgentSessionID == session.activeAgentSessionID,
           let revision = session.lastTerminalCommitRevision,
           revision.expectedRunID == target.expectedRunID,
           revision.ownership.attemptID == target.expectedRunAttemptID,
           let owner = session.oracleBackgroundOwner,
           OracleBackgroundInvocationRegistry.shared.hasLiveOwner(owner)
        {
            prepareAgentRunCancellation(session: session, intent: .userStop, origin: .explicitStop)
            _ = await runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).awaitOracleBackgroundDrain(for: session)
            return true
        }
        if let rejectionReason = cancelTargetRejectionReason(target, session: session) {
            logRejectedCancelTarget(target, session: session, reason: rejectionReason)
            resyncAfterRejectedCancelTarget(target)
            return false
        }
        await runService.cancelRun(
            tabID: target.tabID, session: session, completion: completion, origin: .explicitStop
        )
        return true
    }

    private func cancelTargetRejectionReason(_ target: AgentRunCancelTarget, session: TabSession) -> String? {
        guard session.runState.isActive else { return "inactive_run" }
        guard let expectedRunID = target.expectedRunID else { return "missing_expected_run_id" }
        if session.runID != expectedRunID {
            return "run_id_mismatch"
        }
        if session.activeAgentSessionID != target.expectedActiveAgentSessionID {
            return "agent_session_id_mismatch"
        }
        if session.activeRunAttemptID != target.expectedRunAttemptID {
            return "run_attempt_id_mismatch"
        }
        if let expectedPendingUserInputReceipt = target.expectedPendingUserInputReceipt,
           session.pendingUserInputRequest?.receipt != expectedPendingUserInputReceipt
        {
            return "pending_user_input_request_mismatch"
        }
        return nil
    }

    private func logRejectedCancelTarget(_ target: AgentRunCancelTarget, session: TabSession?, reason: String) {
        Self.steeringDebugLog(
            "[AgentCancelTarget] rejected reason=\(reason) targetTab=\(target.tabID) expectedRun=\(target.expectedRunID?.uuidString ?? "nil") liveRun=\(session?.runID?.uuidString ?? "nil")"
        )
        #if DEBUG
            perfRecorder.event(
                "agent.cancelTarget.rejected",
                tabID: target.tabID,
                fields: [
                    "reason": reason,
                    "expectedRunID": perfRecorder.shortID(target.expectedRunID),
                    "liveRunID": perfRecorder.shortID(session?.runID),
                    "expectedAgentSessionID": perfRecorder.shortID(target.expectedActiveAgentSessionID),
                    "liveAgentSessionID": perfRecorder.shortID(session?.activeAgentSessionID),
                    "expectedRunAttemptID": perfRecorder.shortID(target.expectedRunAttemptID),
                    "liveRunAttemptID": perfRecorder.shortID(session?.activeRunAttemptID),
                    "expectedPendingInputRequestID": target.expectedPendingUserInputReceipt?.requestID.displayValue ?? "nil",
                    "livePendingInputRequestID": session?.pendingUserInputRequest?.receipt.requestID.displayValue ?? "nil",
                    "liveRunState": session?.runState.rawValue ?? "missing"
                ]
            )
        #endif
    }

    private func resyncAfterRejectedCancelTarget(_ target: AgentRunCancelTarget) {
        if let currentTabID, currentTabID == target.tabID {
            syncActiveUIState(tabID: currentTabID, invalidation: [.composer, .runInteraction])
        }
        requestUIRefresh(tabID: target.tabID, urgent: true)
        if let currentTabID, currentTabID != target.tabID {
            requestUIRefresh(tabID: currentTabID, urgent: true)
        }
    }

    func claimComposerSubmitAttempt(_ attempt: AgentComposerSubmitAttempt) -> AgentComposerSubmitClaimResult {
        claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: true)
    }

    /// Internal rather than private because a cross-session send must claim a target tab that is
    /// almost never the focused tab in its window. Passing `requireActiveTabOwnership: false` is the
    /// only supported way to do that; nothing else about the admission machinery is relaxed.
    func claimComposerSubmitAttempt(
        _ attempt: AgentComposerSubmitAttempt,
        requireActiveTabOwnership: Bool,
        awaitsExecutor: Bool = false,
        adoptsLocalReprompt: Bool = false,
        allowsPendingStartWithdrawal: Bool = true
    ) -> AgentComposerSubmitClaimResult {
        let target = attempt.target
        if requireActiveTabOwnership, let operation = repromptOperations[target.tabID],
           operation.phase != .completed
        {
            return .rejected(.activeAttemptExists(activeAttemptID: operation.id))
        }
        if requireActiveTabOwnership, currentTabID != target.tabID {
            let rejection = AgentComposerSubmitClaimRejection.targetRejected(reason: "inactive_composer_tab")
            logRejectedSubmitTarget(
                target,
                session: sessions[target.tabID],
                reason: rejection.diagnosticReason,
                attempt: attempt
            )
            resyncAfterRejectedSubmitTarget(target)
            return .rejected(rejection)
        }
        let source = sessions[target.tabID]
        let foregroundDraftCarrier: ComposeTabState? = if source?.isUnsentForegroundComposer == true,
                                                          target.route == .createAgentSessionFromSourceTab,
                                                          let workspaceID = runtimeHost.workspaceActivation?.key.owner.workspaceID,
                                                          workspaceManager?.activeWorkspaceID == workspaceID
        {
            workspaceManager?.composeTab(with: target.tabID)
        } else {
            nil
        }
        let result = composerSubmitRuntime.claim(
            attempt,
            presentationRejection: submitTargetRejectionReason(target, session: source),
            foregroundDraftCarrier: foregroundDraftCarrier,
            publishesPresentation: false,
            awaitsExecutor: awaitsExecutor,
            allowsPendingStartWithdrawal: allowsPendingStartWithdrawal
        )
        switch result {
        case let .claimed(claim):
            if requireActiveTabOwnership || adoptsLocalReprompt { adoptRepromptPreparation(into: claim) }
            // Transfer local preparation before publishing the rotated submission token. An
            // earlier UI refresh would invalidate and discard that still-unadopted preparation.
            runtimeSessionStore.presentation.composerClaimChanged(claim.sourceSession)
            logComposerSubmitClaimAccepted(claim)
        case let .rejected(rejection):
            logRejectedSubmitTarget(target, session: sessions[target.tabID], reason: rejection.diagnosticReason, attempt: attempt)
            resyncAfterRejectedSubmitTarget(target)
        }
        return result
    }

    @discardableResult
    func releaseComposerSubmitClaim(_ claim: AgentComposerSubmitClaim) -> Bool {
        let released = claim.scope.submissions.release(claim)
        logComposerSubmitClaimRelease(claim, accepted: released)
        return released
    }

    private func clearComposerDraftIfUnchanged(for claim: AgentComposerSubmitClaim) {
        if claim.scope.executableHost?.workspaceActivation != nil {
            claim.scope.submissions.clearSubmittedDraft(claim)
            return
        }
        let attempt = claim.attempt
        let session = claim.sourceSession
        guard ObjectIdentifier(session) == attempt.sourceTabSessionIdentity,
              session.draftMutationGeneration == claim.draftMutationGeneration,
              session.draftText == attempt.rawDraftSnapshot
        else { return }
        claim.cancellation.oweDraftRestoration(attempt.rawDraftSnapshot)
        storeDraftText(for: attempt.sourceTabID, "")
    }

    private func submitTargetRejectionReason(
        _ target: AgentComposerSubmitTarget,
        session: TabSession?,
        validateSubmissionToken: Bool = true
    ) -> String? {
        if hasDetachedClosingPresentation { return "presentation_closed" }
        let liveHasLinkedSession = hasLinkedAgentSession(for: target.tabID)
        let liveSourceAgentSessionID = composerSourceAgentSessionID(tabID: target.tabID, session: session)
        let liveRunState = session?.runState ?? .idle
        let liveRunID = session?.runID
        let liveRunAttemptID = session?.activeRunAttemptID
        let liveInitialStartLocation = initialStartLocationProps(tabID: target.tabID)?.selection

        if let session,
           ObjectIdentifier(session) != target.expectedSourceTabSessionIdentity
        {
            return "source_session_identity_mismatch"
        }
        if session?.restorationAdmissionFailureMessage != nil {
            return "restoration_unavailable"
        }
        if validateSubmissionToken, session?.composerSubmissionToken != target.expectedSubmissionToken {
            return "submission_token_mismatch"
        }
        if workspaceSwitchInFlight, (target.expectedInitialStartLocation ?? .local) == .local {
            return "workspace_switch_in_flight"
        }

        switch target.route {
        case .existingAgentSession:
            guard liveHasLinkedSession else { return "linked_state_mismatch" }
            guard let expectedSourceAgentSessionID = target.expectedSourceAgentSessionID else {
                return "missing_expected_agent_session_id"
            }
            guard liveSourceAgentSessionID == expectedSourceAgentSessionID else {
                return "agent_session_id_mismatch"
            }
            guard liveInitialStartLocation == target.expectedInitialStartLocation else {
                return "initial_start_location_mismatch"
            }
            return nil
        case .createAgentSessionFromSourceTab:
            guard !liveHasLinkedSession else { return "linked_state_mismatch" }
            guard liveSourceAgentSessionID == target.expectedSourceAgentSessionID else {
                return "agent_session_id_mismatch"
            }
            guard liveRunState == target.expectedRunState else {
                return "run_state_mismatch"
            }
            if liveRunState.isActive, target.expectedRunID == nil {
                return "missing_expected_run_id"
            }
            guard liveRunID == target.expectedRunID else {
                return "run_id_mismatch"
            }
            guard liveRunAttemptID == target.expectedRunAttemptID else {
                return "run_attempt_id_mismatch"
            }
            guard liveInitialStartLocation == target.expectedInitialStartLocation else {
                return "initial_start_location_mismatch"
            }
            if liveSourceAgentSessionID != nil || liveRunState.isActive || liveRunID != nil || liveRunAttemptID != nil {
                return "unlinked_source_has_run_identity"
            }
            return nil
        }
    }

    private func logRejectedSubmitTarget(
        _ target: AgentComposerSubmitTarget,
        session: TabSession?,
        reason: String,
        attempt: AgentComposerSubmitAttempt? = nil,
        activeAttempt: AgentComposerSubmitAttempt? = nil
    ) {
        let liveSourceAgentSessionID = composerSourceAgentSessionID(tabID: target.tabID, session: session)
        let reportedAttempt = attempt ?? session?.activeComposerSubmitAttempt
        let reportedActiveAttempt = activeAttempt ?? session?.activeComposerSubmitAttempt
        Self.steeringDebugLog(
            "[AgentSubmitTarget] rejected reason=\(reason) attempt=\(reportedAttempt?.id.uuidString ?? "nil") activeClaim=\(reportedActiveAttempt?.id.uuidString ?? "nil") route=\(target.route.rawValue) targetTab=\(target.tabID) expectedRun=\(target.expectedRunID?.uuidString ?? "nil") liveRun=\(session?.runID?.uuidString ?? "nil")"
        )
        #if DEBUG
            perfRecorder.event(
                "agent.submitTarget.rejected",
                tabID: target.tabID,
                fields: [
                    "reason": reason,
                    "attemptID": perfRecorder.shortID(reportedAttempt?.id),
                    "activeClaimID": perfRecorder.shortID(reportedActiveAttempt?.id),
                    "route": target.route.rawValue,
                    "targetTabID": perfRecorder.shortID(target.tabID),
                    "currentTabID": perfRecorder.shortID(currentTabID),
                    "expectedSourceTabSessionIdentity": String(describing: target.expectedSourceTabSessionIdentity),
                    "liveSourceTabSessionIdentity": session.map { String(describing: ObjectIdentifier($0)) } ?? "nil",
                    "expectedSourceAgentSessionID": perfRecorder.shortID(target.expectedSourceAgentSessionID),
                    "liveSourceAgentSessionID": perfRecorder.shortID(liveSourceAgentSessionID),
                    "expectedPersistentBindingSessionID": perfRecorder.shortID(target.expectedPersistentBindingIdentity?.sessionID),
                    "livePersistentBindingSessionID": perfRecorder.shortID(session?.persistentSessionBindingIdentity?.sessionID),
                    "expectedPersistentBindingGeneration": perfRecorder.shortID(target.expectedPersistentBindingIdentity?.generation),
                    "livePersistentBindingGeneration": perfRecorder.shortID(session?.persistentSessionBindingIdentity?.generation),
                    "expectedBindingTransitionGeneration": String(target.expectedBindingTransitionGeneration),
                    "liveBindingTransitionGeneration": session.map { String($0.bindingTransitionGeneration) } ?? "nil",
                    "liveBindingTransitionInProgress": String(session?.bindingTransitionInProgress ?? false),
                    "expectedRunState": target.expectedRunState.rawValue,
                    "liveRunState": session?.runState.rawValue ?? "idle",
                    "expectedRunID": perfRecorder.shortID(target.expectedRunID),
                    "liveRunID": perfRecorder.shortID(session?.runID),
                    "expectedRunAttemptID": perfRecorder.shortID(target.expectedRunAttemptID),
                    "liveRunAttemptID": perfRecorder.shortID(session?.activeRunAttemptID),
                    "expectedSubmissionToken": perfRecorder.shortID(target.expectedSubmissionToken),
                    "liveSubmissionToken": perfRecorder.shortID(session?.composerSubmissionToken)
                ]
            )
        #endif
    }

    private func logComposerSubmitClaimAccepted(_ claim: AgentComposerSubmitClaim) {
        let attempt = claim.attempt
        Self.steeringDebugLog(
            "[AgentSubmitClaim] accepted attempt=\(attempt.id) targetTab=\(attempt.sourceTabID) token=\(attempt.capturedSubmissionToken)"
        )
        #if DEBUG
            perfRecorder.event(
                "agent.submitClaim.accepted",
                tabID: attempt.sourceTabID,
                fields: [
                    "attemptID": perfRecorder.shortID(attempt.id),
                    "sourceTabSessionIdentity": String(describing: attempt.sourceTabSessionIdentity),
                    "capturedSubmissionToken": perfRecorder.shortID(attempt.capturedSubmissionToken),
                    "liveSubmissionToken": perfRecorder.shortID(claim.sourceSession.composerSubmissionToken),
                    "inputRevision": String(attempt.inputRevision),
                    "persistentBindingSessionID": perfRecorder.shortID(claim.sourceSession.persistentSessionBindingIdentity?.sessionID),
                    "persistentBindingGeneration": perfRecorder.shortID(claim.sourceSession.persistentSessionBindingIdentity?.generation),
                    "bindingTransitionGeneration": String(claim.sourceSession.bindingTransitionGeneration),
                    "composerTargetPublishedNil": String(currentTabID != attempt.sourceTabID || ui.composer.props.submitTarget == nil)
                ]
            )
        #endif
    }

    private func logComposerSubmitClaimRelease(_ claim: AgentComposerSubmitClaim, accepted: Bool) {
        let attempt = claim.attempt
        Self.steeringDebugLog(
            "[AgentSubmitClaim] release accepted=\(accepted) attempt=\(attempt.id) targetTab=\(attempt.sourceTabID) activeClaim=\(claim.sourceSession.activeComposerSubmitAttempt?.id.uuidString ?? "nil")"
        )
        #if DEBUG
            perfRecorder.event(
                accepted ? "agent.submitClaim.released" : "agent.submitClaim.releaseSkipped",
                tabID: attempt.sourceTabID,
                fields: [
                    "attemptID": perfRecorder.shortID(attempt.id),
                    "activeClaimID": perfRecorder.shortID(claim.sourceSession.activeComposerSubmitAttempt?.id),
                    "sourceTabSessionIdentity": String(describing: attempt.sourceTabSessionIdentity),
                    "liveSourceTabSessionIdentity": String(describing: ObjectIdentifier(claim.sourceSession)),
                    "currentTabID": perfRecorder.shortID(currentTabID)
                ]
            )
        #endif
    }

    private func resyncAfterRejectedSubmitTarget(_ target: AgentComposerSubmitTarget) {
        if let currentTabID {
            syncActiveUIState(tabID: currentTabID, invalidation: [.composer, .runInteraction])
        }
        if currentTabID != target.tabID {
            requestUIRefresh(tabID: target.tabID, urgent: true)
        }
    }

    func oracleToolSettlementCallbacks(tabID: UUID, sessionID: UUID?, runID: UUID?, invocationID: UUID, toolName: String) -> OracleToolSettlementCallbacks? {
        guard let session = sessions[tabID], let sessionID, let runID,
              session.activeAgentSessionID == sessionID, session.runID == runID else { return nil }
        return runService.oracleToolSettlementCallbacks(session: session, invocationID: invocationID, toolName: toolName, isOwnerCurrent: { [weak self, weak session] in
            guard let self, let session else { return false }
            return sessions[tabID] === session
        })
    }

    /// Cancel all active MCP tool executions for a given runID.
    @discardableResult
    func cancelActiveToolsForRun(runID: UUID, reason: String? = nil) -> Int {
        mcpRunToolCanceller(runID, reason)
    }

    // MARK: - Share Thoughts (MCP Tool Support)

    /// Share agent thoughts/reasoning with the user (called by MCP tools)
    /// Adds a thinking-style message to the target tab's chat transcript.
    /// Falls back to the active tab when no explicit tab ID is provided.
    func shareThoughts(_ thoughts: String, title: String? = nil, tabID: UUID? = nil) {
        guard let resolvedTabID = tabID ?? currentTabID else { return }
        let session = session(for: resolvedTabID)
        guard session.operationAdmissionFailureMessage == nil else { return }

        let displayText = if let title, !title.isEmpty {
            "**\(title)**\n\n\(thoughts)"
        } else {
            thoughts
        }

        let thinkingItem = AgentChatItem.thinking(displayText, sequenceIndex: session.nextSequenceIndex)
        session.appendItem(thinkingItem)
        updateBindingsFromSession(session)
        persistenceRuntime.scheduleSave(for: resolvedTabID)
    }

    func shareThoughts(
        _ thoughts: String,
        title: String? = nil,
        target: AgentSessionLifecycleAuthority.MutationTarget
    ) throws {
        _ = try requireCurrentAgentSessionLifecycleTarget(target, intent: .shareThoughts)
        if let session = sessions[target.tabID], let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        shareThoughts(thoughts, title: title, tabID: target.tabID)
    }

    // MARK: - Wait for Instruction (MCP Tool Support)

    static func shouldHideAgentToolFromTranscript(_ name: String?) -> Bool {
        AgentTranscriptIO.shouldHideToolFromTranscript(name)
    }

    /// Wait for the user to provide the next instruction (called by MCP tools)
    func waitForNextUserInstruction(
        tabID: UUID,
        prompt: String? = nil,
        timeoutSeconds: TimeInterval? = nil,
        lifecycleTarget: AgentSessionLifecycleAuthority.MutationTarget? = nil
    ) async throws -> UserInstructionResponse {
        let original = session(for: tabID)
        guard let sessionID = original.activeAgentSessionID,
              let writer = try? runtimeWriter(sessionID: sessionID),
              writer.scope === runtimeSessionStore, writer.session === original
        else {
            throw MCPError.invalidParams("The Agent session is unavailable for its instruction wait.")
        }
        let bindingToken = original.currentRestorationBindingToken
        let session = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: true)
        guard sessions[tabID] === original, session === original,
              session.currentRestorationBindingToken == bindingToken
        else {
            throw MCPError.invalidParams("The Agent session changed while preparing to wait.")
        }
        if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        if let lifecycleTarget {
            _ = try requireCurrentAgentSessionLifecycleTarget(
                lifecycleTarget,
                intent: .waitForInstruction
            )
        }

        guard case let .success(command) = writer.admitCommand() else {
            throw MCPError.invalidParams("The Agent session changed while preparing to wait.")
        }
        try linkExecutionRuntime.replacePriorInstructionWait(command: command)
        guard command.isCurrent else { throw MCPError.invalidParams("The Agent session changed while replacing its wait.") }
        let waitID = UUID()

        // Check for queued instructions first
        if !session.pendingInstructions.isEmpty {
            let queuedText = session.pendingInstructions.removeFirst()
            let inputFence = AgentRunStartStopFence(session: session)
            var returnedInstruction = false
            defer {
                // Dequeue owns this original input until physical return, including both
                // augmentation and optional Read proof. Never restore into a rebound payload.
                if !returnedInstruction, sessions[session.tabID] === session,
                   inputFence.binding == session.persistentSessionBindingIdentity
                {
                    if inputFence.permitsStart(of: session) {
                        session.pendingInstructions.insert(queuedText, at: 0)
                        session.isDirty = true
                    } else if let draft = queuedText.localDraftText {
                        restoreComposerDraft(
                            tabID: session.tabID, text: draft,
                            message: "Restored local queued instruction after refused preparation",
                            strategy: .prependAlways
                        )
                    }
                }
            }
            let text = await augmentUserMessageForProviderSend(
                queuedText.providerText,
                agent: session.selectedAgent,
                session: session,
                skipsSlashExpansion: queuedText.skipsSlashExpansion
            )
            guard command.isCurrent, sessions[tabID] === session, session.currentRestorationBindingToken == bindingToken,
                  session.operationAdmissionFailureMessage == nil
            else {
                throw MCPError.invalidParams("The Agent session changed while preparing its queued instruction.")
            }
            // The queue stored undecorated text; this is the immediate-continuation variant of the
            // waiting-instruction dispatch, so it renders the membership revision that is current
            // now. Returning the response *is* the acceptance boundary here: the provider consumes it
            // as this wait's result with no further failure point.
            let dispatchID = AgentSessionLinkPromptDispatchID.waitingContinuation(waitID: waitID)
            let monitoring = linkExecutionRuntime.agentSessionLinkDecoratedProviderText(text, session: session, dispatchID: dispatchID)
            let proof = await linkExecutionRuntime.agentSessionLinkProveProviderInput(for: session, claim: monitoring.claim)
            guard command.isCurrent else { throw CancellationError() }
            if monitoring.claim?.localInput != nil {
                guard !Task.isCancelled, sessions[session.tabID] === session, inputFence.permitsStart(of: session) else { throw CancellationError() }
                if let lifecycleTarget {
                    _ = try requireCurrentAgentSessionLifecycleTarget(lifecycleTarget, intent: .waitForInstruction)
                }
            }
            // This immediate return genuinely bypasses the installed continuation's handoff.
            let released = linkExecutionRuntime.agentSessionLinkHandoffProviderInput(for: session, dispatchID: dispatchID, claim: monitoring.claim, proof: proof)
            guard !released.mustAbortDispatch else { throw CancellationError() }
            let response = UserInstructionResponse(text: released.text(text), timedOut: false, elapsedSeconds: 0)
            linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(released.claim)
            returnedInstruction = true
            return response
        }

        // Compose the existing cancellation owner now; a timeout must not need a live VM to
        // lazily create execution services, including for an otherwise unowned instruction wait.
        if timeoutSeconds != nil { _ = runService }
        return try await linkExecutionRuntime.waitForInstruction(
            command: command, waitID: waitID, prompt: prompt, timeoutSeconds: timeoutSeconds
        )
    }

    func waitForNextUserInstruction(
        target: AgentSessionLifecycleAuthority.MutationTarget,
        prompt: String? = nil,
        timeoutSeconds: TimeInterval? = nil
    ) async throws -> UserInstructionResponse {
        try await waitForNextUserInstruction(
            tabID: target.tabID,
            prompt: prompt,
            timeoutSeconds: timeoutSeconds,
            lifecycleTarget: target
        )
    }

    // MARK: - Ask User Question (MCP Tool Support)

    /// Legacy single-question adapter retained until the public MCP ask_user schema migrates.
    func askUserQuestion(
        tabID: UUID,
        question: String,
        options: [String]? = nil,
        context: String? = nil,
        multiSelect: Bool = false,
        timeoutSeconds: TimeInterval = ContextBuilderDefaults.questionTimeoutSeconds
    ) async throws -> UserQuestionResponse {
        let questionID = "response"
        let interaction = AgentAskUserInteraction(
            title: "Question",
            context: context,
            timeoutSeconds: timeoutSeconds,
            questions: [
                AgentAskUserQuestion(
                    id: questionID,
                    question: question,
                    options: (options ?? []).map { AgentAskUserOption(label: $0) },
                    allowsMultiple: multiSelect,
                    allowsCustom: true
                )
            ]
        )
        let response = try await askUser(tabID: tabID, interaction: interaction)
        if response.timedOut {
            return .timeout(elapsedSeconds: response.elapsedSeconds)
        }
        if response.skipped {
            return .skipped(elapsedSeconds: response.elapsedSeconds)
        }
        let answer = response.answersByQuestionID[questionID]
        if answer?.skipped == true {
            return .skipped(elapsedSeconds: response.elapsedSeconds)
        }
        return .answered(answer?.answers.joined(separator: "\n") ?? "", elapsedSeconds: response.elapsedSeconds)
    }

    func canPresentAskUserInteraction(tabID: UUID) -> Bool {
        guard let session = sessions[tabID], let sessionID = session.activeAgentSessionID,
              let writer = try? runtimeWriter(sessionID: sessionID) else { return false }
        // Loading may still be needed; availability requires a stable owner, not completed hydration.
        return writer.scope === runtimeSessionStore && writer.session === session && !runtimeSessionStore.isRetiring
    }

    func askUserInteraction(
        tabID: UUID,
        interaction: AgentAskUserInteraction
    ) async throws -> AgentAskUserResponse {
        try await askUser(tabID: tabID, interaction: interaction)
    }

    func askUserInteraction(
        target: AgentSessionLifecycleAuthority.MutationTarget,
        interaction: AgentAskUserInteraction
    ) async throws -> AgentAskUserResponse {
        try await askUser(
            tabID: target.tabID,
            interaction: interaction,
            lifecycleTarget: target
        )
    }

    func askUser(
        tabID: UUID,
        interaction: AgentAskUserInteraction,
        lifecycleTarget: AgentSessionLifecycleAuthority.MutationTarget? = nil
    ) async throws -> AgentAskUserResponse {
        try Task.checkCancellation()
        let original = session(for: tabID)
        guard let sessionID = original.activeAgentSessionID,
              let writer = try? runtimeWriter(sessionID: sessionID),
              writer.scope === runtimeSessionStore, writer.session === original
        else {
            throw MCPError.invalidParams("The Agent session is unavailable for its question.")
        }
        let bindingToken = original.currentRestorationBindingToken
        let session = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: true)
        try Task.checkCancellation()
        guard sessions[tabID] === original, session === original,
              session.currentRestorationBindingToken == bindingToken
        else {
            throw MCPError.invalidParams("The Agent session changed while preparing its question.")
        }
        if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        if let lifecycleTarget {
            _ = try requireCurrentAgentSessionLifecycleTarget(lifecycleTarget, intent: .askUser)
        }
        guard case let .success(command) = writer.admitCommand() else {
            throw MCPError.invalidParams("The Agent session changed while preparing its question.")
        }
        return try await interactionRuntime.askUser(command: command, interaction: interaction)
    }

    #if DEBUG
        func test_settleRejectedACPSteeringSubmission(
            id: UUID, session: TabSession, stopFence: AgentRunStartStopFence
        ) {
            runService.settleRejectedACPSteeringSubmission(id: id, session: session, stopFence: stopFence)
        }

        func test_submitWaitingClaudeAttachment(
            session: TabSession,
            text: String,
            attachment: AgentFileAttachment
        ) -> UserTurnSubmissionResult {
            submitPreparedUserTurn(
                tabID: session.tabID, session: session, trimmedText: text,
                attachmentsToSend: [attachment], taggedFilesToSend: [], activeWorkflow: nil
            )
        }

        func test_resumeStaleACPFlush(
            session: TabSession, runID: UUID, runAttemptID: UUID, stopFence: AgentRunStartStopFence
        ) {
            runService.test_resumeStaleACPFlush(
                session: session, runID: runID, runAttemptID: runAttemptID, stopFence: stopFence
            )
        }

        func test_requeueDequeuedACPSteeringAfterStop(
            _ instructions: [TabSession.ACPSteeringInstruction],
            session: TabSession, stopFence: AgentRunStartStopFence
        ) {
            runService.test_requeueDequeuedACPSteeringAfterStop(
                instructions, session: session, stopFence: stopFence
            )
        }
    #endif

    @discardableResult
    func prepareAgentRunCancellation(
        session: TabSession,
        intent: DomainAgentRunCancellationIntent,
        origin: AgentModeRunService.CancellationOrigin
    ) -> (@MainActor () async -> Void)? {
        interactionRuntime.prepareRunCancellation(session: session, intent: intent, origin: origin, links: linkExecutionRuntime)
    }

    // MARK: - Helpers

    func buildInitialThreadMessageIfNeeded(
        tabID: UUID,
        session: TabSession,
        initialMessage: String,
        assumeFreshProvider: Bool = false
    ) async -> String {
        await providerInputRuntime.buildInitialThreadMessageIfNeeded(
            session: session, initialMessage: initialMessage, assumeFreshProvider: assumeFreshProvider,
            input: { self.captureInitialThreadInput(tabID: tabID, workspace: self.providerWorkspaceSource(tabID: tabID, session: session)) },
            isCurrent: { true }
        )
    }

    private func buildInitialThreadContextBlock(tabID: UUID) async -> String? {
        let context = await initialThreadContext(tabID: tabID, session: sessions[tabID])
        let block = AgentSessionProviderInputRuntime.composeInitialThreadMessage(
            initialMessage: "",
            fileTree: context.fileTree,
            promptText: context.promptText
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !block.isEmpty else { return nil }
        return block
    }

    private func initialThreadContext(tabID: UUID, session: TabSession?) async -> (fileTree: String, promptText: String?) {
        guard let input = captureInitialThreadInput(tabID: tabID, workspace: providerWorkspaceSource(tabID: tabID, session: session)) else {
            return ("", nil)
        }
        return await providerInputRuntime.initialThreadContext(input)
    }

    /// Capture presentation-owned prompt/selection values only; no provider input work or session mutation.
    private func captureInitialThreadInput(
        tabID: UUID, workspace: AgentSessionProviderInputRuntime.WorkspaceSource?
    ) -> AgentSessionProviderInputRuntime.InitialThreadInput? {
        guard let promptManager, let workspace else { return nil }
        let isActiveTab = tabID == currentTabID
        if isActiveTab {
            workspaceManager?.publishActiveComposeTabSnapshot(commitToMemory: true)
        }
        let tabState = workspaceManager?.composeTab(with: tabID)
        let promptText = isActiveTab ? promptManager.promptText : tabState?.promptText
        let selection = tabState?.selection ?? StoredSelection()
        return .init(workspace: workspace, selection: selection, promptText: promptText)
    }

    nonisolated static func composeClaudeResumeRecoveryHandoffPayload(
        sourceTabName: String, sourceAgentName: String, transcriptXML: String,
        initialThreadContextBlock: String?, deliveryID: String
    ) -> String {
        AgentSessionHandoffRuntime.composeResumeRecoveryPayload(
            sourceTabName: sourceTabName, sourceAgentName: sourceAgentName,
            transcriptXML: transcriptXML, initialThreadContextBlock: initialThreadContextBlock,
            deliveryID: deliveryID
        )
    }

    nonisolated static func composeSessionHandoffPayload(
        sourceTabName: String,
        sourceAgentName: String,
        sourceModelName: String,
        fileContentsBlock: String?,
        transcriptXML: String,
        deliveryID: String
    ) -> String {
        let trimmedFileContentsBlock = fileContentsBlock?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTranscriptXML = transcriptXML.trimmingCharacters(in: .whitespacesAndNewlines)

        var payloadSections: [String] = []
        if let trimmedFileContentsBlock,
           !trimmedFileContentsBlock.isEmpty
        {
            payloadSections.append(trimmedFileContentsBlock)
        }
        return AgentSessionHandoffRuntime.forkedSessionEnvelope(
            sourceTabName: sourceTabName, deliveryID: deliveryID,
            introduction: "You are continuing a session started with \(sourceAgentName) (\(sourceModelName)). Below is a snapshot of the file system state analyzed by that agent, along with the exchange made with the user up until this point.",
            sections: payloadSections, transcriptXML: trimmedTranscriptXML
        )
    }

    func notifyAgentTurnComplete(for session: TabSession) {
        guard let state = attentionNotificationState(for: session, includeInteraction: false) else { return }
        NotificationService.shared.agentNotifications.postTurnOutcome(
            .completed(preview: latestAssistantPreviewText(in: session)),
            for: state
        )
    }

    func notifyAgentTurnFailed(for session: TabSession, errorText: String?) {
        guard let state = attentionNotificationState(for: session, includeInteraction: false) else { return }
        NotificationService.shared.agentNotifications.postTurnOutcome(.failed(message: errorText), for: state)
    }

    private func latestAssistantPreviewText(in session: TabSession) -> String? {
        AgentTranscriptIO.latestAssistantPreviewText(from: session.transcript)
    }

    /// Check if a tab has an active agent run
    func isTabRunning(_ tabID: UUID) -> Bool {
        tabsWithActiveAgentRun.contains(tabID)
    }

    func runState(for tabID: UUID) -> AgentSessionRunState {
        sessions[tabID]?.runState ?? .idle
    }

    func isTabWaiting(_ tabID: UUID) -> Bool {
        guard let session = sessions[tabID] else { return false }
        return session.runState == .waitingForUser || session.runState == .waitingForQuestion || session.runState == .waitingForApproval
    }

    /// Get pending structured ask_user interaction for a tab (for UI)
    func pendingAskUser(for tabID: UUID?) -> AgentAskUserPendingState? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.uiPendingAskUser
    }

    /// Legacy single-question snapshot shim retained for tests and old call sites during migration.
    func pendingQuestion(for tabID: UUID?) -> DiscoveryQuestion? {
        pendingAskUser(for: tabID)?.legacyDiscoveryQuestion
    }

    func pendingUserInputRequest(for tabID: UUID?) -> AgentRequestUserInputRequest? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.uiPendingUserInputRequest
    }

    func pendingApproval(for tabID: UUID?) -> AgentApprovalRequest? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.uiPendingApproval
    }

    func pendingCodexHookReview(for tabID: UUID?) -> AgentCodexHookReviewRequest? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.uiPendingCodexHookReview
    }

    func pendingPermissionsRequest(for tabID: UUID?) -> AgentPermissionsRequest? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.uiPendingPermissionsRequest
    }

    func pendingMCPElicitationRequest(for tabID: UUID?) -> AgentMCPElicitationRequest? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.uiPendingMCPElicitationRequest
    }

    func pendingApplyEditsReview(for tabID: UUID?) -> PendingApplyEditsReview? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.uiPendingApplyEditsReview
    }

    /// Clear the chat transcript for the current tab
    func clearChat() {
        guard let tabID = currentTabID else { return }
        clearChat(tabID: tabID)
    }

    /// Clear the chat transcript for a specific tab
    func clearChat(tabID: UUID) {
        guard let session = sessions[tabID] else { return }
        runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).closeOracleBackground(for: session)

        ui.transcript.clearDisclosureChoices(for: tabID)
        session.setItemsSilently([], reason: .clearedChat)
        session.clearDerivedTranscriptCaches()
        session.pendingFileAttachments.removeAll()
        session.pendingTaggedFileAttachments.removeAll()
        session.attachmentsPendingProviderConsumptionCleanup.removeAll()
        session.nextSequenceIndex = 0
        session.lastActivityAt = Date()
        session.lastUserMessageAt = nil
        session.isDirty = true
        sessionIndexStore.removeSortDate(forTabID: tabID)

        // Detach before clearing the provider session ID so async cleanup cannot
        // restore the old conversation or affect a replacement controller.
        claudeCoordinator.prepareForConversationResetSync(session)
        // The cap described the process just torn down; the next process's runtime init reports its own.
        session.claudeAutoCompactWindowTokens = nil
        session.providerSessionID = nil
        if let hold = session.oversight.claudeContextAutoWakeHold {
            session.clearClaudeContextAutoWakeHold(matching: hold)
        }
        session.providerCleanupHandle = nil
        session.providerTokenUsageByTurn.removeAll()
        session.automationTurnAudit.removeAll()
        session.pendingNonCodexUserInputTokenQueue.removeAll()
        session.activeNonCodexTurnTokenAccumulator = nil
        session.contextUsageSnapshot = nil
        session.contextCompactedAt = nil
        session.activeReasoningItemID = nil
        session.reasoningItemIDsByGroupID.removeAll()
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        session.codexReasoningSegmentsByKey.removeAll()
        session.pendingTurnRuntimeAnchors.removeAll()
        session.agentMessageRuntimeFootersByItemID.removeAll()
        session.deferredActiveAgentRunTimerRollback = nil

        // Clear Codex-native identifiers and usage
        codexCoordinator.clearCodexSessionState(session)

        applyTranscriptViewportBindingState(
            to: session,
            viewportState: .liveBottom,
            armingState: .armed
        )
        if tabID == currentTabID {
            updateBindingsFromSession(session)
        }
        persistenceRuntime.scheduleSave(for: tabID)
    }

    /// Rename the visible agent session for a tab.
    ///
    /// Agent-mode sidebar rows are session-first, but the user-facing title is also
    /// mirrored through the compose tab so window/tab UI and persisted workspace
    /// state stay in sync.
    func renameSession(
        target: AgentSessionLifecycleAuthority.MutationTarget,
        to newName: String
    ) throws {
        let validatedName = AgentSession.validatedName(newName)
        guard !validatedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let session = try requireCurrentAgentSessionLifecycleTarget(target, intent: .setStatus)
        if session?.subscriptionAccountBinding.blocksProviderOperations == true {
            throw MCPError.invalidParams(AgentSessionSubscriptionBinding.notRunnableMessage)
        }
        guard let identitySessionID = target.identity?.sessionID else {
            promptManager?.renameComposeTab(target.tabID, to: validatedName)
            return
        }
        guard let session, session.activeAgentSessionID == identitySessionID else {
            throw MCPError.invalidParams(
                "The Agent session identity changed before its title could be persisted."
            )
        }
        if var entry = ownerValidatedSessionIndex[identitySessionID] {
            entry.name = validatedName
            applyLocalSessionIndexUpsert(entry)
        }
        session.isDirty = true
        persistenceRuntime.scheduleSave(for: target.tabID)
        mcpRuntime.handleObservedMCPStateChange(for: session)
        codexCoordinator.scheduleCodexThreadNameSyncIfPossible(
            for: session,
            name: validatedName,
            explicitThreadID: session.codexConversationID,
            source: "renameSession.lifecycleAuthority"
        )
        promptManager?.renameComposeTab(target.tabID, to: validatedName)
    }

    func renameSession(tabID: UUID, to newName: String) {
        guard sessions[tabID]?.subscriptionAccountBinding.blocksProviderOperations != true else { return }
        let validatedName = AgentSession.validatedName(newName)
        guard !validatedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        promptManager?.renameComposeTab(tabID, to: validatedName)

        guard let sessionID = boundSessionID(for: tabID) else { return }
        if var entry = ownerValidatedSessionIndex[sessionID] {
            entry.name = validatedName
            applyLocalSessionIndexUpsert(entry)
        }

        if let session = sessions[tabID] {
            if session.activeAgentSessionID == nil {
                _ = installPersistentSessionBindingUpdatingInferredWorkspace(
                    sessionID: sessionID,
                    on: session,
                    invalidateAsyncWork: true
                )
            }
            session.isDirty = true
            persistenceRuntime.scheduleSave(for: tabID)
            mcpRuntime.handleObservedMCPStateChange(for: session)
            codexCoordinator.scheduleCodexThreadNameSyncIfPossible(
                for: session,
                name: validatedName,
                explicitThreadID: session.codexConversationID,
                source: "renameSession"
            )
        } else if let workspace = workspaceManager?.activeWorkspace ?? lastKnownWorkspaceSnapshot {
            Task { [dataService] in
                try? await dataService.renameAgentSession(
                    id: sessionID,
                    to: validatedName,
                    for: workspace
                )
            }
        }
    }

    private func cleanupACPStateForDeletedSession(_ session: TabSession) async {
        await session.teardownACPControllerIfPresent()
    }

    struct DeletedAgentSessionCleanupResult: Equatable {
        let affectedTabIDs: Set<UUID>
        let clearedComposeTabIDs: Set<UUID>
        let clearedStashedTabIDs: Set<UUID>
    }

    @discardableResult
    private func cleanUpDeletedSessionRuntime(_ session: TabSession) async -> ProviderConversationCleanupOutcome? {
        cancelPersistedLoad(for: session)
        session.cancelEphemeralRuntimeState()
        interactionRuntime.cancelPendingQuestion(for: session)
        interactionRuntime.cancelPendingApproval(for: session)
        interactionRuntime.cancelPendingApplyEditsReview(for: session, reason: "Session deleted")
        await teardownApplyEditsApprovalSessionSync(for: session, cleanupScope: true)
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
        await cleanupACPStateForDeletedSession(session)
        await teardownMCPControl(for: session, cleanupSessionStore: true)
        let outcome = await cleanupProviderConversationForDeletedAgentSession(session)
        await session.disposeProviderIfPresent()
        await codexCoordinator.shutdownCodexSession(session)
        await claudeCoordinator.shutdownClaudeSession(session)
        return outcome
    }

    @discardableResult
    func cleanupProviderConversationForDeletedAgentSession(_ session: TabSession) async -> ProviderConversationCleanupOutcome? {
        guard !session.subscriptionAccountBinding.blocksProviderOperations else { return nil }
        let action = GlobalSettingsStore.shared.providerConversationCleanupAction()
        let handle = providerCleanupHandle(
            provider: session.selectedAgent.rawValue,
            explicit: session.providerCleanupHandle,
            providerSessionID: session.providerSessionID,
            codexConversationID: session.codexConversationID,
            codexRolloutPath: session.codexRolloutPath
        )
        guard let handle else { return nil }

        let outcome: ProviderConversationCleanupOutcome = if let controller = session.codexController {
            await controller.cleanupConversation(handle, action: action)
        } else if let controller = session.claudeController {
            await controller.cleanupConversation(handle, action: action)
        } else if let provider = session.provider {
            await provider.cleanupConversation(handle, action: action)
        } else {
            await providerConversationCleanupRegistry.cleanup(handle, action: action)
        }
        logProviderConversationCleanupOutcome(outcome, action: action, handle: handle)
        return outcome
    }

    @discardableResult
    func cleanupProviderConversationForPersistedAgentSession(_ agentSession: AgentSession) async -> ProviderConversationCleanupOutcome? {
        let action = GlobalSettingsStore.shared.providerConversationCleanupAction()
        let handle = agentSession.resolvedProviderCleanupHandle
        guard let handle else { return nil }
        let outcome = await providerConversationCleanupRegistry.cleanup(handle, action: action)
        logProviderConversationCleanupOutcome(outcome, action: action, handle: handle)
        return outcome
    }

    private func providerCleanupHandle(
        provider: String,
        explicit: ProviderConversationCleanupHandle?,
        providerSessionID: String?,
        codexConversationID: String?,
        codexRolloutPath: String?
    ) -> ProviderConversationCleanupHandle? {
        ProviderConversationCleanupHandle.resolved(
            provider: provider,
            explicit: explicit,
            providerSessionID: providerSessionID,
            codexConversationID: codexConversationID,
            codexRolloutPath: codexRolloutPath
        )
    }

    private func logProviderConversationCleanupOutcome(
        _ outcome: ProviderConversationCleanupOutcome,
        action: ProviderConversationCleanupAction,
        handle: ProviderConversationCleanupHandle
    ) {
        #if DEBUG
            print("[AgentModeVM] provider conversation cleanup action=\(action.rawValue) provider=\(handle.provider) status=\(outcome.status) message=\(outcome.message ?? "")")
        #endif
    }

    @discardableResult
    func finalizeDeletedAgentSessionReferences(
        sessionID: UUID,
        workspaceID: UUID?,
        knownTabIDs: Set<UUID> = [],
        reason: String
    ) async -> DeletedAgentSessionCleanupResult {
        #if DEBUG
            let finalizeStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let cleanupRegistration = await AgentRunSessionStore.currentRegistration(for: sessionID)
        var affectedTabIDs = knownTabIDs
        if let indexedTabID = ownerValidatedSessionIndex[sessionID]?.tabID {
            affectedTabIDs.insert(indexedTabID)
        }

        let liveTabIDs = Set(sessions.values.compactMap { session -> UUID? in
            session.activeAgentSessionID == sessionID ? session.tabID : nil
        })
        let stateCleanupTabIDs = knownTabIDs.union(liveTabIDs)
        affectedTabIDs.formUnion(liveTabIDs)

        var clearedComposeTabIDs = Set<UUID>()
        var clearedStashedTabIDs = Set<UUID>()
        if let workspaceManager {
            for workspace in workspaceManager.workspaces where workspaceID == nil || workspace.id == workspaceID {
                for tab in workspace.composeTabs where tab.activeAgentSessionID == sessionID {
                    if workspaceManager.compareAndSetActiveAgentSessionID(
                        expected: sessionID,
                        replacement: nil,
                        forTabID: tab.id,
                        inWorkspaceID: workspace.id
                    ) {
                        clearedComposeTabIDs.insert(tab.id)
                        affectedTabIDs.insert(tab.id)
                    }
                }
                for stashed in workspace.stashedTabs where stashed.tab.activeAgentSessionID == sessionID {
                    if workspaceManager.compareAndSetActiveAgentSessionID(
                        expected: sessionID,
                        replacement: nil,
                        forTabID: stashed.tab.id,
                        inWorkspaceID: workspace.id
                    ) {
                        clearedStashedTabIDs.insert(stashed.tab.id)
                        affectedTabIDs.insert(stashed.tab.id)
                    }
                }
            }
        }
        if var snapshot = lastKnownWorkspaceSnapshot,
           workspaceID == nil || snapshot.id == workspaceID
        {
            var didChangeSnapshot = false
            for tabIndex in snapshot.composeTabs.indices where snapshot.composeTabs[tabIndex].activeAgentSessionID == sessionID {
                affectedTabIDs.insert(snapshot.composeTabs[tabIndex].id)
                snapshot.composeTabs[tabIndex].activeAgentSessionID = nil
                didChangeSnapshot = true
            }
            for stashedIndex in snapshot.stashedTabs.indices where snapshot.stashedTabs[stashedIndex].tab.activeAgentSessionID == sessionID {
                affectedTabIDs.insert(snapshot.stashedTabs[stashedIndex].tab.id)
                snapshot.stashedTabs[stashedIndex].tab.activeAgentSessionID = nil
                didChangeSnapshot = true
            }
            if didChangeSnapshot {
                lastKnownWorkspaceSnapshot = snapshot
            }
        }

        for tabID in stateCleanupTabIDs {
            removePendingUIRefresh(for: tabID)
            if activeSessionLoadInProgressTabID == tabID {
                activeSessionLoadInProgressTabID = nil
            }
            sessionIndexStore.removeSortDate(forTabID: tabID)
            tabsWithActiveAgentRun.remove(tabID)
            mcpControlledTabIDs.remove(tabID)

            guard let session = sessions[tabID], session.activeAgentSessionID == sessionID else { continue }
            await cleanUpDeletedSessionRuntime(session)
            await cleanupLegacyMCPRunRoutingIfPresent(
                boundSessionID: sessionID,
                liveSession: session,
                reason: reason
            )
            sessions.removeValue(forKey: tabID)
        }

        await releaseSessionWorktreeOwnership(sessionID: sessionID)
        removeSessionIndex(sessionID: sessionID)
        if let cleanupRegistration {
            await AgentRunSessionStore.cleanup(registration: cleanupRegistration)
        }

        for tabID in clearedComposeTabIDs.union(clearedStashedTabIDs) {
            postAgentSessionBindingDidChange(
                tabID: tabID,
                previousSessionID: sessionID,
                sessionID: nil
            )
        }

        let activeTabID = currentTabID
        if activeTabID.map(affectedTabIDs.contains) == true {
            onTabChanged(activeTabID)
        } else if activeTabID == nil, !affectedTabIDs.isEmpty {
            onTabChanged(nil)
        }
        syncSidebarUIState(refresh: true, reason: .sessionIndex)

        let result = DeletedAgentSessionCleanupResult(
            affectedTabIDs: affectedTabIDs,
            clearedComposeTabIDs: clearedComposeTabIDs,
            clearedStashedTabIDs: clearedStashedTabIDs
        )
        #if DEBUG
            perfRecorder.durationEvent(
                "cleanup.vm.finalizeDeletedReferences",
                startMS: finalizeStartMS,
                fields: [
                    "sessionID": sessionID.uuidString,
                    "affectedTabCount": String(result.affectedTabIDs.count),
                    "clearedComposeCount": String(result.clearedComposeTabIDs.count),
                    "clearedStashedCount": String(result.clearedStashedTabIDs.count)
                ]
            )
        #endif
        return result
    }

    /// Delete a session completely (clear chat and close tab)
    @discardableResult
    func deleteSession(
        tabID: UUID,
        workspace: WorkspaceModel
    ) async throws -> ProviderConversationCleanupOutcome? {
        #if DEBUG
            let deleteSessionStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let sessionID = boundSessionID(for: tabID)
        let liveSession = sessions[tabID]
        if let liveSession {
            guard await runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).awaitOracleBackgroundDrain(for: liveSession) else { throw CancellationError() }
            guard sessions[tabID] === liveSession, liveSession.activeAgentSessionID == sessionID else { throw CancellationError() }
        }
        if let sessionID {
            liveSession?.saveDebounceTask?.cancel()
            liveSession?.saveDebounceTask = nil
            liveSession?.saveRequestGeneration &+= 1
            runtimeSessionStore.saveQueue.discardFollowUp(sessionID: sessionID)
            do {
                try await dataService.deleteAgentSession(id: sessionID, for: workspace)
            } catch {
                if let liveSession {
                    liveSession.isDirty = true
                    persistenceRuntime.scheduleSave(for: tabID)
                }
                throw error
            }
        }

        var providerCleanupOutcome: ProviderConversationCleanupOutcome?
        if let session = liveSession {
            removePendingUIRefresh(for: tabID)
            providerCleanupOutcome = await cleanUpDeletedSessionRuntime(session)
        }
        await cleanupLegacyMCPRunRoutingIfPresent(
            boundSessionID: sessionID,
            liveSession: liveSession,
            reason: "session_delete"
        )
        let workspaceID = workspace.id
        if let sessionID {
            removeSessionIndex(sessionID: sessionID)
        } else {
            removeSessionIndex(forTabID: tabID)
        }
        tabDraftText.removeValue(forKey: tabID)
        draftRestorationLedger.remove(tabID: tabID)
        sessions.removeValue(forKey: tabID)
        tabsWithActiveAgentRun.remove(tabID)
        mcpControlledTabIDs.remove(tabID)
        sessionIndexStore.removeSortDate(forTabID: tabID)
        removePendingUIRefresh(for: tabID)
        await promptManager?.closeComposeTab(tabID)
        if let sessionID {
            await finalizeDeletedAgentSessionReferences(
                sessionID: sessionID,
                workspaceID: workspaceID,
                knownTabIDs: [tabID],
                reason: "session_delete"
            )
        } else {
            syncSidebarUIState(refresh: true, reason: .sessionIndex)
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "cleanup.vm.deleteSession",
                startMS: deleteSessionStartMS,
                tabID: tabID,
                fields: [
                    "tabID": tabID.uuidString,
                    "sessionID": sessionID?.uuidString ?? "nil"
                ]
            )
        #endif
        return providerCleanupOutcome
    }

    /// Last activity timestamp for sorting tabs in the UI
    func lastActivityDate(for tabID: UUID) -> Date {
        if let session = sessions[tabID] {
            return session.lastActivityAt
        }
        if let tab = promptManager?.currentComposeTabs.first(where: { $0.id == tabID }) {
            return tab.lastModified
        }
        return .distantPast
    }

    /// Last user message timestamp for sorting tabs (user messages and question responses count)
    func lastUserMessageDate(for tabID: UUID) -> Date? {
        if let session = sessions[tabID] {
            if let cached = session.lastUserMessageAt {
                return cached
            }
            if let computed = AgentTranscriptIO.lastUserInteractionDate(in: session.items) {
                return computed
            }
            return sessionListSortDate(for: tabID)
        }
        return sessionListSortDate(for: tabID)
    }

    /// Check if a tab has an agent session (in memory or persisted on disk)
    func hasAgentSession(for tabID: UUID) -> Bool {
        // Check in-memory sessions first (O(1) dictionary lookup)
        if sessions[tabID] != nil {
            return true
        }
        // Check cached metadata from disk (includes sessions without user messages)
        if ownerValidatedSessionIndex.values.contains(where: { $0.tabID == tabID }) {
            return true
        }
        // Check if tab has a persisted agent session ID via workspaceManager
        if let tabState = workspaceManager?.composeTab(with: tabID),
           tabState.activeAgentSessionID != nil
        {
            return true
        }
        return false
    }

    func hasLinkedAgentSession(for tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        return explicitActiveSessionID(for: tabID) != nil
    }

    /// Returns true when a new-session click should be ignored because the current tab is still untouched.
    /// This prevents creating multiple consecutive empty sessions.
    func shouldSwallowNewSessionClick(for tabID: UUID?) -> Bool {
        guard let tabID, let session = sessions[tabID],
              session.isUnsentForegroundComposer || hasLinkedAgentSession(for: tabID)
        else {
            return false
        }

        // If this tab points at a persisted session that has not finished loading,
        // treat it as unknown instead of empty to avoid false positives.
        if session.operationAdmissionFailureMessage != nil {
            return false
        }
        if session.activeAgentSessionID != nil && !session.hasLoadedPersistedState {
            return false
        }

        let hasTranscript = !session.transcript.turns.isEmpty || !session.items.isEmpty
        let hasDraft = !session.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasPendingAttachments = !session.pendingFileAttachments.isEmpty || !session.pendingTaggedFileAttachments.isEmpty
        let hasPendingInteraction = session.runState == .waitingForUser
            || session.hasPendingQuestionUI
            || session.pendingApproval != nil
            || session.hasPendingCodexHookReviewWait
            || session.pendingPermissionsRequest != nil
            || session.pendingApplyEditsReview != nil
        let hasActiveRun = session.runState.isActive

        return !(hasTranscript || hasDraft || hasPendingAttachments || hasPendingInteraction || hasActiveRun)
    }

    private typealias FreshSessionCreation = AgentSessionCreationHandle

    private func captureFreshSessionCreation(
        tab: ComposeTabState, claim: AgentSessionCreationClaim
    ) -> FreshSessionCreation? {
        guard !isAwaitingWorkspaceAdoption, workspaceManager?.activeWorkspaceID == claim.workspaceID,
              tab.activeAgentSessionID == nil || tab.activeAgentSessionID == claim.sessionID,
              sessions[tab.id] == nil else { return nil }
        // Build the complete blocked runtime before either the runtime map or tab carrier exposes it.
        let session = makeSession(for: tab.id)
        _ = installPersistentSessionBinding(
            sessionID: claim.sessionID, on: session, mutationTarget: .runtimeOnly,
            invalidateAsyncWork: false, freshCreation: claim
        )
        guard let handle = claim.creationHandle,
              session.creationHandleIsCurrent(handle) else { return nil }
        sessions[tab.id] = session
        markSessionAsFreshlyCreated(session)
        return handle
    }

    private func freshSessionCreationIsCurrent(_ creation: FreshSessionCreation) -> Bool {
        guard workspaceManager?.activeWorkspaceID == creation.workspaceID,
              sessions[creation.session.tabID] === creation.session,
              creation.session.currentRestorationBindingToken == creation.bindingToken,
              workspaceManager?.activeAgentSessionID(
                  forTabID: creation.session.tabID, inWorkspaceID: creation.workspaceID
              ) == creation.bindingToken.bindingIdentity.sessionID else { return false }
        return creation.session.creationHandleIsCurrent(creation)
            || creation.session.qualifiedRestorationReadiness == .authoritative(
                creation.bindingToken, .freshBindingDurablyCreated
            )
    }

    func requireCurrentCreationPreparation(_ handle: AgentSessionCreationHandle) throws {
        guard freshSessionCreationIsCurrent(handle), handle.session.creationHandleIsCurrent(handle) else {
            throw MCPError.invalidParams("This session's creation owner changed. Open the retained session or create a new one.")
        }
    }

    /// Runtime ownership is independent of the tab/window that presented this command.
    /// Local composition may address only its own exact writer; metadata never supplies a fallback.
    func runtimeCommand(
        sessionID: UUID, requirement: AgentSessionRuntimeStore.CommandRequirement = .restored
    ) throws -> AgentSessionRuntimeStore.Command? {
        guard let writer = try runtimeWriter(sessionID: sessionID) else { return nil }
        guard writer.scope === runtimeSessionStore else { throw PersistentBindingMutationError.staleTransition }
        return try writer.admitCommand(requirement).get()
    }

    private func runtimeWriter(sessionID: UUID, expectedWorkspaceID: UUID? = nil) throws -> AgentSessionRuntimeStore.Writer? {
        switch AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID) {
        case .unavailable(.absent): return nil
        case .unavailable, .conflicting: throw PersistentBindingMutationError.staleTransition
        case let .unique(writer): return writer
        }
    }

    private func requireLocalMCPRuntimeWriter(sessionID: UUID, expectedWorkspaceID: UUID?) throws {
        if case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
            sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID
        ), writer.scope !== runtimeSessionStore {
            throw MCPError.invalidParams("The Agent session is owned by another window's runtime; target it from that window.")
        }
    }

    func requireSessionConfigurationAdmission(
        _ session: TabSession, creationHandle: AgentSessionCreationHandle?
    ) throws {
        try Task.checkCancellation()
        guard !session.isAwaitingWorkspaceAdoption else {
            throw MCPError.invalidParams(TabSession.loadingAdmissionFailureMessage)
        }
        if let creationHandle {
            guard creationHandle.session === session else { throw PersistentBindingMutationError.staleTransition }
            try requireCurrentCreationPreparation(creationHandle)
            guard case .preparing = session.creationState?.phase else {
                throw MCPError.invalidParams("Initial session configuration is already prepared. Retry its save or create a new session.")
            }
        } else if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        guard let sessionID = session.activeAgentSessionID,
              let command = try runtimeCommand(
                  sessionID: sessionID, requirement: creationHandle.map { .creation($0) } ?? .restored
              ), command.writer.session === session else { throw PersistentBindingMutationError.staleTransition }
    }

    func failSessionCreation(_ handle: AgentSessionCreationHandle?, message: String) {
        guard let handle, freshSessionCreationIsCurrent(handle) else { return }
        handle.session.failCreationPreparation(handle, message: message)
    }

    func captureSessionCreationRetry(for session: TabSession) -> AgentSessionCreationHandle? {
        guard sessions[session.tabID] === session,
              let handle = session.captureCreationRetryHandle(),
              freshSessionCreationIsCurrent(handle) else { return nil }
        return handle
    }

    @discardableResult
    func commitConfiguredSessionCreation(target: MCPSessionTarget) async -> Bool {
        guard let handle = target.creationHandle else {
            guard let workspaceID = workspaceManager?.activeWorkspaceID,
                  let session = sessions[target.tabID], let sessionID = target.sessionID,
                  session.activeAgentSessionID == sessionID,
                  session.qualifiedRestorationReadiness.isAuthoritative,
                  (try? requireCurrentMCPWorkspaceTarget(target, expectedWorkspaceID: workspaceID)) != nil else { return false }
            return session.operationAdmissionFailureMessage == nil
        }
        guard let workspaceID = workspaceManager?.activeWorkspaceID,
              (try? requireCurrentMCPWorkspaceTarget(target, expectedWorkspaceID: workspaceID)) != nil,
              await commitConfiguredSessionCreation(handle: handle),
              (try? requireCurrentMCPWorkspaceTarget(target, expectedWorkspaceID: workspaceID)) != nil else { return false }
        // Configured durability is the completed-creation boundary. Later caller cancellation
        // must not invoke provisional rollback against the acknowledged new session.
        mcpAcceptSessionTarget(target)
        return true
    }

    @discardableResult
    func commitConfiguredSessionCreation(handle: AgentSessionCreationHandle) async -> Bool {
        if case .durablySaved = await commitConfiguredSessionCreationResult(handle: handle) {
            return true
        }
        return false
    }

    private func commitConfiguredSessionCreationResult(
        handle: AgentSessionCreationHandle
    ) async -> AgentSessionSaveCoreResult {
        await persistenceRuntime.commitConfiguredCreation(handle)
    }

    /// Retry restoration of the same identity. An absent payload is never a new-session claim.
    @discardableResult
    func retrySessionRestoration(tabID: UUID, expectedSession: TabSession? = nil) async -> Bool {
        guard let session = sessions[tabID], expectedSession == nil || expectedSession === session,
              session.qualifiedRestorationReadiness.terminalFailure != nil || session.qualifiedRestorationReadiness.isInterrupted,
              !session.runState.isActive else { return false }
        cancelPersistedLoad(for: session)
        let generation = session.beginPersistentBindingTransition()
        session.finishPersistentBindingTransition(generation: generation)
        let token = session.currentRestorationBindingToken
        session.hasLoadedPersistedState = false
        await loadSessionFromDisk(for: session)
        guard sessions[tabID] === session, session.currentRestorationBindingToken == token else { return false }
        if currentTabID == tabID {
            applySessionToBindings(session)
        }
        return session.qualifiedRestorationReadiness.isAuthoritative
    }

    /// The banner passes a receipt captured from its exact observed runtime and ready stamp.
    @discardableResult
    func retrySessionInitialSave(_ handle: AgentSessionCreationHandle) async -> Bool {
        guard handle.expectedConfigurationStamp != nil,
              freshSessionCreationIsCurrent(handle), handle.session.creationHandleIsCurrent(handle) else { return false }
        return await commitConfiguredSessionCreation(handle: handle)
    }

    /// Opening a composer is a presentation request. The first message owns the new
    /// Agent writer and its configured save.
    func openNewAgentComposer() async {
        guard let promptManager, let workspaceManager else { return }
        let host = runtimeHost
        guard host.workspaceActivation != nil, workspaceManager.activeWorkspace?.isEphemeral == false else {
            _ = await createAndActivateSessionTab()
            return
        }
        guard !isAwaitingWorkspaceAdoption else { return }
        guard case let .created(tab) = await promptManager.createBlankComposeTab(
            schedulesWorkspaceSave: false,
            onBlankTabCreated: { [self] tab in
                guard runtimeHost === host, sessions[tab.id] == nil else { return false }
                let draft = makeSession(for: tab.id)
                draft.initializeUnboundConversation(isForegroundDraft: true)
                sessions[tab.id] = draft
                return true
            }
        ), currentTabID == tab.id else { return }
        promptManager.requestUserComposerActivation(tabID: tab.id)
    }

    private func sendFromForegroundDraft(
        _ text: String, repromptedText: String?, claim: AgentComposerSubmitClaim, host: AgentSessionRuntimeHost, draft: ComposeTabState
    ) async -> UserTurnSubmissionResult {
        let session = claim.sourceSession
        guard let workspaceID = host.workspaceActivation?.key.owner.workspaceID else {
            return .blocked(message: "This draft’s workspace is unavailable.")
        }
        if let blocked = preflightInitialUserTurn(text: text, session: session) { return blocked }
        func projectSavedBinding() {
            guard session.permitsBoundOperationAndSave, let binding = session.persistentSessionBindingIdentity,
                  binding.workspaceID == workspaceID, claim.cancellation.sourceWriterIdentity?.sessionID == binding.sessionID
            else { return }
            _ = workspaceManager?.compareAndSetActiveAgentSessionID(
                expected: nil, replacement: binding.sessionID, forTabID: binding.tabID, inWorkspaceID: workspaceID
            )
            if currentTabID == session.tabID, sessions[session.tabID] === session {
                updateBindingsFromSession(session)
            }
        }
        do {
            _ = try await host.prepareFreshCreation(submission: claim, draftCarrier: draft)
        } catch {
            projectSavedBinding()
            if claim.cancellation.isWithdrawn { return .blocked(message: "") }
            return .blocked(message: (error as? LocalizedError)?.errorDescription ?? "Couldn’t send this message. Your draft was kept.")
        }
        projectSavedBinding()
        return await submitClaimedComposerUserTurn(
            text: text, claim: claim, session: session, destinationTabID: session.tabID, repromptedText: repromptedText
        )
    }

    func createAndActivateSessionTab(composerClaim: AgentComposerSubmitClaim? = nil) async -> UUID? {
        guard let promptManager, let workspaceManager else { return nil }
        let host = runtimeHost
        let requiresCarrier = host.workspaceActivation != nil && workspaceManager.activeWorkspace?.isEphemeral == false
        var creation: FreshSessionCreation?
        guard case let .created(createdTab) = await promptManager.createBlankComposeTab(
            createAgentSession: true, schedulesWorkspaceSave: !requiresCarrier,
            onAgentSessionCreated: { [self] tab, claim in
                guard runtimeHost === host, let handle = captureFreshSessionCreation(tab: tab, claim: claim) else { return false }
                if let composerClaim {
                    guard host.scope.submissions.alias(composerClaim, to: handle.session, requirement: .creation(handle)) else {
                        if runtimeHost === host, sessions[tab.id] === handle.session { sessions.removeValue(forKey: tab.id) }
                        return false
                    }
                    movePendingComposerSubmission(composerClaim, to: tab.id)
                }
                creation = handle
                return true
            }
        ), let creation else { return nil }
        #if DEBUG
            await test_afterFreshForegroundSessionCreation?(creation)
        #endif
        guard freshSessionCreationIsCurrent(creation), runtimeHost === host else { return nil }
        if requiresCarrier {
            guard await workspaceManager.persistForegroundAgentCarrier(creation.bindingToken.bindingIdentity),
                  freshSessionCreationIsCurrent(creation), runtimeHost === host
            else {
                failSessionCreation(creation, message: "The workspace could not save this new chat.")
                return nil
            }
        }
        let save = if let composerClaim {
            await host.scope.submissions.commitFirstSendCreation(creation, claim: composerClaim)
        } else {
            await commitConfiguredSessionCreationResult(handle: creation)
        }
        guard case .durablySaved = save, freshSessionCreationIsCurrent(creation) else { return nil }
        // The new row is admitted to the baseline (appended within its pin group) on the next sidebar
        // synchronization and selected immediately; existing rows keep their positions (§5.4).
        if currentTabID == createdTab.id {
            updateBindingsFromSession(creation.session)
            promptManager.requestUserComposerActivation(tabID: createdTab.id)
        }
        return createdTab.id
    }

    // MARK: - Session Handoff

    /// Whether the current tab has enough transcript to be worth handing off.
    var canForkCurrentSession: Bool {
        guard let tabID = currentTabID,
              let session = sessions[tabID] else { return false }
        if session.transcript.turns.contains(where: { $0.request != nil }) {
            return true
        }
        return session.items.contains(where: { $0.kind == .user || $0.kind == .assistant || $0.kind == .assistantInline })
    }

    /// Build the handoff payload string for a given item cutoff (used for clipboard copy and handoff).
    @MainActor
    func buildHandoffPayload(upToItemID: UUID?) async -> String {
        guard let sourceTabID = currentTabID,
              let sourceSession = sessions[sourceTabID],
              let sourceTranscript = resolvedHandoffSourceTranscript(
                  for: sourceSession,
                  upToItemID: upToItemID
              ) else { return "" }

        return await buildHandoffPayload(
            sourceTabID: sourceTabID,
            sourceSession: sourceSession,
            sourceTranscript: sourceTranscript,
            upToItemID: upToItemID
        )
    }

    @MainActor
    private func buildHandoffPayload(
        sourceTabID: UUID,
        sourceSession: TabSession,
        sourceTranscript: AgentTranscript,
        upToItemID: UUID?
    ) async -> String {
        guard let workspaceManager else { return "" }

        if sourceTabID == currentTabID {
            workspaceManager.publishActiveComposeTabSnapshot(commitToMemory: true)
        }
        let sourceSelection = workspaceManager.composeTab(with: sourceTabID)?.selection ?? StoredSelection()
        let sourceTabName = workspaceManager.composeTabName(with: sourceTabID) ?? "Session"
        let sourceAgentName = sourceSession.selectedAgent.displayName
        let sourceModelName = modelDisplayName(
            rawModel: sourceSession.selectedModelRaw,
            agentKind: sourceSession.selectedAgent
        )
        let transcriptXML = buildForkTranscriptXML(from: sourceTranscript, upToItemID: upToItemID)
        let lookupContext = await agentWorkspaceLookupContext(tabID: sourceTabID, session: sourceSession)
        let fileContentsBlock = await buildForkFileContentsBlock(
            selection: sourceSelection,
            tokenCap: 60000,
            lookupContext: lookupContext
        )
        // delivery_id makes crash/restart retries best-effort idempotent at the prompt level.
        let deliveryID = UUID().uuidString

        return Self.composeSessionHandoffPayload(
            sourceTabName: sourceTabName,
            sourceAgentName: sourceAgentName,
            sourceModelName: sourceModelName,
            fileContentsBlock: fileContentsBlock,
            transcriptXML: transcriptXML,
            deliveryID: deliveryID
        )
    }

    /// Build the file-contents block used by handoff payload export for the current active tab.
    /// This intentionally snapshots only the current tab selection, matching the in-app handoff path.
    @MainActor
    func buildCurrentTabHandoffFileContentsBlock(
        tokenCap: Int = 60000,
        overTokenCapSummaryWillBegin: (() async -> Void)? = nil
    ) async -> String {
        guard let workspaceManager,
              let sourceTabID = currentTabID else { return "" }
        workspaceManager.publishActiveComposeTabSnapshot(commitToMemory: true)
        let sourceSelection = workspaceManager.composeTab(with: sourceTabID)?.selection ?? StoredSelection()
        let lookupContext = await agentWorkspaceLookupContext(tabID: sourceTabID, session: sessions[sourceTabID])
        return await buildForkFileContentsBlock(
            selection: sourceSelection,
            tokenCap: tokenCap,
            lookupContext: lookupContext,
            overTokenCapSummaryWillBegin: overTokenCapSummaryWillBegin
        )
    }

    @MainActor
    private func fallbackHandoffTranscript(from items: [AgentChatItem]) -> AgentTranscript {
        AgentTranscriptIO.buildTranscript(
            from: items,
            nextSequenceIndex: (items.map(\.sequenceIndex).max() ?? -1) + 1,
            policy: .canonical,
            compact: false
        )
    }

    /// Resolves the authoritative transcript used for handoff payloads and destination
    /// migration. Prefer the structured transcript because historical/compacted rows
    /// can be absent from the mutable `items` suffix.
    @MainActor
    func resolvedHandoffSourceTranscript(
        for session: TabSession,
        upToItemID: UUID?
    ) -> AgentTranscript? {
        let hasStructuredTranscript = !session.transcript.turns.isEmpty

        if let upToItemID {
            if hasStructuredTranscript {
                return AgentTranscriptIO.isValidHandoffExportCutoffRowID(upToItemID, in: session.transcript)
                    ? session.transcript
                    : nil
            }

            let itemTranscript = fallbackHandoffTranscript(from: session.items)
            if AgentTranscriptIO.isValidHandoffExportCutoffRowID(upToItemID, in: itemTranscript) {
                return itemTranscript
            }

            return nil
        }

        if !hasStructuredTranscript, !session.items.isEmpty {
            return fallbackHandoffTranscript(from: session.items)
        }

        return session.transcript
    }

    /// Build transcript items prefix for the destination session (copies items up through upToItemID,
    /// forces streaming off, drops thinking items).
    @MainActor
    func buildHandoffTranscriptItems(
        sourceTranscript: AgentTranscript,
        upToItemID: UUID
    ) -> [AgentChatItem] {
        AgentTranscriptIO.buildHandoffTranscriptItems(from: sourceTranscript, upToRowID: upToItemID)
    }

    /// Compatibility helper for legacy callers/tests that only have live items.
    @MainActor
    func buildHandoffTranscriptItems(
        sourceItems: [AgentChatItem],
        upToItemID: UUID
    ) -> [AgentChatItem] {
        buildHandoffTranscriptItems(
            sourceTranscript: fallbackHandoffTranscript(from: sourceItems),
            upToItemID: upToItemID
        )
    }

    /// Handoff the current session to a new tab with transcript migration and deferred payload injection.
    /// Creates a duplicate tab, migrates transcript items up to the cutoff, sets the pending handoff
    /// payload (delivered on the destination tab's first user send), and switches to the new tab.
    ///
    /// Delegation-scope `fork` passes an explicit `sourceTabID`, `activateDestination: false` (no
    /// focus change), and `inheritOversightLinks: false` (a scope may not mint links to sessions
    /// outside it). The defaults are the user Handoff/Fork behavior.
    ///
    /// - Returns: The destination tab ID on success.
    @MainActor
    @discardableResult
    func prepareHandoffToNewTab(
        upToItemID: UUID,
        destinationAgent: AgentProviderKind,
        destinationModelRaw: String,
        destinationReasoningEffortRaw: String?,
        sourceTabID explicitSourceTabID: UUID? = nil,
        activateDestination: Bool = true,
        inheritOversightLinks: Bool = true,
        missingImagePolicy: AgentSessionAttachmentStore.HandoffMissingImagePolicy = .strict,
        onImagesOmitted: (@MainActor (Int) -> Void)? = nil,
        isStillAuthorized: (@MainActor () -> Bool)? = nil,
        onConfiguredDestination: (@MainActor (AgentSessionRuntimeStore.WriterIdentity) -> Void)? = nil
    ) async throws -> UUID {
        guard let promptManager,
              let workspaceManager,
              let sourceTabID = explicitSourceTabID ?? currentTabID,
              let sourceSession = sessions[sourceTabID]
        else {
            throw AgentSessionError.noActiveWorkspace
        }

        if let message = sourceSession.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        guard let sourceWorkspaceID = workspaceManager.activeWorkspaceID else {
            throw AgentSessionError.noActiveWorkspace
        }
        let sourceBindingToken = sourceSession.currentRestorationBindingToken
        let sourceTabName = workspaceManager.composeTabName(with: sourceTabID) ?? "Session"
        let sourceAgent = sourceSession.selectedAgent
        let sourceModel = sourceSession.selectedModelRaw
        let sourceParameters = sourceSession.acpModelParameterSelections
        let sourceAutoEditEnabled = sourceSession.autoEditEnabled
        // Capture the exact parent incarnation before the first suspension. If it cannot be resolved,
        // Handoff continues normally but inheritance is skipped; the parent is never rediscovered by
        // session UUID after async payload/tab work.
        let parentLinkEndpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: sourceTabID)

        guard let sourceTranscript = resolvedHandoffSourceTranscript(
            for: sourceSession,
            upToItemID: upToItemID
        ) else {
            throw AgentSessionError.invalidHandoffCutoff
        }

        // Capture the source's execution authority before the first suspension so the destination
        // receives the same mappings the payload describes. Unknown authority fails before any tab
        // exists; an unbound source keeps today's primary-checkout behavior.
        let sourceWorktreeSnapshot = try captureHandoffSourceWorktreeSnapshot(
            sourceTabID: sourceTabID,
            sourceSession: sourceSession
        )
        // Pin attachment authority alongside the transcript before payload/tab preparation can
        // suspend or the window can switch workspaces.
        let handoffAttachmentStore = sessionAttachmentsRootURL().map {
            AgentSessionAttachmentStore(rootURL: $0, limits: sessionAttachmentLimits)
        }
        let handoffTemporaryRoot = attachmentWorkspaceDirectoryProvider().map {
            AgentAttachmentStore.managedStorageRootURL(for: $0)
        }

        // 1) Build the handoff payload from the same transcript universe used for migration.
        let payload = await buildHandoffPayload(
            sourceTabID: sourceTabID,
            sourceSession: sourceSession,
            sourceTranscript: sourceTranscript,
            upToItemID: upToItemID
        )

        // 2) Build migrated transcript items (prefix copy up to cutoff, no thinking, no streaming)
        var migratedItems = buildHandoffTranscriptItems(
            sourceTranscript: sourceTranscript,
            upToItemID: upToItemID
        )
        let localAttachments = migratedItems.flatMap(\.attachments).filter {
            if case .localFile = $0.source { true } else { false }
        }

        // Capture the destination through the actual creation owner, before a visible tab can
        // suspend in Oracle cloning or activation. Never claim its later occupant by tab UUID.
        guard workspaceManager.activeWorkspaceID == sourceWorkspaceID,
              sessions[sourceTabID] === sourceSession,
              sourceSession.currentRestorationBindingToken == sourceBindingToken,
              sourceSession.operationAdmissionFailureMessage == nil
        else {
            throw PersistentBindingMutationError.staleTransition
        }
        let destinationClaim = AgentSessionCreationClaim(workspaceID: sourceWorkspaceID)
        var destinationCreation: FreshSessionCreation?
        guard isStillAuthorized?() ?? true else { throw SessionAdminHostError.authorityEnded }
        guard let destTab = await promptManager.createBackgroundForkComposeTab(
            sourceTabID: sourceTabID,
            named: "\(sourceTabName) (handoff)",
            freshAgentSessionID: destinationClaim.sessionID,
            isMutationContextCurrent: isStillAuthorized,
            onCreated: { [self] tab in
                destinationCreation = captureFreshSessionCreation(tab: tab, claim: destinationClaim)
                return destinationCreation != nil
            }
        ) else {
            if isStillAuthorized?() == false {
                throw SessionAdminHostError.authorityEnded
            }
            throw AgentSessionError.emptySession
        }
        // The visible tab creation is the delegated fork's commit boundary. After it commits,
        // finish the same fork and report its receipt even if authority later ends; never delete it
        // or create a replacement as compensation.
        let destTabID = destTab.id
        guard let destinationCreation,
              freshSessionCreationIsCurrent(destinationCreation)
        else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "target_changed",
                detail: "The fork tab was created, but its initial binding changed before preparation."
            )
        }
        let destSession = destinationCreation.session
        let expectedChildBindingToken = destinationCreation.bindingToken
        defer {
            // Only an unfinished preparation is failed. A pinned retry or acknowledged payload
            // survives cancellation; no successor object or binding is ever changed here.
            failSessionCreation(
                destinationCreation,
                message:
                "This fork did not finish preparing its conversation. Create a new fork from the source."
            )
        }
        func destinationIsCurrent() -> Bool {
            // Storage placement can change without rebinding the tab. Copied paths must still
            // belong to the destination's current root at every later preparation boundary.
            freshSessionCreationIsCurrent(destinationCreation)
                && (localAttachments.isEmpty || sessionAttachmentsRootURL() == handoffAttachmentStore?.rootURL)
        }
        #if DEBUG
            await test_afterHandoffDestinationCreation?(destSession)
        #endif
        guard destinationIsCurrent() else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "target_changed",
                detail: "The fork was created, but its destination changed before chat cloning."
            )
        }

        // 4) Clone Oracle/chat sessions before switching tabs
        var clonedActiveChatSessionID: UUID?
        if let oracleViewModel {
            do {
                _ = try await oracleViewModel.cloneChatSessions(fromTabID: sourceTabID, toTabID: destTabID)
                clonedActiveChatSessionID = workspaceManager.activeChatSessionID(forTabID: destTabID)
            } catch {
                print("[AgentVM] Warning: failed to clone chat sessions for handoff: \(error)")
            }
        }

        #if DEBUG
            await test_afterHandoffChatClone?(destSession)
        #endif
        // Clone completion may arrive after tab replacement or a workspace switch.
        guard destinationIsCurrent(), !Task.isCancelled else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "target_changed",
                detail: "The fork was created, but its destination changed during chat cloning."
            )
        }
        var omittedImageCount = 0
        if !localAttachments.isEmpty {
            guard let handoffAttachmentStore else {
                throw SessionAdminPartialForkError(
                    sessionID: destinationClaim.sessionID, code: "attachment_copy_failed",
                    detail: "The fork could not keep its images because conversation attachment storage is unavailable."
                )
            }
            do {
                let copied = try await AgentSessionDataService.shared.copyHandoffAttachments(
                    localAttachments,
                    sourceSessionID: sourceWorktreeSnapshot.sourceSessionID,
                    destinationSessionID: destinationClaim.sessionID,
                    store: handoffAttachmentStore,
                    temporaryRoot: handoffTemporaryRoot,
                    missingImagePolicy: missingImagePolicy
                )
                guard destinationIsCurrent() else {
                    throw PersistentBindingMutationError.staleTransition
                }
                if Task.isCancelled {
                    // Nothing has published these paths or saved this payload yet. Only this
                    // still-current fresh generation may roll back its completed copy. A changed
                    // binding keeps its files, just as the existing failed-creation owner does.
                    handoffAttachmentStore.removeSessionFolder(sessionID: destinationClaim.sessionID)
                    throw CancellationError()
                }
                omittedImageCount = Set(localAttachments.map(\.id)).subtracting(copied.keys).count
                // Keep dead metadata for projection compatibility; omit bytes, not transcript references.
                migratedItems = migratedItems.map { item in
                    var item = item
                    item.attachments = item.attachments.map { attachment in
                        guard case .localFile = attachment.source, let copy = copied[attachment.id] else { return attachment }
                        return AgentFileAttachment(
                            id: attachment.id, source: copy.source,
                            title: attachment.title, createdAt: attachment.createdAt,
                            kind: attachment.kind, fileName: attachment.fileName, byteCount: attachment.byteCount
                        )
                    }
                    return item
                }
            } catch PersistentBindingMutationError.staleTransition {
                throw SessionAdminPartialForkError(
                    sessionID: destinationClaim.sessionID, code: "target_changed",
                    detail: "The fork was created, but its destination changed during image copying."
                )
            } catch {
                throw SessionAdminPartialForkError(
                    sessionID: destinationClaim.sessionID,
                    code: error is CancellationError ? "cancelled" : "attachment_copy_failed",
                    detail: "The fork could not keep its images: \(error.localizedDescription)"
                )
            }
        }
        // 5) Populate only the captured fresh destination.
        destSession.selectedAgent = destinationAgent
        destSession.selectedModelRaw = destinationModelRaw
        destSession.selectedReasoningEffortRaw = destinationReasoningEffortRaw
        if destinationAgent == sourceAgent,
           ACPAIModelCatalog.normalizedCursorModelAlias(destinationModelRaw)
           == ACPAIModelCatalog.normalizedCursorModelAlias(sourceModel)
        {
            destSession.acpModelParameterSelections = sourceParameters
        }
        destSession.autoEditEnabled = sourceAutoEditEnabled
        destSession.replaceItems(migratedItems)
        destSession.hasSentFirstMessage = migratedItems.contains { $0.kind == .user }
        destSession.pendingHandoff = PendingHandoffState(
            payload: payload,
            createdAt: Date(),
            sourceItemID: upToItemID,
            defersProviderLockUntilSend: true,
            isStagedForSend: false
        )
        guard destinationIsCurrent() else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "target_changed",
                detail: "The fork was created, but its binding changed before its first save."
            )
        }

        let needsDurableExecutionGate = isStillAuthorized != nil && !sourceWorktreeSnapshot.bindings.isEmpty
        if needsDurableExecutionGate {
            // Save the recovery marker before awaiting mapping installation. If installation or a
            // later write fails, the last acknowledged record already blocks sends after restart.
            destSession.pendingHandoff.executionLocationFailure = AgentSession.incompleteHandoffExecutionLocationMessage
            destSession.isDirty = true
            destSession.saveDebounceTask?.cancel()
            destSession.saveDebounceTask = nil
            let stagedSave = await persistenceRuntime.saveSessionCore(for: destTabID, creationSave: .recovery(destinationCreation))
            guard case let .durablySaved(token) = stagedSave,
                  token == expectedChildBindingToken,
                  destSession.currentRestorationBindingToken == expectedChildBindingToken,
                  destinationIsCurrent()
            else {
                throw SessionAdminPartialForkError(
                    sessionID: expectedChildBindingToken.bindingIdentity.sessionID, code: "persist_failed",
                    detail: "The fork exists, but its blocked recovery state could not be confirmed on disk. \(AgentSession.incompleteHandoffExecutionLocationMessage)"
                )
            }
        }

        // 5b) Install the captured source worktree mappings on the fresh destination through the
        // ordinary transition authority, before a runnable record, activation, or provider turn.
        // The destination gets its own projection ownership; provider identity, merge operations,
        // spawn parentage, and oversight provenance are not copied. A failed delegated fork retains
        // its durable blocker. Failed human Handoff also retains its blocked destination.
        if !sourceWorktreeSnapshot.bindings.isEmpty {
            // Transcript/payload mutation above already armed the ordinary autosave debounce.
            // Disarm it before awaiting installation; step 6 saves the installed mappings. The
            // delegated path already saved an inert recovery record with a durable send blocker.
            // The background tab is visible, so also hold the existing initial-worktree send gate:
            // the destination must not start a provider turn on the primary checkout mid-install.
            destSession.isInstallingHandoffWorktreeBindings = true
            destSession.isPreparingInitialWorktree = true
            destSession.saveDebounceTask?.cancel()
            destSession.saveDebounceTask = nil
            do {
                defer {
                    destSession.isInstallingHandoffWorktreeBindings = false
                    destSession.isPreparingInitialWorktree = false
                }
                try await installHandoffDestinationWorktreeBindings(
                    sourceWorktreeSnapshot,
                    sourceTabID: sourceTabID,
                    sourceSession: sourceSession,
                    destinationTabID: destTabID,
                    destinationSession: destSession,
                    creationHandle: destinationCreation
                )
            } catch {
                throw SessionAdminPartialForkError(
                    sessionID: expectedChildBindingToken.bindingIdentity.sessionID, code: "worktree_install_failed",
                    detail: "The fork is retained but unavailable because its worktree preparation failed: \(error.localizedDescription)"
                )
            }
            guard destinationIsCurrent() else {
                throw SessionAdminPartialForkError(
                    sessionID: expectedChildBindingToken.bindingIdentity.sessionID, code: "target_changed",
                    detail: "The fork was created, but its binding changed during worktree preparation."
                )
            }
        }

        if needsDurableExecutionGate {
            // The creation owner remains the runtime gate. A previously acknowledged recovery
            // record keeps restart blocked until this complete payload replaces it atomically.
            destSession.pendingHandoff.executionLocationFailure = nil
            destSession.isDirty = true
        }
        guard !Task.isCancelled else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "cancelled",
                detail: "The fork was created, but initial configuration was cancelled. It remains unavailable."
            )
        }
        let configuredSave = await commitConfiguredSessionCreationResult(handle: destinationCreation)
        guard case .durablySaved = configuredSave else {
            let reason: String = switch configuredSave {
            case let .failed(failure): failure.message
            case let .deferred(message): message
            case .durablySaved, .notRequired: "Its exact configuration did not acknowledge a durable first save."
            }
            throw SessionAdminPartialForkError(
                sessionID: expectedChildBindingToken.bindingIdentity.sessionID, code: "persist_failed",
                detail: "The fork exists, but its configured first save did not complete: \(reason)"
            )
        }
        guard destinationIsCurrent() else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "target_changed",
                detail: "The fork was saved, but its destination changed during its first save."
            )
        }
        if let onConfiguredDestination {
            // Return the exact creation receipt, not a tab ID that an awaiting administrator
            // could later resolve to a replacement. Query the writer without admitting new work:
            // retirement or late cancellation cannot undo an acknowledged configured save.
            guard let writer = try? runtimeWriter(sessionID: destinationClaim.sessionID),
                  writer.scope === runtimeSessionStore, writer.session === destSession,
                  writer.restoration == expectedChildBindingToken
            else {
                throw SessionAdminPartialForkError(
                    sessionID: destinationClaim.sessionID, code: "target_changed",
                    detail: "The fork was saved, but its exact destination writer changed before acknowledgement."
                )
            }
            onConfiguredDestination(writer.identity)
        }
        // Acknowledged configured durability cannot be undone by late cancellation. Keep the
        // saved session and omit optional inheritance/focus changes when its caller has ended.
        if Task.isCancelled {
            if omittedImageCount > 0 { onImagesOmitted?(omittedImageCount) }
            return destTabID
        }
        let childEndpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: destTabID)

        // Only the canonical user Handoff/Fork path invokes inheritance. It settles before the tab
        // switch and therefore before a destination composer can claim its first provider turn.
        if inheritOversightLinks,
           let parentLinkEndpoint,
           let childEndpoint,
           parentLinkEndpoint != childEndpoint,
           !Task.isCancelled
        {
            _ = await agentSessionLinkInheritanceHandler(parentLinkEndpoint, childEndpoint)
        }

        guard destinationIsCurrent() else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "target_changed",
                detail: "The fork was saved, but its destination changed before activation."
            )
        }
        guard activateDestination else {
            if omittedImageCount > 0 { onImagesOmitted?(omittedImageCount) }
            return destTabID
        }
        // 7) Switch to the destination tab, focus the cloned active Oracle chat if one
        //    exists, then update active bindings for the handoff session.
        await promptManager.switchComposeTab(destTabID)
        if let oracleViewModel,
           let clonedActiveChatSessionID
        {
            await oracleViewModel.focusSession(clonedActiveChatSessionID, forTab: destTabID)
        }
        guard destinationIsCurrent() else {
            throw SessionAdminPartialForkError(
                sessionID: destinationClaim.sessionID, code: "target_changed",
                detail: "The fork was saved, but its destination changed during activation."
            )
        }
        updateBindingsFromSession(destSession)
        if omittedImageCount > 0 { onImagesOmitted?(omittedImageCount) }

        return destTabID
    }

    /// Source execution authority captured by Handoff before any suspension. `sourceSessionID` pins
    /// the exact source incarnation so later revalidation never rediscovers bindings from another one.
    struct HandoffSourceWorktreeSnapshot: Equatable {
        let sourceSessionID: UUID?
        let bindings: [AgentSessionWorktreeBinding]
    }

    private func captureHandoffSourceWorktreeSnapshot(
        sourceTabID: UUID,
        sourceSession: TabSession
    ) throws -> HandoffSourceWorktreeSnapshot {
        guard let sourceSessionID = sourceSession.activeAgentSessionID else {
            // Worktree bindings are only installed on a bound session identity, so a source without
            // one has never been bound and keeps the existing primary-checkout Handoff behavior.
            guard sourceSession.worktreeBindings.isEmpty else {
                throw AgentSessionError.handoffExecutionLocationUnavailable(
                    "The source conversation's worktree authority is unavailable."
                )
            }
            return HandoffSourceWorktreeSnapshot(sourceSessionID: nil, bindings: [])
        }
        guard !sourceSession.worktreeBindingTransitionInProgress,
              !sourceSession.isChangingExecutionLocation,
              !sourceSession.isPreparingInitialWorktree
        else {
            throw AgentSessionError.handoffExecutionLocationUnavailable(
                "The source conversation is changing its execution location. Try again after it settles."
            )
        }
        // Hydrated-empty is genuinely unbound; unhydrated or unresolvable authority is unknown and
        // must not be mistaken for the primary checkout.
        guard case let .hydrated(bindings) = worktreeBindingState(
            forAgentSessionID: sourceSessionID,
            tabID: sourceTabID
        ) else {
            throw AgentSessionError.handoffExecutionLocationUnavailable(
                "The source conversation's worktree authority could not be resolved."
            )
        }
        if !bindings.isEmpty {
            do {
                try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(bindings)
            } catch {
                throw AgentSessionError.handoffExecutionLocationUnavailable(
                    "The source worktree is no longer available: \(error.localizedDescription)"
                )
            }
        }
        return HandoffSourceWorktreeSnapshot(sourceSessionID: sourceSessionID, bindings: bindings)
    }

    /// Returns the source's current bindings when they still name the captured execution location.
    /// Comparison uses execution identity (logical root -> repository, worktree, path) rather than
    /// whole structs, so branch/head metadata refreshed while the source works in the same worktree
    /// does not abort Handoff.
    private func revalidateHandoffSourceWorktreeSnapshot(
        _ snapshot: HandoffSourceWorktreeSnapshot,
        sourceTabID: UUID,
        sourceSession: TabSession
    ) throws -> [AgentSessionWorktreeBinding] {
        guard let sourceSessionID = snapshot.sourceSessionID,
              sessions[sourceTabID] === sourceSession,
              sourceSession.activeAgentSessionID == sourceSessionID,
              !sourceSession.worktreeBindingTransitionInProgress,
              !sourceSession.isChangingExecutionLocation,
              !sourceSession.isPreparingInitialWorktree,
              case let .hydrated(currentBindings) = worktreeBindingState(
                  forAgentSessionID: sourceSessionID,
                  tabID: sourceTabID
              ),
              currentBindings.count == snapshot.bindings.count,
              Self.executionRootMappings(currentBindings) == Self.executionRootMappings(snapshot.bindings)
        else {
            throw AgentSessionError.handoffExecutionLocationUnavailable(
                "The source conversation's execution location changed during Handoff. Try again."
            )
        }
        do {
            try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(currentBindings)
        } catch {
            throw AgentSessionError.handoffExecutionLocationUnavailable(
                "The source worktree is no longer available: \(error.localizedDescription)"
            )
        }
        return currentBindings
    }

    /// Installs the captured source mappings on a fresh, never-activated Handoff destination through
    /// the established initial-start transition, which materializes the destination's own projection
    /// ownership before publishing its bindings.
    private func installHandoffDestinationWorktreeBindings(
        _ snapshot: HandoffSourceWorktreeSnapshot,
        sourceTabID: UUID,
        sourceSession: TabSession,
        destinationTabID: UUID,
        destinationSession: TabSession,
        creationHandle: AgentSessionCreationHandle
    ) async throws {
        #if DEBUG
            if let hook = test_beforeHandoffDestinationWorktreeInstall {
                await hook()
            }
        #endif
        try Task.checkCancellation()
        let installBindings = try revalidateHandoffSourceWorktreeSnapshot(
            snapshot,
            sourceTabID: sourceTabID,
            sourceSession: sourceSession
        )
        guard sessions[destinationTabID] === destinationSession,
              let destinationSessionID = destinationSession.activeAgentSessionID,
              destinationSessionID != snapshot.sourceSessionID,
              destinationSession.worktreeBindings.isEmpty
        else {
            throw ExecutionLocationTransitionError.stale
        }
        let stagedHandoff = destinationSession.pendingHandoff
        let destinationBindingToken = destinationSession.currentRestorationBindingToken
        _ = try await transitionWorktreeBindings(
            installBindings,
            forSessionID: destinationSessionID,
            intent: .initialSend,
            creationHandle: creationHandle
        )
        guard sessions[destinationTabID] === destinationSession,
              destinationSession.currentRestorationBindingToken == destinationBindingToken,
              destinationSession.activeAgentSessionID == destinationSessionID,
              destinationSession.worktreeBindings == installBindings
        else {
            throw ExecutionLocationTransitionError.stale
        }
        // The fresh destination has no provider runtime to recover; the transition's resume-recovery
        // staging must never replace the Handoff payload staged for its first send.
        if destinationSession.pendingHandoff != stagedHandoff {
            destinationSession.pendingHandoff = stagedHandoff
            destinationSession.isDirty = true
        }
        guard sessions[destinationTabID] === destinationSession,
              destinationSession.activeAgentSessionID == destinationSessionID,
              destinationSession.worktreeBindings == installBindings
        else {
            throw ExecutionLocationTransitionError.stale
        }
        // The transition awaited; the payload and mappings must still describe the same source.
        _ = try revalidateHandoffSourceWorktreeSnapshot(
            snapshot,
            sourceTabID: sourceTabID,
            sourceSession: sourceSession
        )
    }

    /// Builds a handoff transcript XML from the resolved source transcript using the shared
    /// priority-based budgeting policy from `AgentTranscriptIO.buildForkTranscriptXML`.
    /// Tool calls are dropped first, then intermediate assistant narration, then
    /// system/error context, and finally whole oldest essential turns if needed.
    private func buildForkTranscriptXML(
        from transcript: AgentTranscript,
        upToItemID: UUID? = nil,
        maxTranscriptItems: Int = 200,
        maxToolArgsCharacters: Int = 2000
    ) -> String {
        AgentTranscriptIO.buildForkTranscriptXML(
            from: transcript,
            upToRowID: upToItemID,
            maxTranscriptItems: maxTranscriptItems,
            maxToolArgsCharacters: maxToolArgsCharacters
        )
    }

    /// Compatibility wrapper for callers with a session; resolves historical rows against
    /// the structured transcript rather than the mutable working suffix.
    private func buildForkTranscriptXML(
        from source: TabSession,
        upToItemID: UUID? = nil,
        maxTranscriptItems: Int = 200,
        maxToolArgsCharacters: Int = 2000
    ) -> String {
        guard let transcript = resolvedHandoffSourceTranscript(for: source, upToItemID: upToItemID) else {
            return AgentTranscriptIO.buildForkTranscriptXML(
                from: .empty,
                upToRowID: nil,
                maxTranscriptItems: maxTranscriptItems,
                maxToolArgsCharacters: maxToolArgsCharacters
            )
        }
        return buildForkTranscriptXML(
            from: transcript,
            upToItemID: upToItemID,
            maxTranscriptItems: maxTranscriptItems,
            maxToolArgsCharacters: maxToolArgsCharacters
        )
    }

    /// Builds the file contents block for the fork payload.
    /// If the selection token count exceeds the cap, falls back to the formatted
    /// selection reply summary (same format as the manage_selection tool response).
    @MainActor
    private func buildForkFileContentsBlock(
        selection: StoredSelection,
        tokenCap: Int,
        lookupContext: WorkspaceLookupContext,
        overTokenCapSummaryWillBegin: (() async -> Void)? = nil
    ) async -> String {
        guard let promptManager else { return "" }
        let tokenCounter = promptManager.tokenCountingViewModel
        tokenCounter.suspendAutomaticRecounts()
        defer { tokenCounter.resumeAutomaticRecounts() }

        return await AgentProviderContextBuilder.forkFileContentsBlock(
            selection: selection,
            tokenCap: tokenCap,
            store: promptManager.workspaceFileContextStore,
            lookupContext: lookupContext,
            overTokenCapSummaryProvider: { [weak self] selection, lookupContext, presentation in
                guard let self, let mcp = mcpServer else { return nil }
                let reply = await mcp.buildBorrowedTabSelectionReply(
                    codemapPresentation: presentation,
                    from: selection,
                    includeBlocks: false,
                    display: .relative,
                    lookupContext: lookupContext
                )
                let summary = ToolOutputFormatter.formatSelectionReplyToString(reply)
                return """
                <selection_summary>
                \(summary)
                </selection_summary>
                """
            },
            overTokenCapSummaryWillBegin: overTokenCapSummaryWillBegin
        )
    }
}

// MARK: - AgentWorkspaceSessionIndexStoreDelegate

@MainActor
extension AgentModeViewModel: AgentWorkspaceSessionIndexStoreDelegate {
    var activeWorkspaceIDForSessionIndexOwnership: UUID? {
        #if DEBUG
            if let test_activeWorkspaceIDForSessionIndexOverride {
                return test_activeWorkspaceIDForSessionIndexOverride
            }
        #endif
        return workspaceManager?.activeWorkspaceID ?? lastKnownWorkspaceSnapshot?.id
    }

    var activeWorkspaceIDForWorkspaceUnloadValidation: UUID? {
        workspaceManager?.activeWorkspaceID
    }

    var enforcesActiveWorkspaceIDForSessionIndexOwnership: Bool {
        #if DEBUG
            if test_activeWorkspaceIDForSessionIndexOverride != nil {
                return true
            }
        #endif
        return workspaceManager != nil
    }

    func makeSidebarRestoreBaseline(
        for workspace: WorkspaceModel,
        owner: SessionIndexOwner,
        now: Date,
        calendar: Calendar
    ) -> AgentSidebarRestoreBaseline {
        AgentModeSidebarSessionBuilder.makeRestoreBaseline(
            for: persistedSidebarTabs(for: workspace),
            owner: owner,
            now: now,
            calendar: calendar
        )
    }

    func sessionIndexStore(
        _ store: AgentWorkspaceSessionIndexStore,
        didChangeStateWithReason reason: SessionIndexStateChangeReason
    ) {
        switch reason {
        case .sessionIndex:
            rebuildAgentSessionLinkSubagentCensus()
            syncSidebarUIState(refresh: true, reason: .sessionIndex)
        case .sessionMetadata:
            syncSidebarUIState(refresh: true, reason: .sessionIndex)
        case .sortDates:
            syncSidebarUIState(refresh: true, reason: .sortDates)
        case .sessionList:
            syncSidebarUIState(refresh: true, reason: .sessionList)
        case .restoreProjection:
            #if DEBUG
                restorePerfRecorder.event(
                    "sidebarRestore.projectionChanged",
                    fields: [
                        "windowID": "\(windowID)",
                        "baselineReleased": "\(store.sidebarRestoreBaseline == nil)",
                        "ready": "\(store.sessionListCacheReady)"
                    ]
                )
            #endif
            rebuildAgentSessionLinkSubagentCensus()
            syncSidebarUIState(refresh: true, reason: .restoreProjection)
        }
    }
}

// MARK: - WorkspaceSwitchSessionProviderDelegate

@MainActor
extension AgentModeViewModel: WorkspaceSwitchSessionProviderDelegate {
    func teardownMCPControlForDiscardedSession(
        _ session: TabSession,
        cleanupSessionStore: Bool,
        publishChanges: Bool,
        deactivateLiveControlContext: Bool
    ) async {
        await teardownMCPControl(
            for: session,
            cleanupSessionStore: cleanupSessionStore,
            publishChanges: publishChanges,
            deactivateLiveControlContext: deactivateLiveControlContext
        )
    }

    func cleanupMCPRunRoutingForDiscardedSession(
        boundSessionID: UUID?,
        liveSession: TabSession,
        explicitRunID: UUID?,
        reason: String
    ) async {
        await cleanupLegacyMCPRunRoutingIfPresent(
            boundSessionID: boundSessionID,
            liveSession: liveSession,
            explicitRunID: explicitRunID,
            reason: reason
        )
    }
}

extension AgentModeViewModel {
    func closeOracleBackgroundWindowAdmission() {
        runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).closeOracleBackgroundAdmission()
    }

    func joinOracleBackgroundWindowDrain() async {
        await runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).joinOracleBackgroundDrain()
    }
}

@MainActor
struct OracleBackgroundCaller {
    let window: WindowState
    let session: AgentTabSession
    let owner: OracleBackgroundInvocationRegistry.Owner
    let runID: UUID
    let bindingTransitionGeneration: UInt64
    let stopFence: AgentRunStartStopFence

    var isCurrent: Bool {
        !window.isClosing && !WindowStatesManager.shared.isTerminating && !window.workspaceManager.isSwitchingWorkspace
            && !session.bindingTransitionInProgress && !session.worktreeBindingTransitionInProgress && !session.isChangingExecutionLocation
            && !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: owner.binding.sessionID)
            && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: owner.binding.sessionID)
            && window.workspaceManager.activeWorkspaceID == owner.workspaceID
            && window.agentModeViewModel.session(for: owner.binding.tabID, createIfNeeded: false) === session
            && session.persistentSessionBindingIdentity == owner.binding
    }

    var admitsStart: Bool {
        isCurrent && session.bindingTransitionGeneration == bindingTransitionGeneration
            && session.runID == runID && session.runState.isActive && stopFence.permitsStart(of: session)
    }
}

extension MCPOracleToolService {
    func backgroundCaller(args: [String: Value], invocation: ToolInvocationContext, tool: String) async throws -> OracleBackgroundCaller? {
        guard let connectionID = invocation.connectionID, await liveRunPurpose(connectionID) == .agentModeRun else { return nil }
        guard let context = try? await requireCurrentTabContext(tool),
              let tabID = try? await resolveTabIDForAgentMode(args, connectionID),
              let window = try? requireTargetWindow()
        else { return nil }
        guard context.tabID == tabID, let workspaceID = context.workspaceID,
              window.workspaceManager.activeWorkspaceID == workspaceID,
              let sessionID = context.activeAgentSessionID, let runID = context.runID,
              let session = window.agentModeViewModel.session(for: tabID, createIfNeeded: false),
              session.activeAgentSessionID == sessionID, session.runID == runID,
              session.permitsBoundOperationAndSave, !session.bindingTransitionInProgress,
              let binding = session.persistentSessionBindingIdentity,
              session.authoritativeHydratedBinding == binding,
              session.authoritativeHydratedBindingTransitionGeneration == session.bindingTransitionGeneration
        else { return nil }
        let owner = OracleBackgroundInvocationRegistry.Owner(workspaceID: workspaceID, binding: binding)
        return OracleBackgroundCaller(window: window, session: session, owner: owner, runID: runID, bindingTransitionGeneration: session.bindingTransitionGeneration, stopFence: .init(session: session))
    }
}
