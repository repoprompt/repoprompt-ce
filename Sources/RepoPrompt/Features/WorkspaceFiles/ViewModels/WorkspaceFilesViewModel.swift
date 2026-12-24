import AppKit
import Combine
import Foundation
import Observation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI
#if DEBUG || EDIT_FLOW_PERF
    import os
#endif

@MainActor
@Observable
final class WorkspaceFilesViewModel {
    @ObservationIgnored let events = WorkspaceFilesEventBus()
    let allFoldersUnloadedPublisher = PassthroughSubject<Void, Never>()

    /// New: O(1) lookup cache
    @ObservationIgnored var fileHierarchyIndex = FileHierarchyIndex()

    // Track window focus
    @ObservationIgnored var isWindowFocused: Bool = true
    let deferredReplay = DeferredReplayBufferActor()
    @ObservationIgnored var deferredReplayRoutingVersion: UInt64 = 0

    // ─────────────────────────────────────────────────────────────
    // MARK: ‑ Deferred replay routing

    // ─────────────────────────────────────────────────────────────
    // MARK: - Root-keyed storage (stable string keys instead of URL to avoid key instability)

    typealias RootKey = String

    struct RootLoadToken: Equatable {
        let rootKey: RootKey
        let lifecycleGeneration: UInt64
        let rootGeneration: UInt64
    }

    /// Bumped whenever all in-flight root loads should become obsolete (workspace unload,
    /// explicit load cancellation). Per-root generations let one root be invalidated without
    /// making independent root loads stale.
    @ObservationIgnored var rootLoadLifecycleGeneration: UInt64 = 0
    @ObservationIgnored var rootLoadGenerationByRootKey: [RootKey: UInt64] = [:]
    @ObservationIgnored var rootReplayIngressGenerationByRoot: [RootKey: UInt64] = [:]

    /// Result of an identity-pinned root teardown. `superseded` means a different lifetime owns
    /// the path; its selections, load token and state were left untouched.
    enum RootUnloadOutcome: Equatable {
        case unloaded, alreadyAbsent, superseded
    }

    /// One identity-pinned teardown per standardized root key. It is registered synchronously
    /// before the teardown's first suspension, and `loadFolder` waits on it, so a same-key load
    /// cannot observe or reuse the lifetime being unloaded before Store marks the path unloading.
    struct RootTeardownFlight {
        let id: UUID
        let expectedRootID: UUID
        let task: Task<RootUnloadOutcome, Never>
    }

    @ObservationIgnored var rootTeardownsByRootKey: [RootKey: RootTeardownFlight] = [:]
    /// Same-key loads that claimed a load token and have not returned. Teardown admission treats
    /// one as a possibly unpublished successor when the expected root is already absent.
    @ObservationIgnored var activeRootLoadCountByRootKey: [RootKey: Int] = [:]
    #if DEBUG
        @ObservationIgnored var rootLoadDidAttachRootShellHandler: (@Sendable (_ standardizedRootPath: String, _ rootID: UUID) async -> Void)?
        @ObservationIgnored var rootTeardownWillUnloadStoreRootHandler: (@Sendable (_ standardizedRootPath: String, _ rootID: UUID) async -> Void)?
    #endif

    /// True while `flushPendingDeltas()` is actively replaying queued bursts.
    /// Incoming live FSEvents are re-queued when this is set, guaranteeing that
    /// only a single writer mutates the file-tree at any given time.
    @ObservationIgnored var isReplayingDeltas = false

    /// The currently running delta replay task, if any. Used to await completion
    /// instead of spin-waiting with Task.yield().
    @ObservationIgnored var deltaReplayTask: Task<Void, Never>?
    /// Run ID to safely clear deltaReplayTask only if it matches the current run.
    @ObservationIgnored var deltaReplayRunID: UUID?

    // ─────────────────────────────────────────────────────────────
    // MARK: - Child insertion coalescer (same-tick batching)

    /// ─────────────────────────────────────────────────────────────
    /// Coalesces repeated child insertions (typically bursts of `.fileAdded`)
    /// into a single `addChildrenBatch` per parent folder.
    @ObservationIgnored @MainActor var pendingChildInserts: [UUID: [FileSystemItemType]] = [:]
    /// Stores the actual parent instances to avoid re-walking the tree / index by UUID.
    @ObservationIgnored @MainActor var pendingInsertParents: [UUID: FolderViewModel] = [:]
    @ObservationIgnored @MainActor var isInsertFlushScheduled: Bool = false

    let fileTogglePublisher = PassthroughSubject<FileViewModel, Never>()
    let folderDidFinishLoadingPublisher = PassthroughSubject<FolderViewModel, Never>()
    @ObservationIgnored var cancellables = Set<AnyCancellable>()
    let folderRefreshPublisher = PassthroughSubject<FolderViewModel, Never>()
    let selectionClearedPublisher = PassthroughSubject<Void, Never>()
    let fileSystemChangedPublisher = PassthroughSubject<Void, Never>() // Publisher for file system changes

    /// Emitted once after a prepared root delta pass is finalized.
    /// Provides path context so consumers can filter for specific concerns (e.g. skill files).
    let fileSystemDeltasAppliedPublisher = PassthroughSubject<FileSystemDeltasAppliedEvent, Never>()

    /// Summary of a coalesced delta batch applied to a single root.
    struct FileSystemDeltasAppliedEvent {
        let rootKey: String // standardized root full path
        let deltas: [FileSystemDeltaDigest] // minimal path-only summaries
    }

    /// Lightweight, path-only digest of a `FileSystemDelta` for consumer filtering.
    enum FileSystemDeltaDigest {
        case fileAdded(String)
        case fileRemoved(String)
        case folderAdded(String)
        case folderRemoved(String)
        case fileModified(String)
        case folderModified(String)

        /// The relative path carried by this digest entry.
        var relativePath: String {
            switch self {
            case let .fileAdded(p), let .fileRemoved(p),
                 let .folderAdded(p), let .folderRemoved(p),
                 let .fileModified(p), let .folderModified(p):
                p
            }
        }
    }

    /// Monotonic signature for "any root changed".
    @ObservationIgnored var hierarchyGenerationSignature: UInt64 = 0

    /// Per-root hierarchy generations, keyed by standardized root path.
    /// Only topology changes for that root bump its generation.
    @ObservationIgnored @MainActor
    var rootHierarchyGenerations: [String: UInt64] = [:]

    /// Snapshot of per-root generation values keyed by standardized root full path.
    @MainActor
    var hierarchyGenerationByRoot: [String: UInt64] {
        rootHierarchyGenerations
    }

