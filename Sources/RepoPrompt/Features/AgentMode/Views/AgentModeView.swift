import Combine
import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptWorkspaceContext
import SwiftUI

extension EnvironmentValues {
    @Entry var handoffOmittedImageCount: Binding<Int> = .constant(0)
}

/// Agent Mode view - a chat-style interface for long-running agent interactions
/// with per-tab session management, markdown message rendering, and tool call display
struct AgentModeView: View {
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    @Environment(\.repoPromptFontScalePreset) private var fontPreset
    let windowState: WindowState
    let agentModeVM: AgentModeViewModel
    let promptManager: PromptViewModel
    private let workspaceManager: WorkspaceManagerViewModel

    private let sharedSession: AgentWindowSessionStore
    @State private var navigationController: AgentModeNavigationController
    private let rootsSidebarStore: AgentWorkspaceRootsSidebarStore
    @State private var currentTabID: UUID?
    @State private var activeWorkspaceID: UUID?
    @State private var containerWidthBucket: CGFloat = 1200
    @State private var omittedHandoffImageCount = 0

    init(
        windowState: WindowState,
        agentModeVM: AgentModeViewModel,
        promptManager: PromptViewModel
    ) {
        self.windowState = windowState
        self.agentModeVM = agentModeVM
        self.promptManager = promptManager
        workspaceManager = windowState.workspaceManager

        sharedSession = agentModeVM.ui.sharedSession
        _navigationController = State(initialValue: AgentModeNavigationController())
        _currentTabID = State(initialValue: promptManager.activeComposeTabID)
        _activeWorkspaceID = State(initialValue: windowState.workspaceManager.activeWorkspace?.id)
        rootsSidebarStore = agentModeVM.ui.rootsSidebarStore {
            AgentWorkspaceRootsSidebarStore(
                rootProjections: { windowState.workspaceFilesViewModel.visibleRootShellProjections },
                rootChanges: windowState.workspaceFilesViewModel.rootShellProjectionsChangedPublisher,
                gitContextLookup: { promptManager.gitViewModel.gitWorktreeContext(forStandardizedRootPath: $0) },
                gitContextChanges: promptManager.gitViewModel.gitWorktreeContextChanges,
                codemapStatusLookup: { windowState.workspaceFilesViewModel.codemapRootStatus(rootID: $0) },
                codemapStatusChanges: windowState.workspaceFilesViewModel.codemapRootStatusesChangedPublisher,
                setCodemapSuspended: { rootID, suspended in
                    await windowState.workspaceFilesViewModel.setCodemapGenerationSuspended(
                        rootID: rootID,
                        suspended: suspended
                    )
                },
                retryCodemapGraphIndex: { rootID in
                    await windowState.workspaceFilesViewModel.prioritizeCodemapGraphIndexNow(rootID: rootID)
                },
                workspaceManager: windowState.workspaceManager,
                windowID: windowState.windowID
            )
        }
    }

    var body: some View {
        #if DEBUG
            let _ = perfRecorder.increment("ui.body.agentModeRoot")
        #endif
        content
            .environment(\.agentSessionLinkPresentationVM, agentModeVM)
            .environment(\.handoffOmittedImageCount, $omittedHandoffImageCount)
            .alert("Handoff completed", isPresented: Binding(
                get: { omittedHandoffImageCount > 0 },
                set: { if !$0 { omittedHandoffImageCount = 0 } }
            )) {
                Button("OK", role: .cancel) { omittedHandoffImageCount = 0 }
            } message: {
                Text("\(omittedHandoffImageCount) unavailable image(s) could not be copied. The new chat is ready; conversation history is unchanged.")
            }
    }

