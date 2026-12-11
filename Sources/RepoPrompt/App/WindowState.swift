import AppKit
import Combine
import Foundation
import os
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

/// Holds all of the per-window managers/services.
/// Each new window in the app gets a fresh instance of WindowState.
@MainActor
class WindowState: ObservableObject {
    // MARK: - Shared Services

    /// Single shared MCP service instance across all windows
    static let sharedMCPService = AppGlobalMCPServiceComposition.transport

    // MARK: - Window identification

    static let mainWindowTabbingIdentifier: NSWindow.TabbingIdentifier = "com.repoprompt.main"

    static var windowCounter: Int {
        MCPRouteIdentityAllocator.latestWindowID
    }

    static func allocateWindowID() -> Int {
        MCPRouteIdentityAllocator.allocateWindowID()
    }

    #if DEBUG
        static func reserveWindowIDForTesting() -> Int {
            allocateWindowID()
        }
    #endif

    let windowID: Int

    /// Why this window was created (`nil` for SwiftUI's own launch/reopen window).
    let openIntent: MainWindowOpenIntent?

    /// Pending frame/tab-group restoration applied as soon as `nsWindow` (and any tab host) attaches.
    var pendingRestorePlacement: WindowRestorePlacementPlanner.Placement?

    /// Snapshot-relative tab order recorded when restoring into a native tab group.
    var restoredTabOrderIndex: Int?

    @Published var kind: WindowKind = .standard

    // MARK: - Focus Tracking

    @Published var isCurrentlyFocused: Bool = false

    /// Per-window teardown guard. Not @Published (we don't want SwiftUI updates during teardown).
    private(set) var isClosing: Bool = false {
        didSet {
            guard oldValue != isClosing else { return }
            // Exact candidate lookup excludes this window only after the flag changes.
            AgentSessionLinkCandidateReadinessSignal.didChange()
            WindowStatesManager.shared.schedulePreparedOversightCleanup()
        }
    }

    var focusCancellables = Set<AnyCancellable>()
    weak var focusObservedWindow: NSWindow?

    /// Holds Combine subscriptions local to this window state
    var cancellables = Set<AnyCancellable>()

    /// Called whenever `isCurrentlyFocused` changes.
    var onFocusChanged: ((Bool) -> Void)?

    // MARK: - Presentation Visibility

    /// Whether this window is presented on screen (see `WindowPresentationVisibility`). Unlike
    /// focus, a visible non-key window counts as visible. Presentation-only: consumed solely to stop
    /// decorative animation in hidden windows. `true` until an attached window is sampled.
    @Published private(set) var isPresentationVisible: Bool = true

    var presentationVisibilityCancellables = Set<AnyCancellable>()
    weak var presentationVisibilityObservedWindow: NSWindow?

    // MARK: - Per-Window View Models

    private let chooserResources: AgentHostWorkspaceResources
    private let chooserSearchService: WorkspaceSearchService
    var workspaceResources: AgentHostWorkspaceResources {
        AgentHostWorkspaceResources(files: workspaceFileContextStore, contexts: chooserResources.contexts)
    }

    var workspaceFileContextStore: WorkspaceFileContextStore {
        workspaceFilesViewModel.workspaceFileContextStore
    }

    var workspaceSearchService: WorkspaceSearchService {
        workspaceManager.workspaceSearchService
    }

    let selectionCoordinator: WorkspaceSelectionCoordinator
    let workspaceFilesViewModel: WorkspaceFilesViewModel
    let settingsManager: WindowSettingsManager
    let promptManager: PromptViewModel
    let oracleViewModel: OracleViewModel
    let apiSettingsViewModel: APISettingsViewModel
    let routerSettingsViewModel: RouterSettingsViewModel
    let contextBuilderAgentViewModel: ContextBuilderAgentViewModel
    let agentModeViewModel: AgentModeViewModel
    #if DEBUG
        let agentChatStressHarness: AgentChatStressHarness?
    #endif

    // MARK: - MCP Server (one per window)

    let mcpServer: MCPServerViewModel
    let closeCoordinator: WindowCloseCoordinator

    // MARK: - Services and Utilities

    let keyManager: KeyManager
    let aiQueriesService: AIQueriesService
    let chatDataService: ChatDataService

    // MARK: - Possibly shared references

    let workspaceManager: WorkspaceManagerViewModel
    let workspaceCatalogStore: WorkspaceCatalogStore?
    let workspaceRuntimeRegistry: WorkspaceRuntimeRegistry?
    @Published private(set) var activeWorkspaceRuntime: WorkspaceRuntime?
    private var activeWorkspaceRuntimeLease: WorkspaceRuntimeLease?
    private var workspaceRuntimeSyncGeneration: UInt64 = 0
    private var workspaceRuntimeSyncTask: Task<Void, Never>?
    let domainWorkspacePresentationBridge: DomainWorkspacePresentationBridge?
    weak var windowStatesManager: WindowStatesManager?

    /// Reference to the NSWindow this state is associated with
    weak var nsWindow: NSWindow?
    var windowDelegateProxy: InterceptingWindowDelegateProxy?

    // MARK: - Agent Mode Titlebar Accessory

    /// Native titlebar edge accessory controller for the Agent mode New Session button
    weak var agentTitlebarAccessory: AgentModeTitlebarAccessoryViewController?
    /// Whether Agent mode has requested the titlebar accessory be visible
    var wantsAgentTitlebarAccessory: Bool = false
    /// Action to call when the "New Session" button is tapped
    var agentNewSessionAction: (() -> Void)?
    var isAgentSidebarCollapsed = false
    /// Narrow titlebar state observed only by the principal toolbar title cluster.
    let agentChatTitleCluster = AgentChatTitleClusterModel(title: WindowTitleFormatter.defaultTitle)
    /// The workspace colour sticker and its picker, fed from the resolved title; observed only by
    /// the sticker buttons in the sidebar's titlebar cluster and the leading titlebar accessory.
    let workspaceSticker = WorkspaceStickerModel()

    /// The sticky instance number assigned for this window's workspace, qualified by that workspace.
    /// Installed only by `setWorkspaceInstanceAssignment(_:)`; never allocated here.
    @Published private(set) var workspaceInstanceAssignment: WorkspaceInstanceAssignment?