    /// Monotonic signature that bumps whenever workspace file hierarchy changes.
    @MainActor
    func currentHierarchyGenerationSignature() -> UInt64 {
        hierarchyGenerationSignature
    }

    @ObservationIgnored var newlyCreatedFilePaths = Set<String>()
    @ObservationIgnored weak var workspaceManager: WorkspaceManagerViewModel?
    @ObservationIgnored private(set) var currentWorkspaceID: UUID?
    @ObservationIgnored var currentTabID: UUID?

    /// Tracks root shells currently attached in `rootFolders`; descendants remain store-owned.
    @ObservationIgnored var rootShellLoadedPaths = Set<String>()

    /// A simple computed property to check if *any* folder is being loaded
    var isAnyFolderLoading: Bool {
        isLoading
    }

    private(set) var rootFolders: [FolderViewModel] = [] {
        didSet {
            events.sendRootFolders(rootFolders)
        }
    }

    enum RootKind {
        case user
        case supplementalSystem
    }

    enum GitDataRootLoadError: LocalizedError, Equatable {
        case systemWorkspace(workspaceID: UUID)
        case exactRootUnavailable(path: String)

        var errorDescription: String? {
            switch self {
            case let .systemWorkspace(workspaceID):
                "Git-data roots are unavailable for system workspace \(workspaceID.uuidString)."
            case let .exactRootUnavailable(path):
                "The loaded Git-data root does not have the expected workspace Git-data identity: \(path)"
            }
        }
    }

    func workspaceRootKind(for rootKind: RootKind, url: URL) -> WorkspaceRootKind {
        switch rootKind {
        case .user:
            .primaryWorkspace
        case .supplementalSystem:
            url.lastPathComponent == "_git_data" ? .workspaceGitData : .supplementalSystem
        }
    }

    typealias LookupRootScope = WorkspaceLookupRootScope

    // Cache expanded folder paths to avoid recursive traversal
    @ObservationIgnored var expandedFolderPaths: Set<String> = []
    @ObservationIgnored var isApplyingExpansionState = false

    /// Tracked sort method synced to `UserDefaults.standard`.
    var currentSortMethod: SortMethod = .nameAscending {
        didSet {
            // Guard against redundant UserDefaults writes (and cross-window ping-pong)
            let raw = currentSortMethod.rawValue
            if UserDefaults.standard.string(forKey: "fileTreeSortMethod") != raw {
                UserDefaults.standard.set(raw, forKey: "fileTreeSortMethod")
            }
        }
    }

    @MainActor
    func addRootFolder(_ folder: FolderViewModel) {
        rootFolders.append(folder)
        registerExpansionTracking(for: folder)
        // Mark snapshot cache as dirty
        invalidateStaticSnapshot(forRootFullPath: folder.standardizedFullPath)
        publishRootShellProjectionsChanged()
    }

    @MainActor
    func removeRootFolder(_ folder: FolderViewModel) {
        let stdPath = folder.standardizedFullPath
        let rootKey = rootKey(forPath: folder.fullPath)
        appliedIndexProjectionHandledGenerationByRootID.removeValue(forKey: folder.id)
        unregisterExpansionTracking(for: folder)
        rootFolders.removeAll { $0.id == folder.id }
        rootShellPersistenceKeysByRootKey.removeValue(forKey: rootKey)
        if workspaceFileContextRootsByRootKey[rootKey]?.id == folder.id {
            workspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
        }
        if preloadedWorkspaceFileContextRootsByRootKey[rootKey]?.id == folder.id {
            preloadedWorkspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
        }

        // Topology: root disappeared - remove per-root generation entry
        removeHierarchyGenerationEntry(forRootFullPath: stdPath)
        // Mark global path snapshot dirty (don't bump removed root)
        invalidateStaticSnapshot(forRootFullPath: nil)

        if rootFolders.isEmpty {
            allFoldersUnloadedPublisher.send(())
        }
        publishRootShellProjectionsChanged()
    }

    @MainActor
    func refreshSortingIfNeeded(_ method: SortMethod) {
        for root in rootFolders {
            root.markDirtyRecursively() // Mark entire hierarchy as needing resort
            root.sortChildrenIfNeeded(method)
        }
    }

    /// Single entry point for changing the file tree sort method.
    /// Sets the method and reorders the tree without recomputing checkbox state.
    @MainActor
    func setFileTreeSortMethod(_ method: SortMethod) {
        guard currentSortMethod != method else { return }
        currentSortMethod = method
        for root in rootFolders {
            root.markDirtyRecursively()
            root.sortChildrenIfNeeded(method, recomputeCheckbox: false)
        }
    }

    private(set) var selectionStateRevision: UInt64 = 0
    private(set) var codemapMarkerReadinessRevision: UInt64 = 0

    private(set) var selectedFiles: [FileViewModel] = [] {
        didSet {
            defer { events.sendSelectedFiles(selectedFiles) }
            guard selectedFiles.map(\.id) != oldValue.map(\.id) else { return }
            selectionStateRevision &+= 1
        }
    }

    private(set) var autoCodemapFiles: [FileViewModel] = [] {
        didSet {
            defer { events.sendAutoCodemapFiles(autoCodemapFiles) }
            guard autoCodemapFiles.map(\.id) != oldValue.map(\.id) else { return }
            selectionStateRevision &+= 1
        }
    }

    private(set) var manualCodemapFiles: [FileViewModel] = [] {
        didSet {
            defer { events.sendManualCodemapFiles(manualCodemapFiles) }
            guard manualCodemapFiles.map(\.id) != oldValue.map(\.id) else { return }
            selectionStateRevision &+= 1
        }
    }

    @ObservationIgnored var autoCodemapFileIDs: Set<UUID> = []
    @ObservationIgnored var manualCodemapFileIDs: Set<UUID> = []
    var codemapAutoEnabled: Bool = true {
        didSet {
            // Synchronous subscribers snapshot the selection and its revision together.
            defer { events.sendCodemapAutoEnabled(codemapAutoEnabled) }
            guard codemapAutoEnabled != oldValue else { return }
            selectionStateRevision &+= 1
            invalidateAutomaticCodemapSelection()
            // Crossing either direction invalidates the transient inferred projection.
            // Explicit manual files are added only after auto mode is disabled.
            resetAutoCodemapFiles([])
            if codemapAutoEnabled {
                resetManualCodemapFiles([])
                scheduleAutoCodemapSync()
            }
        }
    }

