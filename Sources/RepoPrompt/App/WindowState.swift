import AppKit
import Combine
import Foundation
import os
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

enum WindowKind: String, Codable {
    case standard
    case contextBuilder

    init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        switch rawValue {
        case Self.standard.rawValue:
            self = .standard
        case Self.contextBuilder.rawValue, "discoverAgent":
            self = .contextBuilder
        default:
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Unknown window kind: \(rawValue)"
                )
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

enum WindowTitleFormatter {
    /// Text-presentation eye marker used for the exact current overseer role.
    ///
    /// Variation Selector-15 is intentional: the native title must use the monochrome text glyph,
    /// not an emoji-presentation eye that can change titlebar metrics.
    static let overseerPrefix = "\u{1F441}\u{FE0E} "

    /// Default window title when no user workspace is active.
    /// Mirrors the app's display name so window and tab titles match the running distribution.
    static let defaultTitle: String = {
        let info = Bundle.main.infoDictionary
        let candidates = [info?["CFBundleDisplayName"] as? String, info?["CFBundleName"] as? String]
        let resolved = candidates
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        return resolved ?? "RepoPrompt CE"
    }()

    static func compose(
        workspaceTitle: String,
        agentSessionTitle: String?,
        duplicateWorkspaceTitle: String? = nil
    ) -> String {
        let trimmedSessionTitle = agentSessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedSessionTitle.isEmpty else { return workspaceTitle }

        let duplicateTitles = [workspaceTitle, duplicateWorkspaceTitle]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !duplicateTitles.contains(where: { trimmedSessionTitle.caseInsensitiveCompare($0) == .orderedSame }) else {
            return workspaceTitle
        }

        return "\(workspaceTitle) — \(trimmedSessionTitle)"
    }

    static func applyingOverseerPrefix(to baseTitle: String, isOverseer: Bool) -> String {
        isOverseer ? overseerPrefix + baseTitle : baseTitle
    }
}

/// Sticky instance number qualified by the workspace it was allocated for.
struct WorkspaceInstanceAssignment: Equatable {
    let workspaceID: UUID
    let number: Int
}

/// One complete window-title resolution: workspace label, decorated tab and rendered title together.
struct CoherentWindowTitlePresentation: Equatable {
    let workspaceID: UUID?
    let tabID: UUID?
    let workspaceDisplayName: String
    let renderedTitle: String
    /// Colour of the workspace this title shows; nil for None, System, or no workspace. Resolved
    /// with the title so the sticker never describes a different workspace than the text.
    var workspaceColor: WorkspaceColor?

    static let appDefault = CoherentWindowTitlePresentation(
        workspaceID: nil,
        tabID: nil,
        workspaceDisplayName: WindowTitleFormatter.defaultTitle,
        renderedTitle: WindowTitleFormatter.defaultTitle
    )
}

/// The active workspace's title-relevant model facts. A window re-resolves its title only when these
/// change, so a same-ID edit (colour, rename) repaints while edits to any other workspace — about 40
/// windows each hold this subscription — emit nothing.
struct ActiveWorkspaceTitleFacts: Equatable {
    let name: String
    let color: WorkspaceColor?