    /// Both properties publish in willSet. Read the committed workspace index on
    /// the main queue instead of retaining or scanning every published catalog.
    static func activeWorkspaceIDs(in manager: WorkspaceManagerViewModel) -> AnyPublisher<UUID?, Never> {
        Publishers.Merge(
            manager.events.activeWorkspaceIDChanges.map { _ in () },
            manager.events.workspacesChanges.map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .map { [weak manager] _ in manager?.activeWorkspace?.id }
        .removeDuplicates()
        .eraseToAnyPublisher()
    }

    private static func quantizedContainerWidth(_ width: CGFloat) -> CGFloat {
        guard width.isFinite, width > 0 else { return 1200 }
        return max(320, (width / 16).rounded(.down) * 16)
    }

    private var content: some View {
        @Bindable var navigationController = navigationController
        let sidebarMinWidth = AgentSidebarSizing.minWidth(for: fontPreset)
        let sidebarMaxWidth = AgentSidebarSizing.resolvedMaxWidth(for: containerWidthBucket, preset: fontPreset)
        let sidebarIdealWidth = AgentSidebarSizing.resolvedIdealWidth(for: containerWidthBucket, preset: fontPreset)

        return NavigationSplitView(
            columnVisibility: $navigationController.columnVisibility,
            preferredCompactColumn: $navigationController.preferredColumn
        ) {
            // Sidebar column: Sessions list
            AgentModeSessionsSidebarView(
                rootsStore: rootsSidebarStore,
                agentModeVM: agentModeVM,
                sidebarUI: agentModeVM.ui.sessionSidebar,
                promptManager: promptManager,
                apiSettingsVM: windowState.apiSettingsViewModel,
                currentTabID: currentTabID,
                activeWorkspaceID: activeWorkspaceID,
                onManageWorkspaces: {
                    NotificationCenter.default.post(
                        name: .showManageWorkspacesTab,
                        object: nil,
                        userInfo: ["windowID": windowState.windowID]
                    )
                },
                onNewSession: {
                    navigationController.requestNewSession(agentModeVM: agentModeVM)
                }
            )
            .navigationSplitViewColumnWidth(
                min: sidebarMinWidth,
                ideal: sidebarIdealWidth,
                max: sidebarMaxWidth
            )
        } detail: {
            if let blocked = sharedSession.unavailableTabID, blocked == currentTabID {
                ContentUnavailableView("Session unavailable", systemImage: "text.bubble")
            } else if let projection = sharedSession.current, projection.tabID == currentTabID {
                AgentSharedSessionView(
                    projection: projection, transcript: projection.transcript, windowID: windowState.windowID, draft: projection.draft
                )
                .id(projection.id)
            } else {
                #if DEBUG
                    AgentModeDetailWithSidebarView(
                        agentModeVM: agentModeVM,
                        runtimeVM: agentModeVM.ui.runtimeMetrics.runtimeVM,
                        statusPillsUI: agentModeVM.ui.statusPills,
                        contextBuilderAgentVM: windowState.contextBuilderAgentViewModel,
                        oracleViewModel: windowState.oracleViewModel,
                        promptManager: promptManager,
                        workspaceSearchService: windowState.workspaceSearchService,
                        selectionCoordinator: windowState.selectionCoordinator,
                        stressHarness: windowState.agentChatStressHarness,
                        windowID: windowState.windowID,
                        currentTabID: currentTabID,
                        codexManagedLoginAction: codexManagedLoginAction
                    )
                    .modifier(AgentWindowFocusEnvironmentModifier(windowState: windowState))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                #else
                    AgentModeDetailWithSidebarView(
                        agentModeVM: agentModeVM,
                        runtimeVM: agentModeVM.ui.runtimeMetrics.runtimeVM,
                        statusPillsUI: agentModeVM.ui.statusPills,
                        contextBuilderAgentVM: windowState.contextBuilderAgentViewModel,
                        oracleViewModel: windowState.oracleViewModel,
                        promptManager: promptManager,
                        workspaceSearchService: windowState.workspaceSearchService,
                        selectionCoordinator: windowState.selectionCoordinator,
                        windowID: windowState.windowID,
                        currentTabID: currentTabID,
                        codexManagedLoginAction: codexManagedLoginAction
                    )
                    .modifier(AgentWindowFocusEnvironmentModifier(windowState: windowState))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                #endif
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { proxy in
            Self.quantizedContainerWidth(proxy.size.width)
        } action: { bucket in
            containerWidthBucket = bucket
        }
        .onChange(of: promptManager.activeComposeTabID, initial: true) { _, tabID in
            if currentTabID != tabID {
                currentTabID = tabID
            }
        }
        .onReceive(Self.activeWorkspaceIDs(in: workspaceManager)) { workspaceID in
            if activeWorkspaceID != workspaceID {
                activeWorkspaceID = workspaceID
            }
        }
        .onAppear {
            let liveTabID = promptManager.activeComposeTabID
            if currentTabID != liveTabID {
                currentTabID = liveTabID
            }
            let liveWorkspaceID = workspaceManager.activeWorkspace?.id
            if activeWorkspaceID != liveWorkspaceID {
                activeWorkspaceID = liveWorkspaceID
            }
            navigationController.onAppear(
                isEmptyWorkspace: liveWorkspaceID == nil,
                windowState: windowState,
                agentModeVM: agentModeVM
            )
        }
        .onDisappear {
            navigationController.onDisappear(windowState: windowState, agentModeVM: agentModeVM)
        }
        .onChange(of: navigationController.columnVisibility, initial: true) { _, visibility in
            windowState.setAgentSidebarCollapsed(visibility == .detailOnly)
        }
        .onChange(of: activeWorkspaceID == nil) { _, isEmpty in
            navigationController.onWorkspaceModeChanged(
                isEmptyWorkspace: isEmpty,
                windowState: windowState,
                agentModeVM: agentModeVM
            )
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .toggleRepoPromptNavigationSidebar)
        ) { note in
            if let id = note.userInfo?["windowID"] as? Int,
               id == windowState.windowID,
               workspaceManager.activeWorkspace != nil
            {
                toggleAgentSessionSidebar()
            }
        }
    }

    private func toggleAgentSessionSidebar() {
        withAnimation(.easeInOut(duration: 0.2)) {
            if navigationController.columnVisibility == .detailOnly {
                navigationController.columnVisibility = .all
            } else {
                navigationController.columnVisibility = .detailOnly
            }
        }
    }

    private var codexManagedLoginAction: CodexManagedLoginAction {
        CodexManagedLoginAction(
            ownerID: ObjectIdentifier(windowState.apiSettingsViewModel),
            browser: { openURL in
                try await windowState.apiSettingsViewModel.startCodexManagedChatgptLogin(openURL: openURL)
            },
            deviceCode: { presentDeviceCode in
                try await windowState.apiSettingsViewModel.startCodexManagedChatgptDeviceCodeLogin(
                    presentDeviceCode: presentDeviceCode
                )
            }
        )
    }
}

// Sidebar views extracted to Components/AgentSessionsSidebarView.swift
// Transcript scroll types extracted to Components/AgentTranscriptScrollTypes.swift

struct AgentModeChatDetailView: View {
    let agentModeVM: AgentModeViewModel
    let transcriptUI: AgentTranscriptUIStore
    let runInteractionUI: AgentRunInteractionUIStore
    let statusPillsUI: AgentStatusPillsUIStore
    let openContextDrawerFiles: () -> Void
    let contextBuilderAgentVM: ContextBuilderAgentViewModel
    let isContextBuilderQuestionPresented: Bool
    let oracleViewModel: OracleViewModel
    let promptManager: PromptViewModel
    let workspaceSearchService: WorkspaceSearchService
    let selectionCoordinator: WorkspaceSelectionCoordinator
    #if DEBUG
        let stressHarness: AgentChatStressHarness?
    #endif
    let runtimeVM: AgentRuntimeSidebarViewModel
    let windowID: Int
    let currentTabID: UUID?
    let codexManagedLoginAction: CodexManagedLoginAction
    @Environment(\.agentWindowIsFocused) var agentWindowIsFocused
    @Environment(\.repoPromptFontScalePreset) var fontPreset

    // MARK: - Consolidated Scroll State

    @State var scrollViewState = AgentTranscriptScrollViewState()
    @State var transcriptScrollerStyle = NSScroller.preferredScrollerStyle
    @State var lastPresentedPendingSendByTab: [UUID: UUID] = [:]
    @StateObject var scrollEngine = AgentTranscriptScrollEngine()
    @StateObject var transcriptTabPool = AppKitTranscriptTabPool()

    /// Non-grouped state
    @State var resetTextFieldTrigger = false
    // Held without observation so drag updates re-render only the overlay, not the pane.
    @State var attachmentDropController = AgentAttachmentDropController()
    @State var isTranscriptWindowExpanded = false

    // MARK: - Computed Shims (bridge existing references to struct members)

    // These shims bridge existing references to struct members without renaming
    // every call site. They are removed as code migrates to coordinators.

    var presentation: TranscriptPresentationViewState {
        get { scrollViewState.presentation }
        nonmutating set { scrollViewState.presentation = newValue }
    }

    var attachment: FollowAttachmentState {
        get { scrollEngine.attachment }
        nonmutating set {
            scrollEngine.attachment = newValue
            syncScrollOverlayButtons()
        }
    }

    var bottomAffordance: AgentTranscriptBottomAffordanceState {
        get { scrollEngine.bottomAffordance }
        nonmutating set {
            scrollEngine.bottomAffordance = newValue
            syncScrollOverlayButtons()
        }
    }

    func syncScrollOverlayButtons() {
        #if DEBUG
            let showForceDetach = shouldShowStressForceDetachButton
        #else
            let showForceDetach = false
        #endif
        let responseIDs = navigableResponseBlockIDs
        let hasMultipleResponses = responseIDs.count >= 2
        let currentIndex = resolvedNavigationResponseIndex
        let canHopPrevious = hasMultipleResponses && (currentIndex > 0 || hasLoadableOlderHistory)
        let canHopNext = hasMultipleResponses && (currentIndex < responseIDs.count - 1 || !isNearBottom)
        let hasFoldedContent = hasFoldedTranscriptContent
        scrollEngine.scrollOverlayButtonStore.update(
            showScrollToBottom: shouldShowScrollToBottomButton,
            showScrollToTop: shouldShowScrollToTopButton,
            canHopToPreviousResponse: canHopPrevious,
            canHopToNextResponse: canHopNext,
            hasExpandableToolContent: hasExpandableToolContent || hasFoldedContent,
            areToolsBulkFolded: hasFoldedContent,
            showStressForceDetach: showForceDetach
        )
    }

    var pinnedMaintenance: PinnedMaintenanceState {
        get { scrollEngine.pinnedMaintenance }
        nonmutating set { scrollEngine.pinnedMaintenance = newValue }
    }

    var smoothSend: SmoothSendEnvelopeState {
        get { scrollEngine.smoothSend }
        nonmutating set { scrollEngine.smoothSend = newValue }
    }

    var rehydrate: RehydrateRestoreState {
        get { scrollEngine.rehydrate }
        nonmutating set { scrollEngine.rehydrate = newValue }
    }

    var detachedRebase: DetachedRebaseCaptureState {
        get { scrollEngine.detachedRebase }
        nonmutating set { scrollEngine.detachedRebase = newValue }
    }

    var userScroll: UserScrollInteractionState {
        get { scrollEngine.userScroll }
        nonmutating set { scrollEngine.userScroll = newValue }
    }

    var bottomScrollOutcome: BottomScrollOutcomeState {
        get { scrollEngine.bottomScrollOutcome }
        nonmutating set { scrollEngine.bottomScrollOutcome = newValue }
    }

    @State var pendingBottomReveal: PendingBottomReveal?

    var programmaticScrollGate: ProgrammaticScrollGate {
        get { scrollEngine.programmaticScrollGate }
        nonmutating set { scrollEngine.programmaticScrollGate = newValue }
    }

    // 2a: TranscriptPresentationViewState shims
    var scrollMetrics: AgentTranscriptScrollMetrics {
        scrollEngine.scrollMetrics
    }

    var legacyIsNearBottom: Bool {
        get { presentation.legacyIsNearBottom }
        nonmutating set {
            guard newValue != legacyIsNearBottom else { return }
            presentation.legacyIsNearBottom = newValue
            syncScrollOverlayButtons()
        }
    }

    var didChatChange: Bool {
        get { scrollEngine.rehydrate.didChatChange }
        nonmutating set { scrollEngine.rehydrate.didChatChange = newValue }
    }

    var transcriptScrollResetRevision: Int {
        get { presentation.transcriptScrollResetRevision }
        nonmutating set { presentation.transcriptScrollResetRevision = newValue }
    }

    var activationRepaintRemountKey: AgentTranscriptRehydrateRetryKey? {
        get { scrollEngine.rehydrate.activationRepaintRemountKey }
        nonmutating set { scrollEngine.rehydrate.activationRepaintRemountKey = newValue }
    }

    var activationRepaintRemountCount: Int {
        get { scrollEngine.rehydrate.activationRepaintRemountCount }
        nonmutating set { scrollEngine.rehydrate.activationRepaintRemountCount = newValue }
    }

    var composerBottomInset: CGFloat {
        get { presentation.composerBottomInset }
        nonmutating set { presentation.composerBottomInset = newValue }
    }

    var transcriptBottomClearance: CGFloat {
        get { presentation.transcriptBottomClearance }
        nonmutating set { presentation.transcriptBottomClearance = newValue }
    }

    var showCompressedHistory: Bool {
        get { presentation.showCompressedHistory }
        nonmutating set { presentation.showCompressedHistory = newValue }
    }

    var pendingCompressionRestoreStrategy: AgentTranscriptCompressionRestoreStrategy? {
        get { scrollEngine.pendingCompressionRestoreStrategy }
        nonmutating set { scrollEngine.pendingCompressionRestoreStrategy = newValue }
    }

    var transcriptDisclosureTabID: UUID? {
        transcriptPresentation.tabID ?? transcriptSnapshot.currentTabID ?? currentTabID
    }

    var transcriptDisclosureWorkspaceID: UUID? {
        transcriptSnapshot.paneTarget.scope?.owner.workspaceID ?? oracleViewModel.workspaceManager.activeWorkspaceID
    }

    var hasFoldedTranscriptContent: Bool {
        hasLoadableOlderHistory || transcriptUI.disclosures.summary(
            for: transcriptDisclosureTabID, workspaceID: transcriptDisclosureWorkspaceID
        ).hasFoldedContent
    }

    var hasUserInteractedWithScroll: Bool {
        get { scrollEngine.hasUserInteractedWithScroll }
        nonmutating set { scrollEngine.hasUserInteractedWithScroll = newValue }
    }

    var isUserInteractingWithScroll: Bool {
        get { scrollEngine.isUserInteractingWithScroll }
        nonmutating set { scrollEngine.isUserInteractingWithScroll = newValue }
    }

    // 2b: FollowAttachmentState shims
    var isPinnedToLiveBottom: Bool {
        get { attachment.isPinnedToLiveBottom }
        nonmutating set { attachment.isPinnedToLiveBottom = newValue }
    }

    var userDetachedAutoFollow: Bool {
        get { attachment.userDetachedAutoFollow }
        nonmutating set { attachment.userDetachedAutoFollow = newValue }
    }

    var shouldRestorePinnedBottomAfterBlocker: Bool {
        get { attachment.shouldRestorePinnedBottomAfterBlocker }
        nonmutating set { attachment.shouldRestorePinnedBottomAfterBlocker = newValue }
    }

    var manualDetachOverrideUntil: Date? {
        get { attachment.manualDetachOverrideUntil }
        nonmutating set { attachment.manualDetachOverrideUntil = newValue }
    }

    var repinGraceState: RepinGraceState? {
        get { attachment.repinGraceState }
        nonmutating set { attachment.repinGraceState = newValue }
    }

    // 2c: PinnedMaintenanceState shims
    var pinnedBottomMaintenanceGate: WorkItemGate {
        get { pinnedMaintenance.gate }
        nonmutating set { pinnedMaintenance.gate = newValue }
    }

    var pinnedMaintenanceGeneration: UInt64 {
        pinnedMaintenance.generation
    }

    var pendingPinnedMaintenanceRequest: AgentTranscriptPinnedMaintenanceRequest? {
        get { pinnedMaintenance.pendingRequest }
        nonmutating set { pinnedMaintenance.pendingRequest = newValue }
    }

    var deferredPinnedMaintenanceRequestAfterSmoothSend: AgentTranscriptPinnedMaintenanceRequest? {
        get { pinnedMaintenance.deferredRequestAfterSmoothSend }
        nonmutating set { pinnedMaintenance.deferredRequestAfterSmoothSend = newValue }
    }

    var pendingPinnedBottomSource: PinnedBottomRequestSource? {
        get { pendingPinnedMaintenanceRequest?.source }
        nonmutating set {
            guard let newValue else {
                pendingPinnedMaintenanceRequest = nil
                return
            }
            pendingPinnedMaintenanceRequest = pinnedMaintenance.makeRequest(source: newValue)
        }
    }

    var deferredPinnedCorrectionAfterSmoothSend: PinnedBottomRequestSource? {
        get { deferredPinnedMaintenanceRequestAfterSmoothSend?.source }
        nonmutating set {
            guard let newValue else {
                deferredPinnedMaintenanceRequestAfterSmoothSend = nil
                return
            }
            deferredPinnedMaintenanceRequestAfterSmoothSend = pinnedMaintenance.makeRequest(source: newValue)
        }
    }

    var pinnedTranscriptChangeSuppressionUntil: Date? {
        get { pinnedMaintenance.transcriptChangeSuppressionUntil }
        nonmutating set { pinnedMaintenance.transcriptChangeSuppressionUntil = newValue }
    }

    var pinnedIdleTransitionManualDetachUntil: Date? {
        get { pinnedMaintenance.idleTransitionManualDetachUntil }
        nonmutating set { pinnedMaintenance.idleTransitionManualDetachUntil = newValue }
    }

    var lastPinnedBottomRequestAt: Date? {
        get { pinnedMaintenance.lastRequestAt }
        nonmutating set { pinnedMaintenance.lastRequestAt = newValue }
    }

    var lastBottomSettleAt: Date? {
        get { pinnedMaintenance.lastSettleAt }
        nonmutating set { pinnedMaintenance.lastSettleAt = newValue }
    }

    var bottomClearanceSuppressionUntil: Date? {
        get { pinnedMaintenance.bottomClearanceSuppressionUntil }
        nonmutating set { pinnedMaintenance.bottomClearanceSuppressionUntil = newValue }
    }

    var pinnedBottomProtectionUntil: Date? {
        get { pinnedMaintenance.protectionUntil }
        nonmutating set { pinnedMaintenance.protectionUntil = newValue }
    }

    var lastTranscriptChangePinnedMaintenanceRevision: Int? {
        get { pinnedMaintenance.lastTranscriptChangeRevision }
        nonmutating set { pinnedMaintenance.lastTranscriptChangeRevision = newValue }
    }

    // 2d: SmoothSendEnvelopeState shims
    var smoothPinnedSendState: SmoothPinnedSendState? {
        get { smoothSend.state }
        nonmutating set { smoothSend.state = newValue }
    }

    var smoothPinnedSendLaunchGate: WorkItemGate {
        get { smoothSend.launchGate }
        nonmutating set { smoothSend.launchGate = newValue }
    }

    var lastSeenUserMessageID: UUID? {
        get { smoothSend.lastSeenUserMessageID }
        nonmutating set { smoothSend.lastSeenUserMessageID = newValue }
    }

    // 2e: RehydrateRestoreState shims
    var rehydrateRestorePhase: AgentTranscriptRehydrateRestorePhase {
        get { scrollEngine.rehydrate.phase }
        nonmutating set { scrollEngine.rehydrate.phase = newValue }
    }

    var rehydrateLayoutPassToken: UInt64 {
        get { scrollEngine.rehydrate.layoutPassToken }
        nonmutating set { scrollEngine.rehydrate.layoutPassToken = newValue }
    }

    var lastSettledRehydrateRetryKey: AgentTranscriptRehydrateRetryKey? {
        get { scrollEngine.rehydrate.lastSettledRetryKey }
        nonmutating set { scrollEngine.rehydrate.lastSettledRetryKey = newValue }
    }

    var currentRehydrateLayoutSampleKey: AgentTranscriptRehydrateRetryKey? {
        get { scrollEngine.rehydrate.currentLayoutSampleKey }
        nonmutating set { scrollEngine.rehydrate.currentLayoutSampleKey = newValue }
    }

    // 2g: DetachedRebaseCaptureState shims
    var detachedPresentationRevisionCheckToken: UInt64 {
        get { detachedRebase.presentationRevisionCheckToken }
        nonmutating set { detachedRebase.presentationRevisionCheckToken = newValue }
    }

    // 2h: UserScrollInteractionState shims
    var currentUserScrollPhase: AgentTranscriptUserScrollPhase {
        get { userScroll.phase }
        nonmutating set { userScroll.phase = newValue }
    }

    var activeUserScrollSession: AgentTranscriptUserScrollSession? {
        get { userScroll.session }
        nonmutating set { userScroll.session = newValue }
    }

    var lastCompletedUserScrollSession: AgentTranscriptCompletedUserScrollSession? {
        get { userScroll.lastCompletedSession }
        nonmutating set { userScroll.lastCompletedSession = newValue }
    }

    var lastUserScrollIntent: DetachedManualScrollDirection {
        get { userScroll.lastIntent }
        nonmutating set { userScroll.lastIntent = newValue }
    }

    var lastUserScrollIntentAt: Date? {
        get { userScroll.lastIntentAt }
        nonmutating set { userScroll.lastIntentAt = newValue }
    }

    // 2i: BottomScrollOutcomeState shims
    var pendingBottomScrollOutcome: PendingBottomScrollOutcome? {
        get { bottomScrollOutcome.pendingOutcome }
        nonmutating set { bottomScrollOutcome.pendingOutcome = newValue }
    }

    var pendingBottomScrollOutcomeLastLayoutMutationAt: Date? {
        get { bottomScrollOutcome.lastLayoutMutationAt }
        nonmutating set { bottomScrollOutcome.lastLayoutMutationAt = newValue }
    }

    var pendingBottomScrollOutcomeGenerationToken: UInt64 {
        get { bottomScrollOutcome.generationToken }
        nonmutating set { bottomScrollOutcome.generationToken = newValue }
    }

    var deferredPendingBottomScrollOutcomeTask: Task<Void, Never>? {
        get { bottomScrollOutcome.deferredResolveTask }
        nonmutating set { bottomScrollOutcome.deferredResolveTask = newValue }
    }

    #if DEBUG
        var stressTelemetryState: AgentChatStressTelemetryState {
            get { scrollEngine.stressTelemetryState }
            nonmutating set { scrollEngine.stressTelemetryState = newValue }
        }

        var lastTelemetryDistanceToBottom: CGFloat? {
            get { scrollEngine.lastTelemetryDistanceToBottom }
            nonmutating set { scrollEngine.lastTelemetryDistanceToBottom = newValue }
        }

        @State var visibleToolCardRenderStatesByID: [UUID: AgentToolCardRenderState] = [:]
    #endif
    @FocusState var isInputFocused: Bool

    /// Reserved layout height for the running status row.
    /// Keeping this slot stable prevents scroll-jumps when status appears/disappears.
    var runningIndicatorReservedHeight: CGFloat {
        fontPreset.scaledMetric(24)
    }

    static let scrollButtonVisibilityThreshold: CGFloat = 24
    static let detachDistanceThreshold: CGFloat = scrollButtonVisibilityThreshold
    static let repinDistanceThreshold: CGFloat = 18
    static let repinGraceDuration: TimeInterval = 0.9
    static let smoothPinnedSendMaxDuration: TimeInterval = 8.0
    static let stagedSmoothSendStabilizationDelay: TimeInterval = 0.12
    static let pinnedBottomProtectionDuration: TimeInterval = 0.35
    static let pinnedBottomProtectionNearBottomThreshold: CGFloat = 24
    static let bottomBoundDetachedRearmMeaningfulProgressThreshold: CGFloat = 12
    static let actualBottomRepinDistanceThreshold: CGFloat = 1
    static let stagedSmoothSendMinimumAnimationDistance: CGFloat = 64
    static let pinnedTranscriptChangeUpwardIntentLeadWindow: TimeInterval = 0.35
    static let pinnedIdleTransitionManualDetachLeadWindow: TimeInterval = 1.2
    static let pinnedIdleTransitionManualDetachDistanceThreshold: CGFloat = 6
    static let manualDetachOverrideDuration: TimeInterval = 0.75
    static let userScrollIntentFreshnessDuration: TimeInterval = 0.4
    static let manualScrollProgressDistanceThreshold: CGFloat = 8
    static let manualScrollProgressVisibleMinYThreshold: CGFloat = 6
    static let scrollToBottomSuccessDistanceThreshold: CGFloat = scrollButtonVisibilityThreshold
    static let bottomScrollOutcomeLayoutQuietPeriod: TimeInterval = 0.12
    static let bottomScrollOutcomeMaxPendingAge: TimeInterval = 0.75
    static let bottomScrollOutcomeContentHeightMutationThreshold: CGFloat = 2
    static let bottomScrollOutcomeViewportHeightMutationThreshold: CGFloat = 2
    static let restoreScrollResponsivenessSuppressionDuration: TimeInterval = 0.35
    static let rawScrollHistoryAvailabilityEpsilon: CGFloat = 1

    #if DEBUG
        init(
            agentModeVM: AgentModeViewModel,
            transcriptUI: AgentTranscriptUIStore,
            runInteractionUI: AgentRunInteractionUIStore,
            statusPillsUI: AgentStatusPillsUIStore,
            openContextDrawerFiles: @escaping () -> Void,
            contextBuilderAgentVM: ContextBuilderAgentViewModel,
            isContextBuilderQuestionPresented: Bool,
            oracleViewModel: OracleViewModel,
            promptManager: PromptViewModel,
            workspaceSearchService: WorkspaceSearchService,
            selectionCoordinator: WorkspaceSelectionCoordinator,
            stressHarness: AgentChatStressHarness?,
            runtimeVM: AgentRuntimeSidebarViewModel,
            windowID: Int,
            currentTabID: UUID?,
            codexManagedLoginAction: CodexManagedLoginAction
        ) {
            self.agentModeVM = agentModeVM
            self.transcriptUI = transcriptUI
            self.runInteractionUI = runInteractionUI
            self.statusPillsUI = statusPillsUI
            self.openContextDrawerFiles = openContextDrawerFiles
            self.contextBuilderAgentVM = contextBuilderAgentVM
            self.isContextBuilderQuestionPresented = isContextBuilderQuestionPresented
            self.oracleViewModel = oracleViewModel
            self.promptManager = promptManager
            self.workspaceSearchService = workspaceSearchService
            self.selectionCoordinator = selectionCoordinator
            self.stressHarness = stressHarness
            self.runtimeVM = runtimeVM
            self.windowID = windowID
            self.currentTabID = currentTabID
            self.codexManagedLoginAction = codexManagedLoginAction
        }
    #else
        init(
            agentModeVM: AgentModeViewModel,
            transcriptUI: AgentTranscriptUIStore,
            runInteractionUI: AgentRunInteractionUIStore,
            statusPillsUI: AgentStatusPillsUIStore,
            openContextDrawerFiles: @escaping () -> Void,
            contextBuilderAgentVM: ContextBuilderAgentViewModel,
            isContextBuilderQuestionPresented: Bool,
            oracleViewModel: OracleViewModel,
            promptManager: PromptViewModel,
            workspaceSearchService: WorkspaceSearchService,
            selectionCoordinator: WorkspaceSelectionCoordinator,
            runtimeVM: AgentRuntimeSidebarViewModel,
            windowID: Int,
            currentTabID: UUID?,
            codexManagedLoginAction: CodexManagedLoginAction
        ) {
            self.agentModeVM = agentModeVM
            self.transcriptUI = transcriptUI
            self.runInteractionUI = runInteractionUI
            self.statusPillsUI = statusPillsUI
            self.openContextDrawerFiles = openContextDrawerFiles
            self.contextBuilderAgentVM = contextBuilderAgentVM
            self.isContextBuilderQuestionPresented = isContextBuilderQuestionPresented
            self.oracleViewModel = oracleViewModel
            self.promptManager = promptManager
            self.workspaceSearchService = workspaceSearchService
            self.selectionCoordinator = selectionCoordinator
            self.runtimeVM = runtimeVM
            self.windowID = windowID
            self.currentTabID = currentTabID
            self.codexManagedLoginAction = codexManagedLoginAction
        }
    #endif

    @State private var unavailableRemovalTarget: AgentUnavailableTabClose?
    @State private var showsUnavailableRemovalConfirmation = false
    @State private var unavailableRemovalNotice = ""
    @State private var showsUnavailableRemovalNotice = false

    func requestUnavailableTabRemoval(_ session: AgentTabSession, retry: AgentTranscriptRetryTarget? = nil) {
        Task {
            let target = await agentModeVM.prepareUnavailableTabClose(for: session, retry: retry)
            guard agentModeVM.currentTabID == session.tabID, agentModeVM.sessions[session.tabID] === session else { return }
            guard let target else {
                unavailableRemovalNotice = "Couldn’t verify that this tab can close safely. Check for drafts or active work in Chat and Context Builder, then try again."
                showsUnavailableRemovalNotice = true
                return
            }
            unavailableRemovalTarget = target
            showsUnavailableRemovalConfirmation = true
        }
    }

    private func confirmUnavailableTabRemoval(_ close: AgentUnavailableTabClose) {
        unavailableRemovalTarget = nil
        Task {
            switch await agentModeVM.removeUnavailableTab(close.target, savedChatProof: close.chatProof) {
            case .removed:
                return
            case .refused:
                unavailableRemovalNotice = "The tab changed or has work that would be lost. Review it before removing it."
            case .workspaceSaveUnconfirmed:
                unavailableRemovalNotice = "The workspace save could not be confirmed. Check whether the tab is still present."
            }
            showsUnavailableRemovalNotice = true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if case .unavailable(_, .some) = transcriptSnapshot.panePresentation {
                // The empty pane owns recovery actions when it has a qualified retry.
                EmptyView()
            } else if let currentTabID,
                      let restorationBanner = agentModeVM.ui.sessionBanners.banners(for: currentTabID)?.restoration,
                      let expectedSession = agentModeVM.observedSession(for: currentTabID),
                      restorationBanner.target.matches(expectedSession)
            {
                AgentSessionRestorationRecoveryView(
                    banner: restorationBanner,
                    expectedSession: expectedSession,
                    viewModel: agentModeVM,
                    onRemove: {
                        guard agentModeVM.sessions[currentTabID] === expectedSession,
                              restorationBanner.target.matches(expectedSession) else { return }
                        requestUnavailableTabRemoval(expectedSession)
                    }
                )
            }
            // Main content area with floating input bar
            ZStack(alignment: .bottom) {
                // Background layer: scroll view + fixed spacer for the base bar
                VStack(spacing: 0) {
                    chatTranscript
                    Color.clear
                        .frame(height: baseInputBarHeight)
                }

                // Floating input bar isolated behind Equatable so transcript delta publishes
                // do not re-evaluate AgentComposerView/ComposerChrome on every stream flush.
                AgentIsolatedInputBar(
                    agentModeVM: agentModeVM,
                    composerUI: agentModeVM.ui.composer,
                    statusPillsUI: agentModeVM.ui.statusPills,
                    openContextDrawerFiles: openContextDrawerFiles,
                    oracleViewModel: oracleViewModel,
                    promptManager: promptManager,
                    workspaceSearchService: workspaceSearchService,
                    selectionCoordinator: selectionCoordinator,
                    runtimeVM: runtimeVM,
                    windowID: windowID,
                    currentTabID: currentTabID,
                    resetTextFieldTrigger: $resetTextFieldTrigger,
                    resetTextFieldValue: resetTextFieldTrigger,
                    composerBottomInset: Binding(
                        get: { composerBottomInset },
                        set: { composerBottomInset = $0 }
                    ),
                    transcriptBottomClearance: Binding(
                        get: { transcriptBottomClearance },
                        set: { transcriptBottomClearance = $0 }
                    ),
                    isFocused: _isInputFocused
                )
                .equatable()
            }
            .frame(maxHeight: .infinity)
            .overlay {
                AgentAttachmentDropOverlay(controller: attachmentDropController)
            }
            .onDrop(of: AgentAttachmentPaneDropDelegate.acceptedTypes, delegate: attachmentPaneDropDelegate)
            .environment(\.agentAttachmentDropController, attachmentDropController)
            .environment(\.agentAttachmentDropHandler, attachmentPaneDropDelegate.performDrop(pasteboard:))
        }
        .alert(
            unavailableRemovalTarget?.target.archiving == true ? "Archive this tab?" : "Remove this tab from the workspace?",
            isPresented: $showsUnavailableRemovalConfirmation,
            presenting: unavailableRemovalTarget
        ) { close in
            Button("Cancel", role: .cancel) { unavailableRemovalTarget = nil }
            Button(close.target.archiving ? "Archive Tab" : "Remove Tab") { confirmUnavailableTabRemoval(close) }
        } message: { close in
            if close.target.archiving {
                Text("This tab has saved chats. Archiving removes it from the active list and keeps those chats with the tab in Archived.")
            } else {
                Text("This won't delete any saved conversation files or revoke oversight links.")
            }
        }
        .alert("Close Unavailable Tab", isPresented: $showsUnavailableRemovalNotice) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(unavailableRemovalNotice)
        }
    }

    var attachmentPaneDropDelegate: AgentAttachmentPaneDropDelegate {
        let tabID = currentTabID
        let agentModeVM = agentModeVM
        return AgentAttachmentPaneDropDelegate(
            controller: attachmentDropController,
            currentTabID: { tabID },
            prepareAttach: { tabID in
                let attach = agentModeVM.prepareAttachmentIntake(tabID: tabID)
                let hold = agentModeVM.sessions[tabID]?.beginDraftAttachmentIntake()
                return { urls, failures in
                    defer { hold?.cancel() }
                    await attach(urls, failures)
                }
            }
        )
    }

    // MARK: - Chat Transcript
}

/// A failed restore must remain visible and recoverable without overwriting its original identity.
private struct AgentSessionRestorationRecoveryView: View {
    let banner: AgentSessionBannerUIStore.RestorationBanner
    let expectedSession: AgentTabSession
    let viewModel: AgentModeViewModel
    let onRemove: () -> Void