    struct AutomaticCodemapPendingMarker: Hashable {
        let rootEpoch: WorkspaceCodemapRootEpoch
        let fileID: UUID
        let requestGeneration: UInt64
    }

    @ObservationIgnored var autoCodemapSyncTask: Task<Void, Never>?
    @ObservationIgnored var autoCodemapReadinessRetryTask: Task<Void, Never>?
    @ObservationIgnored var autoCodemapSelectionGeneration: UInt64 = 0
    @ObservationIgnored var autoCodemapReadinessRetryAvailable = false
    @ObservationIgnored var autoCodemapReadinessRetryPending = false
    @ObservationIgnored var autoCodemapPendingMarkers: Set<AutomaticCodemapPendingMarker> = []
    @ObservationIgnored private var autoCodemapVisibleRootIDs: Set<UUID> = []

    private(set) var isLoading: Bool = false
    private(set) var error: FileManagerError?

    @ObservationIgnored var showEmptyFolders: Bool = false
    @ObservationIgnored var skipSymlinks: Bool = true
    @ObservationIgnored var respectRepoIgnore: Bool = true
    @ObservationIgnored var respectCursorignore: Bool = true
    @ObservationIgnored var enableHierarchicalIgnores: Bool = true

    @ObservationIgnored var onRootFoldersChanged: (() -> Void)?
    private let rootShellProjectionsChangedSubject = PassthroughSubject<Void, Never>()
    let codemapRootStatusesChangedSubject = PassthroughSubject<Void, Never>()
    @ObservationIgnored var codemapRootStatusesByRootID: [UUID: WorkspaceCodemapRootStatusSnapshot] = [:]
    @ObservationIgnored var acceptedCodemapRootStatusRevision: UInt64?
    @ObservationIgnored private var rootShellProjectionChangeBatchDepth = 0
    @ObservationIgnored private var hasPendingRootShellProjectionChange = false

    var rootShellProjectionsChangedPublisher: AnyPublisher<Void, Never> {
        rootShellProjectionsChangedSubject.eraseToAnyPublisher()
    }

    var codemapRootStatusesChangedPublisher: AnyPublisher<Void, Never> {
        codemapRootStatusesChangedSubject.eraseToAnyPublisher()
    }

    func codemapRootStatus(rootID: UUID) -> WorkspaceCodemapRootStatusSnapshot? {
        codemapRootStatusesByRootID[rootID]
    }

    func setCodemapGenerationSuspended(rootID: UUID, suspended: Bool) async {
        _ = await workspaceFileContextStore.setCodemapGenerationSuspended(
            rootID: rootID,
            suspended: suspended
        )
        let update = await workspaceFileContextStore.currentCodemapRootStatusUpdate()
        handleCodemapRootStatus(update)
    }

    @discardableResult
    func prioritizeCodemapGraphIndexNow(
        rootID: UUID
    ) async -> WorkspaceCodemapGraphIndexPrioritizeDisposition {
        let disposition = await workspaceFileContextStore.prioritizeCodemapGraphIndexNow(
            rootID: rootID
        )
        let update = await workspaceFileContextStore.currentCodemapRootStatusUpdate()
        handleCodemapRootStatus(update)
        return disposition
    }

    @MainActor
    func beginRootShellProjectionChangeBatch() {
        rootShellProjectionChangeBatchDepth += 1
    }

    @MainActor
    func endRootShellProjectionChangeBatch() {
        guard rootShellProjectionChangeBatchDepth > 0 else { return }
        rootShellProjectionChangeBatchDepth -= 1
        guard rootShellProjectionChangeBatchDepth == 0, hasPendingRootShellProjectionChange else { return }
        hasPendingRootShellProjectionChange = false
        publishRootShellProjectionsChanged()
    }

    @MainActor
    func publishRootFoldersChanged() {
        onRootFoldersChanged?()
    }

    @MainActor
    func publishRootShellProjectionsChanged() {
        if rootShellProjectionChangeBatchDepth > 0 {
            hasPendingRootShellProjectionChange = true
            return
        }
        publishRootFoldersChanged()
        rootShellProjectionsChangedSubject.send(())

        let visibleRootIDs = Set(visibleRootFolders.map(\.id))
        guard visibleRootIDs != autoCodemapVisibleRootIDs else { return }
        autoCodemapVisibleRootIDs = visibleRootIDs
        guard codemapAutoEnabled else { return }
        invalidateAutomaticCodemapSelection()
        resetAutoCodemapFiles([])
        if !visibleSelectedFileIDs().isEmpty {
            scheduleAutoCodemapSync()
        }
    }

    var selectedFileIDs: Set<UUID> = []
    @ObservationIgnored var isSelectionBatching = false
    @ObservationIgnored var pendingSelectionAdds = [FileViewModel]()
    @ObservationIgnored var pendingSelectionRemoves = [FileViewModel]()
    var folderBeingAdded: FolderViewModel?

    @ObservationIgnored private(set) var workspaceFileContextStore: WorkspaceFileContextStore
    @ObservationIgnored private(set) var runtimeViewportID: DomainWorkspaceViewportID?

    @discardableResult
    func bindFileStore(_ store: WorkspaceFileContextStore, viewportID: DomainWorkspaceViewportID?) -> [Task<Void, Never>] {
        if workspaceFileContextStore === store {
            runtimeViewportID = viewportID
            return []
        }
        let previous = [workspaceStoreDeltaBridgeTask, codemapMarkerReadinessTask, codemapRootStatusTask].compactMap(\.self)
        for task in previous {
            task.cancel()
        }
        workspaceFileContextStore = store
        runtimeViewportID = viewportID
        subscribeToWorkspaceStoreDeltaEvents()
        subscribeToCodemapMarkerReadinessUpdates()
        subscribeToCodemapRootStatusUpdates()
        return previous
    }

    func unloadPresentationRoots(_ ids: [UUID], preservingRetentions: Bool = false) async {
        if preservingRetentions || runtimeViewportID != nil {
            await workspaceFileContextStore.detachRootPresentations(ids: ids, viewportID: runtimeViewportID)
        } else {
            await workspaceFileContextStore.unloadRoots(ids: ids)
        }
    }

