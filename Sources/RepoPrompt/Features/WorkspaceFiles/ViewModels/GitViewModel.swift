import AppKit
import Combine
import Foundation
import Observation
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
@Observable
final class GitViewModel {
    var selectedRootFolder: FolderViewModel? {
        didSet {
            guard isInitialized, !isPreparingForWindowClose else { return }
            let oldPath = oldValue?.fullPath
            let newPath = selectedRootFolder?.fullPath
            Task { [statusActor = self.statusActor] in
                await statusActor.setSelectedRoot(newPath)
            }
            if oldPath != newPath {
                invalidateDiffCache()
                diffInputChanges.send()
            }
        }
    }

    var unstagedFiles: [VCSUncommittedFile] = [] {
        didSet {
            updateUnstagedFileSearchIndex()
            if isInitialized, unstagedFiles != oldValue {
                diffInputChanges.send()
            }
        }
    }

    var currentBranch: String?
    var errorMessage: String?
    var availableRootFolders: [FolderViewModel] = []
    private var gitEnabledStatus: [String: Bool] = [:] // fullPath -> isGitRepo
    private(set) var gitWorktreeContextsByRootPath: [String: GitWorktreeContextSummary] = [:] {
        didSet {
            gitWorktreeContextChangesSubject.send(())
        }
    }

    private(set) var fileSelectionStates: [String: Bool] = [:] { // relativePath -> isSelected
        didSet {
            assert(Thread.isMainThread, "fileSelectionStates mutated off main thread")
            fileSelectionStatesSubject.send(fileSelectionStates)
        }
    }

    private let diffInputChanges = PassthroughSubject<Void, Never>()
    private let inclusionModeChanges = PassthroughSubject<GitDiffInclusionMode, Never>()

    var diffInputsDidChange: AnyPublisher<Void, Never> {
        diffInputChanges.eraseToAnyPublisher()
    }

    var gitDiffInclusionModeDidChange: AnyPublisher<GitDiffInclusionMode, Never> {
        inclusionModeChanges.eraseToAnyPublisher()
    }

    private let gitWorktreeContextChangesSubject = CurrentValueSubject<Void, Never>(())
    private let fileSelectionStatesSubject = CurrentValueSubject<[String: Bool], Never>([:])
    private let isPopoverVisibleSubject = CurrentValueSubject<Bool, Never>(false)

    var gitWorktreeContextChanges: AnyPublisher<Void, Never> {
        gitWorktreeContextChangesSubject
            .receive(on: RunLoop.main)
            .eraseToAnyPublisher()
    }

    func gitWorktreeContext(forStandardizedRootPath path: String) -> GitWorktreeContextSummary? {
        let key = CheckoutPathIdentity.canonicalPathOrOriginal(path)
        return gitWorktreeContextsByRootPath[key] ?? gitWorktreeContextsByRootPath[path]
    }

    private func setGitWorktreeContextsByRootPath(_ contexts: [String: GitWorktreeContextSummary]) {
        guard gitWorktreeContextsByRootPath != contexts else { return }
        gitWorktreeContextsByRootPath = contexts
    }

    private func setGitWorktreeContext(_ context: GitWorktreeContextSummary?, forStandardizedRootPath path: String) {
        let key = CheckoutPathIdentity.canonicalPathOrOriginal(path)
        if let context {
            guard gitWorktreeContextsByRootPath[key] != context else { return }
            var next = gitWorktreeContextsByRootPath
            next[key] = context
            gitWorktreeContextsByRootPath = next
        } else {
            guard gitWorktreeContextsByRootPath[key] != nil else { return }
            var next = gitWorktreeContextsByRootPath
            next.removeValue(forKey: key)
            gitWorktreeContextsByRootPath = next
        }
    }

    /// Thread-safe publisher for external observers of fileSelectionStates.
    /// Always delivers values on the main run loop to prevent data races from background subscribers.
    var fileSelectionStatesPublisher: AnyPublisher<[String: Bool], Never> {
        fileSelectionStatesSubject
            .receive(on: RunLoop.main)
            .eraseToAnyPublisher()
    }

    var isPopoverVisible = false {
        didSet {
            isPopoverVisibleSubject.send(isPopoverVisible)
            if isPopoverVisible, !oldValue { resetGitContextRefreshBackoff() }
        }
    }

    var availableBranches: [VCSBranch] = []
    var availableRemoteBranches: [VCSBranch] = []
    var availableTags: [VCSTag] = []
    var selectedDiffBranch: String = "HEAD" {
        didSet {
            guard isInitialized, !isPreparingForWindowClose else { return }
            guard selectedDiffBranch != oldValue else { return }
            invalidateDiffCache()
            pauseFilteringTemporarily()
            let newBranch = selectedDiffBranch
            Task { [statusActor = self.statusActor] in
                await statusActor.setSelectedDiffBranch(newBranch)
            }
            diffInputChanges.send()
        }
    }

    var fileSearchText: String = ""
    var isFilteringPaused: Bool = false

    var totalAdditions: Int = 0
    var totalDeletions: Int = 0
    var commitDelta: (ahead: Int, behind: Int)?
    var isBulkSelectionRunning: Bool = false
    var isLoadingStatus: Bool = false

    /// Persistent setting for git diff inclusion mode
    var gitDiffInclusionMode: GitDiffInclusionMode = .none {
        didSet {
            guard isInitialized, !isPreparingForWindowClose else { return }
            let newValue = gitDiffInclusionMode
            // The actor may still need the persisted mode on initial workspace sync.
            Task { [statusActor = self.statusActor] in
                await statusActor.setInclusionMode(newValue)
            }
            guard newValue != oldValue else { return }
            gitDiffInclusionModeStorage = newValue.rawValue
            invalidateDiffCache()
            diffInputChanges.send()
            inclusionModeChanges.send(newValue)
        }
    }