    /// Durable restorable identity is separate from the fail-closed live routing pair. Never mix
    /// an incoming workspace's metadata with an outgoing assignment during publication/listener gaps.
    var lastCoherentSessionEntry: WindowSessionEntry?

    /// This window's MCP tools request as it stood when the app began terminating (#143). Quit
    /// teardown (`stopAllServers`) clears the live request, which is not the user's choice, so
    /// every capture after the termination fence records this value instead.
    var terminationMCPToolsPreference: Bool?

    /// The instance number for the current workspace; nil while the assignment belongs to another.
    var workspaceInstanceNumber: Int? {
        workspaceManager.activeWorkspaceID.flatMap { workspaceInstanceNumber(for: $0) }
    }

    /// The instance number only when it was assigned for `workspaceID`, for explicit identity pairs.
    func workspaceInstanceNumber(for workspaceID: UUID) -> Int? {
        guard let assignment = workspaceInstanceAssignment, assignment.workspaceID == workspaceID else { return nil }
        return assignment.number
    }

    /// Installs a qualified assignment for the current workspace, or nil for an unload/termination
    /// result. An assignment for a workspace this window no longer shows is stale and is rejected.
    func setWorkspaceInstanceAssignment(_ assignment: WorkspaceInstanceAssignment?) {
        if let assignment {
            guard assignment.workspaceID == workspaceManager.activeWorkspaceID else { return }
        } else {
            guard workspaceManager.activeWorkspaceID == nil
                || (windowStatesManager ?? WindowStatesManager.shared).isTerminating
            else { return }
        }
        workspaceInstanceAssignment = assignment
        refreshCoherentSessionEntry()
        requestWindowTitleUpdate(reason: .workspaceChanged)
    }

    /// The workspace label of the installed (published) title: the name with " (N)" for N ≥ 2, the
    /// app name for System, retained while a switch is still assigning.
    var workspaceDisplayName: String {
        coherentTitlePresentation.workspaceDisplayName
    }

    /// Source of truth for the SwiftUI scene title (window title and native tab name).
    /// Published so the scene keeps re-applying it; otherwise SwiftUI falls back to the
    /// app display name whenever it refreshes the window chrome.
    @Published private(set) var displayedWindowTitle: String = WindowTitleFormatter.defaultTitle

    /// The last complete title resolution. Retained, never partially updated, while the active
    /// workspace model is unresolved or a real switch has not yet assigned the target's number.
    var coherentTitlePresentation = CoherentWindowTitlePresentation.appDefault
    var lastAppliedWindowTitle: String?
    /// Workspace ID published by a real switch, with the switching flag and that switch's operation as
    /// observed at publication, not at the deferred title hop, so authority-only adoption or a later
    /// switch that has not yet published is never mistaken for the pending switch of this ID.
    var titleSwitchPublication: (workspaceID: UUID, wasSwitching: Bool, operationID: UUID?)?

    func noteActiveWorkspacePublishedForTitle(_ workspaceID: UUID?) {
        let wasSwitching = workspaceManager.isSwitchingWorkspace
        if let workspaceID, wasSwitching {
            titleSwitchPublication = (workspaceID, wasSwitching, workspaceManager.activeWorkspaceSwitch?.operationID)
        } else if workspaceID != titleSwitchPublication?.workspaceID {
            titleSwitchPublication = nil
        }
        requestWindowTitleUpdate(reason: .workspaceChanged)
    }