    @ObservationIgnored private(set) lazy var selectionChanges = WorkspaceSelectionChangeRelay(files: self)
    @ObservationIgnored private var pendingPresentationTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var workspaceFileContextRootsByRootKey: [RootKey: WorkspaceRootRecord] = [:]
    @ObservationIgnored var preloadedWorkspaceFileContextRootsByRootKey: [RootKey: WorkspaceRootRecord] = [:]
    @ObservationIgnored var rootShellPersistenceKeysByRootKey: [RootKey: WorkspaceRootShellPersistenceKey] = [:]
    @ObservationIgnored var partitionStoreSaveCancellable: AnyCancellable?
    @ObservationIgnored var fileSystemSettingsCancellable: AnyCancellable?
    @ObservationIgnored var nonGitCodeMapsSettingCancellable: SettingsSubscription?
    @ObservationIgnored var globalCodeMapsSettingCancellable: SettingsSubscription?
    @ObservationIgnored var forceReloadOnNextFileSystemSettingsRefresh = false

    let selectionSliceCoordinator = SelectionSliceCoordinator()
    @ObservationIgnored var currentSlicesByRoot: [String: [String: PartitionStore.StoredSlices]] = [:]
    private(set) var selectionSlicesByFileID: [UUID: [LineRange]] = [:] {
        didSet {
            defer { events.sendSelectionSlicesByFileID(selectionSlicesByFileID) }
            guard selectionSlicesByFileID != oldValue else { return }
            selectionStateRevision &+= 1
        }
    }

    @ObservationIgnored var sliceSnapshotRebuildDeferralDepth = 0
    @ObservationIgnored var sliceSnapshotRebuildPending = false
    #if DEBUG
        @ObservationIgnored var sliceSnapshotRebuildPendingReasons = Set<String>()
    #endif
    @ObservationIgnored var sliceRebaseTasksByFullPath: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var sliceRebaseTaskIDsByFullPath: [String: UUID] = [:]
    @ObservationIgnored var sliceRebaseRegistrationGenerationByFullPath: [String: UInt64] = [:]
    @ObservationIgnored var sliceRebaseSourceSnapshotByFullPath: [String: SliceRebaseSourceSnapshot] = [:]
    @ObservationIgnored var sliceRebaseCommitTasksByFullPath: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var sliceRebaseCommitIDsByFullPath: [String: UUID] = [:]
    @ObservationIgnored var sessionWorktreeBindingStatesProvider: (@MainActor (Set<UUID>) -> [UUID: AgentSessionWorktreeBindingState])?
    @ObservationIgnored var hiddenSessionHandledGenerationByRootLifetime: [HiddenSessionRootLifetimeKey: UInt64] = [:]
    @ObservationIgnored var hiddenSessionRootLifetimeByPhysicalPath: [String: HiddenSessionRootLifetimeKey] = [:]
    /// Monotonic revision incremented for any partition save seen in the current workspace.
    /// Used to avoid re-checking files already confirmed as "no slices" until new saves occur.
    @ObservationIgnored var partitionSliceSaveRevision: UInt64 = 0
    /// Cache of files confirmed to have no slices at `partitionSliceSaveRevision`.
    @ObservationIgnored var noSlicesKnownRevisionByFullPath: [String: UInt64] = [:]
    @ObservationIgnored var workspaceSaveDebounceTask: Task<Void, Never>?

    // MARK: - Path Search Caches

    struct MarkdownPathSearchEntry {
        let queryPath: String
        let fileFullPath: String
    }

    @ObservationIgnored var markdownPathSearchIndex: PathSearchIndex?
    @ObservationIgnored var markdownPathSearchEntries: [MarkdownPathSearchEntry] = []
    @ObservationIgnored var markdownPathSearchGeneration: UInt64?

    @MainActor
    private func bumpHierarchyGeneration(forRootFullPath rootFullPath: String?) {
        if let path = rootFullPath {
            // Bump only this root
            rootHierarchyGenerations[path, default: 0] &+= 1
        } else {
            // Unknown / multi-root change: conservatively bump all known roots
            for key in rootHierarchyGenerations.keys {
                rootHierarchyGenerations[key]! &+= 1
            }
        }
        // Always bump global signature
        hierarchyGenerationSignature &+= 1
    }

    @MainActor
    func removeHierarchyGenerationEntry(forRootFullPath rootFullPath: String) {
        if rootHierarchyGenerations.removeValue(forKey: rootFullPath) != nil {
            // Root disappearing is also a topology change for external consumers.
            hierarchyGenerationSignature &+= 1
        }
    }

    @MainActor
    func clearPathResolutionCaches() async {
        markdownPathSearchIndex = nil
        markdownPathSearchEntries.removeAll(keepingCapacity: false)
        markdownPathSearchGeneration = nil
    }

    @discardableResult
    func beginRootLoadToken(forRootKey rootKey: RootKey) -> RootLoadToken {
        let nextRootGeneration = (rootLoadGenerationByRootKey[rootKey] ?? 0) &+ 1
        rootLoadGenerationByRootKey[rootKey] = nextRootGeneration
        return RootLoadToken(
            rootKey: rootKey,
            lifecycleGeneration: rootLoadLifecycleGeneration,
            rootGeneration: nextRootGeneration
        )
    }

    func invalidateRootLoadToken(forRootKey rootKey: RootKey) {
        rootLoadGenerationByRootKey[rootKey, default: 0] &+= 1
    }

    func invalidateAllRootLoadTokens() {
        rootLoadLifecycleGeneration &+= 1
        rootLoadGenerationByRootKey.removeAll(keepingCapacity: true)
    }

    func isRootLoadTokenCurrent(_ token: RootLoadToken) -> Bool {
        rootLoadLifecycleGeneration == token.lifecycleGeneration
            && rootLoadGenerationByRootKey[token.rootKey] == token.rootGeneration
    }

    func validateRootLoadToken(_ token: RootLoadToken) throws {
        try Task.checkCancellation()
        guard isRootLoadTokenCurrent(token) else {
            throw CancellationError()
        }
    }

    #if DEBUG
        func setRootLoadDidAttachRootShellHandler(
            _ handler: (@Sendable (_ standardizedRootPath: String, _ rootID: UUID) async -> Void)?
        ) {
            rootLoadDidAttachRootShellHandler = handler
        }

        /// Holds an admitted identity-pinned teardown after gate registration and its cleanup,
        /// before the actor re-read and ordinary Store unload, so before Store's unload mark.
        func setRootTeardownWillUnloadStoreRootHandler(
            _ handler: (@Sendable (_ standardizedRootPath: String, _ rootID: UUID) async -> Void)?
        ) {
            rootTeardownWillUnloadStoreRootHandler = handler
        }
    #endif

    #if DEBUG
        func debugPerfTimestampMS() -> Double {
            CFAbsoluteTimeGetCurrent() * 1000
        }

        func debugPerfElapsedMS(since startMS: Double) -> Double {
            debugPerfTimestampMS() - startMS
        }