    static func publisher(
        workspaces: some Publisher<[WorkspaceModel], Never>,
        activeWorkspaceID: some Publisher<UUID?, Never>
    ) -> AnyPublisher<ActiveWorkspaceTitleFacts?, Never> {
        workspaces
            .combineLatest(activeWorkspaceID)
            .map { workspaces, activeWorkspaceID in
                activeWorkspaceID
                    .flatMap { id in workspaces.first { $0.id == id } }
                    .map { ActiveWorkspaceTitleFacts(name: $0.name, color: $0.workspaceColor) }
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}

enum PendingInteractionSurface {
    case contextualQuestion
    case agentQuestion
}

/// Represents a command from CLI or URL
struct AppCommand {
    let workspaceName: String?
    let fileList: [String]
    let promptText: String?
    let folderPath: String?

    /// NEW: prompt that should be saved to `PromptViewModel`
    let newPrompt: (title: String, content: String)?

    /// When true, attempt to focus an existing window for the given workspace/folder if already open.
    let focus: Bool?

    /// When true, do not persist this workspace to disk/index (only keep in memory).
    /// If set, you can treat this as "ephemeral" usage.
    let ephemeral: Bool?

    /// When false, skip saving changes to disk/index. If nil or true, persist by default.
    let persist: Bool?

    var isEmpty: Bool {
        workspaceName == nil
            && fileList.isEmpty
            && promptText == nil
            && folderPath == nil
            && newPrompt == nil // <- include new field
            && focus == nil
            && ephemeral == nil
            && persist == nil
    }
}

@MainActor
enum FolderRouteState: Equatable {
    case notRequested
    case unresolved(expectedRoot: WorkspaceRootSetKey)
    case authorityExactRoot(expectedRoot: WorkspaceRootSetKey)
    case pendingPersistentPublication(PendingPersistentWorkspacePublication)
    case ephemeralLiveWindowSupplement(workspaceID: UUID, expectedRoot: WorkspaceRootSetKey)

    var expectedRoot: WorkspaceRootSetKey? {
        switch self {
        case .notRequested:
            nil
        case let .unresolved(expectedRoot),
             let .authorityExactRoot(expectedRoot),
             let .ephemeralLiveWindowSupplement(_, expectedRoot):
            expectedRoot
        case let .pendingPersistentPublication(publication):
            publication.expectedRoot
        }
    }

    var routedPersistentResolution: PersistentFolderOpenProvenance? {
        switch self {
        case .authorityExactRoot, .pendingPersistentPublication:
            .reused
        case .notRequested, .unresolved, .ephemeralLiveWindowSupplement:
            nil
        }
    }

    var logLabel: String {
        switch self {
        case .notRequested:
            "notRequested"
        case .unresolved:
            "unresolved"
        case .authorityExactRoot:
            "authorityExactRoot"
        case .pendingPersistentPublication:
            "pendingPersistentPublication"
        case .ephemeralLiveWindowSupplement:
            "ephemeralLiveWindowSupplement"
        }
    }
}

enum AppCommandExecutionFailure: String, Equatable {
    case invalidFolder
    case workspaceUnavailable
    case workspaceSwitchBlocked
    case authorityFailure
    case routeChangedAfterRetry
    case windowClosed
    case payloadApplicationFailed
}

enum AppCommandPartialSuccessReason: Equatable {
    case cancelled
    case failed(AppCommandExecutionFailure)
}

enum AppCommandExecutionResult: Equatable {
    case completed(workspaceID: UUID?)
    case partialSuccess(workspaceID: UUID, reason: AppCommandPartialSuccessReason)
    case failed(AppCommandExecutionFailure)
    case cancelled
}

typealias AppCommandCompletion = @MainActor (AppCommandExecutionResult) -> Void
typealias AgentSessionHandoffInstructionsProvider = @MainActor () -> String

enum AgentChatHandoffCopyOutcome: Equatable {
    case copied
    case staleTarget
    case instructionsTooLong(count: Int, maximum: Int)
}

/// Holds all of the per-window managers/services.
/// Each new window in the app gets a fresh instance of WindowState.
@MainActor
class WindowState: ObservableObject {
    // MARK: - Shared Services

    /// Single shared MCP service instance across all windows
    static let sharedMCPService = AppGlobalMCPServiceComposition.transport

    // MARK: - Window identification

    private static let mainWindowTabbingIdentifier: NSWindow.TabbingIdentifier = "com.repoprompt.main"

    static var windowCounter: Int {
        MCPRouteIdentityAllocator.latestWindowID
    }

    private static func allocateWindowID() -> Int {
        MCPRouteIdentityAllocator.allocateWindowID()
    }

    #if DEBUG
        static func reserveWindowIDForTesting() -> Int {
            allocateWindowID()
        }
    #endif

    let windowID: Int

    @Published var kind: WindowKind = .standard

    // MARK: - Focus Tracking

    @Published var isCurrentlyFocused: Bool = false

    /// Per-window teardown guard. Not @Published (we don't want SwiftUI updates during teardown).
    private(set) var isClosing: Bool = false {
        didSet {
            guard oldValue != isClosing else { return }
            // Exact candidate lookup excludes this window only after the flag changes.
            AgentSessionLinkCandidateReadinessSignal.didChange()
            if !isPreparedSessionOwner { WindowStatesManager.shared.schedulePreparedOversightCleanup() }
        }
    }

    private var focusCancellables = Set<AnyCancellable>()
    private weak var focusObservedWindow: NSWindow?

    /// Holds Combine subscriptions local to this window state
    private var cancellables = Set<AnyCancellable>()

    /// Called whenever `isCurrentlyFocused` changes.
    var onFocusChanged: ((Bool) -> Void)?

    // MARK: - Presentation Visibility

    /// Whether this window is presented on screen (see `WindowPresentationVisibility`). Unlike
    /// focus, a visible non-key window counts as visible. Presentation-only: consumed solely to stop
    /// decorative animation in hidden windows. `true` until an attached window is sampled.
    @Published private(set) var isPresentationVisible: Bool = true

    private var presentationVisibilityCancellables = Set<AnyCancellable>()
    private weak var presentationVisibilityObservedWindow: NSWindow?

    // MARK: - Per-Window View Models

    let workspaceResources: AgentHostWorkspaceResources
    let workspaceFileContextStore: WorkspaceFileContextStore
    let workspaceSearchService: WorkspaceSearchService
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
    private let domainWorkspacePresentationBridge: DomainWorkspacePresentationBridge?
    weak var windowStatesManager: WindowStatesManager?

    /// Reference to the NSWindow this state is associated with
    weak var nsWindow: NSWindow?
    private var windowDelegateProxy: InterceptingWindowDelegateProxy?

    // MARK: - Agent Mode Titlebar Accessory

    /// Native titlebar edge accessory controller for the Agent mode New Session button
    private weak var agentTitlebarAccessory: AgentModeTitlebarAccessoryViewController?
    /// Whether Agent mode has requested the titlebar accessory be visible
    private var wantsAgentTitlebarAccessory: Bool = false
    /// Action to call when the "New Session" button is tapped
    private var agentNewSessionAction: (() -> Void)?
    private var isAgentSidebarCollapsed = false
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
    private var lastCoherentSessionEntry: WindowSessionEntry?

    /// This window's MCP tools request as it stood when the app began terminating (#143). Quit
    /// teardown (`stopAllServers`) clears the live request, which is not the user's choice, so
    /// every capture after the termination fence records this value instead.
    private var terminationMCPToolsPreference: Bool?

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
    private var coherentTitlePresentation = CoherentWindowTitlePresentation.appDefault
    private var lastAppliedWindowTitle: String?
    /// Workspace ID published by a real switch, with the switching flag and that switch's operation as
    /// observed at publication, not at the deferred title hop, so authority-only adoption or a later
    /// switch that has not yet published is never mistaken for the pending switch of this ID.
    private var titleSwitchPublication: (workspaceID: UUID, wasSwitching: Bool, operationID: UUID?)?

    private func noteActiveWorkspacePublishedForTitle(_ workspaceID: UUID?) {
        let wasSwitching = workspaceManager.isSwitchingWorkspace
        if let workspaceID, wasSwitching {
            titleSwitchPublication = (workspaceID, wasSwitching, workspaceManager.activeWorkspaceSwitch?.operationID)
        } else if workspaceID != titleSwitchPublication?.workspaceID {
            titleSwitchPublication = nil
        }
        requestWindowTitleUpdate(reason: .workspaceChanged)
    }

    private func resolveCoherentTitlePresentation() -> CoherentWindowTitlePresentation {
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

        let label = if workspace.isSystemWorkspace {
            WindowTitleFormatter.defaultTitle
        } else if let number, number >= 2 {
            "\(workspace.name) (\(number))"
        } else {
            workspace.name
        }
        let baseTitle = WindowTitleFormatter.compose(
            workspaceTitle: label,
            agentSessionTitle: workspace.isSystemWorkspace
                ? nil
                : selectedTab.map { AgentSessionRestoreSupport.normalizedSessionTitle($0.name) },
            duplicateWorkspaceTitle: workspace.isSystemWorkspace ? WindowTitleFormatter.defaultTitle : workspace.name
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
            workspaceColor: workspace.isSystemWorkspace ? nil : workspace.workspaceColor
        )
    }

    /// Chat options may act only for the workspace and decorated tab the installed title shows.
    private func titlePresentationAdmits(workspaceID: UUID, tabID: UUID) -> Bool {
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

    private enum CommandHandlingOutcome {
        case terminal(AppCommandExecutionResult)
        case retry(expectedRoot: WorkspaceRootSetKey, failure: AppCommandExecutionFailure)
        case forward(WindowState, FolderRouteState)
    }

    private enum FolderTargetResolution {
        case resolved(ResolvedFolderTarget)
        case retry(expectedRoot: WorkspaceRootSetKey, failure: AppCommandExecutionFailure)
        case terminal(AppCommandExecutionResult)
    }

    private struct ResolvedFolderTarget {
        let workspace: WorkspaceModel
        let source: FolderTargetSource
        let activationState: FolderOpenActivationState
    }

    private struct FolderCandidateRepresentation {
        let workspace: WorkspaceModel
        let source: FolderTargetSource
    }

    @MainActor
    private enum FolderTargetSource {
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
    private var commandQueue: [AppCommandLifetime] = []
    private var isProcessingCommandQueue = false
    #if DEBUG
        private var automaticallyProcessesEnqueuedCommands = true
        private var persistentFolderCreationCommitDidRecordHandlerForTesting: ((UUID) -> Void)?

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
    private var pendingWindowTitleUpdateTask: Task<Void, Never>?
    #if DEBUG
        /// Passive checkpoint after each deferred title resolution, including deduplicated ones.
        private var windowTitleResolutionDidCompleteHandlerForTesting: (@MainActor () -> Void)?

        func setWindowTitleResolutionDidCompleteHandlerForTesting(_ handler: (@MainActor () -> Void)?) {
            windowTitleResolutionDidCompleteHandlerForTesting = handler
        }
    #endif
    /// Lazily scheduled task to coalesce focus updates outside of mutation scopes.
    private var pendingFocusUpdateTask: Task<Void, Never>?
    /// Lazily scheduled task to coalesce focus side-effects outside of mutation scopes.
    private var pendingFocusSideEffectsTask: Task<Void, Never>?
    /// Lazily scheduled task to coalesce presentation-visibility samples outside of mutation scopes.
    private var pendingPresentationVisibilityTask: Task<Void, Never>?

    private var shouldSuppressObservationSideEffects: Bool {
        // Avoid SwiftUI observation churn during teardown/termination.
        isClosing || WindowStatesManager.shared.isTerminating
    }

    private var detachedAgentExecutionAtClose: (
        host: AgentSessionRuntimeHost, switchProvider: AgentModeWorkspaceSwitchSessionProvider?
    )?
    private var isRequestingWorkspaceDeletionClose = false

    func beginClose(preservingOversightIntent: Bool = true) {
        guard !isClosing else { return }
        let manager = windowStatesManager ?? WindowStatesManager.shared
        if !manager.isTerminating, preservingOversightIntent {
            AgentSessionLinkRuntimeBridge.shared.noteOversightWindowClosing(windowID: windowID)
        }
        isClosing = true
        if !manager.isTerminating, !isPreparedSessionOwner, preservingOversightIntent, !isRequestingWorkspaceDeletionClose,
           let host = agentModeViewModel.detachExecutionForWindowClose()
        {
            detachedAgentExecutionAtClose = (host, workspaceManager.agentSwitchSessionProvider)
        } else {
            agentModeViewModel.closeOracleBackgroundWindowAdmission()
        }
        failUnstartedCommandsForWindowClose()

        if !manager.isTerminating, !isPreparedSessionOwner {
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
        if !isPreparedSessionOwner { apiSettingsViewModel.prepareForWindowClose() }
        promptManager.cancelInitialModelRefreshForWindowClose()
        contextBuilderAgentViewModel.prepareForWindowClose()
        workspaceManager.prepareForWindowClose()
        promptManager.gitViewModel.prepareForWindowClose()
    }

    /// Accepted restore execution and the protection session capture relies on. See
    /// `WindowRestoreLifetime` for why the two lifetimes stay independent.
    private var restoreLifetime = WindowRestoreLifetime()
    var hasUnfinishedRestoreExecution: Bool {
        restoreLifetime.hasUnfinishedExecution
    }

    var abandonedRestoreCount: Int {
        restoreLifetime.abandonedRestoreCount
    }

    private(set) var claimedInitialRefreshDeferralID: UUID?
    private(set) var claimedInitialRefreshDeferralWaiterID: UUID?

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

    convenience init(domainRuntime: MCPDomainRuntime, automaticProviderModelDiscoveryEnabled: Bool = true) {
        self.init(
            contextBuilderProviderFactory: nil,
            loadStoredAPISettingsDataOnInit: true,
            codexModelPollingService: .shared,
            automaticProviderModelDiscoveryEnabled: automaticProviderModelDiscoveryEnabled,
            domainRuntimeOverride: domainRuntime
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

    #endif

    /// Compatibility for visible-presentation lifetime callers pending their census cleanup.
    /// All WindowStates are now presenters; saved execution never constructs one.
    let isPreparedSessionOwner = false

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
        mcpTransport: MCPService? = nil
    ) {
        // Assign a unique window ID
        windowID = WindowState.allocateWindowID()
        let manager = WindowStatesManager.shared

        let claimedInitialRefreshDeferral = manager.claimInitialRefreshDeferralForNewWindow()
        let deferredInitialAgentSystemWorkspaceRefresh = claimedInitialRefreshDeferral != nil
        claimedInitialRefreshDeferralID = claimedInitialRefreshDeferral?.id
        claimedInitialRefreshDeferralWaiterID = claimedInitialRefreshDeferral?.waiterID

        // ️⃣ Connect to the global WindowStatesManager singleton
        windowStatesManager = manager

        let compositionSpan = StartupPhaseLog.begin(.windowComposition, window: windowID)
        let composition = WindowStateCompositionFactory.make(
            windowID: windowID,
            deferredInitialAgentSystemWorkspaceRefresh: deferredInitialAgentSystemWorkspaceRefresh,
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

        workspaceResources = composition.workspaceResources
        workspaceFileContextStore = composition.workspaceFileContextStore
        workspaceSearchService = composition.workspaceSearchService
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
        domainWorkspacePresentationBridge = composition.domainWorkspacePresentationBridge

        workspaceSticker.onSelectColor = { [weak self] workspaceID, color in
            self?.setTitleWorkspaceColor(color, expectedWorkspaceID: workspaceID)
        }
        workspaceManager.isUnusedAutomaticChat = { [weak oracleViewModel] id in
            oracleViewModel?.isUnusedImplicitDefaultChat(id) == true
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
            Task {
                guard !self.isClosing else { return }
                StartupPhaseLog.mark(.initCallbackStart, window: self.windowID)
                self.applyPendingRestoreEntryIfPossible()
                await self.processCommands()
            }
        }

        // Default activation can finish before the authority catalog is accepted. A later
        // accepted publication must release queued restores without polling the legacy index.
        workspaceManager.$workspaceChooserPresentation
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.applyPendingRestoreEntryIfPossible()
            }
            .store(in: &cancellables)

        // Once this window lands on any real workspace, a protected restore entry no longer
        // describes it. This covers a successful restore, a user switch, and a restore whose
        // switch was refused after resolution succeeded -- and it lets a later deliberate switch
        // back to Default persist normally. The witness is taken at publication, before the
        // deferred hop, so a selection published before a newer acceptance cannot release it.
        workspaceManager.$activeWorkspaceID
            .map { [weak self] newWorkspaceID in
                (newWorkspaceID, self?.restoreLifetime.selectionWitness)
            }
            .receive(on: RunLoop.main)
            .sink { [weak self] newWorkspaceID, witness in
                guard let self,
                      let newWorkspaceID,
                      let witness,
                      let workspace = workspaceManager.workspaces.first(where: { $0.id == newWorkspaceID }),
                      !workspace.isSystemWorkspace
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

    private func notificationTargetsActiveComposeTab(_ notification: Notification) -> Bool {
        guard let notifiedWindowID = notification.userInfo?["windowID"] as? Int,
              notifiedWindowID == windowID,
              let tabID = notification.userInfo?["tabID"] as? UUID,
              tabID == promptManager.activeComposeTabID
        else { return false }
        return true
    }

    private func setupMCPAutoStart() {
        Task { [weak self] in
            await self?.mcpServer.startServer()
        }
    }

    // MARK: - Window Management

    /// Attaches the NSWindow to this state and updates the title.
    /// Uses deferred title update to avoid triggering layout during window lifecycle events
    /// (REPOPROMPT-1K4 fix).
    func attachWindow(_ window: NSWindow?) {
        performWindowAttachment(window, update: updateAttachedWindow)
    }

    /// The admission boundary is window-independent so a deferred attach can be tested without
    /// opening an AppKit window. Detach must still clean up after closing has begun.
    func performWindowAttachment<Window>(_ window: Window?, update: (Window?) -> Void) {
        // WindowAccessor may deliver its deferred callback after the idempotent beginClose ran.
        guard window == nil || !isClosing else { return }
        update(window)
    }

    private func updateAttachedWindow(_ window: NSWindow?) {
        // Detach path (always do the cleanup even if both are nil)
        if window == nil {
            let oldWindow = nsWindow
            dismissStickerPickerBeforeLosingAnchor()
            detachTitlebarAccessoryControllers(from: oldWindow)
            nsWindow = nil
            removeFocusObservers()
            removePresentationVisibilityObservers()
            pendingWindowTitleUpdateTask?.cancel()
            pendingWindowTitleUpdateTask = nil
            pendingFocusUpdateTask?.cancel()
            pendingFocusUpdateTask = nil
            scheduleFocusUpdate(false)
            schedulePresentationVisibilityUpdate(from: nil)
            return
        }
        guard let window else { return }

        if nsWindow === window {
            configureWindowChrome(for: window)
            ensureWindowDelegateProxy(for: window)
            scheduleFocusUpdate(from: window)
            schedulePresentationVisibilityUpdate(from: window)
            requestWindowTitleUpdate(reason: .windowAttached)
            applyAgentTitlebarAccessoryIfPossible()
            return
        }

        if let oldWindow = nsWindow, oldWindow !== window {
            dismissStickerPickerBeforeLosingAnchor()
            detachTitlebarAccessoryControllers(from: oldWindow)
        }
        nsWindow = window
        if AppLaunchConfiguration.current.isUITestSession {
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
        }
        configureWindowChrome(for: window)
        installFocusObservers(for: window)
        scheduleFocusUpdate(from: window)
        installPresentationVisibilityObservers(for: window)
        schedulePresentationVisibilityUpdate(from: window)
        ensureWindowDelegateProxy(for: window)
        // Use deferred update to avoid recursive layout issues
        requestWindowTitleUpdate(reason: .windowAttached)
        // Install Agent mode titlebar accessory if requested before window was attached
        applyAgentTitlebarAccessoryIfPossible()
        StartupPhaseLog.mark(.windowAttached, window: windowID)
    }

    /// A live detach or window replacement removes the sticker's anchors, and the next window's
    /// hosts must not inherit an open picker. A true close publishes nothing.
    private func dismissStickerPickerBeforeLosingAnchor() {
        guard !shouldSuppressObservationSideEffects else { return }
        workspaceSticker.dismissPicker()
    }

    private func configureWindowChrome(for window: NSWindow) {
        // Give independently created SwiftUI scenes one explicit main-window tabbing group so
        // AppKit keeps Merge All Windows available from whichever main window is active.
        window.tabbingIdentifier = Self.mainWindowTabbingIdentifier
        window.tabbingMode = .automatic

        // Keep titlebar visually continuous with content (no horizontal separator).
        window.toolbar?.showsBaselineSeparator = false
        if #unavailable(macOS 15.0) {
            window.titleVisibility = .hidden
        }
        // SwiftUI can recreate toolbar chrome during toolbar updates; re-apply on next runloop.
        DispatchQueue.main.async { [weak window] in
            window?.toolbar?.showsBaselineSeparator = false
            if #unavailable(macOS 15.0) {
                window?.titleVisibility = .hidden
            }
        }
    }

    private func ensureWindowDelegateProxy(for window: NSWindow) {
        if let proxy = windowDelegateProxy {
            if window.delegate !== proxy {
                proxy.forwardedDelegate = window.delegate
                window.delegate = proxy
            }
        } else {
            let proxy = InterceptingWindowDelegateProxy(windowState: self, forwardedDelegate: window.delegate)
            windowDelegateProxy = proxy
            window.delegate = proxy
        }
    }

    private func installFocusObservers(for window: NSWindow) {
        guard focusObservedWindow !== window else { return }
        removeFocusObservers()
        focusObservedWindow = window

        let nc = NotificationCenter.default

        nc.publisher(for: NSWindow.didBecomeKeyNotification, object: window)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let appIsActive = NSApplication.shared.isActive
                scheduleFocusUpdate(appIsActive)
                if appIsActive { workspaceManager.refreshWorkspaceOpeningAvailability() }
            }
            .store(in: &focusCancellables)

        nc.publisher(for: NSWindow.didResignKeyNotification, object: window)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleFocusUpdate(false)
            }
            .store(in: &focusCancellables)

        nc.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self, weak window] _ in
                guard let self, let window else { return }
                scheduleFocusUpdate(window.isKeyWindow)
                if window.isKeyWindow { workspaceManager.refreshWorkspaceOpeningAvailability() }
            }
            .store(in: &focusCancellables)

        nc.publisher(for: NSApplication.didResignActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleFocusUpdate(false)
            }
            .store(in: &focusCancellables)
    }

    private func removeFocusObservers() {
        focusCancellables.removeAll()
        focusObservedWindow = nil
    }

    private func installPresentationVisibilityObservers(for window: NSWindow) {
        guard !isClosing, presentationVisibilityObservedWindow !== window else { return }
        removePresentationVisibilityObservers()
        presentationVisibilityObservedWindow = window

        let nc = NotificationCenter.default
        let publishers = WindowPresentationVisibility.windowNotifications.map {
            nc.publisher(for: $0, object: window)
        } + WindowPresentationVisibility.applicationNotifications.map {
            nc.publisher(for: $0)
        }
        for publisher in publishers {
            publisher
                .receive(on: RunLoop.main)
                .sink { [weak self, weak window] _ in
                    guard let self, let window else { return }
                    schedulePresentationVisibilityUpdate(from: window)
                }
                .store(in: &presentationVisibilityCancellables)
        }
    }

    private func removePresentationVisibilityObservers() {
        presentationVisibilityCancellables.removeAll()
        presentationVisibilityObservedWindow = nil
    }

    /// Samples after a yield so a notification delivered mid-update never publishes in place, and
    /// only for the window still attached; `nil` (detached) restores the unknown-is-visible default.
    private func schedulePresentationVisibilityUpdate(from window: NSWindow?) {
        guard !shouldSuppressObservationSideEffects else { return }
        pendingPresentationVisibilityTask?.cancel()
        pendingPresentationVisibilityTask = Task { [weak self, weak window] in
            guard let self else { return }
            await Task.yield()
            guard !Task.isCancelled, !shouldSuppressObservationSideEffects else { return }
            let visible: Bool
            if let window {
                guard nsWindow === window else { return }
                visible = WindowPresentationVisibility.sample(window)
            } else {
                guard nsWindow == nil else { return }
                visible = true
            }
            guard isPresentationVisible != visible else { return }
            isPresentationVisible = visible
        }
    }

    private var hasHadInitialFocus = false

    private func setFocused(_ focused: Bool) {
        guard !shouldSuppressObservationSideEffects else { return }
        guard isCurrentlyFocused != focused else { return }
        isCurrentlyFocused = focused
        if focused {
            let forceDevinRefresh = hasHadInitialFocus
            hasHadInitialFocus = true
            Task { [weak apiSettingsViewModel] in
                await apiSettingsViewModel?.refreshDirectCLIProviderConnectionState(forceDevinRefresh: forceDevinRefresh)
            }
        }
        NotificationService.shared.agentNotifications.visibilityMayHaveChanged()
        workspaceFilesViewModel.setWindowFocused(focused)
        scheduleFocusSideEffects(focused)
    }

    private func scheduleFocusUpdate(from window: NSWindow) {
        let focused = NSApplication.shared.isActive && window.isKeyWindow
        scheduleFocusUpdate(focused)
    }

    private func scheduleFocusUpdate(_ focused: Bool) {
        guard !shouldSuppressObservationSideEffects else { return }
        pendingFocusUpdateTask?.cancel()
        pendingFocusUpdateTask = Task { [weak self] in
            guard let self else { return }
            await Task.yield()
            guard !shouldSuppressObservationSideEffects else { return }
            applyFocus(focused)
        }
    }

    private func scheduleFocusSideEffects(_ focused: Bool) {
        guard !shouldSuppressObservationSideEffects else { return }
        pendingFocusSideEffectsTask?.cancel()
        pendingFocusSideEffectsTask = Task { [weak self] in
            guard let self else { return }
            await Task.yield()
            guard !shouldSuppressObservationSideEffects else { return }
            guard isCurrentlyFocused == focused else { return }
            onFocusChanged?(focused)
        }
    }

    @MainActor
    private func applyFocus(_ focused: Bool) {
        setFocused(focused)
    }

    /// Safe to call from WindowAccessor notifications; doesn't mutate SwiftUI state.
    private func reassertWindowTitle() {
        guard !shouldSuppressObservationSideEffects else { return }
        applyCoherentWindowTitle()
    }

    /// Installs one complete resolution and reasserts the same string to SwiftUI and AppKit.
    @MainActor
    private func applyCoherentWindowTitle() {
        coherentTitlePresentation = resolveCoherentTitlePresentation()
        let title = coherentTitlePresentation.renderedTitle
        if displayedWindowTitle != title {
            displayedWindowTitle = title
        }
        refreshAgentChatTitleCluster()
        guard let window = nsWindow else { return }
        if window.title == title, lastAppliedWindowTitle == title {
            return
        }
        window.title = title
        lastAppliedWindowTitle = title
    }

    func makeCloseImpactSnapshot() -> WindowCloseImpactSnapshot {
        let manager = windowStatesManager ?? WindowStatesManager.shared
        let allWindows = manager.allWindows
        let mcpEnabledWindowIDs = Set(manager.mcpEnabledWindowIDs())
        let activityItems = workspaceManager.activeSessionSnapshot().items.map {
            WindowCloseActivityItem(
                id: $0.id,
                count: $0.count,
                singularLabel: $0.singularLabel,
                pluralLabel: $0.pluralLabel
            )
        }

        return WindowCloseImpactSnapshot(
            isTerminating: manager.isTerminating,
            isLastAppWindow: allWindows.count == 1 && allWindows.first === self,
            isLastMCPEnabledWindow: mcpEnabledWindowIDs.count == 1 && mcpEnabledWindowIDs.contains(windowID),
            activeItems: activityItems,
            mcp: mcpServer.closeSafetyState
        )
    }

    @discardableResult
    func closeActiveComposeTabFromShortcut() -> Task<Void, Never>? {
        guard let activeTabID = promptManager.activeComposeTabID,
              promptManager.canCloseActiveComposeTab
        else {
            return nil
        }

        return Task {
            await AgentSessionDeletionOrigin.currentTaskLocal.withValue(.userUI) {
                _ = await promptManager.stashTab(activeTabID)
            }
        }
    }

    /// Starts a new Agent session tab (mirrors the titlebar "New Session" control).
    func startNewAgentSessionFromGlobalShortcut() {
        guard workspaceManager.activeWorkspace?.isSystemWorkspace == false else { return }

        Task {
            let activeTabID = await MainActor.run { agentModeViewModel.currentTabID }
            if await MainActor.run(body: { agentModeViewModel.shouldSwallowNewSessionClick(for: activeTabID) }) {
                return
            }
            await agentModeViewModel.openNewAgentComposer()
        }
    }

    /// Stops the current session's active run through the same guarded target as the composer
    /// Stop button. Returns `false` when there is nothing to stop.
    @discardableResult
    func stopAgentRunFromShortcut() -> Bool {
        let viewModel = agentModeViewModel
        guard viewModel.isAgentModeActive else { return false }
        if let target = viewModel.composerRunCancelTarget(tabID: viewModel.currentTabID) {
            Task { _ = await viewModel.cancelAgentRun(target: target) }
            return true
        }
        guard let target = viewModel.composerOracleBackgroundCancelTarget(tabID: viewModel.currentTabID) else { return false }
        Task { _ = await viewModel.cancelOracleBackground(target: target) }
        return true
    }

    /// Moves focus to the current session's composer. Ending the current field's editing first
    /// matches clicking into the composer; the composer still validates its tab and window.
    func focusAgentComposerFromShortcut() {
        let viewModel = agentModeViewModel
        guard viewModel.isAgentModeActive, let tabID = viewModel.currentTabID, let nsWindow else { return }
        if nsWindow.firstResponder !== nsWindow { nsWindow.makeFirstResponder(nil) }
        viewModel.repromptUIStore.requestComposerFocus(tabID: tabID)
    }

    /// Restores the most recently stashed session, like reopening the last closed tab.
    func reopenLastStashedAgentSessionFromShortcut() {
        guard let workspace = workspaceManager.activeWorkspace, !workspace.isSystemWorkspace,
              agentModeViewModel.canPerformDirectSidebarCommand(workspaceID: workspace.id),
              let stashed = workspace.stashedTabs.max(by: { $0.stashedAt < $1.stashedAt })
        else { return }
        Task { await promptManager.unstashTab(stashed.id) }
    }

    /// Switches to the next session in sidebar order with an unseen attention badge.
    func focusNextAttentionAgentSessionFromShortcut() {
        guard workspaceManager.activeWorkspace?.isSystemWorkspace == false,
              let tabID = agentModeViewModel.nextAttentionSidebarSessionTabID(
                  from: promptManager.activeComposeTabID,
                  in: promptManager.currentComposeTabs
              )
        else { return }
        Task { await promptManager.switchComposeTab(tabID) }
    }

    func requestClose(authorization: WindowCloseAuthorization? = nil) {
        // A vetoed deletion close must not turn a subsequent ordinary close into retirement.
        let wasRequestingDeletionClose = isRequestingWorkspaceDeletionClose
        isRequestingWorkspaceDeletionClose = wasRequestingDeletionClose || authorization?.source == .workspaceDelete
        defer { isRequestingWorkspaceDeletionClose = wasRequestingDeletionClose }
        if let authorization {
            closeCoordinator.enqueueAuthorization(authorization)
        }
        nsWindow?.performClose(nil)
    }

    // MARK: - Agent Mode Titlebar Accessory

    @discardableResult
    private func removeTitlebarAccessory(
        _ accessory: NSTitlebarAccessoryViewController?,
        from window: NSWindow? = nil
    ) -> Bool {
        guard let accessory, let window = window ?? nsWindow else { return false }
        let indexes = window.titlebarAccessoryViewControllers.enumerated().compactMap { index, candidate in
            candidate === accessory ? index : nil
        }
        guard !indexes.isEmpty else { return false }

        for index in indexes.sorted(by: >) {
            window.removeTitlebarAccessoryViewController(at: index)
        }
        configureWindowChrome(for: window)
        return true
    }

    private func detachTitlebarAccessoryControllers(from window: NSWindow?) {
        let accessories: [NSTitlebarAccessoryViewController] = [
            agentTitlebarAccessory as NSTitlebarAccessoryViewController?
        ].compactMap(\.self)

        if let window, !accessories.isEmpty {
            let accessoryIDs = Set(accessories.map { ObjectIdentifier($0) })
            let indexes = window.titlebarAccessoryViewControllers.enumerated().compactMap { index, candidate in
                accessoryIDs.contains(ObjectIdentifier(candidate)) ? index : nil
            }

            for index in indexes.sorted(by: >) {
                window.removeTitlebarAccessoryViewController(at: index)
            }
            if !indexes.isEmpty {
                configureWindowChrome(for: window)
            }
        }

        agentTitlebarAccessory = nil
    }

    private func clearTitlebarAccessoryRequestsForClose() {
        wantsAgentTitlebarAccessory = false
        agentNewSessionAction = nil
    }

    private func currentAgentTitlebarChatOptionsTarget() -> AgentChatOptionsMenuTarget? {
        guard wantsAgentTitlebarAccessory,
              let workspace = workspaceManager.activeWorkspace,
              let tabID = promptManager.activeComposeTabID,
              agentModeViewModel.currentTabID == tabID,
              let tab = workspace.composeTabs.first(where: { $0.id == tabID }),
              let agentSessionID = agentModeViewModel.explicitActiveSessionID(for: tabID),
              titlePresentationAdmits(workspaceID: workspace.id, tabID: tabID)
        else {
            return nil
        }
        return AgentChatOptionsMenuTarget(
            windowID: windowID,
            workspaceID: workspace.id,
            tabID: tabID,
            agentSessionID: agentSessionID,
            tabName: tab.name
        )
    }

    func agentChatTitleClusterMenuTargetIsValid(_ target: AgentChatOptionsMenuTarget) -> Bool {
        guard target.windowID == windowID,
              let workspace = workspaceManager.activeWorkspace,
              workspace.id == target.workspaceID,
              workspace.composeTabs.contains(where: { $0.id == target.tabID }),
              titlePresentationAdmits(workspaceID: target.workspaceID, tabID: target.tabID)
        else {
            return false
        }
        guard let tab = workspace.composeTabs.first(where: { $0.id == target.tabID }),
              tab.name == target.tabName
        else {
            return false
        }
        return agentModeViewModel.explicitActiveSessionID(for: target.tabID) == target.agentSessionID
    }

    func agentChatTitleClusterMenuSnapshot() -> AgentChatOptionsMenuSnapshot? {
        guard let target = currentAgentTitlebarChatOptionsTarget(),
              agentChatTitleClusterMenuTargetIsValid(target),
              let tab = workspaceManager.activeWorkspace?.composeTabs.first(where: { $0.id == target.tabID })
        else {
            refreshAgentChatTitleCluster()
            return nil
        }
        return AgentChatOptionsMenuSnapshot(
            target: target,
            isPinned: tab.isPinned,
            copySessionIDTarget: agentModeViewModel.agentSessionCopyIDTarget(
                tabID: target.tabID,
                sessionID: target.agentSessionID,
                tabName: tab.name
            )
        )
    }

    /// Keyboard actions reuse the titlebar's captured, revalidated targets and confirmation UI.
    func performAgentChatShortcut(_ action: AgentChatShortcutAction) {
        guard !isClosing,
              NSApplication.shared.modalWindow == nil,
              nsWindow?.attachedSheet == nil,
              let snapshot = agentChatTitleClusterMenuSnapshot()
        else { return }
        action.perform(snapshot: snapshot, actions: agentChatTitleClusterMenuActions())
    }

    func agentChatTitleClusterMenuActions(
        handoffInstructionsProvider: @escaping AgentSessionHandoffInstructionsProvider = {
            GlobalSettingsStore.shared.agentSessionHandoffInstructions()
        },
        handoffOversizedFeedback: ((Int, Int) -> Void)? = nil,
        copyToClipboard: @escaping (String) -> Void = { value in
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(value, forType: .string)
        }
    ) -> AgentChatOptionsMenuActions {
        AgentChatOptionsMenuActions(
            togglePin: { [weak self] target in
                self?.toggleAgentChatPinFromTitlebar(target: target)
            },
            rename: { [weak self] target in
                self?.renameAgentChatFromTitlebar(target: target)
            },
            stash: { [weak self] target in
                self?.stashAgentChatFromTitlebar(target: target)
            },
            copyHandoffPrompt: { [weak self] target in
                self?.copyAgentChatHandoffPromptFromTitlebar(
                    target: target,
                    handoffInstructionsProvider: handoffInstructionsProvider,
                    handoffOversizedFeedback: handoffOversizedFeedback,
                    copyToClipboard: copyToClipboard
                )
            },
            copySessionID: { [weak self] target in
                self?.copyAgentSessionIDFromTitlebar(target: target, copyToClipboard: copyToClipboard)
            },
            delete: { [weak self] target in
                self?.confirmDeleteAgentChatFromTitlebar(target: target)
            }
        )
    }

    /// Titlebar Copy Session ID.
    ///
    /// Revalidates the generation-bearing capture immediately before writing. A stale capture writes
    /// nothing to the clipboard and shows no confirmation, so the user is never told a copy happened
    /// for a session that already rebound or closed.
    @discardableResult
    func copyAgentSessionIDFromTitlebar(
        target: AgentSessionCopyIDTarget,
        copyToClipboard: (String) -> Void = { value in
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(value, forType: .string)
        }
    ) -> Bool {
        guard !isClosing,
              target.windowID == windowID,
              titlePresentationAdmits(workspaceID: target.workspaceID, tabID: target.tabID)
        else { return false }
        let copied = agentModeViewModel.copyAgentSessionID(
            target: target,
            isWindowClosing: isClosing,
            copyToClipboard: copyToClipboard
        )
        guard copied else { return false }
        agentChatTitleCluster.showCopiedNotice("Session ID copied")
        return true
    }

    private func refreshAgentChatTitleCluster() {
        agentChatTitleCluster.update(
            title: displayedWindowTitle,
            showsChatOptions: currentAgentTitlebarChatOptionsTarget() != nil
        )
        let stickerVisibilityChanged = workspaceSticker.update(
            workspaceID: titleColorableWorkspace()?.id,
            color: coherentTitlePresentation.workspaceColor
        )
        // The collapsed accessory's width depends on whether it shows the sticker.
        if stickerVisibilityChanged, isAgentSidebarCollapsed {
            applyAgentTitlebarAccessoryIfPossible()
        }
    }

    /// The workspace the installed title shows, when it can be coloured (not System).
    private func titleColorableWorkspace() -> WorkspaceModel? {
        guard let workspaceID = coherentTitlePresentation.workspaceID,
              let workspace = workspaceManager.workspace(withID: workspaceID),
              !workspace.isSystemWorkspace
        else { return nil }
        return workspace
    }

    /// Sticker picker action: colours the workspace whose name the title shows, only while it is
    /// still the workspace the picker was opened for. Once the title shows another workspace the
    /// click writes nothing; while a switch is still pending the title still shows the original
    /// workspace, so the click colours that one.
    func setTitleWorkspaceColor(_ color: WorkspaceColor?, expectedWorkspaceID: UUID) {
        guard !isClosing,
              let workspace = titleColorableWorkspace(),
              workspace.id == expectedWorkspaceID
        else { return }
        workspaceManager.setWorkspaceColor(workspace, color: color)
    }

    private func toggleAgentChatPinFromTitlebar(target: AgentChatOptionsMenuTarget) {
        guard agentChatTitleClusterMenuTargetIsValid(target) else { return }
        promptManager.toggleComposeTabPinned(target.tabID)
    }

    private func copyAgentChatHandoffPromptFromTitlebar(
        target: AgentChatOptionsMenuTarget,
        handoffInstructionsProvider: AgentSessionHandoffInstructionsProvider,
        handoffOversizedFeedback: ((Int, Int) -> Void)?,
        copyToClipboard: (String) -> Void
    ) {
        guard !isClosing, agentChatTitleClusterMenuTargetIsValid(target) else { return }
        let instructions = handoffInstructionsProvider()
        let outcome = performAgentChatHandoffCopy(
            target: target,
            instructions: instructions,
            copyToClipboard: copyToClipboard
        )
        guard case let .instructionsTooLong(count, maximum) = outcome else { return }
        if let handoffOversizedFeedback {
            handoffOversizedFeedback(count, maximum)
        } else {
            presentAgentChatHandoffInstructionsTooLongFeedback(count: count, maximum: maximum)
        }
    }

    @discardableResult
    private func performAgentChatHandoffCopy(
        target: AgentChatOptionsMenuTarget,
        instructions: String,
        copyToClipboard: (String) -> Void
    ) -> AgentChatHandoffCopyOutcome {
        guard !isClosing, agentChatTitleClusterMenuTargetIsValid(target) else {
            return .staleTarget
        }
        switch AgentSessionHandoffInstructionsPolicy.validation(of: instructions) {
        case .valid:
            break
        case let .tooLong(count, maximum):
            return .instructionsTooLong(count: count, maximum: maximum)
        }

        let prompt = AgentSessionHandoffPrompt.render(
            target: target,
            cliCommandName: MCPFilesystemConstants.identity.pathCLICommandName,
            instructions: instructions
        )
        copyToClipboard(prompt)
        return .copied
    }

    private func presentAgentChatHandoffInstructionsTooLongFeedback(count: Int, maximum: Int) {
        guard !isClosing, let window = nsWindow, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Handoff Instructions Too Long"
        alert.informativeText = "The saved default contains \(count) characters; the maximum is \(maximum). Shorten or clear it in Settings → Agent Mode → Handoff Instructions, then try again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    private func stashAgentChatFromTitlebar(target: AgentChatOptionsMenuTarget) {
        guard agentChatTitleClusterMenuTargetIsValid(target) else { return }
        Task { @MainActor [weak self] in
            guard let self, agentChatTitleClusterMenuTargetIsValid(target) else { return }
            await promptManager.stashTab(
                target.tabID,
                isMutationContextCurrent: { [weak self] in
                    self?.agentChatTitleClusterMenuTargetIsValid(target) == true
                }
            )
        }
    }

    private func renameAgentChatFromTitlebar(target: AgentChatOptionsMenuTarget) {
        guard agentChatTitleClusterMenuTargetIsValid(target) else { return }
        let currentName = target.tabName
        let alert = NSAlert()
        alert.messageText = "Rename chat"
        alert.informativeText = "Choose a new name for this chat."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(string: currentName)
        input.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        input.selectText(nil)
        alert.accessoryView = input

        let applyRename: (NSApplication.ModalResponse) -> Void = { [weak self, weak input] response in
            guard response == .alertFirstButtonReturn,
                  let self,
                  let input,
                  agentChatTitleClusterMenuTargetIsValid(target)
            else { return }
            let newName = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !newName.isEmpty, newName != currentName else { return }
            agentModeViewModel.renameSession(tabID: target.tabID, to: newName)
        }

        if let window = nsWindow {
            alert.beginSheetModal(for: window, completionHandler: applyRename)
        } else {
            applyRename(alert.runModal())
        }
    }

    private func confirmDeleteAgentChatFromTitlebar(target: AgentChatOptionsMenuTarget) {
        guard agentChatTitleClusterMenuTargetIsValid(target) else { return }
        let alert = NSAlert()
        alert.messageText = "Delete chat?"
        alert.informativeText = "This permanently deletes “\(target.tabName)”."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")

        let applyDelete: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn,
                  let self,
                  agentChatTitleClusterMenuTargetIsValid(target)
            else { return }
            Task { @MainActor [weak self] in
                guard let self, agentChatTitleClusterMenuTargetIsValid(target) else { return }
                #if DEBUG
                    agentModeViewModel.debugBeginSidebarDeleteRequest(
                        tabID: target.tabID,
                        source: "WindowState.titlebarDelete",
                        reason: "titlebar_delete_confirmation"
                    )
                #endif
                await deleteAgentChatFromTitlebar(target: target)
            }
        }

        if let window = nsWindow {
            alert.beginSheetModal(for: window, completionHandler: applyDelete)
        } else {
            applyDelete(alert.runModal())
        }
    }

    /// Executes the confirmed titlebar Delete action, retaining its stale-target guard.
    func deleteAgentChatFromTitlebar(target: AgentChatOptionsMenuTarget) async {
        guard agentChatTitleClusterMenuTargetIsValid(target) else { return }
        await promptManager.closeComposeTab(
            target.tabID,
            deletionOrigin: .userUI,
            isMutationContextCurrent: { [weak self] in
                self?.agentChatTitleClusterMenuTargetIsValid(target) == true
            }
        )
    }

    /// Shows or hides the Agent mode New Session titlebar edge accessory.
    /// - Parameters:
    ///   - visible: Whether to show the accessory
    ///   - onNewSession: Action to call when button is tapped (required when visible is true)
    func setAgentTitlebarAccessoryVisible(_ visible: Bool, onNewSession: (() -> Void)? = nil) {
        if visible {
            guard !shouldSuppressObservationSideEffects else { return }
            wantsAgentTitlebarAccessory = true
            agentNewSessionAction = onNewSession
            refreshAgentChatTitleCluster()
            applyAgentTitlebarAccessoryIfPossible()
        } else {
            wantsAgentTitlebarAccessory = false
            agentNewSessionAction = nil
            // Leaving Agent mode hides both sticker hosts; an open picker must not survive the return.
            workspaceSticker.dismissPicker()
            removeAgentTitlebarAccessory()
            refreshAgentChatTitleCluster()
        }
    }

    /// Tells the accessory the sidebar was hidden or shown: compose moves into it while hidden.
    func setAgentSidebarCollapsed(_ collapsed: Bool) {
        guard isAgentSidebarCollapsed != collapsed else { return }
        isAgentSidebarCollapsed = collapsed
        // The sticker moves to the other host, so an open picker would lose its anchor.
        workspaceSticker.dismissPicker()
        applyAgentTitlebarAccessoryIfPossible()
    }

    /// Installs the titlebar accessory if conditions are met (Agent mode active + window attached)
    private func applyAgentTitlebarAccessoryIfPossible() {
        guard !shouldSuppressObservationSideEffects,
              wantsAgentTitlebarAccessory,
              let window = nsWindow,
              let action = agentNewSessionAction
        else {
            return
        }

        let windowID = windowID
        let toggleSidebar = {
            NotificationCenter.default.post(
                name: .toggleRepoPromptNavigationSidebar,
                object: nil,
                userInfo: ["windowID": windowID]
            )
        }
        if let existing = agentTitlebarAccessory {
            existing.update(
                isSidebarCollapsed: isAgentSidebarCollapsed,
                workspaceSticker: workspaceSticker,
                onToggleSidebar: toggleSidebar,
                onNewSession: action
            )
            if !window.titlebarAccessoryViewControllers.contains(where: { $0 === existing }) {
                window.addTitlebarAccessoryViewController(existing)
            }
        } else {
            let accessory = AgentModeTitlebarAccessoryViewController(
                isSidebarCollapsed: isAgentSidebarCollapsed,
                workspaceSticker: workspaceSticker,
                onToggleSidebar: toggleSidebar,
                onNewSession: action
            )
            window.addTitlebarAccessoryViewController(accessory)
            agentTitlebarAccessory = accessory
        }
        configureWindowChrome(for: window)
        collapseRedundantSingleWindowTabBarIfNeeded(for: window)
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window else { return }
            collapseRedundantSingleWindowTabBarIfNeeded(for: window)
        }
    }