    var body: some View {
        switch banner.kind {
        case .missingPayload, .restorationFailed, .restorationInterrupted:
            let recoveryMessage = switch banner.kind {
            case .missingPayload:
                "This session's saved conversation is unavailable. Its identity has been preserved."
            case .restorationFailed:
                "This session could not be restored. Its saved data has not been replaced."
            default:
                "This session's restoration was interrupted. Its saved data has not been replaced."
            }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(recoveryMessage)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Menu("Recovery") {
                    Button("Retry Loading") {
                        Task {
                            guard viewModel.sessions[banner.target.tabID] === expectedSession,
                                  banner.target.matches(expectedSession) else { return }
                            await viewModel.retrySessionRestoration(tabID: expectedSession.tabID, expectedSession: expectedSession)
                        }
                    }
                    if banner.kind == .missingPayload {
                        Button("Close Tab…", action: onRemove)
                    }
                    Button("New Session") {
                        Task { await viewModel.openNewAgentComposer() }
                    }
                }
                .fixedSize()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.orange.opacity(0.1), ignoresSafeAreaEdges: [])
        case .creationReadyToPersist:
            recoveryRow("Couldn’t save this chat.", actionTitle: "Retry Saving") {
                guard viewModel.sessions[banner.target.tabID] === expectedSession,
                      banner.target.matches(expectedSession),
                      let handle = viewModel.captureSessionCreationRetry(for: expectedSession) else { return }
                Task { await viewModel.retrySessionInitialSave(handle) }
            }
        case let .creationFailed(message):
            recoveryRow(message, actionTitle: "New Session") {
                Task { await viewModel.openNewAgentComposer() }
            }
        }
    }