        func restorePerfRootKindName(_ rootKind: RootKind) -> String {
            switch rootKind {
            case .user:
                "user"
            case .supplementalSystem:
                "supplementalSystem"
            }
        }

        /// Secondary UI projection counts for workspace-loading diagnostics; canonical workspace size
        /// comes from `WorkspaceFileContextStore.catalogDiagnostics(...)`.
        func restorePerfLoadedTreeCounts() -> (rootCount: Int, folderCount: Int, fileCount: Int) {
            (
                rootFolders.count,
                fileHierarchyIndex.foldersByFullPath.count,
                fileHierarchyIndex.filesByFullPath.count
            )
        }

        static var isRootCleanupOwnershipIntegrityValidationEnabled: Bool {
            UserDefaults.standard.bool(forKey: "enableWorkspaceFilesOwnershipIntegrityValidation")
        }

        @MainActor
        func invalidateStaticSnapshot(forRootFullPath rootFullPath: String? = nil) {
            bumpHierarchyGeneration(forRootFullPath: rootFullPath)
            // Notify subscribers that file system has changed
            fileSystemChangedPublisher.send()
        }
    #else
        @MainActor
        func invalidateStaticSnapshot(forRootFullPath rootFullPath: String? = nil) {
            bumpHierarchyGeneration(forRootFullPath: rootFullPath)
            // Notify subscribers that file system has changed
            fileSystemChangedPublisher.send()
        }
    #endif

    /// Shared instance to avoid recreating a search actor for every query
    let fileSearchActor = FileSearchActor()
    let deltaReplayPreparationActor = DeltaReplayPreparationActor()

    @ObservationIgnored var currentFolderLoadingTask: Task<Void, Error>?
    @ObservationIgnored var currentFolderLoadingTaskID: UUID?

    #if !DEBUG
        typealias RootReplayPassPerfSample = Never
    #endif

    @ObservationIgnored var appliedIndexProjectionHandledGenerationByRootID: [UUID: UInt64] = [:]

    #if DEBUG
        struct IndexRebuildPerfSample: Equatable {
            let rootKey: String
            let totalFolderKeysBefore: Int
            let totalFileKeysBefore: Int
            let ownedFolderKeysBefore: Int
            let ownedFileKeysBefore: Int
            let cleanupCandidateFolderKeys: Int
            let cleanupCandidateFileKeys: Int
            let usedOwnershipFallback: Bool
            let cleanupCandidateSelectionDurationMS: Double
            let cleanupFolderRemovalDurationMS: Double
            let cleanupFileRemovalDurationMS: Double
            let reindexTraversalDurationMS: Double
            let reindexVisitedFolderCount: Int
            let reindexVisitedFileCount: Int
            let totalDurationMS: Double
        }

        struct RootReplayPerfSample: Equatable {
            let rootKey: String
            var passIndex: Int = 0
            var chunkIndexInPass: Int = 0
            var chunkCountInPass: Int = 0
            var coalesceDurationMS: Double = 0
            var preparationDurationMS: Double = 0
            var applyAwaitDurationMS: Double = 0
            var yieldedAfterChunk = false
            var yieldDurationMSAfterChunk: Double = 0
            var interChunkSleepDurationMSAfterChunk: Double = 0
            let batchQueuedDeltaCount: Int
            let batchCoalescedDeltaCount: Int
            let batchDiscardedDeltaCount: Int
            let chunkDeltaCount: Int
            let fileAddedCount: Int
            let fileRemovedCount: Int
            let folderAddedCount: Int
            let folderRemovedCount: Int
            let modifiedCount: Int
            let folderModifiedCount: Int
            let folderModifiedCarriedDateCount: Int
            let folderModifiedFallbackStatSuccessCount: Int
            let folderModifiedSkippedNoDateCount: Int
            let parentLookupCount: Int
            let removedSubtreeDescendantLookupCount: Int
            let deltaLoopDurationMS: Double
            let pendingInsertRootCountBeforeFlush: Int
            let pendingInsertEntryCountBeforeFlush: Int
            let pendingInsertEntryCountForReplayedRootBeforeFlush: Int
            let pendingInsertEntryCountRemainingAfterFlush: Int
            let flushPendingInsertsDurationMS: Double
            let updateFolderStatesDurationMS: Double
            let usedFullRootFolderStateRefresh: Bool
            let dirtyFolderStateStartCount: Int
            let onRootFoldersChangedDurationMS: Double
            let usedIncrementalIndexCleanup: Bool
            let incrementalIndexCleanupDurationMS: Double
            let incrementalRemovedFolderCount: Int
            let incrementalRemovedFileCount: Int
            let incrementalIndexCleanupFallbackToRebuild: Bool
            let rebuildDurationMS: Double?
            let rebuildCleanupCandidateSelectionDurationMS: Double?
            let rebuildCleanupFolderRemovalDurationMS: Double?
            let rebuildCleanupFileRemovalDurationMS: Double?
            let rebuildTraversalDurationMS: Double?
            let rebuildCleanupCandidateFolderKeys: Int?
            let rebuildCleanupCandidateFileKeys: Int?
            let rebuildUsedOwnershipFallback: Bool?
            let sliceRebaseBatchInvocationCount: Int
            let sliceRebaseCandidateCount: Int
            let invalidateSnapshotDurationMS: Double
            let totalApplyDurationMS: Double
        }

        struct RootReplayPassPerfSample: Equatable {
            let rootKey: String
            let passIndex: Int
            let chunkCount: Int
            let digestCount: Int
            let topologyChanged: Bool
            let onRootFoldersChangedInvocationCount: Int
            let snapshotInvalidationCount: Int
            let deltaAppliedPublisherInvocationCount: Int
            let sliceRebaseBatchInvocationCount: Int
            let sliceRebaseCandidateCount: Int
            let onRootFoldersChangedDurationMS: Double
            let invalidateSnapshotDurationMS: Double
            let finalizeDurationMS: Double
        }

        struct ImmediateReplayPerfSample: Equatable {
            let rootKey: String
            let passIndex: Int
            let chunkCount: Int
            let totalDeltaCount: Int
            let queuedDeltaCount: Int
            let coalescedDeltaCount: Int
            let discardedDeltaCount: Int
            let replayedChunks: [RootReplayPerfSample]
            let rootPass: RootReplayPassPerfSample?
            let totalDurationMS: Double
        }

        struct DeltaReplayPerfSample: Equatable {
            struct ServiceFlushSample: Equatable {
                let rootKey: String
                let pendingRawEventCountBeforeFlush: Int
            }

