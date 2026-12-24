import Combine
import Foundation
import Observation
import RepoPromptCodeMapCore
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import SwiftUI

@MainActor
@Observable
final class TokenCountingViewModel {
    // MARK: - Token Counting Properties

    private(set) var tokenCount: String = "0.00k"
    private(set) var tokenCountFilesOnly: String = "0.00k"
    private(set) var charCount: Int = 0
    private(set) var totalTokenCount: Int = 0
    private(set) var totalTokenCountFilesOnly: Int = 0
    private(set) var gitDiffTokenCount: Int = 0
    private(set) var gitDiffTokenCountString: String = "0.00k"
    private(set) var folderTokenInfo: [String: TokenInfo] = [:]
    private(set) var fileTokenInfo: [UUID: TokenInfo] = [:]
    private(set) var codeMapFileCount: Int = 0
    private(set) var codeMapTokenCount: Int = 0
    private(set) var fileTreeContent: String = ""
    private(set) var codeMapContent: String = ""
    private(set) var codemapPresentation: WorkspaceCodemapUIPresentationSnapshot = .empty
    private(set) var scannedLanguages: Set<LanguageType> = []
    private(set) var copyContextTotalTokens: Int = 0
    private(set) var copyContextTokenCountString: String = "0.00k"

    /// Combined property preserving legacy behaviour
    var combinedTreeAndCodeMapContent: String {
        [fileTreeContent, codeMapContent]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    /// Total display tokens for files in the current mode.
    /// In .selected mode, this combines non-API file tokens + codemap tokens.
    /// Use this for consistent file token display across UI surfaces.
    var totalFileTokensDisplay: Int {
        totalTokenCountFilesOnly + codeMapTokenCount
    }

    /// Formatted string for total file tokens display.
    var fileTokensDisplayString: String {
        String(format: "%.2fk", Double(totalFileTokensDisplay) / 1000.0)
    }

    let tokenCalculationCompletedPublisher = PassthroughSubject<Void, Never>()

    // MARK: - Dirty Flags

    struct DirtyKind: OptionSet {
        let rawValue: Int
        static let selection = DirtyKind(rawValue: 1 << 0) // selected files changed
        static let fileTree = DirtyKind(rawValue: 1 << 1) // tree needs rebuild
        static let codeMap = DirtyKind(rawValue: 1 << 2) // code-map cache changed
        static let settings = DirtyKind(rawValue: 1 << 3) // settings affecting baseline
        static let gitDiff = DirtyKind(rawValue: 1 << 4) // just diff tokens changed
        static let promptText = DirtyKind(rawValue: 1 << 5) // user instructions text changed
        static let instructions = DirtyKind(rawValue: 1 << 6) // stored/meta instructions changed
    }

    private let heavyDirtyKinds: DirtyKind = [.selection, .fileTree, .codeMap, .settings]
    @ObservationIgnored private var pendingDirty: DirtyKind = [] {
        didSet {
            let nextHasPendingDirty = !pendingDirty.isEmpty
            if hasPendingDirty != nextHasPendingDirty {
                hasPendingDirty = nextHasPendingDirty
            }
        }
    }

    private var hasPendingDirty: Bool = false

    /// Cached components to support light, incremental recomputation.
    private var didComputeBaseline: Bool = false
    @ObservationIgnored private var lastBaseWithoutUserText: Int = 0 // Everything except user prompt/instructions
    @ObservationIgnored private var lastPromptTokens: Int = 0 // Tokens for prompt text only
    @ObservationIgnored private var lastDuplicatePromptTokens: Int = 0 // Duplicate prompt tokens (if setting is on)
    @ObservationIgnored private var lastInstructionsTokens: Int = 0 // Tokens for meta/stored instructions
    @ObservationIgnored private var lastGitDiffTokens: Int = 0
    private var lastFileTreeTokens: Int = 0

    // MARK: - Private Properties

    private static let tokenUpdateDebounceNanoseconds: UInt64 = 500_000_000

    private let tokenCalculationService = TokenCalculationService()
    private let promptContextAccountingService = PromptContextAccountingService()
    @ObservationIgnored private var tokenUpdateDebounceTask: Task<Void, Never>? {
        didSet { syncHasScheduledRecountTask() }
    }

    @ObservationIgnored private var updateTokenCountTask: Task<Void, Never>? {
        didSet { syncHasScheduledRecountTask() }
    }

    private var hasScheduledRecountTask: Bool = false
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private var isTokenCountSchedulerActive = false
    private var isImmediateRecountInProgress = false
    @ObservationIgnored private var tokenCountSchedulerGeneration: UInt64 = 0
    @ObservationIgnored private var selectionObservationRevision: UInt64 = 0
    @ObservationIgnored private var lastObservedSelectionObservationRevision: UInt64 = 0
    @ObservationIgnored private var lastPredominantLanguage: String = "Swift"
    @ObservationIgnored private var automaticRecountSuspendDepth: Int = 0
    private var lastPublishedSelection: StoredSelection?
    @ObservationIgnored private var lastPublishedCodeMapUsage: CodeMapUsage?
    @ObservationIgnored private var lastPublishedFilePathDisplay: FilePathDisplay?
    @ObservationIgnored private var lastPublishedEntryMetricsSnapshot: PromptContextEntryMetricsSnapshot = .empty

    // MARK: - Dependencies

    @ObservationIgnored private weak var fileManager: WorkspaceFilesViewModel?
    @ObservationIgnored private weak var gitViewModel: GitViewModel?
    @ObservationIgnored private var getPromptText: (() -> String)?
    @ObservationIgnored private var getSelectedInstructionsText: (() -> String)?
    @ObservationIgnored private var getSettings: (() -> TokenCalculationSettings)?
    @ObservationIgnored private var getCopyContext: (() -> CopyContextSnapshot)?
    @ObservationIgnored private var getStoredSelection: (@MainActor () -> StoredSelection?)?

    private func syncHasScheduledRecountTask() {
        let next = tokenUpdateDebounceTask != nil || updateTokenCountTask != nil
        if hasScheduledRecountTask != next {
            hasScheduledRecountTask = next
        }
    }

    // MARK: - Settings Structure

    struct TokenCalculationSettings {
        let fileTreeOption: FileTreeOption
        let codeMapUsage: CodeMapUsage
        let filePathDisplayOption: FilePathDisplay
        let includeFilesInClipboard: Bool
        let duplicateUserInstructionsAtTop: Bool
        let onlyIncludeRootsWithSelectedFiles: Bool
        let codeMapsGloballyDisabled: Bool
    }

    struct CopyContextSnapshot {
        let includeFiles: Bool
        let includeUserPrompt: Bool
        let includeMetaPrompts: Bool
        let includeFileTree: Bool
        let fileTreeMode: FileTreeOption
        let codeMapUsage: CodeMapUsage
        let gitInclusion: GitInclusion
        let duplicateUserInstructionsAtTop: Bool

        static var `default`: CopyContextSnapshot {
            CopyContextSnapshot(
                includeFiles: true,
                includeUserPrompt: true,
                includeMetaPrompts: true,
                includeFileTree: true,
                fileTreeMode: .auto,
                codeMapUsage: .none,
                gitInclusion: .none,
                duplicateUserInstructionsAtTop: false
            )
        }
    }

    // MARK: - Initialization

    init() {
        // Initialize with empty state
    }

    func configure(
        fileManager: WorkspaceFilesViewModel,
        gitViewModel: GitViewModel,
        getPromptText: @escaping () -> String,
        getSelectedInstructionsText: @escaping () -> String,
        getSettings: @escaping () -> TokenCalculationSettings,
        getCopyContext: @escaping () -> CopyContextSnapshot,
        getStoredSelection: @escaping @MainActor () -> StoredSelection?
    ) {
        self.fileManager = fileManager
        self.gitViewModel = gitViewModel
        self.getPromptText = getPromptText
        self.getSelectedInstructionsText = getSelectedInstructionsText
        self.getSettings = getSettings
        self.getCopyContext = getCopyContext
        self.getStoredSelection = getStoredSelection

        setupObservers()
        startTokenCountUpdateTimer()
    }

    // MARK: - Setup and Observer Configuration

    private func setupObservers() {
        guard let fileManager else { return }

        fileManager.events.selectedFilesChanges
            .dropFirst()
            .sink { [weak self] _ in
                self?.recordSelectionProjectionChanged()
            }
            .store(in: &cancellables)

        fileManager.events.selectionSlicesByFileIDChanges
            .dropFirst()
            .sink { [weak self] _ in
                self?.recordSelectionProjectionChanged()
            }
            .store(in: &cancellables)

        fileManager.events.autoCodemapFilesChanges
            .dropFirst()
            .sink { [weak self] _ in
                self?.markDirty(.codeMap)
            }
            .store(in: &cancellables)

        fileManager.events.manualCodemapFilesChanges
            .dropFirst()
            .sink { [weak self] _ in
                self?.markDirty(.codeMap)
            }
            .store(in: &cancellables)

        // NEW: Clear caches when roots are added/removed/rebuilt so UI doesn't show stale data
        fileManager.fileSystemChangedPublisher
            .sink { [weak self] in
                self?.handleFileSystemTopologyChanged()
            }
            .store(in: &cancellables)

        // NEW: Explicitly handle the "all folders unloaded" signal
        fileManager.allFoldersUnloadedPublisher
            .sink { [weak self] in
                self?.handleFileSystemTopologyChanged()
            }
            .store(in: &cancellables)

        // Observe git diff input changes to recalculate only diff tokens
        gitViewModel?.diffInputsDidChange
            .sink { [weak self] in
                self?.markDirty(.gitDiff)
            }
            .store(in: &cancellables)
    }

    // MARK: - Dirty Update Scheduling

    func startTokenCountUpdateTimer() {
        // A forced recount can already own this generation during workspace restoration.
        if !isTokenCountSchedulerActive, !isImmediateRecountInProgress {
            tokenCountSchedulerGeneration &+= 1
        }
        isTokenCountSchedulerActive = true
        scheduleTokenCountUpdateIfNeeded()
    }

    func stopTokenCountUpdateTimer() async {
        isTokenCountSchedulerActive = false
        tokenCountSchedulerGeneration &+= 1
        isImmediateRecountInProgress = false
        tokenUpdateDebounceTask?.cancel()
        tokenUpdateDebounceTask = nil
        updateTokenCountTask?.cancel()
        updateTokenCountTask = nil
        await tokenCalculationService.shutdown()
    }

    private func scheduleTokenCountUpdateIfNeeded() {
        guard isTokenCountSchedulerActive,
              !isImmediateRecountInProgress,
              automaticRecountSuspendDepth == 0,
              !pendingDirty.isEmpty,
              updateTokenCountTask == nil
        else {
            return
        }

        let generation = tokenCountSchedulerGeneration
        tokenUpdateDebounceTask?.cancel()
        tokenUpdateDebounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.tokenUpdateDebounceNanoseconds)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  tokenCountSchedulerGeneration == generation
            else {
                return
            }
            tokenUpdateDebounceTask = nil
            startPendingTokenCountUpdate(generation: generation)
        }
    }

    private func startPendingTokenCountUpdate(generation: UInt64) {
        guard isTokenCountSchedulerActive,
              tokenCountSchedulerGeneration == generation,
              !isImmediateRecountInProgress,
              automaticRecountSuspendDepth == 0,
              !pendingDirty.isEmpty,
              updateTokenCountTask == nil
        else {
            return
        }

        // Snapshot and clear to coalesce changes; anything that happens during compute is queued for the next debounce.
        let kindsToProcess = pendingDirty
        pendingDirty = []

        let needsHeavy = !kindsToProcess.intersection(heavyDirtyKinds).isEmpty
        updateTokenCountTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let published = if needsHeavy {
                await performTokenCountOffMainThread(generation: generation)
            } else {
                await recalculateLight(kinds: kindsToProcess, generation: generation)
            }
            guard tokenCountSchedulerGeneration == generation else { return }
            updateTokenCountTask = nil
            finishRecount(published: published)
        }
    }

    private func finishRecount(published: Bool) {
        // The drawer reads the snapshot synchronously. Only newer work may still mark it pending.
        scheduleTokenCountUpdateIfNeeded()
        if published {
            tokenCalculationCompletedPublisher.send()
        }
    }

    // MARK: - Dirty Markers (Public)

    /// Backwards-compatible "everything changed" flag (used by existing callers).
    func markDirty() {
        markDirty(.selection.union(.fileTree).union(.codeMap).union(.settings))
    }

    func markDirty(_ kind: DirtyKind) {
        pendingDirty.formUnion(kind)

        let currentSelectionRevision = selectionObservationRevision
        if kind.contains(.selection),
           resolveCopyContextSnapshot().includeFiles,
           currentSelectionRevision != lastObservedSelectionObservationRevision
        {
            updateTokenCountTask?.cancel()
        }
        lastObservedSelectionObservationRevision = currentSelectionRevision

        scheduleTokenCountUpdateIfNeeded()
    }

    private func recordSelectionProjectionChanged() {
        selectionObservationRevision &+= 1
        markDirty(.selection)
    }

    func markPromptDirty() {
        markDirty(.promptText)
    }

    func markInstructionsDirty() {
        markDirty(.instructions)
    }

    func markGitDiffDirty() {
        markDirty(.gitDiff)
    }

    func suspendAutomaticRecounts() {
        automaticRecountSuspendDepth += 1
    }

    func resumeAutomaticRecounts() {
        automaticRecountSuspendDepth = max(0, automaticRecountSuspendDepth - 1)
        if automaticRecountSuspendDepth == 0 {
            scheduleTokenCountUpdateIfNeeded()
        }
    }

    struct PublishedTokenSnapshot {
        let breakdown: TokenBreakdown
        let filesContentTokens: Int
        let codeMapTokens: Int
        let entryMetricsSnapshot: PromptContextEntryMetricsSnapshot
        let codeMapUsage: CodeMapUsage?
        let filePathDisplay: FilePathDisplay?
        let isComplete: Bool
        let isStale: Bool
        let refreshPending: Bool
    }

    func latestPublishedTokenSnapshot(
        for expectedSelection: StoredSelection?,
        scheduleRefreshIfNeeded: Bool = true
    ) -> PublishedTokenSnapshot {
        let selectionMatches = expectedSelection == nil || expectedSelection == lastPublishedSelection
        let calculationPending = hasScheduledRecountTask || isImmediateRecountInProgress
        let isComplete = didComputeBaseline
        let isStale = hasPendingDirty || calculationPending || !selectionMatches
        if scheduleRefreshIfNeeded {
            if !isComplete {
                markDirty()
            } else if !selectionMatches {
                markDirty(.selection)
            }
        }
        return PublishedTokenSnapshot(
            breakdown: latestTokenBreakdown(),
            filesContentTokens: totalTokenCountFilesOnly,
            codeMapTokens: codeMapTokenCount,
            entryMetricsSnapshot: lastPublishedEntryMetricsSnapshot,
            codeMapUsage: lastPublishedCodeMapUsage,
            filePathDisplay: lastPublishedFilePathDisplay,
            isComplete: isComplete,
            isStale: isStale,
            refreshPending: !isComplete || isStale || hasScheduledRecountTask
        )
    }

    func latestPublishedTokenInfo(forFullPath fullPath: String) -> TokenInfo? {
        guard let fileID = fileManager?.findFileByFullPath(fullPath)?.id else { return nil }
        return fileTokenInfo[fileID]
    }

    #if DEBUG
        func debugTokenRecountStateFields() -> [String: String] {
            [
                "pendingDirtyRaw": "\(pendingDirty.rawValue)",
                "schedulerActive": "\(isTokenCountSchedulerActive)",
                "suspendDepth": "\(automaticRecountSuspendDepth)",
                "debouncePending": "\(tokenUpdateDebounceTask != nil)",
                "updatePending": "\(updateTokenCountTask != nil)",
                "immediateInProgress": "\(isImmediateRecountInProgress)",
                "didComputeBaseline": "\(didComputeBaseline)",
                "totalTokens": "\(totalTokenCount)",
                "fileTokens": "\(totalTokenCountFilesOnly)",
                "codeMapTokens": "\(codeMapTokenCount)",
                "fileTreeTokens": "\(lastFileTreeTokens)",
                "codemapAuthority": "operationPresentation"
            ]
        }

        private func debugSelectionFields(_ selection: StoredSelection) -> [String: String] {
            PromptTokenRecountDiagnostics.selectionFields(selection)
        }
    #endif

    @MainActor
    func forceImmediateRecount(windowOrdinal: Int? = nil) async {
        guard !Task.isCancelled else { return }
        #if DEBUG
            let forceStartMS = PromptTokenRecountDiagnostics.start()
            let replacedDebounceTask = tokenUpdateDebounceTask != nil
            let cancelledUpdateTask = updateTokenCountTask != nil
            var beginFields = debugTokenRecountStateFields()
            beginFields["replacedDebounceTask"] = "\(replacedDebounceTask)"
            beginFields["cancelledUpdateTask"] = "\(cancelledUpdateTask)"
            PromptTokenRecountDiagnostics.event("tokenRecount.force.begin", fields: beginFields)
        #endif
        tokenCountSchedulerGeneration &+= 1
        if tokenUpdateDebounceTask != nil || updateTokenCountTask != nil {
            #if DEBUG
                PromptTokenRecountDiagnostics.event(
                    "tokenRecount.force.cancelPending",
                    fields: [
                        "debouncePending": "\(tokenUpdateDebounceTask != nil)",
                        "updatePending": "\(updateTokenCountTask != nil)",
                        "generation": "\(tokenCountSchedulerGeneration)"
                    ]
                )
            #endif
        }
        tokenUpdateDebounceTask?.cancel()
        tokenUpdateDebounceTask = nil
        updateTokenCountTask?.cancel()
        updateTokenCountTask = nil
        pendingDirty = []
        isImmediateRecountInProgress = true
        let generation = tokenCountSchedulerGeneration
        let immediateRecountSpan = StartupPhaseLog.begin(.immediateRecount, window: windowOrdinal)
        let published = await performTokenCountOffMainThread(generation: generation)
        immediateRecountSpan.end()
        guard tokenCountSchedulerGeneration == generation else { return }
        if !published, Task.isCancelled {
            // This forced count already consumed pending work. Leave it for the active scheduler.
            markDirty()
        }
        isImmediateRecountInProgress = false
        finishRecount(published: published)
        #if DEBUG
            var endFields = debugTokenRecountStateFields()
            endFields["outcome"] = Task.isCancelled ? "cancelled" : "completed"
            endFields["duration"] = forceStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"
            PromptTokenRecountDiagnostics.event(Task.isCancelled ? "tokenRecount.force.cancelled" : "tokenRecount.force.end", fields: endFields)
        #endif
    }

    private func resolveCopyContextSnapshot() -> CopyContextSnapshot {
        getCopyContext?() ?? .default
    }

    func currentExpectedSelectionForPublishedSnapshot() -> StoredSelection {
        expectedSelectionForPublishedSnapshot(resolveCopyContextSnapshot())
    }

    private func expectedSelectionForPublishedSnapshot(_ copySnapshot: CopyContextSnapshot) -> StoredSelection {
        currentStoredSelection(includeFiles: copySnapshot.includeFiles)
    }

    private func currentStoredSelection(includeFiles: Bool) -> StoredSelection {
        guard includeFiles else { return StoredSelection() }
        if let selection = getStoredSelection?() {
            return selection
        }
        // Fallback for legacy/test uses where TokenCountingViewModel is configured
        // without a compose-tab owner. Normal compose-tab flows inject a provider
        // that publishes the active tab snapshot and reads ComposeTabState.selection.
        return fileManager?.snapshotSelection() ?? StoredSelection()
    }

    private func predominantLanguage(
        from entries: [ResolvedPromptFileEntry],
        includeFiles: Bool,
        codeMapUsage: CodeMapUsage
    ) -> String {
        guard includeFiles else { return "Swift" }
        let languageFiles: [WorkspaceFileRecord] = if codeMapUsage == .selected {
            // `.selected` renders explicitly selected files as codemap entries, so they
            // should still participate in language inference like live selectedFiles did.
            deduplicatedFilesPreservingOrder(entries.map(\.file))
        } else {
            // For `.auto` and `.complete`, codemap entries can include unselected files;
            // prefer full/sliced selected files to avoid workspace-wide language bias.
            deduplicatedFilesPreservingOrder(entries.filter { !$0.isCodemap }.map(\.file))
        }
        guard !languageFiles.isEmpty else { return "Swift" }
        return SystemPromptService.predominantLanguage(from: languageFiles)
    }

    private func deduplicatedFilesPreservingOrder(_ files: [WorkspaceFileRecord]) -> [WorkspaceFileRecord] {
        var seen = Set<UUID>()
        var result: [WorkspaceFileRecord] = []
        for file in files where seen.insert(file.id).inserted {
            result.append(file)
        }
        return result
    }

    // MARK: - Token Calculation

    /// Heavy path (rebuild baseline and everything else).
    private func performTokenCountOffMainThread(generation: UInt64) async -> Bool {
        #if DEBUG
            let calculateStartMS = PromptTokenRecountDiagnostics.start()
            PromptTokenRecountDiagnostics.event("tokenRecount.calculate.begin", fields: debugTokenRecountStateFields())
        #endif
        guard let fileManager,
              let promptSource = getPromptText?(),
              let instructionsSource = getSelectedInstructionsText?(),
              let settings = getSettings?()
        else {
            #if DEBUG
                PromptTokenRecountDiagnostics.event(
                    "tokenRecount.calculate.error",
                    fields: [
                        "reason": "missingDependencies",
                        "duration": calculateStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return false
        }

        let copySnapshot = resolveCopyContextSnapshot()
        let includeFiles = copySnapshot.includeFiles
        #if DEBUG
            let selectionSnapshotStartMS = PromptTokenRecountDiagnostics.start()
        #endif
        let selectionAtStart = expectedSelectionForPublishedSnapshot(copySnapshot)
        #if DEBUG
            var selectionFields = debugSelectionFields(selectionAtStart)
            selectionFields["includeFiles"] = "\(includeFiles)"
            selectionFields["duration"] = selectionSnapshotStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"
            PromptTokenRecountDiagnostics.event("tokenRecount.calculate.selectionSnapshot", fields: selectionFields)
        #endif
        let includeUserPrompt = copySnapshot.includeUserPrompt
        let includeMetaPrompts = copySnapshot.includeMetaPrompts
        let includeFileTree = copySnapshot.includeFileTree

        let promptText = includeUserPrompt ? promptSource : ""
        // For MCP system prompts, always include them even if includeMetaPrompts is false
        // (e.g., MCP Discover has includeMetaPrompts=false but still needs system prompt counted)
        let selectedInstructionsText = includeMetaPrompts ? instructionsSource : ""
        let duplicatePromptAtTop = includeUserPrompt ? copySnapshot.duplicateUserInstructionsAtTop : false

        let store = fileManager.workspaceFileContextStore
        #if DEBUG
            let fileExtensionsStartMS = PromptTokenRecountDiagnostics.start()
            PromptTokenRecountDiagnostics.event("tokenRecount.calculate.fileExtensions.begin")
        #endif
        let detectedExts = await store.allLoadedFileExtensions()
        #if DEBUG
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.calculate.fileExtensions.end",
                fields: [
                    "extensions": "\(detectedExts.count)",
                    "duration": fileExtensionsStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        guard !Task.isCancelled, tokenCountSchedulerGeneration == generation else {
            #if DEBUG
                PromptTokenRecountDiagnostics.event("tokenRecount.calculate.cancelled", fields: ["phase": "fileExtensions", "duration": calculateStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"])
            #endif
            return false
        }
        // Preserve all-loaded language scope without enumerating file records.
        let detectedLangs = detectedExts.compactMap { SyntaxManager.shared.extensionToLanguage[$0] }

        let effectiveCodeMapUsage = copySnapshot.codeMapUsage
        let accountingCodeMapUsage: CodeMapUsage = includeFiles ? effectiveCodeMapUsage : .none
        let accountingSelection = includeFiles ? selectionAtStart : StoredSelection()

        let effectiveFileTreeOption: FileTreeOption = includeFileTree ? copySnapshot.fileTreeMode : .none
        #if DEBUG
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.calculate.context",
                fields: [
                    "includeFiles": "\(includeFiles)",
                    "includeFileTree": "\(includeFileTree)",
                    "fileTreeMode": "\(effectiveFileTreeOption)",
                    "codeMapUsage": "\(accountingCodeMapUsage)",
                    "gitInclusion": "\(copySnapshot.gitInclusion)"
                ]
            )
        #endif
        let fileTreePresentationRequest: WorkspaceFileTreePresentationRequest? = if includeFileTree, effectiveFileTreeOption != .none {
            WorkspaceFileTreePresentationRequest(
                mode: WorkspaceFileTreePresentationMode(fileTreeOption: effectiveFileTreeOption),
                filePathDisplay: settings.filePathDisplayOption,
                onlyIncludeRootsWithSelectedFiles: settings.onlyIncludeRootsWithSelectedFiles,
                includeLegend: true,
                showCodeMapMarkers: !settings.codeMapsGloballyDisabled,
                rootScope: .allLoaded
            )
        } else {
            nil
        }
        guard !Task.isCancelled, tokenCountSchedulerGeneration == generation else {
            #if DEBUG
                PromptTokenRecountDiagnostics.event("tokenRecount.calculate.cancelled", fields: ["phase": "fileTree", "duration": calculateStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"])
            #endif
            return false
        }
        let accountingRequest = PromptContextAccountingRequest(
            selection: accountingSelection,
            promptText: promptText,
            selectedInstructionsText: selectedInstructionsText,
            duplicateUserInstructionsAtTop: duplicatePromptAtTop,
            fileTree: .none,
            codeMapUsage: accountingCodeMapUsage,
            filePathDisplay: settings.filePathDisplayOption,
            rootScope: .allLoaded,
            pathLocateProfile: .uiAssisted
        )
        #if DEBUG
            let accountingStartMS = PromptTokenRecountDiagnostics.start()
            PromptTokenRecountDiagnostics.event("tokenRecount.calculate.accounting.begin")
        #endif
        let accountingResult: PromptContextAccountingResult
        do {
            accountingResult = try await promptContextAccountingService.withPromptStats(
                request: accountingRequest,
                store: store,
                lookupContext: WorkspaceLookupContext(rootScope: .allLoaded, bindingProjection: nil),
                fileTreePresentationRequest: fileTreePresentationRequest
            ) { $0 }
        } catch {
            #if DEBUG
                PromptTokenRecountDiagnostics.event(
                    "tokenRecount.calculate.cancelled",
                    fields: [
                        "phase": error is CancellationError ? "coordination_cancelled" : "coordination_unavailable",
                        "duration": calculateStartMS.map {
                            PromptTokenRecountDiagnostics.formatElapsedMS(since: $0)
                        } ?? "notMeasured"
                    ]
                )
            #endif
            return false
        }
        #if DEBUG
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.calculate.accounting.end",
                fields: [
                    "resolvedEntries": "\(accountingResult.resolvedEntries.count)",
                    "promptEntries": "\(accountingResult.promptFileEntrySnapshots.count)",
                    "missingPaths": "\(accountingResult.missingPaths.count)",
                    "invalidPaths": "\(accountingResult.invalidPaths.count)",
                    "codemapsUsed": "\(accountingResult.codemapFileIDsUsed.count)",
                    "duration": accountingStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        guard !Task.isCancelled, tokenCountSchedulerGeneration == generation else {
            #if DEBUG
                PromptTokenRecountDiagnostics.event("tokenRecount.calculate.cancelled", fields: ["phase": "accounting", "duration": calculateStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"])
            #endif
            return false
        }

        let predominantLanguage = predominantLanguage(
            from: accountingResult.resolvedEntries,
            includeFiles: includeFiles,
            codeMapUsage: accountingCodeMapUsage
        )
        let result = accountingResult.tokenResult

        // Git diff tokens: only count generated diffs from GitViewModel when no artifact files are selected.
        // Artifact files (_git_data/*.diff/*.patch) are already counted as normal files in calculatePromptStats,
        // so we don't double-count them here. gitDiffTokenCount represents ONLY generated diffs.
        let resolvedFileEntries = includeFiles ? accountingResult.resolvedEntries : []
        let (diffEntries, _) = PromptPackagingService.partitionPromptEntriesForGitDiff(resolvedFileEntries)
        let hasSelectedArtifacts = !diffEntries.isEmpty

        var gitDiffTokens = 0
        #if DEBUG
            let gitDiffStartMS = PromptTokenRecountDiagnostics.start()
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.calculate.gitDiff.begin",
                fields: [
                    "hasSelectedArtifacts": "\(hasSelectedArtifacts)",
                    "gitInclusion": "\(copySnapshot.gitInclusion)"
                ]
            )
        #endif
        if !hasSelectedArtifacts, let gitViewModel {
            // No artifact files selected - use GitViewModel to generate diff if git inclusion is enabled
            switch copySnapshot.gitInclusion {
            case .none:
                break
            case .selected:
                if let diff = await gitViewModel.getDiffUsing(inclusionMode: .selectedFiles) {
                    gitDiffTokens = TokenCalculationService.estimateTokens(for: diff)
                }
            case .complete:
                if let diff = await gitViewModel.getDiffUsing(inclusionMode: .all) {
                    gitDiffTokens = TokenCalculationService.estimateTokens(for: diff)
                }
            }
        }
        #if DEBUG
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.calculate.gitDiff.end",
                fields: [
                    "gitDiffTokens": "\(gitDiffTokens)",
                    "duration": gitDiffStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        // When artifact files ARE selected, gitDiffTokens stays 0 - those files are counted as normal files in calculatePromptStats
        guard !Task.isCancelled, tokenCountSchedulerGeneration == generation else {
            #if DEBUG
                PromptTokenRecountDiagnostics.event("tokenRecount.calculate.cancelled", fields: ["phase": "gitDiff", "duration": calculateStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"])
            #endif
            return false
        }
        #if DEBUG
            let consistencyStartMS = PromptTokenRecountDiagnostics.start()
        #endif
        if includeFiles, currentStoredSelection(includeFiles: true) != selectionAtStart {
            #if DEBUG
                PromptTokenRecountDiagnostics.event(
                    "tokenRecount.calculate.selectionChanged",
                    fields: ["duration": consistencyStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"]
                )
            #endif
            markDirty(.selection)
            return false
        }
        #if DEBUG
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.calculate.selectionConsistent",
                fields: ["duration": consistencyStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"]
            )
        #endif

        let copyTotal = result.totalTokenCount + gitDiffTokens
        let copyTokenString = String(format: "%.2fk", Double(copyTotal) / 1000.0)

        #if DEBUG
            let publishStartMS = PromptTokenRecountDiagnostics.start()
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.publish.begin",
                fields: [
                    "resolvedEntries": "\(accountingResult.resolvedEntries.count)",
                    "fileTokenInfos": "\(result.fileTokenInfo.count)",
                    "folderTokenInfos": "\(result.folderTokenInfo.count)",
                    "totalTokens": "\(copyTotal)",
                    "fileTokens": "\(result.totalTokenCountFilesOnly)",
                    "codeMapTokens": "\(result.codeMapTokenCount)",
                    "fileTreeTokens": "\(result.fileTreeTokenCountRaw)"
                ]
            )
        #endif
        scannedLanguages = Set(detectedLangs)
        fileTokenInfo = remapStoreFileTokenInfo(
            result.fileTokenInfo,
            resolvedEntries: accountingResult.resolvedEntries,
            fileManager: fileManager
        )
        folderTokenInfo = result.folderTokenInfo
        fileTreeContent = result.fileTreeContent
        codeMapContent = result.codeMapContent
        codemapPresentation = WorkspaceCodemapUIPresentationSnapshot(accountingResult.codemapPresentation)
        lastFileTreeTokens = result.fileTreeTokenCountRaw
        charCount = result.charCount
        totalTokenCount = copyTotal
        tokenCount = copyTokenString
        tokenCountFilesOnly = result.tokenCountFilesOnlyString
        totalTokenCountFilesOnly = result.totalTokenCountFilesOnly
        codeMapFileCount = result.codeMapFileCount
        codeMapTokenCount = result.codeMapTokenCount
        lastPredominantLanguage = predominantLanguage

        gitDiffTokenCount = gitDiffTokens
        gitDiffTokenCountString = String(format: "%.2fk", Double(gitDiffTokens) / 1000.0)

        let promptTokensLocal = TokenCalculationService.estimateTokens(for: promptText)
        let instructionsTokensLocal = TokenCalculationService.estimateTokens(for: selectedInstructionsText)
        let duplicatePromptTokensLocal = duplicatePromptAtTop ? promptTokensLocal : 0

        lastBaseWithoutUserText = max(
            0,
            result.totalTokenCount - promptTokensLocal - duplicatePromptTokensLocal - instructionsTokensLocal
        )
        lastPromptTokens = promptTokensLocal
        lastDuplicatePromptTokens = duplicatePromptTokensLocal
        lastInstructionsTokens = instructionsTokensLocal
        lastGitDiffTokens = gitDiffTokens
        lastPublishedSelection = selectionAtStart
        lastPublishedCodeMapUsage = accountingCodeMapUsage
        lastPublishedFilePathDisplay = settings.filePathDisplayOption
        lastPublishedEntryMetricsSnapshot = accountingResult.entryMetricsSnapshot
        copyContextTotalTokens = copyTotal
        copyContextTokenCountString = copyTokenString
        didComputeBaseline = true
        #if DEBUG
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.publish.apply.end",
                fields: [
                    "mappedFileTokenInfos": "\(fileTokenInfo.count)",
                    "duration": publishStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        #if DEBUG
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.calculate.end",
                fields: [
                    "outcome": Task.isCancelled ? "cancelled" : "completed",
                    "duration": calculateStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        return true
    }

    private func remapStoreFileTokenInfo(
        _ storeFileTokenInfo: [UUID: TokenInfo],
        resolvedEntries: [ResolvedPromptFileEntry],
        fileManager: WorkspaceFilesViewModel
    ) -> [UUID: TokenInfo] {
        var mapped: [UUID: TokenInfo] = [:]
        for entry in resolvedEntries {
            guard let tokenInfo = storeFileTokenInfo[entry.file.id],
                  let liveFile = fileManager.findFileByFullPath(entry.file.standardizedFullPath)
            else { continue }
            mapped[liveFile.id] = tokenInfo
        }
        return mapped
    }

    /// Light path (prompt text and/or meta instructions and/or git diff only).
    private func recalculateLight(kinds: DirtyKind, generation: UInt64) async -> Bool {
        guard !Task.isCancelled, tokenCountSchedulerGeneration == generation else { return false }
        guard didComputeBaseline,
              let promptSource = getPromptText?(),
              let instructionsSource = getSelectedInstructionsText?()
        else {
            return await performTokenCountOffMainThread(generation: generation)
        }

        let copySnapshot = resolveCopyContextSnapshot()
        let includeUserPrompt = copySnapshot.includeUserPrompt
        let includeMetaPrompts = copySnapshot.includeMetaPrompts
        let promptText = includeUserPrompt ? promptSource : ""
        let selectedInstructionsText = includeMetaPrompts ? instructionsSource : ""
        let duplicatePrompt = includeUserPrompt ? copySnapshot.duplicateUserInstructionsAtTop : false

        let promptTokens = TokenCalculationService.estimateTokens(for: promptText)
        let duplicatePromptTokens = duplicatePrompt ? promptTokens : 0
        let instructionsTokens = TokenCalculationService.estimateTokens(for: selectedInstructionsText)

        var gitDiffTokens = gitDiffTokenCount
        if kinds.contains(.gitDiff) {
            switch copySnapshot.gitInclusion {
            case .none:
                gitDiffTokens = 0
            case .selected, .complete:
                if let fileManager {
                    // Check if artifact files are selected - if so, they're already counted as normal files.
                    let hasSelectedArtifacts: Bool
                    if copySnapshot.includeFiles {
                        let store = fileManager.workspaceFileContextStore
                        let selection = currentStoredSelection(includeFiles: true)
                        let resolution = await promptContextAccountingService.resolveEntries(
                            selection: selection,
                            store: store,
                            rootScope: .allLoaded,
                            profile: .uiAssisted,
                            codeMapUsage: copySnapshot.codeMapUsage
                        )
                        let (diffEntries, _) = PromptPackagingService.partitionPromptEntriesForGitDiff(resolution.entries)
                        hasSelectedArtifacts = !diffEntries.isEmpty
                    } else {
                        hasSelectedArtifacts = false
                    }

                    if hasSelectedArtifacts {
                        // Artifact files are selected - they're counted as normal files, not as gitDiffTokens
                        gitDiffTokens = 0
                    } else if let gitViewModel {
                        // No artifact files - use GitViewModel to generate diff if git inclusion is enabled
                        switch copySnapshot.gitInclusion {
                        case .none:
                            gitDiffTokens = 0
                        case .selected:
                            if let diff = await gitViewModel.getDiffUsing(inclusionMode: .selectedFiles) {
                                gitDiffTokens = TokenCalculationService.estimateTokens(for: diff)
                            } else {
                                gitDiffTokens = 0
                            }
                        case .complete:
                            if let diff = await gitViewModel.getDiffUsing(inclusionMode: .all) {
                                gitDiffTokens = TokenCalculationService.estimateTokens(for: diff)
                            } else {
                                gitDiffTokens = 0
                            }
                        }
                    } else {
                        gitDiffTokens = 0
                    }
                } else {
                    gitDiffTokens = 0
                }
            }
            guard !Task.isCancelled, tokenCountSchedulerGeneration == generation else { return false }
            gitDiffTokenCount = gitDiffTokens
            gitDiffTokenCountString = String(format: "%.2fk", Double(gitDiffTokens) / 1000.0)
            lastGitDiffTokens = gitDiffTokens
        }

        let mainTotal = lastBaseWithoutUserText + promptTokens + duplicatePromptTokens + instructionsTokens
        let totalWithGit = mainTotal + gitDiffTokens

        let copyTokenString = String(format: "%.2fk", Double(totalWithGit) / 1000.0)
        totalTokenCount = totalWithGit
        tokenCount = copyTokenString
        copyContextTotalTokens = totalWithGit
        copyContextTokenCountString = copyTokenString

        lastPromptTokens = promptTokens
        lastDuplicatePromptTokens = duplicatePromptTokens
        lastInstructionsTokens = instructionsTokens

        return true
    }

    // MARK: - File Tree Properties

    var fileTreeTokenCount: Double {
        Double(lastFileTreeTokens) / 1000.0
    }

    var tooManyFileTreeTokens: Bool {
        fileTreeTokenCount > 10
    }

    struct TokenBreakdown {
        let total: Int
        let files: Int
        let prompt: Int
        let meta: Int
        let fileTree: Int
        let git: Int
        let other: Int
    }

    func latestTokenBreakdown() -> TokenBreakdown {
        let promptSource = getPromptText?() ?? ""
        let instructionsSource = getSelectedInstructionsText?() ?? ""
        let promptTokens = didComputeBaseline
            ? (lastPromptTokens + lastDuplicatePromptTokens)
            : (promptSource.isEmpty ? 0 : TokenCalculationService.estimateTokens(for: promptSource))
        let metaTokens = didComputeBaseline
            ? lastInstructionsTokens
            : (instructionsSource.isEmpty ? 0 : TokenCalculationService.estimateTokens(for: instructionsSource))
        let gitTokens = didComputeBaseline ? lastGitDiffTokens : 0
        let fileTreeTokens = didComputeBaseline
            ? lastFileTreeTokens
            : (fileTreeContent.isEmpty ? 0 : TokenCalculationService.estimateTokens(for: fileTreeContent))
        let filesTokens = totalTokenCountFilesOnly
        let total = didComputeBaseline
            ? totalTokenCount
            : (promptTokens + filesTokens + metaTokens + gitTokens + fileTreeTokens)
        let otherTokens = max(total - (filesTokens + promptTokens + metaTokens + gitTokens + fileTreeTokens), 0)
        return TokenBreakdown(
            total: total,
            files: filesTokens,
            prompt: promptTokens,
            meta: metaTokens,
            fileTree: fileTreeTokens,
            git: gitTokens,
            other: otherTokens
        )
    }

    // MARK: - Token Breakdown

    var tokenBreakdownDescription: String {
        var parts: [String] = []

        if totalTokenCountFilesOnly > 0 {
            parts.append("• Files: \(tokenCountFilesOnly)")
        }

        if codeMapTokenCount > 0 {
            parts.append("• Code Maps: \(String(format: "%.2fk", Double(codeMapTokenCount) / 1000.0))")
        }

        if gitDiffTokenCount > 0 {
            parts.append("• Git Diff: \(gitDiffTokenCountString)")
        }

        let treeTokens = Int(fileTreeTokenCount * 1000)
        if treeTokens > 0 {
            parts.append("• File Tree: \(String(format: "%.2fk", fileTreeTokenCount))")
        }

        // Add other components like prompt text, instructions, etc.
        let otherTokens = totalTokenCount - totalTokenCountFilesOnly - codeMapTokenCount - gitDiffTokenCount - treeTokens
        if otherTokens > 0 {
            parts.append("• Other: \(String(format: "%.2fk", Double(otherTokens) / 1000.0))")
        }

        return parts.joined(separator: "\n")
    }

    // MARK: - Cleanup

    deinit {
        tokenUpdateDebounceTask?.cancel()
        tokenUpdateDebounceTask = nil
        updateTokenCountTask?.cancel()
        updateTokenCountTask = nil
        cancellables.removeAll()
    }

    // MARK: - File System Topology

    private func handleFileSystemTopologyChanged() {
        // Immediately clear caches used by UI previews so we don't show stale data
        scannedLanguages = []
        codeMapContent = ""
        codemapPresentation = .empty
        lastPublishedEntryMetricsSnapshot = .empty
        lastPublishedCodeMapUsage = nil
        lastPublishedFilePathDisplay = nil
        fileTreeContent = ""
        codeMapFileCount = 0
        codeMapTokenCount = 0
        lastFileTreeTokens = 0

        // Mark heavy recomputation so totals and tree are rebuilt by the dirty debounce scheduler.
        let heavy: DirtyKind = [.selection, .fileTree, .codeMap, .settings]
        markDirty(heavy)
    }
}