    @ObservationIgnored @AppStorage private var gitDiffInclusionModeStorage: String

    // Background actor for git operations
    private let statusActor: GitStatusActor
    @ObservationIgnored private var isInitialized = false
    @ObservationIgnored private var statusStreamTask: Task<Void, Never>?

    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private weak var fileManager: WorkspaceFilesViewModel?
    @ObservationIgnored private var searchDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var rootUpdateTask: Task<Void, Never>?
    @ObservationIgnored private var rootUpdateGeneration: Int = 0
    @ObservationIgnored private var lastVisibleRootPaths: [String] = []
    @ObservationIgnored private var lastVisibleRootRawPaths: [String] = []
    @ObservationIgnored private var gitContextRefreshTask: Task<Void, Never>?
    private let gitContextRefreshIntervalNanoseconds: UInt64
    @ObservationIgnored private var gitContextRefreshDelayNanoseconds: UInt64
    @ObservationIgnored private var gitContextRefreshActivityGeneration: UInt64 = 0
    private let refreshGitContexts: @Sendable ([String]) async -> [GitStatusActor.RepoDetection]
    @ObservationIgnored private var isRefreshingGitContexts = false
    @ObservationIgnored private var isPreparingForWindowClose = false
    @ObservationIgnored private var pendingWindowCloseTasks: [Task<Void, Never>] = []
    #if DEBUG
        @ObservationIgnored private var testWindowCloseTask: Task<Void, Never>?
    #endif

    @ObservationIgnored private var resolvedStateTask: Task<Void, Never>?
    @ObservationIgnored private var resolvedStateGeneration: Int = 0
    @ObservationIgnored private var latestStatusGeneration: Int = 0
    @ObservationIgnored private var latestStatusRootPath: String?
    private var currentGitRootPath: String?

    @ObservationIgnored private var unstagedFileSearchIndex: [(file: VCSUncommittedFile, pathKey: String)] = []
    private var selectedChangedAbsolutePaths: Set<String> = []

    // Cache for git diffs to avoid regenerating for token counting
    @ObservationIgnored private var cachedDiff: String?
    @ObservationIgnored private var cachedDiffMode: GitDiffInclusionMode?
    @ObservationIgnored private var cachedDiffBranch: String?
    @ObservationIgnored private var cachedSelectedFiles: Set<String> = []

    init(
        fileManager: WorkspaceFilesViewModel? = nil,
        statusActor: GitStatusActor = GitStatusActor(),
        defaults: UserDefaults? = nil,
        gitContextRefreshIntervalNanoseconds: UInt64 = 2_500_000_000,
        refreshGitContexts: (@Sendable ([String]) async -> [GitStatusActor.RepoDetection])? = nil
    ) {
        _gitDiffInclusionModeStorage = AppStorage(
            wrappedValue: GitDiffInclusionMode.none.rawValue, "gitDiffInclusionMode", store: defaults
        )
        self.fileManager = fileManager
        self.statusActor = statusActor
        self.gitContextRefreshIntervalNanoseconds = gitContextRefreshIntervalNanoseconds
        gitContextRefreshDelayNanoseconds = gitContextRefreshIntervalNanoseconds
        self.refreshGitContexts = refreshGitContexts ?? { roots in
            await statusActor.updateRoots(roots)
        }

        // Initialize from @AppStorage before arming property change observers
        gitDiffInclusionMode = GitDiffInclusionMode(rawValue: gitDiffInclusionModeStorage) ?? .none
        isInitialized = true

        setupActorSubscription()
        setupFileManagerObservers(fileManager)
    }

    private func setupActorSubscription() {
        statusStreamTask = Task { [weak self, statusActor] in
            for await snapshot in statusActor.statusStream {
                guard let self else { break }
                apply(snapshot)
            }
        }
    }

    private func apply(_ snapshot: GitStatusActor.GitStatusSnapshot) {
        guard !isPreparingForWindowClose else { return }
        // Only apply if this snapshot matches the current selected root
        // (or if we have no selection yet)
        if let selected = selectedRootFolder, !snapshot.rootPath.isEmpty {
            guard selected.fullPath == snapshot.rootPath else { return }
        }

        let filesChanged = snapshot.unstagedFiles != unstagedFiles

        // Map the current repository snapshot to observable UI state.
        unstagedFiles = snapshot.unstagedFiles
        currentBranch = snapshot.currentBranch
        errorMessage = snapshot.errorMessage
        totalAdditions = snapshot.totalAdditions
        totalDeletions = snapshot.totalDeletions
        commitDelta = snapshot.commitDelta
        availableBranches = snapshot.availableBranches
        availableRemoteBranches = snapshot.availableRemoteBranches
        availableTags = snapshot.availableTags
        currentGitRootPath = snapshot.gitRootPath
        if !snapshot.rootPath.isEmpty {
            let contextKey = if selectedRootFolder?.fullPath == snapshot.rootPath {
                selectedRootFolder?.standardizedFullPath ?? snapshot.rootPath
            } else {
                snapshot.rootPath
            }
            setGitWorktreeContext(snapshot.gitWorktreeContext, forStandardizedRootPath: contextKey)
        }
        latestStatusGeneration = snapshot.generation
        latestStatusRootPath = snapshot.rootPath

        reconcileSelectedDiffBranchIfInvalid()

        if filesChanged {
            invalidateDiffCache()
        }
        scheduleResolvedStateRebuild(for: snapshot)
    }

    private struct ResolvedStateInput {
        let baseRootPath: String
        let unstagedRelativePaths: [String]
        let selectedAbsolutePaths: [String]
    }

    private struct ResolvedStateOutput {
        let fileSelectionStates: [String: Bool]
        let changedAbsolutePaths: Set<String>
        let selectedAbsolutePaths: Set<String>
    }