            let aggressive: Bool
            let pendingRootCountAtStart: Int
            let pendingDeltaCountAtStart: Int
            let whileLoopPassCount: Int
            let totalRootPassCount: Int
            let totalChunkCount: Int
            let totalRootPassFinalizeDurationMS: Double
            let totalCoalescedDeltaCount: Int
            let totalDiscardedDeltaCount: Int
            let totalCoalesceDurationMS: Double
            let totalPreparationDurationMS: Double
            let totalApplyAwaitDurationMS: Double
            let totalYieldDurationMS: Double
            let totalInterChunkSleepDurationMS: Double
            let totalDeltaLoopDurationMS: Double
            let totalFlushPendingInsertsDurationMS: Double
            let totalUpdateFolderStatesDurationMS: Double
            let totalIncrementalIndexCleanupDurationMS: Double
            let totalOnRootFoldersChangedDurationMS: Double
            let totalOnRootFoldersChangedInvocationCount: Int
            let totalSnapshotInvalidationCount: Int
            let totalDeltaAppliedPublisherInvocationCount: Int
            let totalReplaySliceRebaseBatchInvocationCount: Int
            let totalRebuildDurationMS: Double
            let totalSliceRebaseCandidateCount: Int
            let totalInvalidateSnapshotDurationMS: Double
            let preReplayServiceFlushes: [ServiceFlushSample]
            let postReplayServiceFlushes: [ServiceFlushSample]
            let replayedRoots: [RootReplayPerfSample]
            let rootPasses: [RootReplayPassPerfSample]
            let totalDurationMS: Double
        }

        struct PendingInsertPerfSnapshot {
            let rootCount: Int
            let entryCount: Int
            let entryCountForRoot: Int
        }

        @ObservationIgnored var lastIndexRebuildPerfSample: IndexRebuildPerfSample?
        @ObservationIgnored var lastDeltaReplayPerfSample: DeltaReplayPerfSample?
        @ObservationIgnored var lastImmediateReplayPerfSample: ImmediateReplayPerfSample?
        @ObservationIgnored var currentRootReplayPerfSample: RootReplayPerfSample?
        @ObservationIgnored var currentReplayParentLookupCount = 0
        @ObservationIgnored var deltaReplayChunkSizeOverride: Int?
        @ObservationIgnored var deltaReplayInterChunkDelayNanosecondsOverride: UInt64?

        struct AppliedIndexProjectionDiagnosticsSnapshot: Equatable {
            let handledEventCount: Int
            let handledGenerationByRootID: [UUID: UInt64]
            let directFileIDLookupCount: Int
            let directFolderIDLookupCount: Int
            let directIDLookupMissCount: Int
            let canonicalResyncCount: Int
            let indexRebuildCount: Int
            let indexRebuildTotalDurationMS: Double
            let indexRebuildTraversalDurationMS: Double
            let indexRebuildVisitedFolderCount: Int
            let indexRebuildVisitedFileCount: Int
        }

        struct ApplyEditsRebaseProbePathSnapshot: Equatable {
            let handledGeneration: UInt64
            let registrationGeneration: UInt64
            let hasPendingRebaseTask: Bool
        }

        @ObservationIgnored var appliedIndexProjectionHandledEventCount = 0
        @ObservationIgnored var appliedIndexProjectionDirectFileIDLookupCount = 0
        @ObservationIgnored var appliedIndexProjectionDirectFolderIDLookupCount = 0
        @ObservationIgnored var appliedIndexProjectionDirectIDLookupMissCount = 0
        @ObservationIgnored var appliedIndexProjectionCanonicalResyncCount = 0
        @ObservationIgnored var appliedIndexProjectionIndexRebuildCount = 0
        @ObservationIgnored var appliedIndexProjectionIndexRebuildTotalDurationMS: Double = 0
        @ObservationIgnored var appliedIndexProjectionIndexRebuildTraversalDurationMS: Double = 0
        @ObservationIgnored var appliedIndexProjectionIndexRebuildVisitedFolderCount = 0
        @ObservationIgnored var appliedIndexProjectionIndexRebuildVisitedFileCount = 0
        @ObservationIgnored var appliedIndexProjectionWillHandleHandler: (@Sendable (UUID, UInt64) async -> Void)?
        @ObservationIgnored var hiddenSessionSliceRebaseWillCommitHandler: (@Sendable (String) async -> Void)?
        @ObservationIgnored private var appliedIndexProjectionStateObserver: ((AppliedIndexProjectionDiagnosticsSnapshot) -> Void)?

        func setAppliedIndexProjectionWillHandleHandlerForTesting(
            _ handler: (@Sendable (UUID, UInt64) async -> Void)?
        ) {
            appliedIndexProjectionWillHandleHandler = handler
        }

        func setHiddenSessionSliceRebaseWillCommitHandlerForTesting(
            _ handler: (@Sendable (String) async -> Void)?
        ) {
            hiddenSessionSliceRebaseWillCommitHandler = handler
        }

        func setAppliedIndexProjectionStateObserverForTesting(
            _ observer: ((AppliedIndexProjectionDiagnosticsSnapshot) -> Void)?
        ) {
            appliedIndexProjectionStateObserver = observer
            observer?(appliedIndexProjectionDiagnosticsSnapshot())
        }

        @MainActor
        func debugApplyEditsRebaseProbePathSnapshot(
            fullPath rawFullPath: String,
            rootID: UUID
        ) -> ApplyEditsRebaseProbePathSnapshot {
            let fullPath = StandardizedPath.absolute(rawFullPath)
            return ApplyEditsRebaseProbePathSnapshot(
                handledGeneration: appliedIndexProjectionHandledGenerationByRootID[rootID] ?? 0,
                registrationGeneration: sliceRebaseRegistrationGenerationByFullPath[fullPath] ?? 0,
                hasPendingRebaseTask: sliceRebaseTasksByFullPath[fullPath] != nil
            )
        }