    private func recoveryRow(_ message: String, actionTitle: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Text(message).font(.callout)
            Spacer(minLength: 8)
            Button(actionTitle, action: action)
        }
        .padding(12)
        .background(Color.orange.opacity(0.1), ignoresSafeAreaEdges: [])
    }
}

/// Equatable firewall around `AgentInputBar` so streaming `transcriptUI` publishes in
/// `AgentModeChatDetailView` do not re-evaluate `AgentComposerView` / `ComposerChrome`.
@MainActor
private struct AgentIsolatedInputBar: View, @MainActor Equatable {
    let agentModeVM: AgentModeViewModel
    let composerUI: AgentComposerUIStore
    let statusPillsUI: AgentStatusPillsUIStore
    let openContextDrawerFiles: () -> Void
    let oracleViewModel: OracleViewModel
    let promptManager: PromptViewModel
    let workspaceSearchService: WorkspaceSearchService
    let selectionCoordinator: WorkspaceSelectionCoordinator
    let runtimeVM: AgentRuntimeSidebarViewModel
    let windowID: Int
    let currentTabID: UUID?
    let resetTextFieldTrigger: Binding<Bool>
    let resetTextFieldValue: Bool
    let composerBottomInset: Binding<CGFloat>
    let transcriptBottomClearance: Binding<CGFloat>
    let isFocused: FocusState<Bool>

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agentModeVM === rhs.agentModeVM
            && lhs.composerUI === rhs.composerUI
            && lhs.statusPillsUI === rhs.statusPillsUI
            && lhs.oracleViewModel === rhs.oracleViewModel
            && lhs.promptManager === rhs.promptManager
            && lhs.workspaceSearchService === rhs.workspaceSearchService
            && lhs.selectionCoordinator === rhs.selectionCoordinator
            && lhs.runtimeVM === rhs.runtimeVM
            && lhs.windowID == rhs.windowID
            && lhs.currentTabID == rhs.currentTabID
            && lhs.resetTextFieldValue == rhs.resetTextFieldValue
    }

    var body: some View {
        AgentInputBar(
            agentModeVM: agentModeVM,
            composerUI: composerUI,
            statusPillsUI: statusPillsUI,
            openContextDrawerFiles: openContextDrawerFiles,
            oracleViewModel: oracleViewModel,
            promptManager: promptManager,
            workspaceSearchService: workspaceSearchService,
            selectionCoordinator: selectionCoordinator,
            runtimeVM: runtimeVM,
            windowID: windowID,
            currentTabID: currentTabID,
            resetTextFieldTrigger: resetTextFieldTrigger,
            composerBottomInset: composerBottomInset,
            transcriptBottomClearance: transcriptBottomClearance,
            isFocused: isFocused
        )
    }
}

/// Keeps window focus observation scoped to the detail environment so focus/blur
/// transitions do not invalidate `AgentModeView` or `NavigationSplitView`.
@MainActor
private struct AgentWindowFocusEnvironmentModifier: ViewModifier {
    #if DEBUG
        @Environment(\.agentModePerfRecorder) private var perfRecorder
    #endif
    let chrome: WindowChromePresentation

    init(windowState: WindowState) {
        chrome = windowState.chromePresentation
    }

    func body(content: Content) -> some View {
        #if DEBUG
            let _ = perfRecorder.increment("ui.body.agentWindowFocus")
        #endif
        content
            .environment(\.agentWindowIsFocused, chrome.isCurrentlyFocused)
    }
}