    private func scheduleResolvedStateRebuild(for snapshot: GitStatusActor.GitStatusSnapshot) {
        let baseRootPath = snapshot.gitRootPath ?? selectedRootFolder?.fullPath
        scheduleResolvedStateRebuild(
            baseRootPath: baseRootPath,
            unstagedRelativePaths: snapshot.unstagedFiles.map(\.path),
            selectedRootPath: selectedRootFolder?.fullPath,
            generation: snapshot.generation,
            rootPath: snapshot.rootPath
        )
    }

    @discardableResult
    private func supersedeResolvedStateRebuild() -> Int {
        resolvedStateGeneration &+= 1
        resolvedStateTask?.cancel()
        return resolvedStateGeneration
    }

    private func scheduleResolvedStateRebuild(
        baseRootPath: String?,
        unstagedRelativePaths: [String],
        selectedRootPath: String?,
        generation: Int,
        rootPath: String?
    ) {
        let rebuildGeneration = supersedeResolvedStateRebuild()

        guard let fileManager, let baseRootPath else {
            fileSelectionStates = [:]
            selectedChangedAbsolutePaths = []
            return
        }

        let selectedAbsPaths = fileManager.selectedFiles.map(\.fullPath)
        let input = ResolvedStateInput(
            baseRootPath: baseRootPath,
            unstagedRelativePaths: unstagedRelativePaths,
            selectedAbsolutePaths: selectedAbsPaths
        )

        resolvedStateTask = Task.detached(
            priority: .userInitiated
        ) { [input, generation, rebuildGeneration, rootPath, selectedRootPath] in
            if Task.isCancelled {
                return
            }
            let output = Self.buildResolvedState(input: input)
            if Task.isCancelled {
                return
            }

            await MainActor.run { [weak self] in
                guard !Task.isCancelled else { return }
                self?.publishResolvedState(
                    output,
                    statusGeneration: generation,
                    rebuildGeneration: rebuildGeneration,
                    rootPath: rootPath,
                    selectedRootPath: selectedRootPath
                )
            }
        }
    }

    private func publishResolvedState(
        _ output: ResolvedStateOutput,
        statusGeneration: Int,
        rebuildGeneration: Int,
        rootPath: String?,
        selectedRootPath: String?
    ) {
        guard rebuildGeneration == resolvedStateGeneration else { return }
        guard statusGeneration == latestStatusGeneration else { return }
        if let rootPath {
            guard rootPath == latestStatusRootPath else { return }
        }
        if let selectedRootPath {
            guard selectedRootPath == selectedRootFolder?.fullPath else { return }
        }

        fileSelectionStates = output.fileSelectionStates
        reconcileTrackedSelectedChangedPaths(
            changedAbsolutePaths: output.changedAbsolutePaths,
            selectedAbsolutePaths: output.selectedAbsolutePaths
        )
    }

    private nonisolated static func buildResolvedState(input: ResolvedStateInput) -> ResolvedStateOutput {
        let selectedAbsolutePaths = Set(input.selectedAbsolutePaths.map { normalizeForComparison($0) })
        var states: [String: Bool] = [:]
        var changedAbsolutePaths = Set<String>()
        states.reserveCapacity(input.unstagedRelativePaths.count)
        changedAbsolutePaths.reserveCapacity(input.unstagedRelativePaths.count)

        for relativePath in input.unstagedRelativePaths {
            let absolutePath = normalizedAbsolutePath(for: relativePath, baseRootPath: input.baseRootPath)
            changedAbsolutePaths.insert(absolutePath)
            states[relativePath] = selectedAbsolutePaths.contains(absolutePath)
        }

        return ResolvedStateOutput(
            fileSelectionStates: states,
            changedAbsolutePaths: changedAbsolutePaths,
            selectedAbsolutePaths: selectedAbsolutePaths
        )
    }

    private func setupFileManagerObservers(_ fileManager: WorkspaceFilesViewModel?) {
        guard let fileManager else { return }

        fileManager.events.selectedFilesChanges
            .dropFirst()
            .sink { [weak self] selectedFiles in
                guard let self else { return }
                supersedeResolvedStateRebuild()
                reconcileTrackedSelectedChangedPaths(selectedFiles: selectedFiles)
            }
            .store(in: &cancellables)

        // Observe file manager selection changes only when popover is visible
        fileManager.events.selectedFilesChanges
            .combineLatest(isPopoverVisibleSubject)
            .receive(on: RunLoop.main)
            .filter { _, isVisible in isVisible }
            .removeDuplicates { prev, current in
                prev.0.map(\.fullPath).sorted() == current.0.map(\.fullPath).sorted()
            }
            .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
            .sink { [weak self] _, _ in
                self?.updateFileSelectionStates()
            }
            .store(in: &cancellables)
    }

    func setFileManager(_ fileManager: WorkspaceFilesViewModel) {
        self.fileManager = fileManager
        setupFileManagerObservers(fileManager)
    }

    private func updateUnstagedFileSearchIndex() {
        unstagedFileSearchIndex = unstagedFiles.map { file in
            (file: file, pathKey: file.path.lowercased())
        }
    }