    private func collapseRedundantSingleWindowTabBarIfNeeded(for window: NSWindow) {
        guard let tabbedWindows = window.tabbedWindows,
              tabbedWindows.count == 1,
              window.tabGroup?.isTabBarVisible == true
        else {
            return
        }
        window.toggleTabBar(nil)
    }

    /// Removes the titlebar accessory from the window
    private func removeAgentTitlebarAccessory() {
        let accessory = agentTitlebarAccessory
        removeTitlebarAccessory(accessory)
        agentTitlebarAccessory = nil
    }

    func requestWindowTitleUpdate(reason: WindowTitleUpdateReason = .unspecified) {
        _ = reason
        scheduleWindowTitleUpdate()
    }

    /// Updates the window title to include the workspace name and instance number
    func updateWindowTitleIfPossible() {
        requestWindowTitleUpdate(reason: .explicit)
    }

    /// Only update the window title after a deferred hop to avoid recursive layout issues.
    private func scheduleWindowTitleUpdate() {
        guard !shouldSuppressObservationSideEffects else { return }
        pendingWindowTitleUpdateTask?.cancel()
        pendingWindowTitleUpdateTask = Task { [weak self] in
            // Ensure this cannot run re-entrantly during a layout/constraints pass. Resolve `self`
            // only after the hop: a deferred title update must never keep a closing window alive.
            await Task.yield()
            guard let self else { return }
            guard !shouldSuppressObservationSideEffects else { return }
            performWindowTitleUpdateIfWorkspaceAvailable()
        }
    }