        @MainActor
        func debugWaitForAppliedIndexGeneration(
            rootID: UUID,
            targetGeneration: UInt64,
            deadline: ContinuousClock.Instant
        ) async -> Bool {
            let clock = ContinuousClock()
            while appliedIndexProjectionHandledGenerationByRootID[rootID, default: 0] < targetGeneration,
                  clock.now < deadline
            {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return appliedIndexProjectionHandledGenerationByRootID[rootID, default: 0] >= targetGeneration
        }

        func appliedIndexProjectionDiagnosticsSnapshot() -> AppliedIndexProjectionDiagnosticsSnapshot {
            AppliedIndexProjectionDiagnosticsSnapshot(
                handledEventCount: appliedIndexProjectionHandledEventCount,
                handledGenerationByRootID: appliedIndexProjectionHandledGenerationByRootID,
                directFileIDLookupCount: appliedIndexProjectionDirectFileIDLookupCount,
                directFolderIDLookupCount: appliedIndexProjectionDirectFolderIDLookupCount,
                directIDLookupMissCount: appliedIndexProjectionDirectIDLookupMissCount,
                canonicalResyncCount: appliedIndexProjectionCanonicalResyncCount,
                indexRebuildCount: appliedIndexProjectionIndexRebuildCount,
                indexRebuildTotalDurationMS: appliedIndexProjectionIndexRebuildTotalDurationMS,
                indexRebuildTraversalDurationMS: appliedIndexProjectionIndexRebuildTraversalDurationMS,
                indexRebuildVisitedFolderCount: appliedIndexProjectionIndexRebuildVisitedFolderCount,
                indexRebuildVisitedFileCount: appliedIndexProjectionIndexRebuildVisitedFileCount
            )
        }

        func notifyAppliedIndexProjectionStateChanged() {
            appliedIndexProjectionStateObserver?(appliedIndexProjectionDiagnosticsSnapshot())
        }

        func resetAppliedIndexProjectionLookupDiagnosticsForTesting() {
            appliedIndexProjectionDirectFileIDLookupCount = 0
            appliedIndexProjectionDirectFolderIDLookupCount = 0
            appliedIndexProjectionDirectIDLookupMissCount = 0
        }
    #endif
    @ObservationIgnored var workspaceStoreDeltaBridgeTask: Task<Void, Never>?
    @ObservationIgnored var codemapMarkerReadinessTask: Task<Void, Never>?
    @ObservationIgnored var codemapRootStatusTask: Task<Void, Never>?
    let automaticCodemapSelectionRequestPolicy: WorkspaceCodemapAutomaticSelectionRequestPolicy
    let automaticCodemapReadinessRetryPolicy: WorkspaceCodemapAutomaticSelectionRequestPolicy
    let automaticCodemapSelectionWaiter: WorkspaceCodemapAutomaticSelectionWaiter
    let automaticCodemapReadinessRetryDelay: Duration
    let defaultApplicationOpener: DefaultApplicationOpener
    let settingsStore: GlobalSettingsStore
    let restorePerfRecorder: any WorkspaceRestorePerfRecording

    init(
        workspaceFileContextStore: WorkspaceFileContextStore,
        settingsStore: GlobalSettingsStore = .shared,
        automaticCodemapSelectionRequestPolicy: WorkspaceCodemapAutomaticSelectionRequestPolicy = .default,
        automaticCodemapReadinessRetryPolicy: WorkspaceCodemapAutomaticSelectionRequestPolicy = .init(
            maximumReadinessRounds: 16,
            initialBackoffMilliseconds: 50,
            maximumBackoffMilliseconds: 1000,
            maximumTotalWait: .seconds(10)
        ),
        automaticCodemapSelectionWaiter: WorkspaceCodemapAutomaticSelectionWaiter = .production,
        automaticCodemapReadinessRetryDelay: Duration = .milliseconds(400),
        defaultApplicationOpener: DefaultApplicationOpener = .system,
        restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder()
    ) {
        self.restorePerfRecorder = restorePerfRecorder
        self.settingsStore = settingsStore
        self.workspaceFileContextStore = workspaceFileContextStore
        self.automaticCodemapSelectionRequestPolicy = automaticCodemapSelectionRequestPolicy
        self.automaticCodemapReadinessRetryPolicy = automaticCodemapReadinessRetryPolicy
        self.automaticCodemapSelectionWaiter = automaticCodemapSelectionWaiter
        self.automaticCodemapReadinessRetryDelay = automaticCodemapReadinessRetryDelay
        self.defaultApplicationOpener = defaultApplicationOpener
        currentSortMethod = UserDefaults.standard.string(forKey: "fileTreeSortMethod").flatMap(SortMethod.init(rawValue:)) ?? .nameAscending

        // Initialize runtime file-system flags from the JSON-backed source of truth
        // before any FileSystemService instances can be created for loaded folders.
        syncFileSystemPreferencesFromGlobalSettings()

        subscribeToWorkspaceStoreDeltaEvents()
        subscribeToCodemapMarkerReadinessUpdates()
        subscribeToCodemapRootStatusUpdates()
        subscribeToPartitionStoreSaves()
        subscribeToFileSystemPreferenceChanges()
    }

    #if DEBUG
        convenience init() {
            self.init(workspaceFileContextStore: WorkspaceFileContextStore())
        }
    #endif

    deinit {
        // Cancel the subscriptions if this VM goes away
        workspaceStoreDeltaBridgeTask?.cancel()
        codemapMarkerReadinessTask?.cancel()
        codemapRootStatusTask?.cancel()
        autoCodemapSyncTask?.cancel()
        autoCodemapReadinessRetryTask?.cancel()
        for task in sliceRebaseTasksByFullPath.values {
            task.cancel()
        }
        sliceRebaseTasksByFullPath.removeAll()
        sliceRebaseTaskIDsByFullPath.removeAll()
        workspaceSaveDebounceTask?.cancel()
        for task in pendingPresentationTasks.values {
            task.cancel()
        }
        pendingPresentationTasks.removeAll()
        partitionStoreSaveCancellable?.cancel()
        fileSystemSettingsCancellable?.cancel()
    }

    /// Compatibility setter for narrow callers. Production composition installs
    /// the batch provider below so a multi-tab projection shares one authority scan.
    func setSessionWorktreeBindingsProvider(
        _ provider: @escaping @MainActor (UUID) -> [AgentSessionWorktreeBinding]
    ) {
        sessionWorktreeBindingStatesProvider = { sessionIDs in
            Dictionary(uniqueKeysWithValues: sessionIDs.map { sessionID in
                (sessionID, .hydrated(provider(sessionID)))
            })
        }
    }

    func setSessionWorktreeBindingStatesProvider(
        _ provider: @escaping @MainActor (Set<UUID>) -> [UUID: AgentSessionWorktreeBindingState]
    ) {
        sessionWorktreeBindingStatesProvider = provider
    }

    func sessionWorktreeBindingState(for sessionID: UUID) -> AgentSessionWorktreeBindingState {
        sessionWorktreeBindingStatesProvider?([sessionID])[sessionID] ?? .unavailable
    }

    func scheduleSelectionMirror(
        _ change: WorkspaceSelectionCoordinator.Change,
        from coordinator: WorkspaceSelectionCoordinator
    ) {
        launchPresentationTask { [weak self, weak coordinator] in
            guard let self, let coordinator, workspaceManager?.selectionCoordinator === coordinator else { return }
            if let changeTabID = change.tabID {
                guard let activeIdentity = coordinator.activeSelectionIdentity(),
                      activeIdentity.tabID == changeTabID,
                      coordinator.selectionSnapshot(
                          for: activeIdentity,
                          flushPendingUIIfActive: false
                      )?.selection == change.selection
                else { return }
            }
            guard snapshotSelection() != change.selection else { return }
            if change.source == .runtimeMutation, let tabID = change.tabID {
                // Keep unresolved paths canonical when the sidebar reads after the mirror.
                await coordinator.mirrorSelectionToActiveUI(change.selection, forTabID: tabID)
                return
            }
            await coordinator.withApplyingSelectionMirror {
                await self.applyStoredSelection(change.selection)
            }
        }
    }

    func setWorkspaceManager(_ manager: WorkspaceManagerViewModel) {
        workspaceManager = manager
        currentWorkspaceID = manager.activeWorkspaceID
        manager.addWorkspaceDidSwitchListener(label: "fileManager") { [weak self] workspace in
            MainActor.assumeIsolated {
                self?.launchPresentationTask { [weak self] in
                    await self?.handleWorkspaceSwitch(to: workspace)
                }
            }
        }
        if let activeWorkspace = manager.activeWorkspace {
            launchPresentationTask { [weak self] in
                await self?.handleWorkspaceSwitch(to: activeWorkspace)
            }
        } else {
            currentSlicesByRoot.removeAll()
            requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")
        }
    }

    private func launchPresentationTask(
        _ operation: @escaping @MainActor () async -> Void
    ) {
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.pendingPresentationTasks.removeValue(forKey: taskID) }
            await operation()
        }
        pendingPresentationTasks[taskID] = task
    }

    /// Waits for concrete workspace-switch and stored-selection presentation tasks that were
    /// synchronously registered before this barrier, including work they register in turn.
    /// Callers must not invoke this from inside a tracked presentation task.
    func waitForPendingPresentationTasks() async {
        while !pendingPresentationTasks.isEmpty {
            let tasks = Array(pendingPresentationTasks.values)
            for task in tasks {
                await task.value
            }
        }
    }

    /// Explicitly set the current workspace ID (used during workspace restoration to ensure timing)
    @MainActor
    func setCurrentWorkspaceID(_ id: UUID?) {
        currentWorkspaceID = id
    }

    @MainActor
    private func handleWorkspaceSwitch(to workspace: WorkspaceModel?) async {
        #if DEBUG
            let switchSlicesStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        currentWorkspaceID = workspace?.id
        currentTabID = nil
        guard let workspaceID = workspace?.id else {
            currentSlicesByRoot.removeAll()
            requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceFiles.workspaceSwitchSlices.clear",
                    fields: [
                        "duration": switchSlicesStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        #if DEBUG
            restorePerfRecorder.event(
                "workspaceFiles.workspaceSwitchSlices.begin",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspaceID),
                    "rootCount": "\(rootFolders.count)"
                ]
            )
        #endif
        var refreshed: [String: [String: PartitionStore.StoredSlices]] = [:]
        for root in rootFolders {
            let rootPath = root.standardizedFullPath
            let data = await selectionSliceCoordinator.loadSlices(
                forRootPath: rootPath,
                scope: PartitionScope(workspaceID: workspaceID)
            )
            if !data.isEmpty {
                refreshed[rootPath] = data
            }
        }
        currentSlicesByRoot = refreshed
        requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceFiles.workspaceSwitchSlices.end",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspaceID),
                    "rootCount": "\(rootFolders.count)",
                    "rootsWithSlices": "\(refreshed.count)",
                    "duration": switchSlicesStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
    }

    @MainActor
    func setActiveTabID(_ id: UUID?) {
        currentTabID = id
    }

    #if DEBUG
        @MainActor
        var currentTabIDForDebugOwnerTrace: UUID? {
            currentTabID
        }
    #endif

    @ObservationIgnored var onRequestRefresh: (() -> Void)?

    // MARK: - Encapsulated State Mutators (preserving private(set) boundaries)

    func appendRootFolder(_ folder: FolderViewModel) {
        rootFolders.append(folder)
    }

    func removeRootFolders(where shouldBeRemoved: (FolderViewModel) -> Bool) {
        rootFolders.removeAll(where: shouldBeRemoved)
    }

    func removeAllRootFolders() {
        rootFolders.removeAll()
    }

    func replaceRootFolders(_ folders: [FolderViewModel]) {
        rootFolders = folders
    }

    func incrementCodemapMarkerReadinessRevision() {
        codemapMarkerReadinessRevision &+= 1
    }

    func setSelectedFiles(_ files: [FileViewModel]) {
        selectedFiles = files
    }

    func setAutoCodemapFiles(_ files: [FileViewModel]) {
        autoCodemapFiles = files
    }

    func removeAutoCodemapFiles(where shouldBeRemoved: (FileViewModel) -> Bool) {
        autoCodemapFiles.removeAll(where: shouldBeRemoved)
    }

    func setManualCodemapFiles(_ files: [FileViewModel]) {
        manualCodemapFiles = files
    }

    func appendManualCodemapFile(_ file: FileViewModel) {
        manualCodemapFiles.append(file)
    }

    func removeManualCodemapFiles(where shouldBeRemoved: (FileViewModel) -> Bool) {
        manualCodemapFiles.removeAll(where: shouldBeRemoved)
    }

    func setIsLoading(_ loading: Bool) {
        isLoading = loading
        events.sendIsLoading(loading)
    }

    func setError(_ newError: FileManagerError?) {
        error = newError
    }

    func setSelectionSlices(_ ranges: [LineRange], forFileID fileID: UUID) {
        selectionSlicesByFileID[fileID] = ranges
    }

    @discardableResult
    func removeSelectionSlices(forFileID fileID: UUID) -> [LineRange]? {
        selectionSlicesByFileID.removeValue(forKey: fileID)
    }

    func removeAllSelectionSlices() {
        selectionSlicesByFileID.removeAll()
    }

    func replaceSelectionSlicesByFileID(_ snapshot: [UUID: [LineRange]]) {
        selectionSlicesByFileID = snapshot
    }
}