    func resolveCoherentTitlePresentation() -> CoherentWindowTitlePresentation {
        guard let workspaceID = workspaceManager.activeWorkspaceID else { return .appDefault }
        guard let workspace = workspaceManager.activeWorkspace else { return coherentTitlePresentation }
        let switchInFlight = titleSwitchPublication.map { publication in
            publication.wasSwitching
                && publication.workspaceID == workspaceID
                && publication.operationID != nil
                && workspaceManager.activeWorkspaceSwitch?.operationID == publication.operationID
        } ?? false
        let number = workspaceInstanceNumber(for: workspaceID)
        let selectedTabID = promptManager.activeComposeTabID
        // Membership comes from this workspace directly; a global tab-name lookup cannot establish it.
        let selectedTab = selectedTabID.flatMap { tabID in workspace.composeTabs.first { $0.id == tabID } }
        let adoptionPending = agentModeViewModel.hasPendingOwnerAdoption(forWorkspaceID: workspaceID)
        if switchInFlight || adoptionPending, number == nil || (selectedTabID != nil && selectedTab == nil) {
            return coherentTitlePresentation
        }

        let label = if let number, number >= 2 {
            "\(workspace.name) (\(number))"
        } else {
            workspace.name
        }
        let baseTitle = WindowTitleFormatter.compose(
            workspaceTitle: label,
            agentSessionTitle: selectedTab.map { AgentSessionRestoreSupport.normalizedSessionTitle($0.name) },
            duplicateWorkspaceTitle: workspace.name
        )
        // Role facts count only from the runtime currently owning this workspace.
        let isOverseer = selectedTab.map { tab in
            agentModeViewModel.currentPaneOwner?.workspaceID == workspaceID
                && agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tab.id)?.workspaceID == workspaceID
                && agentModeViewModel.agentSessionLinkIsOverseer(tabID: tab.id)
        } ?? false
        return CoherentWindowTitlePresentation(
            workspaceID: workspaceID,
            tabID: selectedTab?.id,
            workspaceDisplayName: label,
            renderedTitle: WindowTitleFormatter.applyingOverseerPrefix(to: baseTitle, isOverseer: isOverseer),
            workspaceColor: workspace.workspaceColor
        )
    }

    /// Chat options may act only for the workspace and decorated tab the installed title shows.
    func titlePresentationAdmits(workspaceID: UUID, tabID: UUID) -> Bool {
        coherentTitlePresentation.workspaceID == workspaceID && coherentTitlePresentation.tabID == tabID
    }

    enum WindowTitleUpdateReason {
        case windowAttached
        case workspaceChanged
        case focusChanged
        case appBecameActive
        case activeComposeTabChanged
        case agentSessionNameChanged
        case agentSessionOverseerProjectionChanged
        case activeWorkspaceModelChanged
        case explicit
        case unspecified
    }

    enum CommandHandlingOutcome {
        case terminal(AppCommandExecutionResult)
        case retry(expectedRoot: WorkspaceRootSetKey, failure: AppCommandExecutionFailure)
        case forward(WindowState, FolderRouteState)
    }

    enum FolderTargetResolution {
        case resolved(ResolvedFolderTarget)
        case retry(expectedRoot: WorkspaceRootSetKey, failure: AppCommandExecutionFailure)
        case terminal(AppCommandExecutionResult)
    }

    struct ResolvedFolderTarget {
        let workspace: WorkspaceModel
        let source: FolderTargetSource
        let activationState: FolderOpenActivationState
    }

    struct FolderCandidateRepresentation {
        let workspace: WorkspaceModel
        let source: FolderTargetSource
    }

    @MainActor
    enum FolderTargetSource {
        case authority
        case pendingPersistentPublication(PendingPersistentWorkspacePublication)
        case ephemeralLiveWindow(WindowState)

        var permitsLocalEphemeralAdmission: Bool {
            if case .ephemeralLiveWindow = self {
                return true
            }
            return false
        }

        func route(
            workspaceID: UUID,
            expectedRoot: WorkspaceRootSetKey
        ) -> FolderRouteState {
            switch self {
            case .authority:
                .authorityExactRoot(expectedRoot: expectedRoot)
            case let .pendingPersistentPublication(publication):
                .pendingPersistentPublication(publication)
            case .ephemeralLiveWindow:
                .ephemeralLiveWindowSupplement(
                    workspaceID: workspaceID,
                    expectedRoot: expectedRoot
                )
            }
        }
    }

    /// Command queue to store all pending commands
    var commandQueue: [AppCommandLifetime] = []
    var isProcessingCommandQueue = false
    #if DEBUG
        var automaticallyProcessesEnqueuedCommands = true
        var persistentFolderCreationCommitDidRecordHandlerForTesting: ((UUID) -> Void)?

        func setAutomaticCommandProcessingForTesting(_ enabled: Bool) {
            automaticallyProcessesEnqueuedCommands = enabled
        }

        var queuedCommandCountForTesting: Int {
            commandQueue.count
        }

        func setPersistentFolderCreationCommitDidRecordHandlerForTesting(
            _ handler: ((UUID) -> Void)?
        ) {
            persistentFolderCreationCommitDidRecordHandlerForTesting = handler
        }

        func stopDomainWorkspaceProjectionForTesting() {
            domainWorkspacePresentationBridge?.stop()
        }
    #endif

    /// Lazily scheduled task to coalesce window title updates outside of mutation scopes.
    var pendingWindowTitleUpdateTask: Task<Void, Never>?
    #if DEBUG
        /// Passive checkpoint after each deferred title resolution, including deduplicated ones.
        var windowTitleResolutionDidCompleteHandlerForTesting: (@MainActor () -> Void)?

        func setWindowTitleResolutionDidCompleteHandlerForTesting(_ handler: (@MainActor () -> Void)?) {
            windowTitleResolutionDidCompleteHandlerForTesting = handler
        }
    #endif
    /// Lazily scheduled task to coalesce focus updates outside of mutation scopes.
    var pendingFocusUpdateTask: Task<Void, Never>?
    /// Lazily scheduled task to coalesce focus side-effects outside of mutation scopes.
    var pendingFocusSideEffectsTask: Task<Void, Never>?
    /// Lazily scheduled task to coalesce presentation-visibility samples outside of mutation scopes.
    var pendingPresentationVisibilityTask: Task<Void, Never>?

    var shouldSuppressObservationSideEffects: Bool {
        // Avoid SwiftUI observation churn during teardown/termination.
        isClosing || WindowStatesManager.shared.isTerminating
    }

    var detachedAgentExecutionAtClose: (
        host: AgentSessionRuntimeHost, switchProvider: AgentModeWorkspaceSwitchSessionProvider?
    )?
    var isRequestingWorkspaceDeletionClose = false

    func beginClose(preservingOversightIntent: Bool = true) {
        guard !isClosing else { return }
        let manager = windowStatesManager ?? WindowStatesManager.shared
        if !manager.isTerminating, preservingOversightIntent {
            AgentSessionLinkRuntimeBridge.shared.noteOversightWindowClosing(windowID: windowID)
        }
        isClosing = true
        if !manager.isTerminating, preservingOversightIntent, !isRequestingWorkspaceDeletionClose,
           let host = agentModeViewModel.detachExecutionForWindowClose()
        {
            detachedAgentExecutionAtClose = (host, workspaceManager.agentSwitchSessionProvider)
        } else {
            agentModeViewModel.closeOracleBackgroundWindowAdmission()
        }
        failUnstartedCommandsForWindowClose()

        if !manager.isTerminating {
            manager.markWindowAsExplicitlyClosing(windowID: windowID)
        }
        // Close-triggered initialization completion must never dispatch a pending restore.
        // Retired after the explicit-close mark so a persist flushed by the completion already
        // excludes this window.
        retirePendingRestoreEntry()
        closeCoordinator.beginClose()
        onFocusChanged = nil
        removeFocusObservers()
        removePresentationVisibilityObservers()
        pendingPresentationVisibilityTask?.cancel()
        pendingPresentationVisibilityTask = nil
        pendingWindowTitleUpdateTask?.cancel()
        pendingWindowTitleUpdateTask = nil
        pendingFocusUpdateTask?.cancel()
        pendingFocusUpdateTask = nil
        pendingFocusSideEffectsTask?.cancel()
        pendingFocusSideEffectsTask = nil
        detachTitlebarAccessoryControllers(from: nsWindow)
        clearTitlebarAccessoryRequestsForClose()
        apiSettingsViewModel.prepareForWindowClose()
        promptManager.cancelInitialModelRefreshForWindowClose()
        contextBuilderAgentViewModel.prepareForWindowClose()
        workspaceManager.prepareForWindowClose()
        promptManager.gitViewModel.prepareForWindowClose()
    }

    /// Accepted restore execution and the protection session capture relies on. See
    /// `WindowRestoreLifetime` for why the two lifetimes stay independent.
    var restoreLifetime = WindowRestoreLifetime()
    var hasUnfinishedRestoreExecution: Bool {
        restoreLifetime.hasUnfinishedExecution
    }

    var abandonedRestoreCount: Int {
        restoreLifetime.abandonedRestoreCount
    }

    // MARK: - Initialization

    convenience init(automaticProviderModelDiscoveryEnabled: Bool = true) {
        self.init(
            contextBuilderProviderFactory: nil,
            loadStoredAPISettingsDataOnInit: true,
            codexModelPollingService: .shared,
            automaticProviderModelDiscoveryEnabled: automaticProviderModelDiscoveryEnabled,
            domainRuntimeOverride: nil
        )
    }

    convenience init(
        domainRuntime: MCPDomainRuntime,
        automaticProviderModelDiscoveryEnabled: Bool = true,
        openRequestID: UUID? = nil
    ) {
        self.init(
            contextBuilderProviderFactory: nil,
            loadStoredAPISettingsDataOnInit: true,
            codexModelPollingService: .shared,
            automaticProviderModelDiscoveryEnabled: automaticProviderModelDiscoveryEnabled,
            domainRuntimeOverride: domainRuntime,
            openRequestID: openRequestID
        )
    }

    #if DEBUG
        convenience init(
            agentModeViewModelFactory: @escaping WindowStateCompositionFactory.AgentModeViewModelFactory,
            contextBuilderProviderFactory: @escaping ContextBuilderAgentViewModel.ProviderFactory,
            domainRuntime: MCPDomainRuntime? = nil
        ) {
            self.init(
                contextBuilderProviderFactory: contextBuilderProviderFactory,
                loadStoredAPISettingsDataOnInit: false,
                codexModelPollingService: .shared,
                domainRuntimeOverride: domainRuntime,
                agentModeViewModelFactory: agentModeViewModelFactory
            )
        }

        convenience init(
            contextBuilderProviderFactory: @escaping ContextBuilderAgentViewModel.ProviderFactory,
            domainRuntime: MCPDomainRuntime,
            keyManager: KeyManager,
            codexModelPollingService: CodexModelPollingService,
            loadStoredAPISettingsDataOnInit: Bool,
            automaticProviderModelDiscoveryEnabled: Bool = true
        ) {
            self.init(
                contextBuilderProviderFactory: Optional(contextBuilderProviderFactory),
                loadStoredAPISettingsDataOnInit: loadStoredAPISettingsDataOnInit,
                codexModelPollingService: codexModelPollingService,
                automaticProviderModelDiscoveryEnabled: automaticProviderModelDiscoveryEnabled,
                domainRuntimeOverride: domainRuntime,
                keyManager: keyManager
            )
        }

        var domainWorkspacePresentationBridgeForTesting: DomainWorkspacePresentationBridge? {
            domainWorkspacePresentationBridge
        }

        func joinDomainWorkspaceBridgeForTesting() async {
            await domainWorkspacePresentationBridge?.stopAndJoinForTesting()
        }

        convenience init(
            domainRuntime: MCPDomainRuntime,
            visibleAgentProviderResources: AgentRunProviderComposition,
            mcpTransport: MCPService,
            aiQueriesServiceFactory: ((KeyManager) -> AIQueriesService)? = nil,
            visibleClaudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory? = nil
        ) {
            self.init(
                contextBuilderProviderFactory: nil, loadStoredAPISettingsDataOnInit: false,
                codexModelPollingService: .shared, automaticProviderModelDiscoveryEnabled: false,
                domainRuntimeOverride: domainRuntime, aiQueriesServiceFactory: aiQueriesServiceFactory,
                visibleAgentProviderResources: visibleAgentProviderResources,
                visibleClaudeControllerFactory: visibleClaudeControllerFactory, mcpTransport: mcpTransport
            )
        }

        func restartDomainWorkspaceProjectionForTesting() {
            domainWorkspacePresentationBridge?.start()
        }

        var hasPendingRestoreEntryForTesting: Bool {
            restoreLifetime.hasPendingEntry
        }

        /// The restore entry session capture currently protects, if any.
        var protectedRestoreEntryForTesting: WindowSessionEntry? {
            restoreLifetime.protectedEntry
        }

        convenience init(contextBuilderProviderFactory: @escaping ContextBuilderAgentViewModel.ProviderFactory) {
            self.init(
                contextBuilderProviderFactory: Optional(contextBuilderProviderFactory),
                loadStoredAPISettingsDataOnInit: true,
                codexModelPollingService: .shared,
                domainRuntimeOverride: nil
            )
        }

        convenience init(
            codexModelPollingService: CodexModelPollingService,
            loadStoredAPISettingsDataOnInit: Bool
        ) {
            self.init(
                contextBuilderProviderFactory: nil,
                loadStoredAPISettingsDataOnInit: loadStoredAPISettingsDataOnInit,
                codexModelPollingService: codexModelPollingService,
                domainRuntimeOverride: nil
            )
        }

        convenience init(workspaceFileContextStore: WorkspaceFileContextStore) {
            self.init(
                contextBuilderProviderFactory: nil,
                loadStoredAPISettingsDataOnInit: true,
                codexModelPollingService: .shared,
                workspaceFileContextStore: workspaceFileContextStore,
                domainRuntimeOverride: nil
            )
        }

        convenience init(
            domainRuntime: MCPDomainRuntime?,
            storedPromptPersistence: any StoredPromptPersistenceServing
        ) {
            self.init(
                contextBuilderProviderFactory: nil,
                loadStoredAPISettingsDataOnInit: true,
                codexModelPollingService: .shared,
                storedPromptPersistence: storedPromptPersistence,
                domainRuntimeOverride: domainRuntime
            )
        }

        convenience init(
            openRequestID: UUID? = nil,
            openIntentOverride: MainWindowOpenIntent?? = nil,
            windowStatesManager: WindowStatesManager,
            domainRuntime: MCPDomainRuntime? = nil,
            loadStoredAPISettingsDataOnInit: Bool = false,
            automaticProviderModelDiscoveryEnabled: Bool = false
        ) {
            self.init(
                contextBuilderProviderFactory: nil,
                loadStoredAPISettingsDataOnInit: loadStoredAPISettingsDataOnInit,
                codexModelPollingService: .shared,
                automaticProviderModelDiscoveryEnabled: automaticProviderModelDiscoveryEnabled,
                domainRuntimeOverride: domainRuntime,
                openRequestID: openRequestID,
                openIntentOverride: openIntentOverride,
                windowStatesManagerOverride: windowStatesManager
            )
        }

    #endif

    private init(
        contextBuilderProviderFactory: ContextBuilderAgentViewModel.ProviderFactory?,
        loadStoredAPISettingsDataOnInit: Bool,
        codexModelPollingService: CodexModelPollingService,
        workspaceFileContextStore injectedWorkspaceFileContextStore: WorkspaceFileContextStore? = nil,
        storedPromptPersistence: (any StoredPromptPersistenceServing)? = nil,
        automaticProviderModelDiscoveryEnabled: Bool = true,
        domainRuntimeOverride: MCPDomainRuntime?,
        keyManager injectedKeyManager: KeyManager? = nil,
        aiQueriesServiceFactory: ((KeyManager) -> AIQueriesService)? = nil,
        agentModeViewModelFactory: WindowStateCompositionFactory.AgentModeViewModelFactory? = nil,
        visibleAgentProviderResources: AgentRunProviderComposition? = nil,
        visibleClaudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory? = nil,
        mcpTransport: MCPService? = nil,
        openRequestID: UUID? = nil,
        openIntentOverride: MainWindowOpenIntent?? = nil,
        windowStatesManagerOverride: WindowStatesManager? = nil
    ) {
        // Assign a unique window ID
        windowID = WindowState.allocateWindowID()
        let manager = windowStatesManagerOverride ?? WindowStatesManager.shared
        let intent = openIntentOverride ?? AppWindowOpener.shared.claimPendingIntent(for: openRequestID)
        openIntent = intent

        // ️⃣ Connect to the global WindowStatesManager singleton
        windowStatesManager = manager

        let compositionSpan = StartupPhaseLog.begin(.windowComposition, window: windowID)
        let composition = WindowStateCompositionFactory.make(
            windowID: windowID,
            sharedMCPService: mcpTransport ?? Self.sharedMCPService,
            domainRuntime: domainRuntimeOverride,
            contextBuilderProviderFactory: contextBuilderProviderFactory,
            keyManager: injectedKeyManager,
            aiQueriesServiceFactory: aiQueriesServiceFactory,
            workspaceFileContextStore: injectedWorkspaceFileContextStore,
            storedPromptPersistence: storedPromptPersistence,
            loadStoredAPISettingsDataOnInit: loadStoredAPISettingsDataOnInit,
            automaticProviderModelDiscoveryEnabled: automaticProviderModelDiscoveryEnabled,
            codexModelPollingService: codexModelPollingService,
            agentModeViewModelFactory: agentModeViewModelFactory,
            visibleAgentProviderResources: visibleAgentProviderResources,
            visibleClaudeControllerFactory: visibleClaudeControllerFactory
        )
        compositionSpan.end()

        chooserResources = composition.workspaceResources
        chooserSearchService = composition.workspaceSearchService
        selectionCoordinator = composition.selectionCoordinator
        workspaceFilesViewModel = composition.workspaceFilesViewModel
        settingsManager = composition.settingsManager
        promptManager = composition.promptManager
        oracleViewModel = composition.oracleViewModel
        apiSettingsViewModel = composition.apiSettingsViewModel
        routerSettingsViewModel = composition.routerSettingsViewModel
        contextBuilderAgentViewModel = composition.contextBuilderAgentViewModel
        agentModeViewModel = composition.agentModeViewModel
        #if DEBUG
            agentChatStressHarness = composition.agentChatStressHarness
        #endif
        mcpServer = composition.mcpServer
        closeCoordinator = composition.closeCoordinator
        keyManager = composition.keyManager
        aiQueriesService = composition.aiQueriesService
        chatDataService = composition.chatDataService
        workspaceManager = composition.workspaceManager
        workspaceCatalogStore = composition.workspaceCatalogStore
        workspaceRuntimeRegistry = composition.workspaceRuntimeRegistry
        domainWorkspacePresentationBridge = composition.domainWorkspacePresentationBridge

        workspaceSticker.onSelectColor = { [weak self] workspaceID, color in
            self?.setTitleWorkspaceColor(color, expectedWorkspaceID: workspaceID)
        }
        contextBuilderAgentViewModel.onRevealPendingQuestion = { [weak self] tabID in
            guard let self,
                  WindowStatesManager.shared.allWindows.contains(where: { $0.windowID == self.windowID })
            else { return false }
            return await revealPendingInteraction(tabID: tabID, surface: .contextualQuestion)
        }
        promptManager.resolveClosedTabMCPContextPurge = { [weak self] in
            guard let self, WindowStatesManager.shared.hasWindow(id: windowID) else { return nil }
            return { [window = self] tabID in
                window.mcpServer.purgeClosedTabContext(route: window.mcpServer.routeResources, tabID: tabID)
            }
        }

        // Set up additional actions
        oracleViewModel.setupSendPromptAction()
        #if DEBUG
            if AppLaunchConfiguration.current.forcesMCPAutoStart {
                setupMCPAutoStart()
            }
        #endif

        // Set up workspace switch listener to sync settings and validate prompts
        workspaceManager.addWorkspaceDidSwitchListener(label: "windowState") { [weak self] workspace in
            guard let self else { return }
            promptManager.syncSettingsFromSettingsManager()

            // Validate workspace skills for workspace root folders (if previously installed)
            let roots = workspace.map(WorkspaceManagerViewModel.loadableRepoPaths(for:)) ?? []
            Task.detached(priority: .utility) {
                await MCPPromptValidationService.shared.validateWorkspaceSkills(forRoots: roots)
            }
        }

        // Explicit (non-startup) activation wins over a restore that has not dispatched yet.
        // Installed before yielding so startup cannot race ahead of it.
        workspaceManager.onNonStartupWorkspaceActivationRequested = { [weak self] in
            self?.retirePendingRestoreEntry()
        }

        // The per-window MCP tools switch is part of the saved window session (#143), so a change
        // re-captures the session like a workspace switch does. This observes the requested
        // intent that capture records, not registration state: a pending or failed registration
        // must not hide the user's change. The subject only emits real changes (no initial value),
        // synchronously on the main actor. Persistence stays gated during restore, so the
        // auto-start seeding at launch cannot overwrite the saved snapshot, and quit teardown
        // disabling every window's tools is not a user change worth persisting.
        mcpServer.windowToolsRequestChanges
            .sink { [weak self] _ in
                self?.mcpToolsRequestDidChange()
            }
            .store(in: &cancellables)

        // Process any queued commands once the workspace is initialized
        workspaceManager.onceInitialized { [weak self] in
            guard let self else { return }
            StartupPhaseLog.mark(.initCallbackEnqueue, window: windowID)
            guard !isClosing else { return }
            StartupPhaseLog.mark(.initCallbackStart, window: windowID)
            applyPendingRestoreEntryIfPossible()
            guard !commandQueue.isEmpty else { return }
            #if DEBUG
                guard automaticallyProcessesEnqueuedCommands else { return }
            #endif
            Task {
                guard !self.isClosing else { return }
                await self.processCommands()
            }
        }

        // Default activation can finish before the authority catalog is accepted. A later
        // accepted publication must release queued restores without polling the legacy index.
        if workspaceRuntimeRegistry != nil, injectedWorkspaceFileContextStore == nil {
            workspaceManager.awaitWorkspaceFileResources = { [weak self] workspaceID in
                guard let self else { return false }
                await workspaceRuntimeSyncTask?.value
                guard !isClosing, let runtime = activeWorkspaceRuntime else { return false }
                return runtime.workspaceID == workspaceID && workspaceFileContextStore === runtime.fileContextStore
            }
        }

        workspaceManager.$workspaceChooserPresentation
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.applyPendingRestoreEntryIfPossible()
            }
            .store(in: &cancellables)

        // Once this window lands on any real workspace, a protected restore entry no longer
        // describes it. This covers a successful restore, a user switch, and a restore whose
        // switch was refused after resolution succeeded -- and it lets a later deliberate exit
        // back to the empty chooser persist normally. The witness is taken at publication, before
        // the deferred hop, so a selection published before a newer acceptance cannot release it.
        workspaceManager.$activeWorkspaceID
            .map { [weak self] newWorkspaceID in
                (newWorkspaceID, self?.restoreLifetime.selectionWitness)
            }
            .receive(on: RunLoop.main)
            .sink { [weak self] newWorkspaceID, witness in
                guard let self,
                      let newWorkspaceID,
                      let witness,
                      workspaceManager.workspaces.contains(where: { $0.id == newWorkspaceID })
                else { return }
                restoreLifetime.noteRealSelectionPublished(witness)
            }
            .store(in: &cancellables)

        // Title transition facts are read at publication, separately from the restore witness
        // above: whether this ID arrived inside a real switch. A switch ending (successfully,
        // recovered, or cancelled) requests reevaluation after the switching flag clears.
        workspaceManager.$activeWorkspaceID
            .sink { [weak self] workspaceID in
                self?.noteActiveWorkspacePublishedForCapture(workspaceID)
                self?.noteActiveWorkspacePublishedForTitle(workspaceID)
                self?.syncWorkspaceRuntimeAttachment(workspaceID: workspaceID)
            }
            .store(in: &cancellables)
        workspaceManager.$activeWorkspaceSwitch
            .filter { $0 == nil }
            .sink { [weak self] _ in
                self?.requestWindowTitleUpdate(reason: .workspaceChanged)
            }
            .store(in: &cancellables)
        // Same-ID model edits (colour, rename) do not republish the active ID. The initial value is
        // covered by the active-ID subscription above.
        ActiveWorkspaceTitleFacts.publisher(
            workspaces: workspaceManager.$workspaces,
            activeWorkspaceID: workspaceManager.$activeWorkspaceID
        )
        .dropFirst()
        .sink { [weak self] _ in
            self?.requestWindowTitleUpdate(reason: .activeWorkspaceModelChanged)
        }
        .store(in: &cancellables)
        // A queued owner adoption ends when the pane publishes its installed target (awaiting owner →
        // owner); reevaluate a title retained for it. Stable targets do not retrigger on content.
        agentModeViewModel.ui.transcript.$snapshot
            .map(\.paneTarget)
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.requestWindowTitleUpdate(reason: .workspaceChanged)
            }
            .store(in: &cancellables)

        // Keep the window title in sync when this window's active compose tab changes,
        // so the Agent session portion of the title does not go stale.
        NotificationCenter.default.publisher(for: .activeComposeTabChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let self,
                      let notifiedWindowID = notification.userInfo?["windowID"] as? Int,
                      notifiedWindowID == windowID
                else { return }
                requestWindowTitleUpdate(reason: .activeComposeTabChanged)
                syncWorkspaceRuntimeContext(tabID: promptManager.activeComposeTabID)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .workspaceRepoPathsDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let self,
                      let changedWorkspaceID = notification.userInfo?["workspaceID"] as? UUID,
                      changedWorkspaceID == workspaceManager.activeWorkspaceID,
                      let workspace = workspaceManager.workspace(withID: changedWorkspaceID)
                else { return }
                syncWorkspaceRuntimeRoots(workspaceID: changedWorkspaceID, rootPaths: workspace.repoPaths)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .composeTabNameChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let self, notificationTargetsActiveComposeTab(notification) else { return }
                requestWindowTitleUpdate(reason: .agentSessionNameChanged)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(
            for: .agentSessionLinkOverseerProjectionDidChange,
            object: agentModeViewModel
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            self?.requestWindowTitleUpdate(reason: .agentSessionOverseerProjectionChanged)
        }
        .store(in: &cancellables)

        Self.sessionBindingTitleTargets()
            .sink { [weak self] target in
                guard let self, target.matches(windowID: windowID, activeTabID: promptManager.activeComposeTabID) else { return }
                refreshAgentChatTitleCluster()
            }
            .store(in: &cancellables)
    }

    struct SessionBindingTitleTarget: Equatable {
        let windowID: Int
        let tabID: UUID

        init?(_ notification: Notification) {
            guard let windowID = notification.userInfo?["windowID"] as? Int,
                  let tabID = notification.userInfo?["tabID"] as? UUID else { return nil }
            self.windowID = windowID
            self.tabID = tabID
        }

        func matches(windowID: Int, activeTabID: UUID?) -> Bool {
            self.windowID == windowID && tabID == activeTabID
        }
    }

    /// The notification's object is the presenter. Drop it synchronously before queueing
    /// title work, including for unrelated windows; only value identities cross the hop.
    /// Active-tab matching remains at delivery time, after any intervening selection change.
    static func sessionBindingTitleTargets(center: NotificationCenter = .default) -> AnyPublisher<SessionBindingTitleTarget, Never> {
        center.publisher(for: .agentSessionBindingDidChange)
            .compactMap { SessionBindingTitleTarget($0) }
            .receive(on: RunLoop.main)
            .eraseToAnyPublisher()
    }

    func notificationTargetsActiveComposeTab(_ notification: Notification) -> Bool {
        guard let notifiedWindowID = notification.userInfo?["windowID"] as? Int,
              notifiedWindowID == windowID,
              let tabID = notification.userInfo?["tabID"] as? UUID,
              tabID == promptManager.activeComposeTabID
        else { return false }
        return true
    }

    func setupMCPAutoStart() {
        Task { [weak self] in
            await self?.mcpServer.startServer()
        }
    }

    // MARK: - Relocated Stored State (accessed across WindowState extensions)

    var hasHadInitialFocus = false

    /// At most one dispatch task is queued; it rechecks readiness when it runs.
    var isRestoreDispatchScheduled = false

    #if DEBUG
        /// Receives the entry session capture would record each time an MCP tools intent change
        /// requests persistence, so tests can write it through the real session writer.
        var mcpToolsPersistRequestObserverForTesting: ((WindowSessionEntry?) -> Void)?
    #endif

    // MARK: - Internal State Mutators (preserve private(set) encapsulation)

    func setIsPresentationVisible(_ visible: Bool) {
        isPresentationVisible = visible
    }

    func setDisplayedWindowTitle(_ title: String) {
        displayedWindowTitle = title
    }

    // MARK: - Window ID Management

    /// Returns the ID of the most recently created window
    static func latestWindowID() -> Int {
        windowCounter
    }

    // MARK: - Process-Owned WorkspaceRuntime Viewport Binding

    @discardableResult
    private func installFileResources(runtime: WorkspaceRuntime?) -> [Task<Void, Never>] {
        let store = runtime?.fileContextStore ?? chooserResources.files
        guard store !== workspaceFileContextStore else { return [] }
        let search = runtime?.searchService ?? chooserSearchService
        let previous = workspaceFilesViewModel.bindFileStore(store, viewportID: runtime == nil ? nil : windowID)
        selectionCoordinator.bindFileStore(store)
        workspaceManager.workspaceSearchService = search
        workspaceManager.checkoutRefreshService = WorkspaceCheckoutRefreshService(store: store, searchService: search)
        return previous
    }

    func syncWorkspaceRuntimeAttachment(workspaceID: UUID?) {
        guard let registry = workspaceRuntimeRegistry else { return }
        if let workspaceID, activeWorkspaceRuntime?.workspaceID == workspaceID { return }
        workspaceRuntimeSyncGeneration &+= 1
        let generation = workspaceRuntimeSyncGeneration
        let viewportID = DomainWorkspaceViewportID.window(windowID)
        let priorTask = workspaceRuntimeSyncTask
        let outgoingStore = workspaceFileContextStore
        let outgoingViewport = workspaceFilesViewModel.runtimeViewportID
        let bindsFileResources = workspaceManager.awaitWorkspaceFileResources != nil
        let oldSubscriptions = bindsFileResources ? installFileResources(runtime: nil) : []
        activeWorkspaceRuntimeLease = nil
        activeWorkspaceRuntime = nil

        let target = workspaceID.flatMap { workspaceManager.workspace(withID: $0) }
        let targetContext = target?.activeComposeTabID
        let roots = target?.repoPaths ?? []
        workspaceRuntimeSyncTask = Task { [weak self] in
            await priorTask?.value
            for task in oldSubscriptions {
                await task.value
            }
            if let outgoingViewport { await outgoingStore.detachAllRootPresentations(viewportID: outgoingViewport) }
            guard let self, workspaceRuntimeSyncGeneration == generation else { return }
            guard !isClosing, let workspaceID else {
                _ = await registry.release(viewportID: viewportID)
                return
            }
            let lease = await registry.acquire(workspaceID: workspaceID, viewportID: viewportID, contextID: targetContext, rootPaths: roots)
            guard !isClosing, workspaceRuntimeSyncGeneration == generation else { return }
            if bindsFileResources {
                let settings = workspaceFilesViewModel.settingsStore
                await lease.runtime.fileContextStore.setNonGitCodeMapsEnabled(settings.nonGitCodeMapsEnabled)
                await lease.runtime.fileContextStore.setCodeMapsGloballyDisabled(settings.globalCodeMapsDisabled())
                guard !isClosing, workspaceRuntimeSyncGeneration == generation else { return }
                installFileResources(runtime: lease.runtime)
            }
            activeWorkspaceRuntimeLease = lease
            activeWorkspaceRuntime = lease.runtime
        }
    }

    func syncWorkspaceRuntimeContext(tabID: UUID?) {
        guard let registry = workspaceRuntimeRegistry, !isClosing,
              workspaceManager.activeWorkspaceID != nil
        else { return }
        let viewportID = DomainWorkspaceViewportID.window(windowID)
        let priorTask = workspaceRuntimeSyncTask
        workspaceRuntimeSyncTask = Task {
            await priorTask?.value
            _ = await registry.updateContext(viewportID: viewportID, contextID: tabID)
        }
    }

    func syncWorkspaceRuntimeRoots(workspaceID: UUID, rootPaths: [String]) {
        guard let registry = workspaceRuntimeRegistry, !isClosing else { return }
        let priorTask = workspaceRuntimeSyncTask
        workspaceRuntimeSyncTask = Task {
            await priorTask?.value
            _ = await registry.updateRoots(workspaceID: workspaceID, rootPaths: rootPaths)
        }
    }

    func detachWorkspaceRuntimeForWindowClose() async {
        workspaceRuntimeSyncGeneration &+= 1
        let priorTask = workspaceRuntimeSyncTask
        workspaceRuntimeSyncTask = nil
        activeWorkspaceRuntimeLease = nil
        activeWorkspaceRuntime = nil
        await priorTask?.value
        if let viewportID = workspaceFilesViewModel.runtimeViewportID {
            await workspaceFileContextStore.detachAllRootPresentations(viewportID: viewportID)
        }
        if let registry = workspaceRuntimeRegistry {
            _ = await registry.release(viewportID: .window(windowID))
        }
    }

    #if DEBUG
        func awaitWorkspaceRuntimeSyncForTesting() async {
            await workspaceRuntimeSyncTask?.value
        }
    #endif

    // MARK: - Teardown

    func tearDown() async {
        beginClose()
        // The retained host drain joins its own Oracle producers. Waiting here would delay
        // starting that drain and skip its bounded observation when the window closes.
        let detachedAgentHost = detachedAgentExecutionAtClose?.host
        if detachedAgentHost == nil, !WindowStatesManager.shared.isTerminating,
           agentModeViewModel.runtimeHost.workspaceActivation == nil
        {
            await agentModeViewModel.joinOracleBackgroundWindowDrain()
        }
        await workspaceManager.awaitPostSwitchGitDataLoadShutdown()
        await promptManager.awaitInitialModelRefreshCompletion()
        // Finish this window's own saves (including the final `onDisappear` capture) before any
        // teardown step can stop the presentation that owns them (#1089).
        await workspaceManager.awaitOwnSavesForWindowClose()
        await workspaceManager.awaitRootReconciliationShutdown()
        await promptManager.gitViewModel.shutdownForWindowClose()

        let isAppTermination = WindowStatesManager.shared.isTerminating
        #if DEBUG
            agentChatStressHarness?.pause()
        #endif

        // Optional: persist window settings to workspace defaults if auto-persist is enabled
        if !isAppTermination, UserDefaults.standard.bool(forKey: "autoPersistWindowSettings") {
            await MainActor.run {
                settingsManager.commitAllVisitedWorkspaces()
            }
        }

        // Stop domain projection before removing the presentation incarnation. The bridge owns
        // a long-lived subscription, so explicit cancellation is required to bound closed-window
        // memory and prevent stale windows from multiplying catalog snapshot work.
        domainWorkspacePresentationBridge?.stop()
        await detachWorkspaceRuntimeForWindowClose()
        // A shared route belongs to the lease owner, not this teardown. In particular a
        // timed-out retirement waiter must not revoke routing needed by the retained host.
        let mayDisposePresentationRoute = !mcpServer.routeResources.isLeaseManaged
            && detachedAgentHost?.route !== mcpServer.routeResources
        if mayDisposePresentationRoute { await mcpServer.unregisterDomainRoutingWindow() }
        mcpServer.stopServiceObservation()

        // App-level termination already coordinates agent/session and MCP shutdown.
        // Skip duplicate per-window teardown work on quit so close latency stays bounded.
        if isAppTermination {
            aiQueriesService.cancelQuery()
            return
        }

        await contextBuilderAgentViewModel.cancelAllActiveRuns()
        await workspaceManager.cancelActiveSessions(excluding: detachedAgentExecutionAtClose?.switchProvider)
        if detachedAgentHost == nil {
            await agentModeViewModel.retireRuntimeForClosingOrQuit()
        }
        // Independent host approvals are keyed to their own route. If the route is shared,
        // the host's exact interaction owner, not this closing window, settles those requests.
        if detachedAgentHost?.routeID != windowID {
            WorkspaceApprovalManager.shared.cancelPending(forWindowID: windowID)
        }

        if mayDisposePresentationRoute { await mcpServer.stopServer() }

        // Cancel any ongoing AI query
        aiQueriesService.cancelQuery()

        // IMPORTANT:
        // During window close / app termination, avoid mutating UI-observed state
        // (file selections, prompt text, root folders, etc.). That churn can crash SwiftUI
        // while NSHostingView is updating constraints / tearing down.
        guard !shouldSuppressObservationSideEffects else {
            return
        }

        // Clear workspace files UI adapter state
        await workspaceFilesViewModel.clearSelection()
        for rootFolder in workspaceFilesViewModel.rootFolders {
            await workspaceFilesViewModel.unloadRootFolder(rootFolder)
        }

        // Clear prompt manager state
        await MainActor.run {
            promptManager.clearPrompt()
        }
    }

    /// Attempts to bring this window to the front if possible
    func focusWindowIfPossible() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        nsWindow?.makeKeyAndOrderFront(nil)
    }

    @discardableResult
    func revealPendingInteraction(tabID: UUID, surface: PendingInteractionSurface) async -> Bool {
        guard let window = nsWindow else { return false }

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        _ = surface

        // An agent asking a question reaches here automatically, so it must not end typing.
        if promptManager.activeComposeTabID != tabID {
            await promptManager.switchComposeTab(tabID, focusIntent: .preservesLiveText)
        }

        return true
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        pendingWindowTitleUpdateTask?.cancel()
        pendingFocusUpdateTask?.cancel()
        pendingFocusSideEffectsTask?.cancel()
        workspaceRuntimeSyncTask?.cancel()
        // Do not call unregisterWindowState here; deinit is nonisolated and
        // you can't hop to @MainActor. Unregistration happens in ContentView onDisappear.
    }
}

extension WindowState: WorkspaceWindowHost {
    func hasActiveWorkPreventingDuplicateCleanup() -> Bool {
        let impact = makeCloseImpactSnapshot()
        return impact.activeItems.contains { $0.count > 0 } || impact.mcp.activeExecutionCount > 0
    }

    func drainTrackedAutosaves(for workspaceID: UUID) async {
        await oracleViewModel.drainTrackedAutosaves(for: workspaceID)
    }
}