    @MainActor
    private func performWindowTitleUpdateIfWorkspaceAvailable() {
        applyCoherentWindowTitle()
        #if DEBUG
            windowTitleResolutionDidCompleteHandlerForTesting?()
        #endif
    }

    // ------------------------------------------------------------------
    // MARK: – MCP server helpers (simple wrappers)

    /// ------------------------------------------------------------------
    func startMCPServer() {
        Task { await WindowState.sharedMCPService.join(windowID: windowID) }
    }

    func stopMCPServer() {
        Task { await WindowState.sharedMCPService.leave(windowID: windowID) }
    }

    // MARK: - Command handling

    /// Decodes percent-encodings and expands '~' in a file path
    private func decodeAndExpandTilde(_ rawPath: String) -> String {
        // Decode percent-encoded strings, e.g. "%7E" -> "~", "%20" -> " "
        guard let decoded = rawPath.removingPercentEncoding else {
            return (rawPath as NSString).expandingTildeInPath
        }
        // Then expand '~'
        return (decoded as NSString).expandingTildeInPath
    }

    func enqueueCommand(
        _ command: AppCommand,
        completion: AppCommandCompletion? = nil
    ) {
        let folderRoute: FolderRouteState = if let folderPath = command.folderPath, !folderPath.isEmpty {
            .unresolved(expectedRoot: WorkspaceRootSetKey(paths: [folderPath]))
        } else {
            .notRequested
        }
        enqueueCommand(command, folderRoute: folderRoute, completion: completion)
    }