    func updateRootFolders(_ rootFolders: [FolderViewModel]) {
        guard !isPreparingForWindowClose else { return }
        availableRootFolders = rootFolders

        gitEnabledStatus = gitEnabledStatus.filter { key, _ in
            rootFolders.contains { $0.fullPath == key }
        }
        let visibleStandardizedPaths = Set(rootFolders.map { CheckoutPathIdentity.canonicalPathOrOriginal($0.standardizedFullPath) })
        setGitWorktreeContextsByRootPath(gitWorktreeContextsByRootPath.filter { key, _ in
            visibleStandardizedPaths.contains(key)
        })

        let rootPaths = rootFolders.map(\.fullPath)
        let standardizedRootPaths = rootFolders.map { CheckoutPathIdentity.canonicalPathOrOriginal($0.standardizedFullPath) }
        let standardizedPathByRootPath = Self.standardizedPathByRootPath(for: rootFolders)
        if lastVisibleRootRawPaths != rootPaths || lastVisibleRootPaths != standardizedRootPaths {
            resetGitContextRefreshBackoff()
        }
        lastVisibleRootPaths = standardizedRootPaths
        lastVisibleRootRawPaths = rootPaths
        updateGitContextRefreshLoop()
        rootUpdateGeneration &+= 1
        let generation = rootUpdateGeneration
        let inclusionMode = gitDiffInclusionMode

        rootUpdateTask?.cancel()
        rootUpdateTask = Task { [weak self, statusActor, rootFolders, rootPaths, standardizedRootPaths, standardizedPathByRootPath, generation, inclusionMode] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            let currentInclusionMode = await MainActor.run {
                self?.gitDiffInclusionMode ?? inclusionMode
            }

            // Ensure the actor has the current inclusion policy before a selected-root change can refresh.
            await statusActor.setInclusionMode(currentInclusionMode)
            let detections = await statusActor.updateRoots(rootPaths)
            guard !Task.isCancelled else { return }

            let updateResult = await MainActor.run { [weak self] () -> (isCurrent: Bool, selectedRootPath: String?) in
                guard let self else { return (false, nil) }
                guard generation == rootUpdateGeneration else { return (false, nil) }
                guard standardizedRootPaths == lastVisibleRootPaths else { return (false, nil) }

                applyRootDetections(detections, standardizedPathByRootPath: standardizedPathByRootPath)

                let gitFolders = gitEnabledRootFolders
                if selectedRootFolder == nil ||
                    !gitFolders.contains(where: { $0.id == self.selectedRootFolder?.id })
                {
                    selectedRootFolder = gitFolders.first ?? rootFolders.first
                }
                return (true, selectedRootFolder?.fullPath)
            }
            guard updateResult.isCurrent else { return }
            await statusActor.setSelectedRoot(updateResult.selectedRootPath)
        }
    }