    func enqueueCommand(
        _ command: AppCommand,
        folderRoute: FolderRouteState,
        completion: AppCommandCompletion? = nil
    ) {
        let queuedCommand = AppCommandLifetime(
            command: command,
            folderRoute: folderRoute,
            windowID: windowID,
            completion: completion
        )
        enqueueQueuedCommand(queuedCommand)
    }

    private func enqueueQueuedCommand(_ queuedCommand: AppCommandLifetime) {
        guard !isClosing else {
            queuedCommand.windowClosed(in: windowID)
            return
        }
        commandQueue.append(queuedCommand)
        #if DEBUG
            guard automaticallyProcessesEnqueuedCommands else { return }
        #endif
        if workspaceManager.isInitialized {
            Task { await processCommands() }
        }
    }

    /// Applies a restore entry to this window. `completion` is invoked exactly once,
    /// after the restore attempt finished (successfully or not) or when the entry is
    /// skipped, so callers can release restore-in-progress guards.
    func applyWindowRestoreEntry(_ entry: WindowSessionEntry, completion: (() -> Void)? = nil) {
        guard !isClosing else {
            completion?()
            return
        }
        guard !entry.isEphemeral else {
            completion?()
            return
        }
        // Protection is armed at acceptance, not dispatch: termination can persist the session
        // before the restore (or failed startup) runs. The newer state is installed before the
        // displaced completion runs so reentrant capture or explicit intent sees it.
        let displacedCompletion = restoreLifetime.accept(entry, completion: completion)
        windowStatesManager?.windowRestoreExecutionDidChange()
        displacedCompletion?()
        StartupPhaseLog.mark(.restoreEntryAssigned, window: windowID)
        applyRestoredMCPToolsPreference(entry.mcpToolsEnabled)
        applyPendingRestoreEntryIfPossible()
    }

    /// A restored window keeps its own MCP tools switch (#143). The preference is independent of
    /// the workspace the entry names, so it applies at acceptance rather than after the switch.
    /// New windows keep seeding from the global default inside `MCPServerViewModel`; a `nil`
    /// (legacy) preference leaves that seeding untouched, and the global default is never written.
    private func applyRestoredMCPToolsPreference(_ preference: Bool?) {
        guard let preference else { return }
        // Compared inside the task so the view model's own auto-start seeding task, enqueued at
        // composition, has already recorded its intent; a redundant transition is then skipped.
        Task { [weak self] in
            guard let self, preference != mcpServer.windowToolsAreRequested else { return }
            _ = await mcpServer.setWindowToolsEnabled(preference)
        }
    }

    /// Completes a not-yet-dispatched restore exactly once without dispatching it. Its protection
    /// is untouched, so session capture keeps the requested entry if explicit intent is refused.
    private func retirePendingRestoreEntry() {
        let completion = restoreLifetime.retirePending()
        windowStatesManager?.windowRestoreExecutionDidChange()
        completion?()
    }

    /// At most one dispatch task is queued; it rechecks readiness when it runs.
    private var isRestoreDispatchScheduled = false

    private var canDispatchPendingRestoreEntry: Bool {
        workspaceManager.isInitialized && workspaceManager.hasAcceptedDomainCatalogForRestoration
    }

    private func applyPendingRestoreEntryIfPossible() {
        guard !isClosing, restoreLifetime.hasPendingEntry else { return }
        guard canDispatchPendingRestoreEntry else {
            releasePendingRestoreCompletionIfCatalogFailed()
            return
        }
        guard !isRestoreDispatchScheduled else { return }
        isRestoreDispatchScheduled = true
        StartupPhaseLog.mark(.restoreDispatchEnqueue, window: windowID)
        Task {
            self.isRestoreDispatchScheduled = false
            // Enqueueing is not dispatch: close, explicit intent, a newer acceptance, or a
            // reconciliation fence can intervene before this task runs. Recheck readiness and
            // claim the entry in the same turn; an unready entry stays pending for the next
            // accepted chooser publication instead of resolving as unavailable.
            guard !self.isClosing else { return }
            guard self.canDispatchPendingRestoreEntry else {
                self.releasePendingRestoreCompletionIfCatalogFailed()
                return
            }
            guard let dispatch = self.restoreLifetime.takePendingForDispatch() else { return }
            self.windowStatesManager?.windowRestoreExecutionDidChange()
            await self.restoreWorkspace(from: dispatch.entry, acceptanceSequence: dispatch.acceptanceSequence)
            self.restoreLifetime.finishDispatch(acceptanceSequence: dispatch.acceptanceSequence)
            self.windowStatesManager?.windowRestoreExecutionDidChange()
            // The dispatch owns this acceptance's completion, even if a newer acceptance
            // arrived while it ran.
            dispatch.completion?()
        }
    }

    /// A failed catalog may never be accepted, so it must not hold the run-wide restore
    /// persistence gate. The entry stays pending and protected: session capture keeps the saved
    /// identity, and a later accepted catalog still dispatches it.
    private func releasePendingRestoreCompletionIfCatalogFailed() {
        guard workspaceManager.workspaceChooserPresentation.failure != nil else { return }
        let previouslyAbandoned = restoreLifetime.abandonedRestoreCount
        let completion = restoreLifetime.releasePendingCompletion()
        if restoreLifetime.abandonedRestoreCount != previouslyAbandoned {
            windowStatesManager?.windowRestoreExecutionDidChange()
        }
        completion?()
    }

    private func restoreWorkspace(from entry: WindowSessionEntry, acceptanceSequence: UInt64) async {
        let restoreSpan = StartupPhaseLog.begin(.restoreWorkspace, window: windowID)
        var resolvedTarget = 0
        var switchOutcome: StartupPhaseLog.SwitchOutcome?
        defer {
            var fields = ["resolved": resolvedTarget]
            if let switchOutcome {
                fields["switch_result"] = switchOutcome.rawValue
            }
            restoreSpan.end(extraFields: fields)
        }
        #if DEBUG
            let restoreStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        // Protection was armed when this entry was accepted and is released only once a real
        // workspace is published after that acceptance. Resolving a target does not prove the
        // switch took, so releasing on resolution alone would let a refused switch persist the
        // Default fallback over the snapshot.
        if let target = resolveWorkspace(for: entry) {
            resolvedTarget = 1
            #if DEBUG
                WorkspaceRestorePerfLog.log(
                    "restore.window workspaceResolved windowID=\(windowID) workspaceID=\(WorkspaceRestorePerfLog.shortID(target.id)) workspaceName=\(target.name) entryWorkspaceID=\(WorkspaceRestorePerfLog.shortID(entry.workspaceID))"
                )
            #endif
            if target.isSystemWorkspace, workspaceManager.activeWorkspaceID == target.id,
               !workspaceManager.isSwitchingWorkspace
            {
                // Startup may already have selected this exact accepted System identity.
                // The switch API reports an already-active target as blocked, not switched.
                restoreLifetime.releaseProtection(forDispatchedAcceptance: acceptanceSequence)
                return
            }
            let result = await workspaceManager.requestWorkspaceSwitch(
                to: target, saveState: true, reason: "restore"
            )
            switchOutcome = StartupPhaseLog.SwitchOutcome(result)
            if result.didSwitch, target.isSystemWorkspace {
                restoreLifetime.releaseProtection(forDispatchedAcceptance: acceptanceSequence)
            }
            #if DEBUG
                if let restoreStartMS {
                    WorkspaceRestorePerfLog.log(
                        "restore.window workspaceApplied windowID=\(windowID) workspaceID=\(WorkspaceRestorePerfLog.shortID(target.id)) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: restoreStartMS))"
                    )
                }
            #endif
            return
        }

        #if DEBUG
            if let restoreStartMS {
                WorkspaceRestorePerfLog.log(
                    "restore.window workspaceMissing windowID=\(windowID) entryWorkspaceID=\(WorkspaceRestorePerfLog.shortID(entry.workspaceID)) entryName=\(entry.workspaceName ?? "nil") duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: restoreStartMS))"
                )
            }
        #endif
        // Keep the accepted restore entry when its exact identity is unavailable, including
        // System entries. The existing per-window notice makes the retained entry actionable.
        let label = entry.workspaceName.flatMap { $0.isEmpty ? nil : "\"\($0)\"" } ?? "saved workspace"
        let identity = entry.workspaceID.map { "\(label) (\($0.uuidString))" } ?? label
        let isRecoveryCopy = entry.workspaceID.flatMap { workspaceManager.workspace(withID: $0) }?
            .consolidatedIntoWorkspaceID != nil
        let explanation = isRecoveryCopy
            ? "is a consolidated recovery copy. Restore it before opening it."
            : "is unavailable in the workspace catalog. Restore it or choose another workspace."
        let error = NSError(domain: "WindowSessionRestore", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "The \(identity) \(explanation) This window's saved restore entry has been kept."
        ])
        workspaceManager.reportWindowRestoreFailure(error, workspaceID: entry.workspaceID)
    }

    /// Clear on an actual published departure, not a later capture/switch-flag observation. A
    /// System/ephemeral/unloaded stop must not resurrect an older persistent identity on return.
    private func noteActiveWorkspacePublishedForCapture(_ workspaceID: UUID?) {
        guard let workspaceID else {
            lastCoherentSessionEntry = nil
            return
        }
        if let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceID }),
           workspace.isSystemWorkspace || workspace.isEphemeral
        {
            lastCoherentSessionEntry = nil
        }
    }

    private func makeLiveSessionEntry(for workspace: WorkspaceModel) -> WindowSessionEntry {
        WindowSessionEntry(
            windowKind: kind,
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            isSystemWorkspace: workspace.isSystemWorkspace,
            isEphemeral: workspace.isEphemeral,
            primaryRepoPath: workspace.repoPaths.first.map { ($0 as NSString).expandingTildeInPath },
            lastFocused: isCurrentlyFocused,
            workspaceInstanceNumber: workspaceInstanceNumber(for: workspace.id),
            mcpToolsEnabled: terminationMCPToolsPreference ?? mcpServer.windowToolsAreRequested
        )
    }

    private func mcpToolsRequestDidChange() {
        guard !isClosing, !(windowStatesManager ?? WindowStatesManager.shared).isTerminating else { return }
        #if DEBUG
            mcpToolsPersistRequestObserverForTesting?(sessionCaptureCandidate().entry)
        #endif
        windowStatesManager?.persistWindowSession(reason: "mcpToolsEnabled:\(windowID)")
    }

    #if DEBUG
        /// Receives the entry session capture would record each time an MCP tools intent change
        /// requests persistence, so tests can write it through the real session writer.
        var mcpToolsPersistRequestObserverForTesting: ((WindowSessionEntry?) -> Void)?
    #endif

    /// Pins the MCP tools request for every session capture from here on. Called synchronously by
    /// `WindowStatesManager.signalTermination()` before `stopAllServers()` clears the live request;
    /// idempotent, so the `applicationWillTerminate` fallback cannot re-pin a torn-down value.
    func freezeMCPToolsPreferenceForTermination() {
        guard terminationMCPToolsPreference == nil else { return }
        terminationMCPToolsPreference = mcpServer.windowToolsAreRequested
    }

    /// Assignment installation captures immediately, even if no ordinary persist happened before
    /// the next switch. Nil during termination leaves the last complete persistent entry intact.
    private func refreshCoherentSessionEntry() {
        guard let workspace = workspaceManager.activeWorkspace,
              !workspace.isSystemWorkspace, !workspace.isEphemeral
        else {
            lastCoherentSessionEntry = nil
            return
        }
        guard workspaceInstanceNumber(for: workspace.id) != nil else { return }
        lastCoherentSessionEntry = makeLiveSessionEntry(for: workspace)
    }

    /// This window's session-capture decision, computed from the authoritative live selection.
    /// Explicit-close exclusion and persistence gating stay in `WindowStatesManager`, so a
    /// closing window still reports its candidate here.
    func sessionCaptureCandidate() -> WindowSessionCaptureCandidate {
        let workspace = workspaceManager.activeWorkspace
        let selection: WindowRestoreLifetime.LiveSelection = switch workspace {
        case nil: .none
        case let workspace? where workspace.isEphemeral: .ephemeral
        case let workspace? where workspace.isSystemWorkspace: .system
        case .some: .persistent
        }

        switch restoreLifetime.captureDisposition(for: selection) {
        case .omit:
            return WindowSessionCaptureCandidate(windowID: windowID, entry: nil)
        case let .preserve(entry):
            return WindowSessionCaptureCandidate(windowID: windowID, entry: entry)
        case .captureLive:
            guard let workspace else {
                return WindowSessionCaptureCandidate(windowID: windowID, entry: nil)
            }
            if !workspace.isSystemWorkspace, !workspace.isEphemeral,
               workspaceInstanceNumber(for: workspace.id) == nil
            {
                guard var retained = lastCoherentSessionEntry else {
                    return WindowSessionCaptureCandidate(windowID: windowID, entry: nil)
                }
                let isOutgoingSwitchGap = workspaceManager.isSwitchingWorkspace
                    && workspaceManager.activeWorkspaceSwitch.map { activity in
                        activity.targetWorkspaceID == workspace.id
                            && activity.previousWorkspaceID == retained.workspaceID
                            && activity.previousWorkspaceID != workspace.id
                    } == true
                let isTerminatingCurrentIdentity = (windowStatesManager ?? WindowStatesManager.shared).isTerminating
                    && retained.workspaceID == workspace.id
                guard isOutgoingSwitchGap || isTerminatingCurrentIdentity else {
                    return WindowSessionCaptureCandidate(windowID: windowID, entry: nil)
                }
                // Only a proven switch gap retains outgoing metadata. Live MCP stays unassigned.
                retained.lastFocused = isCurrentlyFocused
                return WindowSessionCaptureCandidate(windowID: windowID, entry: retained)
            }
            let entry = makeLiveSessionEntry(for: workspace)
            lastCoherentSessionEntry = workspace.isSystemWorkspace || workspace.isEphemeral ? nil : entry
            return WindowSessionCaptureCandidate(windowID: windowID, entry: entry)
        }
    }

    private func resolveWorkspace(for entry: WindowSessionEntry) -> WorkspaceModel? {
        // A saved UUID is authoritative. Paths and names are legacy hints, never substitutes
        // for a missing identity (especially when a same-named recovery copy survives).
        if let id = entry.workspaceID {
            guard workspaceManager.isWorkspaceAvailableForWindowRestoration(id) else { return nil }
            return workspaceManager.workspace(withID: id)
        }

        let workspaces = workspaceManager.workspaces.filter {
            workspaceManager.isWorkspaceAvailableForWindowRestoration($0.id)
        }
        if entry.isSystemWorkspace {
            let matches = workspaces.filter(\.isSystemWorkspace)
            return matches.count == 1 ? matches.first : nil
        }

        let candidates = workspaces.filter { !$0.isSystemWorkspace }
        if let path = entry.primaryRepoPath {
            let expanded = (path as NSString).expandingTildeInPath
            let matches = candidates.filter { workspace in
                workspace.repoPaths.contains { repoPath in
                    (repoPath as NSString).expandingTildeInPath == expanded
                }
            }
            if !matches.isEmpty {
                return matches.count == 1 ? matches.first : nil
            }
        }

        if let name = entry.workspaceName, !name.isEmpty {
            let matches = candidates.filter { $0.name == name }
            return matches.count == 1 ? matches.first : nil
        }

        return nil
    }

    // No workspace creation fallback; restoration is best-effort for existing workspaces only.

    func processCommands() async {
        guard !isProcessingCommandQueue else { return }
        isProcessingCommandQueue = true
        defer { isProcessingCommandQueue = false }

        while let queuedCommand = commandQueue.first {
            guard queuedCommand.beginExecution(in: windowID) else {
                commandQueue.removeFirst()
                continue
            }
            let outcome: CommandHandlingOutcome = if Task.isCancelled {
                .terminal(.cancelled)
            } else if isClosing {
                .terminal(.failed(.windowClosed))
            } else {
                await handleCommand(queuedCommand)
            }

            // Close retains the executing entry. Detach it before any transition
            // can invoke a completion that reenters this window's queue.
            commandQueue.removeFirst()
            switch outcome {
            case let .terminal(result):
                queuedCommand.finish(result, in: windowID)
            case let .retry(expectedRoot, failure):
                if queuedCommand.retry(expectedRoot: expectedRoot, failure: failure, in: windowID) {
                    commandQueue.insert(queuedCommand, at: 0)
                }
            case let .forward(targetWindow, folderRoute):
                if queuedCommand.transfer(to: targetWindow.windowID, route: folderRoute, from: windowID) {
                    targetWindow.enqueueQueuedCommand(queuedCommand)
                }
            }
        }
    }

    private func failUnstartedCommandsForWindowClose() {
        let closingCommands = commandQueue
        commandQueue.removeAll { !$0.isExecuting(in: windowID) }
        for command in closingCommands {
            command.windowClosed(in: windowID)
        }
    }

    @MainActor
    func routeToAgentSession(_ route: AgentSessionDeepLinkRoute, validatedWorkspace: WorkspaceModel) async -> AgentSessionRouteResult {
        let departure = workspaceManager.activeWorkspaceID
        func canNavigate() -> Bool {
            !Task.isCancelled && !isClosing && !hasUnfinishedRestoreExecution && workspaceManager.isInitialized
                && !workspaceManager.isSwitchingWorkspace && workspaceManager.activeWorkspaceSwitch == nil
        }
        guard canNavigate(), validatedWorkspace.id == route.workspaceID else { return .workspaceUnavailable }
        let workspace = departure == route.workspaceID ? workspaceManager.activeWorkspace : validatedWorkspace
        guard let workspace, workspace.id == route.workspaceID,
              !workspace.composeTabsDecodeWasLossy else { return .workspaceUnavailable }
        guard AppDeepLinkRouter.containsAgentDeepLinkTab(route.tabID, in: workspace) else { return .tabUnavailable }

        focusWindowIfPossible()
        guard canNavigate(), workspaceManager.activeWorkspaceID == departure else { return .workspaceUnavailable }
        if departure != route.workspaceID {
            let switchResult = await requestAgentDeepLinkWorkspaceSwitch(to: workspace)
            if !switchResult.didSwitch {
                return .workspaceSwitchBlocked(switchResult.message)
            }
        }

        guard canNavigate(), workspaceManager.activeWorkspaceID == route.workspaceID else { return .workspaceUnavailable }
        let result = await navigateAgentDeepLinkTab(route.tabID, sessionID: route.sessionID, workspaceID: route.workspaceID) { [weak self] in
            self?.finishAgentRoutePresentation(route)
        }
        guard result == .routed else { return result }
        guard canNavigate(), let activeWorkspace = workspaceManager.activeWorkspace,
              activeWorkspace.id == route.workspaceID else { return .workspaceUnavailable }
        guard AppDeepLinkRouter.containsAgentDeepLinkTab(route.tabID, in: activeWorkspace) else { return .tabUnavailable }
        finishAgentRoutePresentation(route)
        return .routed
    }

    private func finishAgentRoutePresentation(_ route: AgentSessionDeepLinkRoute) {
        guard !Task.isCancelled, !isClosing, !hasUnfinishedRestoreExecution, workspaceManager.isInitialized,
              !workspaceManager.isSwitchingWorkspace, workspaceManager.activeWorkspaceSwitch == nil,
              let activeWorkspace = workspaceManager.activeWorkspace, activeWorkspace.id == route.workspaceID,
              AppDeepLinkRouter.containsAgentDeepLinkTab(route.tabID, in: activeWorkspace),
              promptManager.activeComposeTabID == route.tabID else { return }
        if let window = nsWindow {
            window.makeKeyAndOrderFront(nil)
        } else {
            focusWindowIfPossible()
        }
        if route.interactionID != nil {
            agentModeViewModel.notificationAttention.revealRequests.send(route.tabID)
        }
    }

    func navigateAgentDeepLinkTab(
        _ tabID: UUID, sessionID: UUID?, workspaceID: UUID, workspaceLink: Bool = false,
        existingVisitIntent: UUID? = nil, onDeferredSuccess: (@MainActor () -> Void)? = nil
    ) async -> AgentSessionRouteResult {
        guard !isClosing, !Task.isCancelled, !workspaceManager.isSwitchingWorkspace,
              let activeWorkspace = workspaceManager.activeWorkspace,
              activeWorkspace.id == workspaceID
        else {
            return .workspaceUnavailable
        }

        let tabIsActive = activeWorkspace.composeTabs.contains(where: { $0.id == tabID })
        let tabIsStashed = activeWorkspace.stashedTabs.contains(where: { $0.tab.id == tabID })
        guard tabIsActive || tabIsStashed else {
            return .tabUnavailable
        }

        let visitRegistry = workspaceLink || workspaceManager.isSessionRuntimeProjection ? nil : agentModeViewModel.preparedSessionRuntimes
        let visitSessionID = sessionID ?? workspaceManager.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspaceID)
        let visitIntent = existingVisitIntent ?? visitSessionID.flatMap { visitRegistry?.beginRuntimeVisitIntent($0) }
        func visitIsCurrent() -> Bool {
            guard let visitSessionID, let visitRegistry else { return true }
            return visitRegistry.isRuntimeVisitIntentCurrent(visitSessionID, intent: visitIntent)
        }
        let resume: @MainActor (UUID) async -> Void = { [weak self] intent in
            guard let self else { return }
            let result = await navigateAgentDeepLinkTab(
                tabID, sessionID: sessionID, workspaceID: workspaceID, existingVisitIntent: intent, onDeferredSuccess: onDeferredSuccess
            )
            if result == .routed { onDeferredSuccess?() }
        }

        guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
        let preparedTarget = visitSessionID.flatMap { visitRegistry?.hasPreparedRuntime($0) == true ? $0 : nil }
        if let target = sessionID ?? preparedTarget {
            let activationResult = await agentModeViewModel.activateRoutedAgentSession(
                tabID: tabID,
                sessionID: target,
                workspace: activeWorkspace,
                workspaceLink: workspaceLink,
                restoringStashedCarrier: tabIsStashed && !tabIsActive,
                visitIntent: visitIntent,
                resumePreparedVisit: resume
            )
            guard activationResult == .ready else {
                return agentSessionRouteResult(for: activationResult)
            }
        }

        if workspaceLink, isClosing || Task.isCancelled || workspaceManager.activeWorkspaceID != workspaceID || workspaceManager.isSwitchingWorkspace {
            return .workspaceUnavailable
        }
        guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
        if tabIsStashed {
            guard await promptManager.restoreStashedComposeTab(containingTabID: tabID) != nil else {
                return .tabUnavailable
            }
        } else if promptManager.activeComposeTabID != tabID {
            await promptManager.switchComposeTab(tabID)
        }

        guard promptManager.activeComposeTabID == tabID else {
            return .tabUnavailable
        }
        guard let finalWorkspace = workspaceManager.activeWorkspace,
              finalWorkspace.id == workspaceID
        else {
            return .workspaceUnavailable
        }
        if workspaceLink { return .routed }
        guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
        let finalActivationResult = await agentModeViewModel.activateRoutedAgentSession(
            tabID: tabID,
            sessionID: sessionID,
            workspace: finalWorkspace,
            visitIntent: visitIntent,
            resumePreparedVisit: resume
        )
        guard finalActivationResult == .ready else {
            return agentSessionRouteResult(for: finalActivationResult)
        }
        return .routed
    }

    func requestAgentDeepLinkWorkspaceSwitch(to workspace: WorkspaceModel) async -> WorkspaceSwitchResult {
        await workspaceManager.requestWorkspaceSwitch(
            to: workspace, saveState: true, reason: WorkspaceManagerViewModel.agentDeepLinkSwitchReason
        )
    }

    /// Whether the given agent session is the transcript the user is looking at in this window.
    func isAgentSessionVisible(tabID: UUID, sessionID: UUID?) -> Bool {
        guard !isClosing, isCurrentlyFocused else { return false }
        return agentModeViewModel.isAgentSessionDisplayed(tabID: tabID, sessionID: sessionID)
    }

    private func agentSessionRouteResult(for activationResult: AgentRouteSessionActivationResult) -> AgentSessionRouteResult {
        switch activationResult {
        case .ready:
            .routed
        case .sessionNotFound:
            .sessionUnavailable
        case .sessionWorkspaceMismatch, .sessionTabMismatch:
            .sessionMismatch
        case .blockedByActiveDifferentSession:
            .blockedByActiveDifferentSession
        }
    }

    // MARK: - Handling URL commands

    func decodeOpenCommand(from url: URL) -> AppCommand? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              AppDeepLinkURLScheme.isSupported(components.scheme)
        else {
            return nil
        }
        return decodeOpenCommand(from: components)
    }

    func handleIncomingURL(_ url: URL) {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              AppDeepLinkURLScheme.isSupported(comps.scheme)
        else {
            return
        }

        // Check for prompt opener URLs first
        if comps.host?.lowercased() == "prompt" {
            let title = comps.queryItems?.first(where: { $0.name == "title" })?.value?
                .removingPercentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Untitled Prompt"
            let content = comps.queryItems?.first(where: { $0.name == "content" })?.value?
                .removingPercentEncoding ?? ""

            /// Optional "focus" flag still works
            func flag(_ name: String) -> Bool? {
                guard let v = comps.queryItems?.first(where: { $0.name == name })?.value else { return nil }
                switch v.lowercased() { case "1", "true": return true
                case "0", "false": return false
                default: return nil }
            }
            let focusFlag = flag("focus")

            let cmd = AppCommand(
                workspaceName: nil,
                fileList: [],
                promptText: nil,
                folderPath: nil,
                newPrompt: (title, content),
                focus: focusFlag,
                ephemeral: nil,
                persist: nil
            )

            // Send to a window exactly the same way we already do for /open
            if focusFlag == true,
               let wsMgr = windowStatesManager,
               let front = wsMgr.latestWindowState
            { // fall back to latest-created
                front.enqueueCommand(cmd)
            } else {
                enqueueCommand(cmd)
            }
            return // ← we handled the prompt command
        }

        guard let command = decodeOpenCommand(from: comps) else {
            return
        }
        enqueueCommand(command)
    }

    private func decodeOpenCommand(from components: URLComponents) -> AppCommand? {
        guard components.host?.lowercased() == "open" else {
            return nil
        }

        var rawFolderPath = components.path
        if rawFolderPath.hasPrefix("/") {
            rawFolderPath.removeFirst()
        }
        let folderPath = rawFolderPath.isEmpty ? nil : decodeAndExpandTilde(rawFolderPath)

        let workspaceName = components.queryItems?
            .filter { $0.name == "workspace" }
            .compactMap { $0.value?.trimmingCharacters(in: .whitespaces) }
            .last

        let fileList: [String] = components.queryItems?
            .filter { $0.name == "files" }
            .compactMap(\.value)
            .flatMap { $0.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } }
            .map { decodeAndExpandTilde($0) }
            ?? []

        let promptParts = components.queryItems?
            .filter { $0.name == "prompt" }
            .compactMap { $0.value?.removingPercentEncoding }
            ?? []
        let promptText = promptParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let finalPrompt = promptText.isEmpty ? nil : promptText

        func boolFromQuery(_ name: String) -> Bool? {
            guard let value = components.queryItems?.first(where: { $0.name == name })?.value else {
                return nil
            }
            switch value.lowercased() {
            case "true", "1":
                return true
            case "false", "0":
                return false
            default:
                return nil
            }
        }

        return AppCommand(
            workspaceName: workspaceName,
            fileList: fileList,
            promptText: finalPrompt,
            folderPath: folderPath,
            newPrompt: nil,
            focus: boolFromQuery("focus"),
            ephemeral: boolFromQuery("ephemeral"),
            persist: boolFromQuery("persist")
        )
    }

    @MainActor
    private func handleCommand(_ queuedCommand: AppCommandLifetime) async -> CommandHandlingOutcome {
        let command = queuedCommand.command
        if let folderPath = command.folderPath, !folderPath.isEmpty {
            return await handleFolderCommand(
                queuedCommand,
                folderPath: folderPath,
                shouldBeEphemeral: command.ephemeral == true || command.persist == false
            )
        }
        return await handleNonFolderCommand(queuedCommand)
    }

    private func handleFolderCommand(
        _ queuedCommand: AppCommandLifetime,
        folderPath: String,
        shouldBeEphemeral: Bool
    ) async -> CommandHandlingOutcome {
        let folderURL = URL(fileURLWithPath: folderPath).standardizedFileURL
        let expectedRoot = WorkspaceRootSetKey(paths: [folderURL.path])
        guard !expectedRoot.isEmpty,
              queuedCommand.folderRoute.expectedRoot == expectedRoot
        else {
            return .terminal(.failed(.invalidFolder))
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            return .terminal(.failed(.invalidFolder))
        }

        let resolution = await resolveFolderTarget(
            for: queuedCommand,
            folderURL: folderURL,
            expectedRoot: expectedRoot,
            shouldBeEphemeral: shouldBeEphemeral
        )
        let target: ResolvedFolderTarget
        switch resolution {
        case let .resolved(resolvedTarget):
            target = resolvedTarget
        case let .retry(expectedRoot, failure):
            return .retry(expectedRoot: expectedRoot, failure: failure)
        case let .terminal(result):
            return .terminal(result)
        }

        if let interruption = commandInterruptionResult() {
            return .terminal(interruption)
        }

        if let forwardingOutcome = forwardingOutcome(
            for: target,
            expectedRoot: expectedRoot,
            queuedCommand: queuedCommand
        ) {
            return forwardingOutcome
        }

        let switchResult = await workspaceManager.activateFolderOpenWorkspace(
            target.workspace,
            expectedRoot: expectedRoot,
            activationState: target.activationState,
            policy: .appCommand
        )
        if let interruption = commandInterruptionResult() {
            return .terminal(interruption)
        }
        switch switchResult {
        case .switched:
            break
        case .cancelled:
            return .terminal(.cancelled)
        case .blocked:
            return .terminal(.failed(.workspaceSwitchBlocked))
        }

        guard let activeWorkspace = workspaceManager.activeWorkspace,
              activeWorkspace.id == target.workspace.id
        else {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        }
        let admitsLocalEphemeralTarget = activeWorkspace.isEphemeral
            && target.source.permitsLocalEphemeralAdmission
        guard WorkspaceFolderOpenResolver.bestEligibleMatch(
            forFolderPath: folderURL.path,
            in: [activeWorkspace],
            admittingEphemeral: admitsLocalEphemeralTarget
        )?.id == target.workspace.id else {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        }

        if !admitsLocalEphemeralTarget {
            let selection: WorkspaceManagerViewModel.PersistentFolderOpenSelection
            do {
                selection = try await workspaceManager.persistentFolderOpenSelection(forFolderPath: folderURL.path)
            } catch is CancellationError {
                return .terminal(.cancelled)
            } catch {
                return .terminal(commandInterruptionResult() ?? .failed(.authorityFailure))
            }
            if let interruption = commandInterruptionResult() {
                return .terminal(interruption)
            }
            if case .recoveryBlocked = selection {
                return .terminal(.failed(.authorityFailure))
            }
            guard case let .matched(authoritativeTarget) = selection,
                  authoritativeTarget.id == target.workspace.id,
                  WorkspaceFolderOpenResolver.containsExactRoot(expectedRoot, in: authoritativeTarget),
                  WorkspaceFolderOpenResolver.bestEligibleMatch(
                      forFolderPath: folderURL.path,
                      in: [authoritativeTarget]
                  )?.id == target.workspace.id
            else {
                return .retry(
                    expectedRoot: expectedRoot,
                    failure: .routeChangedAfterRetry
                )
            }
        }

        guard let payloadAdmissionWorkspace = workspaceManager.activeWorkspace,
              payloadAdmissionWorkspace.id == target.workspace.id,
              WorkspaceFolderOpenResolver.bestEligibleMatch(
                  forFolderPath: folderURL.path,
                  in: [payloadAdmissionWorkspace],
                  admittingEphemeral: payloadAdmissionWorkspace.isEphemeral
                      && target.source.permitsLocalEphemeralAdmission
              )?.id == target.workspace.id
        else {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        }

        guard applyStoredPromptIfNeeded(queuedCommand.command) else {
            return .terminal(.failed(.payloadApplicationFailed))
        }
        return await applyRemainingPayload(queuedCommand.command)
    }

    private func resolveFolderTarget(
        for queuedCommand: AppCommandLifetime,
        folderURL: URL,
        expectedRoot: WorkspaceRootSetKey,
        shouldBeEphemeral: Bool
    ) async -> FolderTargetResolution {
        if case let .pendingPersistentPublication(publication) = queuedCommand.folderRoute {
            return await resolvePendingPersistentFolderTarget(
                publication,
                for: queuedCommand,
                folderURL: folderURL,
                expectedRoot: expectedRoot
            )
        }
        if shouldBeEphemeral {
            return await resolveEphemeralFolderTarget(
                folderURL: folderURL,
                expectedRoot: expectedRoot
            )
        }

        switch queuedCommand.folderRoute {
        case .notRequested:
            return .terminal(.failed(.invalidFolder))
        case .unresolved, .authorityExactRoot:
            return await resolvePersistentFolderTarget(
                for: queuedCommand,
                folderURL: folderURL,
                expectedRoot: expectedRoot
            )
        case .pendingPersistentPublication:
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        case .ephemeralLiveWindowSupplement:
            return .retry(
                expectedRoot: expectedRoot,
                failure: .workspaceUnavailable
            )
        }
    }

    private func resolvePendingPersistentFolderTarget(
        _ publication: PendingPersistentWorkspacePublication,
        for queuedCommand: AppCommandLifetime,
        folderURL: URL,
        expectedRoot: WorkspaceRootSetKey
    ) async -> FolderTargetResolution {
        let activationState = workspaceManager.captureFolderOpenActivationState()
        guard publication.expectedRoot == expectedRoot else {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        }

        do {
            let outcome = try await publication.join()
            guard outcome.disposition == .applied
                || outcome.disposition == .unchanged
                || outcome.disposition == .deduplicated
            else {
                return .retry(
                    expectedRoot: expectedRoot,
                    failure: .authorityFailure
                )
            }
        } catch is CancellationError {
            return .terminal(.cancelled)
        } catch {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .authorityFailure
            )
        }
        if let interruption = commandInterruptionResult() {
            return .terminal(interruption)
        }

        let selection: WorkspaceManagerViewModel.PersistentFolderOpenSelection
        do {
            selection = try await workspaceManager.persistentFolderOpenSelection(forFolderPath: folderURL.path)
        } catch is CancellationError {
            return .terminal(.cancelled)
        } catch {
            return .terminal(commandInterruptionResult() ?? .failed(.authorityFailure))
        }
        if let interruption = commandInterruptionResult() {
            return .terminal(interruption)
        }
        if case .recoveryBlocked = selection {
            return .terminal(.failed(.authorityFailure))
        }
        guard case let .matched(authoritativeWorkspace) = selection,
              authoritativeWorkspace.id == publication.workspaceID,
              WorkspaceFolderOpenResolver.containsExactRoot(expectedRoot, in: authoritativeWorkspace),
              WorkspaceFolderOpenResolver.bestEligibleMatch(
                  forFolderPath: folderURL.path,
                  in: [authoritativeWorkspace]
              )?.id == publication.workspaceID
        else {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        }

        queuedCommand.recordPendingPublicationReuse()
        return .resolved(ResolvedFolderTarget(
            workspace: authoritativeWorkspace,
            source: .pendingPersistentPublication(publication),
            activationState: activationState
        ))
    }

    private func resolvePersistentFolderTarget(
        for queuedCommand: AppCommandLifetime,
        folderURL: URL,
        expectedRoot: WorkspaceRootSetKey
    ) async -> FolderTargetResolution {
        do {
            let resolution = try await queuedCommand.resolvePersistentFolder(expectedRoot: expectedRoot) {
                try await workspaceManager.resolveOrCreatePersistentWorkspaceWithProvenance(
                    fromFolderURL: folderURL
                )
            }
            #if DEBUG
                if resolution.provenance == .created, resolution.creationCommitted {
                    persistentFolderCreationCommitDidRecordHandlerForTesting?(
                        resolution.workspace.id
                    )
                }
            #endif
            if let interruption = commandInterruptionResult() {
                return .terminal(interruption)
            }
            let workspace = resolution.workspace
            guard WorkspaceFolderOpenResolver.containsExactRoot(expectedRoot, in: workspace) else {
                return .retry(
                    expectedRoot: expectedRoot,
                    failure: .routeChangedAfterRetry
                )
            }
            return .resolved(ResolvedFolderTarget(
                workspace: workspace,
                source: .authority,
                activationState: resolution.activationState
            ))
        } catch is CancellationError {
            return .terminal(.cancelled)
        } catch let error as DomainWorkspaceAuthorityOperationError
            where error.outcome.diagnostic == "exact_root_selection_changed"
        {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        } catch let error as DomainWorkspaceAuthorityOperationError
            where error.outcome.errorCode == .workspaceUnavailable
        {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .workspaceUnavailable
            )
        } catch {
            return .terminal(commandInterruptionResult() ?? .failed(.authorityFailure))
        }
    }

    private func resolveEphemeralFolderTarget(
        folderURL: URL,
        expectedRoot: WorkspaceRootSetKey
    ) async -> FolderTargetResolution {
        let activationState = workspaceManager.captureFolderOpenActivationState()
        guard let routingCatalog = await workspaceManager.workspaceRoutingCatalogSnapshot() else {
            return .terminal(commandInterruptionResult() ?? .failed(.authorityFailure))
        }
        if let interruption = commandInterruptionResult() {
            return .terminal(interruption)
        }

        let selection: WorkspaceManagerViewModel.PersistentFolderOpenSelection
        do {
            selection = try await workspaceManager.persistentFolderOpenSelection(forFolderPath: folderURL.path)
        } catch is CancellationError {
            return .terminal(.cancelled)
        } catch {
            return .terminal(commandInterruptionResult() ?? .failed(.authorityFailure))
        }
        if let interruption = commandInterruptionResult() {
            return .terminal(interruption)
        }

        // Reserve excluded catalog IDs too, so stale ephemeral copies cannot replace their owners.
        let catalogWorkspaceIDs = Set(routingCatalog.map(\.id))
        var representations: [UUID: FolderCandidateRepresentation] = [:]
        for workspace in routingCatalog where workspace.isEphemeral {
            representations[workspace.id] = FolderCandidateRepresentation(
                workspace: workspace,
                source: .ephemeralLiveWindow(self)
            )
        }
        let recoveryBlocked: Bool
        switch selection {
        case let .matched(workspace):
            representations[workspace.id] = FolderCandidateRepresentation(
                workspace: workspace,
                source: .authority
            )
            recoveryBlocked = false
        case .noMatch:
            recoveryBlocked = false
        case .recoveryBlocked:
            recoveryBlocked = true
        case .changed:
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        }

        for workspace in workspaceManager.workspaces
            where workspace.isEphemeral
            && !catalogWorkspaceIDs.contains(workspace.id)
            && representations[workspace.id] == nil
        {
            representations[workspace.id] = FolderCandidateRepresentation(
                workspace: workspace,
                source: .ephemeralLiveWindow(self)
            )
        }
        let liveWindows = (windowStatesManager?.allWindows ?? [self]).filter { !$0.isClosing }
        for window in liveWindows {
            if let activeWorkspace = window.workspaceManager.activeWorkspace,
               activeWorkspace.isEphemeral,
               !catalogWorkspaceIDs.contains(activeWorkspace.id),
               representations[activeWorkspace.id] == nil
            {
                representations[activeWorkspace.id] = FolderCandidateRepresentation(
                    workspace: activeWorkspace,
                    source: .ephemeralLiveWindow(window)
                )
            }
        }

        let candidates = representations.values.map(\.workspace)
        if let winner = WorkspaceFolderOpenResolver.bestEligibleMatch(
            forFolderPath: folderURL.path,
            in: candidates,
            admittingEphemeral: true
        ), let representation = representations[winner.id] {
            return .resolved(ResolvedFolderTarget(
                workspace: winner,
                source: representation.source,
                activationState: activationState
            ))
        }

        if let interruption = commandInterruptionResult() {
            return .terminal(interruption)
        }
        // Blocked persistent recovery permits ephemeral reuse, but is not a no-match creation path.
        guard !recoveryBlocked else {
            return .terminal(.failed(.authorityFailure))
        }

        let workspace = workspaceManager.createWorkspace(
            name: workspaceManager.uniqueWorkspaceName(baseName: folderURL.lastPathComponent),
            repoPaths: [folderURL.path],
            ephemeral: true
        )
        return .resolved(ResolvedFolderTarget(
            workspace: workspace,
            source: .ephemeralLiveWindow(self),
            activationState: activationState
        ))
    }

    private func forwardingOutcome(
        for target: ResolvedFolderTarget,
        expectedRoot: WorkspaceRootSetKey,
        queuedCommand: AppCommandLifetime
    ) -> CommandHandlingOutcome? {
        if case let .ephemeralLiveWindow(owningWindow) = target.source,
           owningWindow !== self
        {
            guard !owningWindow.isClosing else {
                return .terminal(.failed(.workspaceUnavailable))
            }
            guard queuedCommand.canForward(to: owningWindow.windowID)
            else {
                return .terminal(.failed(.routeChangedAfterRetry))
            }
            return .forward(
                owningWindow,
                target.source.route(
                    workspaceID: target.workspace.id,
                    expectedRoot: expectedRoot
                )
            )
        }

        guard queuedCommand.command.focus == true,
              let windowStatesManager,
              let activeWindow = windowStatesManager.allWindows.first(where: { window in
                  guard window !== self,
                        !window.isClosing,
                        queuedCommand.canForward(to: window.windowID),
                        let activeWorkspace = window.workspaceManager.activeWorkspace,
                        activeWorkspace.id == target.workspace.id
                  else {
                      return false
                  }
                  return WorkspaceFolderOpenResolver.containsExactRoot(
                      expectedRoot,
                      in: activeWorkspace
                  )
              })
        else {
            return nil
        }
        return .forward(
            activeWindow,
            target.source.route(
                workspaceID: target.workspace.id,
                expectedRoot: expectedRoot
            )
        )
    }

    private func commandInterruptionResult() -> AppCommandExecutionResult? {
        if Task.isCancelled {
            return .cancelled
        }
        if isClosing {
            return .failed(.windowClosed)
        }
        return nil
    }

    private func handleNonFolderCommand(
        _ queuedCommand: AppCommandLifetime
    ) async -> CommandHandlingOutcome {
        let command = queuedCommand.command
        guard applyStoredPromptIfNeeded(command) else {
            return .terminal(.failed(.payloadApplicationFailed))
        }

        if command.newPrompt != nil, command.focus == true {
            NSApplication.shared.activate(ignoringOtherApps: true)
            focusWindowIfPossible()
        }
        if command.newPrompt != nil,
           command.workspaceName == nil,
           command.fileList.isEmpty,
           command.promptText == nil
        {
            return .terminal(.completed(workspaceID: workspaceManager.activeWorkspaceID))
        }

        if let workspaceName = command.workspaceName, !workspaceName.isEmpty {
            let targetWorkspace: WorkspaceModel
            if let existing = workspaceManager.workspaces.first(where: { $0.name == workspaceName }) {
                if command.ephemeral == true || command.persist == false,
                   let index = workspaceManager.workspaces.firstIndex(where: { $0.id == existing.id })
                {
                    workspaceManager.workspaces[index].isEphemeral = true
                }
                if command.focus == true,
                   let windowStatesManager,
                   let existingWindow = windowStatesManager.findWindowState(showing: existing.id)
                {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    existingWindow.focusWindowIfPossible()
                    return .terminal(.completed(workspaceID: existing.id))
                }
                targetWorkspace = existing
            } else {
                targetWorkspace = workspaceManager.createWorkspace(
                    name: workspaceName,
                    repoPaths: [],
                    ephemeral: command.ephemeral == true || command.persist == false
                )
            }

            let switchResult = await workspaceManager.requestWorkspaceSwitch(
                to: targetWorkspace,
                saveState: true
            )
            if let interruption = commandInterruptionResult() {
                return .terminal(interruption)
            }
            switch switchResult {
            case .switched:
                break
            case .cancelled:
                return .terminal(.cancelled)
            case .blocked:
                return .terminal(.failed(.workspaceSwitchBlocked))
            }
        }

        guard workspaceManager.activeWorkspace != nil else {
            return .terminal(.failed(.workspaceUnavailable))
        }
        return await applyRemainingPayload(command)
    }

    private func applyStoredPromptIfNeeded(_ command: AppCommand) -> Bool {
        guard let prompt = command.newPrompt else { return true }
        let result = promptManager.addStoredPrompt(
            title: prompt.title,
            content: prompt.content
        )
        switch result {
        case let .created(stored):
            promptManager.selectNewPrompt(stored)
            return true
        case .persistenceFailed:
            presentStoredPromptCommandPersistenceFailure()
            return false
        }
    }

    private func applyRemainingPayload(
        _ command: AppCommand
    ) async -> CommandHandlingOutcome {
        if !command.fileList.isEmpty {
            await workspaceFilesViewModel.selectFiles(withPaths: command.fileList)
            if let interruption = commandInterruptionResult() {
                return .terminal(interruption)
            }
        }

        if let prompt = command.promptText, !prompt.isEmpty {
            promptManager.promptText = prompt
        }
        if command.focus == true {
            NSApplication.shared.activate(ignoringOtherApps: true)
            focusWindowIfPossible()
        }
        return .terminal(.completed(workspaceID: workspaceManager.activeWorkspaceID))
    }

    private func presentStoredPromptCommandPersistenceFailure() {
        let alert = NSAlert()
        alert.messageText = "Stored Prompt Could Not Be Saved"
        alert.informativeText = "The command was stopped because the stored prompt could not be written."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        if let nsWindow, nsWindow.attachedSheet == nil {
            alert.beginSheetModal(for: nsWindow)
        } else {
            alert.runModal()
        }
    }

    // Previous helper methods were refactored into the comprehensive handleCommand method

    // MARK: - Window ID Management

    /// Returns the ID of the most recently created window
    static func latestWindowID() -> Int {
        windowCounter
    }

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
        // Join cancelled startup before saves/root drains so it cannot publish or hydrate late.
        await workspaceManager.awaitInitialWorkspaceActivationCompletion()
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
        // Do not call unregisterWindowState here; deinit is nonisolated and
        // you can't hop to @MainActor. Unregistration happens in ContentView onDisappear.
    }
}