    private static func standardizedPathByRootPath(for rootFolders: [FolderViewModel]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: rootFolders.map {
            ($0.fullPath, CheckoutPathIdentity.canonicalPathOrOriginal($0.standardizedFullPath))
        })
    }

    @discardableResult
    private func applyRootDetections(
        _ detections: [GitStatusActor.RepoDetection],
        standardizedPathByRootPath: [String: String]
    ) -> Bool {
        var map: [String: Bool] = [:]
        var contexts: [String: GitWorktreeContextSummary] = [:]
        for detection in detections {
            map[detection.rootPath] = detection.isGitRepo
            if let context = detection.gitWorktreeContext {
                let standardizedPath = standardizedPathByRootPath[detection.rootPath]
                    ?? CheckoutPathIdentity.canonicalPathOrOriginal(detection.rootPath)
                contexts[standardizedPath] = context
            }
        }
        let changed = gitEnabledStatus != map || gitWorktreeContextsByRootPath != contexts
        if gitEnabledStatus != map {
            gitEnabledStatus = map
        }
        setGitWorktreeContextsByRootPath(contexts)
        return changed
    }

    private func resetGitContextRefreshBackoff() {
        gitContextRefreshActivityGeneration &+= 1
        gitContextRefreshDelayNanoseconds = gitContextRefreshIntervalNanoseconds
    }

    private func updateGitContextRefreshLoop() {
        guard !isPreparingForWindowClose else { return }
        guard !lastVisibleRootRawPaths.isEmpty else {
            gitContextRefreshTask?.cancel()
            gitContextRefreshTask = nil
            return
        }
        guard gitContextRefreshTask == nil else { return }
        let refreshGitContexts = refreshGitContexts
        gitContextRefreshTask = Task { [weak self, refreshGitContexts] in
            while !Task.isCancelled {
                guard let intervalNanoseconds = self?.gitContextRefreshDelayNanoseconds else { break }
                if intervalNanoseconds > 0 {
                    try? await Task.sleep(nanoseconds: intervalNanoseconds)
                }
                guard !Task.isCancelled else { break }
                guard let request = self?.beginPeriodicGitContextRefresh() else {
                    if self == nil {
                        break
                    }
                    continue
                }
                let detections = await refreshGitContexts(request.rootPaths)
                let shouldApply = !Task.isCancelled
                self?.finishPeriodicGitContextRefresh(
                    request,
                    detections: detections,
                    shouldApply: shouldApply
                )
            }
        }
    }

    func prepareForWindowClose() {
        guard !isPreparingForWindowClose else { return }
        isPreparingForWindowClose = true
        cancellables.removeAll()

        var tasks = [
            statusStreamTask,
            searchDebounceTask,
            rootUpdateTask,
            gitContextRefreshTask,
            resolvedStateTask
        ].compactMap(\.self)
        #if DEBUG
            if let testWindowCloseTask {
                tasks.append(testWindowCloseTask)
                self.testWindowCloseTask = nil
            }
        #endif
        tasks.forEach { $0.cancel() }
        pendingWindowCloseTasks = tasks

        statusStreamTask = nil
        searchDebounceTask = nil
        rootUpdateTask = nil
        gitContextRefreshTask = nil
        resolvedStateTask = nil
    }

    func shutdownForWindowClose() async {
        prepareForWindowClose()
        await statusActor.shutdown()
        let tasks = pendingWindowCloseTasks
        for task in tasks {
            await task.value
        }
        pendingWindowCloseTasks.removeAll()
        await statusActor.invalidateUntrackedStats()
    }

    #if DEBUG
        var test_gitContextRefreshDelayNanoseconds: UInt64 {
            gitContextRefreshDelayNanoseconds
        }

        func test_beginPeriodicGitContextRefresh() -> (([GitStatusActor.RepoDetection], Bool) -> Void)? {
            guard let request = beginPeriodicGitContextRefresh() else { return nil }
            return { [weak self] detections, shouldApply in
                self?.finishPeriodicGitContextRefresh(request, detections: detections, shouldApply: shouldApply)
            }
        }

        var test_hasGitContextRefreshTask: Bool {
            gitContextRefreshTask != nil
        }

        var test_gitContextRefreshTask: Task<Void, Never>? {
            gitContextRefreshTask
        }

        var test_pendingWindowCloseTaskCount: Int {
            pendingWindowCloseTasks.count
        }

        func test_installGitContextRefreshTask(_ task: Task<Void, Never>) {
            precondition(testWindowCloseTask == nil)
            testWindowCloseTask = task
        }

        var test_trackedSelectedChangedAbsolutePaths: Set<String> {
            selectedChangedAbsolutePaths
        }

        var test_resolvedStateGeneration: Int {
            resolvedStateGeneration
        }

        func test_publishSelectedChangedProjection(
            changedAbsolutePaths: Set<String>,
            selectedAbsolutePaths: Set<String>,
            rebuildGeneration: Int
        ) {
            publishResolvedState(
                ResolvedStateOutput(
                    fileSelectionStates: [:],
                    changedAbsolutePaths: changedAbsolutePaths,
                    selectedAbsolutePaths: selectedAbsolutePaths
                ),
                statusGeneration: latestStatusGeneration,
                rebuildGeneration: rebuildGeneration,
                rootPath: latestStatusRootPath,
                selectedRootPath: selectedRootFolder?.fullPath
            )
        }

        func test_applyStatusSnapshot(_ snapshot: GitStatusActor.GitStatusSnapshot) async {
            apply(snapshot)
            await resolvedStateTask?.value
        }

        func test_rebuildSelectionProjection() async {
            updateFileSelectionStates()
            await resolvedStateTask?.value
        }

    #endif

    private struct PeriodicGitContextRefreshRequest {
        let activityGeneration: UInt64
        let rootPaths: [String]
        let standardizedRootPaths: [String]
        let standardizedPathByRootPath: [String: String]
    }

    private func beginPeriodicGitContextRefresh() -> PeriodicGitContextRefreshRequest? {
        guard !isRefreshingGitContexts else { return nil }
        let rootPaths = lastVisibleRootRawPaths
        guard !rootPaths.isEmpty else { return nil }
        isRefreshingGitContexts = true
        return PeriodicGitContextRefreshRequest(
            activityGeneration: gitContextRefreshActivityGeneration,
            rootPaths: rootPaths,
            standardizedRootPaths: lastVisibleRootPaths,
            standardizedPathByRootPath: Self.standardizedPathByRootPath(for: availableRootFolders)
        )
    }

    private func finishPeriodicGitContextRefresh(
        _ request: PeriodicGitContextRefreshRequest,
        detections: [GitStatusActor.RepoDetection],
        shouldApply: Bool
    ) {
        isRefreshingGitContexts = false
        guard shouldApply,
              request.rootPaths == lastVisibleRootRawPaths,
              request.standardizedRootPaths == lastVisibleRootPaths
        else { return }
        let changed = applyRootDetections(
            detections,
            standardizedPathByRootPath: request.standardizedPathByRootPath
        )
        // Activity during a suspended refresh must not be undone by its old completion.
        guard request.activityGeneration == gitContextRefreshActivityGeneration else { return }
        if changed || isPopoverVisible {
            resetGitContextRefreshBackoff()
        } else {
            // Keep external worktree discovery bounded while suppressing idle Git processes.
            // Never shorten an explicitly injected base interval, or overflow the delay.
            let maximum = max(gitContextRefreshIntervalNanoseconds, 30_000_000_000)
            let doubled = gitContextRefreshDelayNanoseconds.multipliedReportingOverflow(by: 2)
            gitContextRefreshDelayNanoseconds = doubled.overflow ? maximum : min(doubled.partialValue, maximum)
        }
    }

    // MARK: - Fetch API (delegates to actor)

    func fetchUnstagedFiles(showLoading: Bool = true) async {
        guard selectedRootFolder != nil else {
            unstagedFiles = []
            errorMessage = "No root folder selected"
            return
        }
        let trigger: GitStatusActor.Trigger = showLoading ? .explicitRefresh : .popoverOpen
        await fetchUnstagedFiles(trigger: trigger)
    }

    func fetchUnstagedFiles(trigger: GitStatusActor.Trigger) async {
        if trigger == .explicitRefresh || trigger == .popoverOpen { resetGitContextRefreshBackoff() }
        guard selectedRootFolder != nil else {
            unstagedFiles = []
            errorMessage = "No root folder selected"
            totalAdditions = 0
            totalDeletions = 0
            commitDelta = nil
            return
        }

        // Show loading indicator for user-initiated fetches (not background polls)
        let showLoading = trigger != .backgroundPoll
        if showLoading {
            isLoadingStatus = true
        }

        // Delegate to actor - snapshot will arrive via statusStream
        await statusActor.refresh(trigger: trigger)

        if showLoading {
            isLoadingStatus = false
        }
    }

    func refresh() async {
        await fetchUnstagedFiles(trigger: .explicitRefresh)
    }

    func loadGitBranchSwitchOptions(forRootPath rootPath: String) async throws -> GitBranchSwitchOptions {
        try await statusActor.loadGitBranchSwitchOptions(forRootPath: rootPath)
    }

    func preflightGitBranchSwitch(
        branchName: String,
        forRootPath rootPath: String
    ) async throws -> GitBranchSwitchPreflight {
        try await statusActor.preflightGitBranchSwitch(branchName: branchName, forRootPath: rootPath)
    }

    func switchGitBranch(
        _ request: GitBranchSwitchRequest,
        forRootPath rootPath: String,
        standardizedRootPath: String? = nil
    ) async throws -> GitBranchSwitchResult {
        let (result, context) = try await statusActor.switchGitBranch(request, forRootPath: rootPath)
        let contextKey = CheckoutPathIdentity.canonicalPathOrOriginal(standardizedRootPath ?? rootPath)
        setGitWorktreeContext(context, forStandardizedRootPath: contextKey)
        return result
    }

    var hasValidRepository: Bool {
        selectedRootFolder != nil && errorMessage?.contains("Not a git repository") != true
    }

    /// Whether git features are active (mode is not .none)
    private var isGitActive: Bool {
        gitDiffInclusionMode != .none
    }

    /// Returns only folders that are git repositories
    var gitEnabledRootFolders: [FolderViewModel] {
        availableRootFolders.filter { folder in
            gitEnabledStatus[folder.fullPath] ?? false
        }
    }

    var filteredUnstagedFiles: [VCSUncommittedFile] {
        guard !fileSearchText.isEmpty, !isFilteringPaused else {
            return unstagedFiles
        }

        _ = unstagedFiles
        let needle = fileSearchText.lowercased()
        return unstagedFileSearchIndex.compactMap { entry in
            entry.pathKey.contains(needle) ? entry.file : nil
        }
    }

    func clearFileSearch() {
        searchDebounceTask?.cancel()
        fileSearchText = ""
        isFilteringPaused = false
    }

    private func pauseFilteringTemporarily() {
        isFilteringPaused = true

        searchDebounceTask?.cancel()
        searchDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.isFilteringPaused = false
            }
        }
    }

    var statusText: String {
        if selectedRootFolder == nil {
            "No folders"
        } else if errorMessage?.contains("Not a git repository") == true {
            "No git"
        } else if unstagedFiles.isEmpty {
            "Clean"
        } else {
            "\(unstagedFiles.count) unstaged"
        }
    }

    // MARK: - File Selection

    func addFileToSelection(_ relativePath: String) async {
        guard let fileManager else { return }

        let resolvedPath = getResolvedPath(for: relativePath)
        fileManager.selectPath(resolvedPath, kind: nil)

        selectedChangedAbsolutePaths.insert(resolvedPath)
        fileSelectionStates[relativePath] = true

        if gitDiffInclusionMode == .selectedFiles {
            invalidateDiffCache()
        }
    }

    func removeFileFromSelection(_ relativePath: String) async {
        guard let fileManager else { return }

        let resolvedPath = getResolvedPath(for: relativePath)
        fileManager.deselectPath(resolvedPath, kind: nil)

        selectedChangedAbsolutePaths.remove(resolvedPath)
        fileSelectionStates[relativePath] = false

        if gitDiffInclusionMode == .selectedFiles {
            invalidateDiffCache()
        }
    }

    func isFileSelected(_ relativePath: String) -> Bool {
        fileSelectionStates[relativePath] ?? false
    }

    var hasCurrentSelectedChangedFiles: Bool {
        // The manager also reconciles selections while the popover's row projection is paused.
        _ = selectedChangedAbsolutePaths
        return !selectedChangedPaths().absolute.isEmpty
    }

    var hasTrackedSelectedChangedFiles: Bool {
        !selectedChangedAbsolutePaths.isEmpty || hasCurrentSelectedChangedFiles
    }

    private func updateFileSelectionStates() {
        let baseRootPath = currentGitRootPath ?? selectedRootFolder?.fullPath
        scheduleResolvedStateRebuild(
            baseRootPath: baseRootPath,
            unstagedRelativePaths: unstagedFiles.map(\.path),
            selectedRootPath: selectedRootFolder?.fullPath,
            generation: latestStatusGeneration,
            rootPath: latestStatusRootPath
        )
    }

    func refreshSelectionStatesIfNeeded() {
        guard isGitActive, isPopoverVisible else { return }
        updateFileSelectionStates()
    }

    private func reconcileTrackedSelectedChangedPaths(
        changedAbsolutePaths: Set<String>,
        selectedAbsolutePaths: Set<String>
    ) {
        selectedChangedAbsolutePaths = changedAbsolutePaths.intersection(selectedAbsolutePaths)
    }

    private func reconcileTrackedSelectedChangedPaths(selectedFiles: [FileViewModel]) {
        let changedAbsolutePaths = Set(unstagedFiles.map { getResolvedPath(for: $0.path) })
        let selectedAbsolutePaths = Set(selectedFiles.map { Self.normalizeForComparison($0.fullPath) })
        reconcileTrackedSelectedChangedPaths(
            changedAbsolutePaths: changedAbsolutePaths,
            selectedAbsolutePaths: selectedAbsolutePaths
        )
    }

    private func syncTrackedSelectedChangedPathsFromCurrentSnapshot() {
        reconcileTrackedSelectedChangedPaths(selectedFiles: fileManager?.selectedFiles ?? [])
    }

    // MARK: - Public accessors for artifact publishing

    /// Returns the current git root path if available.
    var gitRootPath: String? {
        currentGitRootPath
    }

    /// Returns the absolute paths of selected changed files for git artifact generation.
    func selectedChangedAbsolutePathsForGitArtifacts() -> [String] {
        selectedChangedPaths().absolute
    }

    private func selectedChangedPaths() -> (relative: [String], absolute: [String]) {
        if let fileManager {
            let selectedAbs = Set(fileManager.selectedFiles.map { Self.normalizeForComparison($0.fullPath) })
            guard !selectedAbs.isEmpty else { return ([], []) }
            var relative: [String] = []
            var absolute: [String] = []
            relative.reserveCapacity(unstagedFiles.count)
            absolute.reserveCapacity(unstagedFiles.count)

            for file in unstagedFiles {
                let resolved = getResolvedPath(for: file.path)
                if selectedAbs.contains(resolved) {
                    relative.append(file.path)
                    absolute.append(resolved)
                }
            }

            guard !relative.isEmpty else { return ([], []) }
            return (Array(Set(relative)).sorted(), Array(Set(absolute)).sorted())
        }

        let relative = unstagedFiles
            .filter { isFileSelected($0.path) }
            .map(\.path)
        guard !relative.isEmpty else { return ([], []) }
        let absolute = relative.map { getResolvedPath(for: $0) }
        return (Array(Set(relative)).sorted(), Array(Set(absolute)).sorted())
    }

    // MARK: - Diff Operations (delegate to actor)

    func copySelectedDiff() async -> Bool {
        guard let diff = await getDiffUsing(inclusionMode: .selectedFiles) else {
            return false
        }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(diff, forType: .string)
        return true
    }

    func copyAllDiff() async -> Bool {
        guard let diff = await getDiffUsing(inclusionMode: .all) else {
            return false
        }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(diff, forType: .string)
        return true
    }

    func copyDiffToClipboard() async -> Bool {
        guard let diff = await getSelectedFilesDiff(forceFresh: true) else {
            return false
        }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(diff, forType: .string)
        return true
    }

    func getDiffUsing(inclusionMode mode: GitDiffInclusionMode, vs branch: String? = nil, forceRefreshStatus: Bool = false) async -> String? {
        guard mode != .none else { return nil }
        guard let rootPath = selectedRootFolder?.fullPath else { return nil }

        let effectiveBranch = branch ?? selectedDiffBranch
        let selectedAbs: [String]
        switch mode {
        case .none:
            return nil
        case .all:
            selectedAbs = []
        case .selectedFiles:
            let selection = selectedChangedPaths()
            guard !selection.absolute.isEmpty else { return nil }
            selectedAbs = selection.absolute
        }

        return await statusActor.generateDiff(
            rootPath: rootPath,
            inclusionMode: mode,
            selectedAbsolutePaths: selectedAbs,
            vsBranch: effectiveBranch,
            forceRefreshSnapshot: forceRefreshStatus
        )
    }

    func getDiffForAbsolutePaths(_ absolutePaths: [String], vs branch: String? = nil, forceRefreshStatus: Bool = false) async -> String? {
        guard !absolutePaths.isEmpty else { return nil }
        guard let rootPath = selectedRootFolder?.fullPath else { return nil }
        let effectiveBranch = branch ?? selectedDiffBranch
        let normalized = Array(Set(absolutePaths.map { ($0 as NSString).standardizingPath })).sorted()
        return await statusActor.generateDiff(
            rootPath: rootPath,
            inclusionMode: .selectedFiles,
            selectedAbsolutePaths: normalized,
            vsBranch: effectiveBranch,
            forceRefreshSnapshot: forceRefreshStatus
        )
    }

    /// Clears all git-related UI state without performing any git operations.
    private func resetGitState() {
        resetGitContextRefreshBackoff()
        rootUpdateTask?.cancel()
        unstagedFiles = []
        fileSelectionStates = [:]
        selectedChangedAbsolutePaths.removeAll()
        supersedeResolvedStateRebuild()
        latestStatusGeneration = 0
        latestStatusRootPath = nil
        currentGitRootPath = nil
        setGitWorktreeContextsByRootPath([:])
        lastVisibleRootPaths = []
        lastVisibleRootRawPaths = []
        gitContextRefreshTask?.cancel()
        gitContextRefreshTask = nil
        isRefreshingGitContexts = false
        availableBranches = []
        availableRemoteBranches = []
        availableTags = []
        totalAdditions = 0
        totalDeletions = 0
        commitDelta = nil
        currentBranch = nil
        selectedDiffBranch = "HEAD"
        errorMessage = nil
        invalidateDiffCache()
    }

    deinit {
        statusStreamTask?.cancel()
        searchDebounceTask?.cancel()
        rootUpdateTask?.cancel()
        gitContextRefreshTask?.cancel()
        resolvedStateTask?.cancel()
        pendingWindowCloseTasks.forEach { $0.cancel() }
        #if DEBUG
            testWindowCloseTask?.cancel()
        #endif
    }

    private func getResolvedPath(for relativePath: String) -> String {
        let basePath = currentGitRootPath ?? selectedRootFolder?.fullPath
        guard let basePath else { return relativePath }
        return Self.normalizedAbsolutePath(for: relativePath, baseRootPath: basePath)
    }

    private func reconcileSelectedDiffBranchIfInvalid() {
        guard selectedDiffBranch != "HEAD" else { return }
        guard !availableBranches.isEmpty || !availableRemoteBranches.isEmpty || !availableTags.isEmpty else { return }

        let branchNames = Set(availableBranches.map(\.name))
        let remoteBranchNames = Set(availableRemoteBranches.map(\.name))
        let tagNames = Set(availableTags.map(\.name))
        if !branchNames.contains(selectedDiffBranch),
           !remoteBranchNames.contains(selectedDiffBranch),
           !tagNames.contains(selectedDiffBranch)
        {
            selectedDiffBranch = "HEAD"
        }
    }

    // MARK: - Bulk Selection Operations

    func addAllUnstagedToFileManager() async {
        guard let fileManager else { return }

        let resolvedPaths = unstagedFiles.map { file in
            getResolvedPath(for: file.path)
        }

        await fileManager.selectFiles(withPaths: resolvedPaths, allowEmpty: false, clear: false)

        selectedChangedAbsolutePaths.formUnion(Set(resolvedPaths))
        updateFileSelectionStates()

        if gitDiffInclusionMode == .selectedFiles {
            invalidateDiffCache()
        }
    }

    func addFilteredUnstagedToFileManager() async {
        guard let fileManager else { return }
        isBulkSelectionRunning = true
        defer { isBulkSelectionRunning = false }

        let resolvedPaths = filteredUnstagedFiles.map { getResolvedPath(for: $0.path) }
        guard !resolvedPaths.isEmpty else { return }

        await fileManager.selectFiles(withPaths: resolvedPaths, allowEmpty: false, clear: false)

        selectedChangedAbsolutePaths.formUnion(Set(resolvedPaths))
        updateFileSelectionStates()
        if gitDiffInclusionMode == .selectedFiles {
            invalidateDiffCache()
        }
    }

    func replaceFileManagerSelectionWithAllUnstaged() async {
        guard let fileManager else { return }

        let resolvedPaths = unstagedFiles.map { file in
            getResolvedPath(for: file.path)
        }

        await fileManager.selectFiles(withPaths: resolvedPaths, allowEmpty: false, clear: true)

        selectedChangedAbsolutePaths = Set(resolvedPaths)
        updateFileSelectionStates()

        if gitDiffInclusionMode == .selectedFiles {
            invalidateDiffCache()
        }
    }

    func removeAllUnstagedFromFileManager() async {
        guard let fileManager else { return }
        isBulkSelectionRunning = true
        defer { isBulkSelectionRunning = false }

        let resolved = unstagedFiles.map { getResolvedPath(for: $0.path) }
        await fileManager.deselectFiles(withPaths: resolved)

        selectedChangedAbsolutePaths.subtract(Set(resolved))
        updateFileSelectionStates()
        if gitDiffInclusionMode == .selectedFiles {
            invalidateDiffCache()
        }
    }

    func removeFilteredUnstagedFromFileManager() async {
        guard let fileManager else { return }
        isBulkSelectionRunning = true
        defer { isBulkSelectionRunning = false }

        let resolved = filteredUnstagedFiles.map { getResolvedPath(for: $0.path) }
        guard !resolved.isEmpty else { return }

        await fileManager.deselectFiles(withPaths: resolved)

        selectedChangedAbsolutePaths.subtract(Set(resolved))
        updateFileSelectionStates()
        if gitDiffInclusionMode == .selectedFiles {
            invalidateDiffCache()
        }
    }

    func clearSelectedChangedFilesFromFileManager() async {
        syncTrackedSelectedChangedPathsFromCurrentSnapshot()
        let resolved = selectedChangedAbsolutePaths.sorted()

        selectedChangedAbsolutePaths.removeAll()
        fileSelectionStates = fileSelectionStates.mapValues { _ in false }
        guard let fileManager, !resolved.isEmpty else {
            if gitDiffInclusionMode == .selectedFiles {
                invalidateDiffCache()
            }
            return
        }

        isBulkSelectionRunning = true
        defer { isBulkSelectionRunning = false }

        await fileManager.deselectFiles(withPaths: resolved)
        updateFileSelectionStates()
        if gitDiffInclusionMode == .selectedFiles {
            invalidateDiffCache()
        }
    }

    // MARK: - Path Utilities

    private nonisolated static func normalizedAbsolutePath(for gitRelativePath: String, baseRootPath: String) -> String {
        let absPath = makeAbsolutePath(for: gitRelativePath, baseRootPath: baseRootPath)
        return normalizeForComparison(absPath)
    }

    private nonisolated static func makeAbsolutePath(for gitRelativePath: String, baseRootPath: String) -> String {
        if gitRelativePath.hasPrefix("/") {
            return gitRelativePath
        }

        var rel = gitRelativePath.replacingOccurrences(of: "\\", with: "/")
        if rel.hasPrefix("./") {
            rel.removeFirst(2)
        }

        // Git paths are always relative to gitRoot - just append directly
        return (baseRootPath as NSString).appendingPathComponent(rel)
    }

    private nonisolated static func normalizeForComparison(_ path: String) -> String {
        let standardized = (path as NSString).standardizingPath
        guard containsNonASCII(standardized) else { return standardized }
        return standardized.precomposedStringWithCanonicalMapping
    }

    private nonisolated static func containsNonASCII(_ value: String) -> Bool {
        for byte in value.utf8 where byte >= 0x80 {
            return true
        }
        return false
    }

    // MARK: - Diff Caching

    private func invalidateDiffCache() {
        cachedDiff = nil
        cachedDiffMode = nil
        cachedDiffBranch = nil
        cachedSelectedFiles = []
    }

    func getSelectedFilesDiff(vs branch: String? = nil, forceFresh: Bool = false) async -> String? {
        guard isGitActive else { return nil }
        guard let rootPath = selectedRootFolder?.fullPath else { return nil }

        let effectiveBranch = branch ?? selectedDiffBranch
        if forceFresh {
            invalidateDiffCache()
        }

        // Check cache (unless forceFresh)
        if !forceFresh,
           let cached = cachedDiff,
           cachedDiffMode == gitDiffInclusionMode,
           cachedDiffBranch == effectiveBranch
        {
            if gitDiffInclusionMode == .selectedFiles {
                let currentSelectedFiles = Set(selectedChangedPaths().relative)
                if currentSelectedFiles == cachedSelectedFiles {
                    return cached
                }
            } else {
                return cached
            }
        }

        // Generate new diff via actor
        let selectedAbs: [String]
        let paths: [String]

        switch gitDiffInclusionMode {
        case .none:
            return nil
        case .selectedFiles:
            let selection = selectedChangedPaths()
            paths = selection.relative
            guard !paths.isEmpty else { return nil }
            selectedAbs = selection.absolute
        case .all:
            paths = unstagedFiles.map(\.path)
            guard !paths.isEmpty else { return nil }
            selectedAbs = []
        }

        let diff = await statusActor.generateDiff(
            rootPath: rootPath,
            inclusionMode: gitDiffInclusionMode,
            selectedAbsolutePaths: selectedAbs,
            vsBranch: effectiveBranch,
            forceRefreshSnapshot: forceFresh
        )

        // Cache result
        if let diff {
            cachedDiff = diff
            cachedDiffMode = gitDiffInclusionMode
            cachedDiffBranch = effectiveBranch
            if gitDiffInclusionMode == .selectedFiles {
                cachedSelectedFiles = Set(paths)
            } else {
                cachedSelectedFiles = []
            }
        }

        return diff
    }
}
