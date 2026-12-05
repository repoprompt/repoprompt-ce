import Foundation
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Dormant value-based orchestration for resolving persisted workspace selections into prompt-entry
/// snapshots and token-accounting inputs. This service intentionally has no PromptViewModel or
/// TokenCountingViewModel dependencies so callers can opt in incrementally.
struct PromptContextAccountingRequest {
    let selection: StoredSelection
    let promptText: String
    let selectedInstructionsText: String
    let duplicateUserInstructionsAtTop: Bool
    let fileTree: TokenCalculationFileTreeInput
    let codeMapUsage: CodeMapUsage
    let filePathDisplay: FilePathDisplay
    let rootScope: WorkspaceLookupRootScope
    let pathLocateProfile: PathLocateProfile

    init(
        selection: StoredSelection,
        promptText: String = "",
        selectedInstructionsText: String = "",
        duplicateUserInstructionsAtTop: Bool = false,
        fileTree: TokenCalculationFileTreeInput = .none,
        codeMapUsage: CodeMapUsage = .auto,
        filePathDisplay: FilePathDisplay = .relative,
        rootScope: WorkspaceLookupRootScope = .allLoaded,
        pathLocateProfile: PathLocateProfile = .uiAssisted
    ) {
        self.selection = selection
        self.promptText = promptText
        self.selectedInstructionsText = selectedInstructionsText
        self.duplicateUserInstructionsAtTop = duplicateUserInstructionsAtTop
        self.fileTree = fileTree
        self.codeMapUsage = codeMapUsage
        self.filePathDisplay = filePathDisplay
        self.rootScope = rootScope
        self.pathLocateProfile = pathLocateProfile
    }

    func withFileTree(_ fileTree: TokenCalculationFileTreeInput) -> PromptContextAccountingRequest {
        PromptContextAccountingRequest(
            selection: selection,
            promptText: promptText,
            selectedInstructionsText: selectedInstructionsText,
            duplicateUserInstructionsAtTop: duplicateUserInstructionsAtTop,
            fileTree: fileTree,
            codeMapUsage: codeMapUsage,
            filePathDisplay: filePathDisplay,
            rootScope: rootScope,
            pathLocateProfile: pathLocateProfile
        )
    }
}

struct PromptContextAccountingResult {
    let tokenResult: TokenCalculationResult
    let resolvedEntries: [ResolvedPromptFileEntry]
    let promptFileEntrySnapshots: [PromptFileEntrySnapshot]
    let tokenCalculationSnapshot: TokenCalculationSnapshot
    let entryMetricsSnapshot: PromptContextEntryMetricsSnapshot
    let missingPaths: [String]
    let invalidPaths: [String]
    let codemapPresentation: WorkspaceCodemapOperationPresentation
    let codemapFileIDsUsed: Set<UUID>
}

struct PromptContextEntryResolution {
    let entries: [ResolvedPromptFileEntry]
    let missingPaths: [String]
    let invalidPaths: [String]
    let codemapPresentation: WorkspaceCodemapOperationPresentation
}

enum PromptContextAccountingContentPolicy {
    case loadContent
    case cachedOnly
}

enum PromptContextResolvedContentAccountingError: Error, Equatable {
    case contentUnavailable(ResolvedFileContentLocation)
}

struct PromptContextResolvedContentMetricsEntry {
    let fileID: UUID
    let rootID: UUID
    let location: ResolvedFileContentLocation
    let renderedDisplayPath: String
    let lineRanges: [LineRange]?
}

typealias PromptContextResolvedContentReader = @Sendable (
    ResolvedFileContentLocation,
    ContentReadWorkloadClass
) async throws -> String?

private struct SelectedFileAccountingReadRequest {
    let selectedPathIndex: Int
    let selectedPath: String
    let file: WorkspaceFileRecord
}

private struct SelectedFileAccountingReadResult {
    let selectedPathIndex: Int
    let content: String?
    let errorDescription: String?
}

private struct ResolvedEntryAccountingReadRequest {
    let entryIndex: Int
    let entry: ResolvedPromptFileEntry
}

private struct ResolvedEntryAccountingReadResult {
    let entryIndex: Int
    let content: String?
}

actor PromptContextAccountingService {
    private static let selectedFileAccountingReadConcurrencyLimit = ContentReadConcurrencyCapacity.maximumConcurrentReads

    private let tokenCalculationService: TokenCalculationService
    private let resolvedContentReader: PromptContextResolvedContentReader

    init(
        tokenCalculationService: TokenCalculationService = TokenCalculationService(),
        resolvedContentReader: @escaping PromptContextResolvedContentReader = { location, workloadClass in
            try await FileSystemService.loadEntireFileContentOptimized(
                at: location,
                workloadClass: workloadClass
            )
        }
    ) {
        self.tokenCalculationService = tokenCalculationService
        self.resolvedContentReader = resolvedContentReader
    }

    private nonisolated func checkResolvedContentCancellation() throws(CancellationError) {
        guard !Task.isCancelled else { throw CancellationError() }
    }

    func calculatePromptStats(
        request: PromptContextAccountingRequest,
        store: WorkspaceFileContextStore,
        fileTreePresentationRequest: WorkspaceFileTreePresentationRequest
    ) async -> PromptContextAccountingResult {
        await calculatePromptStats(
            request: request,
            store: store,
            frozenPresentation: nil,
            codemapDisplayPathResolver: nil,
            codemapLogicalRootDisplayNamesByRootID: [:],
            fileTreePresentationRequest: fileTreePresentationRequest
        )
    }

    func calculatePromptStats(
        request: PromptContextAccountingRequest,
        store: WorkspaceFileContextStore,
        codemapPresentation frozenPresentation: WorkspaceCodemapOperationPresentation? = nil,
        codemapDisplayPathResolver: ((ResolvedPromptFileEntry) -> String?)? = nil,
        codemapLogicalRootDisplayNamesByRootID: [UUID: String] = [:]
    ) async -> PromptContextAccountingResult {
        await calculatePromptStats(
            request: request,
            store: store,
            frozenPresentation: frozenPresentation,
            codemapDisplayPathResolver: codemapDisplayPathResolver,
            codemapLogicalRootDisplayNamesByRootID: codemapLogicalRootDisplayNamesByRootID,
            fileTreePresentationRequest: nil
        )
    }

    func withPromptStats<Value>(
        request: PromptContextAccountingRequest,
        store: WorkspaceFileContextStore,
        lookupContext: WorkspaceLookupContext,
        fileTreePresentationRequest: WorkspaceFileTreePresentationRequest? = nil,
        codemapDisplayPathResolver: ((ResolvedPromptFileEntry) -> String?)? = nil,
        operation: (PromptContextAccountingResult) async throws -> Value
    ) async throws -> Value {
        let plan = await WorkspaceCodemapPresentationIntentResolver.plan(
            codeMapUsage: request.codeMapUsage,
            selection: request.selection,
            store: store,
            rootScope: request.rootScope,
            profile: request.pathLocateProfile
        )
        let rootDisplayNames = await lookupContext.logicalRootDisplayNamesByRootID(store: store)
        return try await WorkspaceCodemapPresentationCoordinator(store: store).withPresentation(
            for: plan.intent,
            rootScope: request.rootScope,
            logicalRootDisplayNamesByRootID: rootDisplayNames
        ) { presentation in
            let result = await calculatePromptStats(
                request: request,
                store: store,
                frozenPresentation: WorkspaceCodemapPresentationIntentResolver.merging(
                    presentation,
                    preflightIssues: plan.preflightIssues
                ),
                codemapDisplayPathResolver: codemapDisplayPathResolver,
                codemapLogicalRootDisplayNamesByRootID: rootDisplayNames,
                lookupContext: lookupContext,
                fileTreePresentationRequest: fileTreePresentationRequest
            )
            try Task.checkCancellation()
            return try await operation(result)
        }
    }

    func calculateEntryMetricsSnapshot(
        entries: [ResolvedPromptFileEntry],
        store: WorkspaceFileContextStore,
        codemapPresentation: WorkspaceCodemapOperationPresentation,
        filePathDisplay: FilePathDisplay,
        displayPathResolver: ((ResolvedPromptFileEntry) -> String?)? = nil
    ) async -> PromptContextEntryMetricsSnapshot {
        let uniqueEntries = uniquePhysicalEntries(entries)
        guard !uniqueEntries.isEmpty else { return .empty }

        let loadedEntries = await entriesLoadingContentIfNeeded(uniqueEntries, store: store)
        let incrementalFullTokenCounts = await incrementalFullTokenCountsByFileID(
            for: loadedEntries,
            store: store
        )
        let snapshots = makePromptFileEntrySnapshots(
            from: loadedEntries,
            codemapPresentation: codemapPresentation,
            filePathDisplay: filePathDisplay,
            displayPathResolver: displayPathResolver,
            cachedFullTokenCountsByFileID: incrementalFullTokenCounts
        )
        let calculationSnapshot = TokenCalculationSnapshot(
            promptText: "",
            selectedInstructionsText: "",
            duplicateUserInstructionsAtTop: false,
            promptEntries: snapshots,
            fileTree: .none
        )
        let tokenResult = await tokenCalculationService.calculatePromptStats(snapshot: calculationSnapshot)
        return makeEntryMetricsSnapshot(from: loadedEntries, tokenResult: tokenResult)
    }

    func calculateEntryMetricsSnapshot(
        resolvedContentEntries: [PromptContextResolvedContentMetricsEntry]
    ) async throws -> PromptContextEntryMetricsSnapshot {
        try checkResolvedContentCancellation()
        let uniqueResolvedContentEntries = uniquePhysicalEntries(resolvedContentEntries)
        guard !uniqueResolvedContentEntries.isEmpty else { return .empty }

        var loadedEntries: [ResolvedPromptFileEntry] = []
        loadedEntries.reserveCapacity(uniqueResolvedContentEntries.count)
        for input in uniqueResolvedContentEntries {
            try checkResolvedContentCancellation()
            guard let content = try await resolvedContentReader(input.location, .promptAccounting) else {
                throw PromptContextResolvedContentAccountingError.contentUnavailable(input.location)
            }
            try checkResolvedContentCancellation()
            let file = WorkspaceFileRecord(
                id: input.fileID,
                rootID: input.rootID,
                name: input.location.resolvedFileURL.lastPathComponent,
                relativePath: input.location.relativePath,
                fullPath: input.location.resolvedFileURL.path,
                parentFolderID: nil
            )
            loadedEntries.append(ResolvedPromptFileEntry(
                file: file,
                lineRanges: input.lineRanges,
                mode: input.lineRanges?.isEmpty == false ? .sliced : .fullFile,
                loadedContent: content,
                rootFolderPath: input.location.resolvedRootURL.path
            ))
        }
        try checkResolvedContentCancellation()
        let displayPathsByFileID = Dictionary(
            uniqueKeysWithValues: uniqueResolvedContentEntries.map { ($0.fileID, $0.renderedDisplayPath) }
        )
        let snapshots = makePromptFileEntrySnapshots(
            from: loadedEntries,
            codemapPresentation: .empty,
            displayPathResolver: { displayPathsByFileID[$0.file.id] }
        )
        let calculationSnapshot = TokenCalculationSnapshot(
            promptText: "",
            selectedInstructionsText: "",
            duplicateUserInstructionsAtTop: false,
            promptEntries: snapshots,
            fileTree: .none
        )
        let tokenResult = await tokenCalculationService.calculatePromptStats(snapshot: calculationSnapshot)
        try checkResolvedContentCancellation()
        return makeEntryMetricsSnapshot(from: loadedEntries, tokenResult: tokenResult)
    }

    private func calculatePromptStats(
        request: PromptContextAccountingRequest,
        store: WorkspaceFileContextStore,
        frozenPresentation: WorkspaceCodemapOperationPresentation? = nil,
        codemapDisplayPathResolver: ((ResolvedPromptFileEntry) -> String?)? = nil,
        codemapLogicalRootDisplayNamesByRootID: [UUID: String] = [:],
        lookupContext: WorkspaceLookupContext? = nil,
        fileTreePresentationRequest: WorkspaceFileTreePresentationRequest?
    ) async -> PromptContextAccountingResult {
        let resolution = await resolveEntries(
            selection: request.selection,
            store: store,
            rootScope: request.rootScope,
            profile: request.pathLocateProfile,
            codeMapUsage: request.codeMapUsage,
            codemapPresentation: frozenPresentation,
            contentPolicy: .loadContent,
            codemapLogicalRootDisplayNamesByRootID: codemapLogicalRootDisplayNamesByRootID
        )
        let effectiveFileTree: TokenCalculationFileTreeInput
        if let fileTreePresentationRequest {
            let treeLookupContext = lookupContext ?? WorkspaceLookupContext(
                rootScope: request.rootScope,
                bindingProjection: nil
            )
            let presentation = await store.makeFileTreePresentation(
                selection: request.selection,
                request: fileTreePresentationRequest,
                lookupContext: treeLookupContext,
                codemapPresentation: resolution.codemapPresentation,
                profile: request.pathLocateProfile
            )
            effectiveFileTree = .rendered(presentation.content)
        } else {
            effectiveFileTree = request.fileTree
        }
        let incrementalFullTokenCounts = await incrementalFullTokenCountsByFileID(
            for: resolution.entries,
            store: store
        )
        let snapshots = makePromptFileEntrySnapshots(
            from: resolution.entries,
            codemapPresentation: resolution.codemapPresentation,
            filePathDisplay: request.filePathDisplay,
            displayPathResolver: codemapDisplayPathResolver,
            cachedFullTokenCountsByFileID: incrementalFullTokenCounts
        )
        let calculationSnapshot = TokenCalculationSnapshot(
            promptText: request.promptText,
            selectedInstructionsText: request.selectedInstructionsText,
            duplicateUserInstructionsAtTop: request.duplicateUserInstructionsAtTop,
            promptEntries: snapshots,
            fileTree: effectiveFileTree
        )
        let tokenResult = await tokenCalculationService.calculatePromptStats(snapshot: calculationSnapshot)
        let entryMetricsSnapshot = makeEntryMetricsSnapshot(
            from: resolution.entries,
            tokenResult: tokenResult
        )
        let usedCodemapFileIDs = Set(snapshots.compactMap { snapshot in
            snapshot.isCodemapRequested && snapshot.codeMapContent != nil ? snapshot.fileID : nil
        })
        return PromptContextAccountingResult(
            tokenResult: tokenResult,
            resolvedEntries: resolution.entries,
            promptFileEntrySnapshots: snapshots,
            tokenCalculationSnapshot: calculationSnapshot,
            entryMetricsSnapshot: entryMetricsSnapshot,
            missingPaths: resolution.missingPaths,
            invalidPaths: resolution.invalidPaths,
            codemapPresentation: resolution.codemapPresentation,
            codemapFileIDsUsed: usedCodemapFileIDs
        )
    }

    func resolveEntries(
        selection: StoredSelection,
        store: WorkspaceFileContextStore,
        rootScope: WorkspaceLookupRootScope = .allLoaded,
        profile: PathLocateProfile = .uiAssisted,
        codeMapUsage: CodeMapUsage = .auto,
        codemapPresentation frozenPresentation: WorkspaceCodemapOperationPresentation? = nil,
        contentPolicy: PromptContextAccountingContentPolicy = .loadContent,
        codemapLogicalRootDisplayNamesByRootID: [UUID: String] = [:]
    ) async -> PromptContextEntryResolution {
        var codemapPresentation = frozenPresentation ?? .empty
        #if DEBUG
            let resolveStartMS = PromptTokenRecountDiagnostics.start()
            var resolveBeginFields = PromptTokenRecountDiagnostics.selectionFields(selection)
            resolveBeginFields["codemapEntries"] = "\(codemapPresentation.orderedEntries.count)"
            resolveBeginFields["codeMapUsage"] = "\(codeMapUsage)"
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.accounting.resolveEntries.begin",
                fields: resolveBeginFields
            )
        #endif
        var entries: [ResolvedPromptFileEntry] = []
        var missingPaths: [String] = []
        var invalidPaths: [String] = []
        var seenAccountingIdentities = PromptContextAccountingIdentitySet()
        var selectedFileIDs = Set<UUID>()
        let orderedSlicePaths = StoredSelectionPathNormalization.orderedSlicePaths(selection.slices)

        #if DEBUG
            let selectedPathsStartMS = PromptTokenRecountDiagnostics.start()
            let selectedPathsDebugState = PromptTokenRecountDiagnostics.SelectedPathsState(selectedPathCount: selection.selectedPaths.count)
            let selectedPathsWatchdog = Task {
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                let snapshot = selectedPathsDebugState.snapshot()
                guard snapshot["finished"] != "true" else { return }
                PromptTokenRecountDiagnostics.event(
                    "tokenRecount.accounting.resolveEntries.selectedPaths.watchdog",
                    fields: snapshot
                )
            }
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.accounting.resolveEntries.selectedPaths.begin",
                fields: PromptTokenRecountDiagnostics.selectionFields(selection)
            )
        #endif
        #if DEBUG
            selectedPathsDebugState.beginLookupBatch()
            let selectedPathLookupBatchStartMS = PromptTokenRecountDiagnostics.start()
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.accounting.resolveEntries.selectedPaths.lookupBatch.begin",
                fields: [
                    "selectedPaths": "\(selection.selectedPaths.count)",
                    "rootScope": "\(rootScope)",
                    "profile": "\(profile)"
                ]
            )
        #endif
        let selectedPathLookupRequests = selection.selectedPaths.map {
            WorkspacePathLookupRequest(userPath: $0, profile: profile, rootScope: rootScope)
        }
        let selectedPathLookupResults = await store.lookupPaths(selectedPathLookupRequests)
        guard !Task.isCancelled else {
            return PromptContextEntryResolution(entries: entries, missingPaths: missingPaths, invalidPaths: invalidPaths, codemapPresentation: codemapPresentation)
        }
        #if DEBUG
            selectedPathsDebugState.finishLookupBatch()
            let lookupResolvedFiles = selection.selectedPaths.reduce(into: 0) { count, path in
                if selectedPathLookupResults[path]?.file != nil {
                    count += 1
                }
            }
            let lookupResolvedFolders = selection.selectedPaths.reduce(into: 0) { count, path in
                if selectedPathLookupResults[path]?.folder != nil {
                    count += 1
                }
            }
            let lookupMissingResults = selection.selectedPaths.reduce(into: 0) { count, path in
                if selectedPathLookupResults[path] == nil {
                    count += 1
                }
            }
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.accounting.resolveEntries.selectedPaths.lookupBatch.end",
                fields: selectedPathsDebugState.snapshot().merging([
                    "selectedPaths": "\(selection.selectedPaths.count)",
                    "requests": "\(selectedPathLookupRequests.count)",
                    "results": "\(selectedPathLookupResults.count)",
                    "resolvedFiles": "\(lookupResolvedFiles)",
                    "resolvedFolders": "\(lookupResolvedFolders)",
                    "missingLookupResults": "\(lookupMissingResults)",
                    "duration": selectedPathLookupBatchStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]) { current, _ in current }
            )
        #endif
        var selectedPathResultsByIndex: [Int: WorkspacePathLookupResult] = [:]
        var selectedPathResultsByPath: [String: WorkspacePathLookupResult] = [:]
        var selectedPathFallbackLookups = 0
        for (selectedPathIndex, path) in selection.selectedPaths.enumerated() {
            guard !Task.isCancelled else {
                return PromptContextEntryResolution(entries: entries, missingPaths: missingPaths, invalidPaths: invalidPaths, codemapPresentation: codemapPresentation)
            }
            if let result = selectedPathLookupResults[path] {
                selectedPathResultsByIndex[selectedPathIndex] = result
                selectedPathResultsByPath[path] = result
            } else if let result = await store.lookupPath(path, profile: profile, rootScope: rootScope) {
                selectedPathResultsByIndex[selectedPathIndex] = result
                selectedPathResultsByPath[path] = result
                selectedPathFallbackLookups += 1
            } else if let result = await store.lookupDiscoverableCatalogPathForExactAbsoluteSearchScope(
                path,
                rootScope: rootScope
            ) {
                selectedPathResultsByIndex[selectedPathIndex] = result
                selectedPathResultsByPath[path] = result
                selectedPathFallbackLookups += 1
            }
        }
        #if DEBUG
            if selectedPathFallbackLookups > 0 {
                PromptTokenRecountDiagnostics.event(
                    "tokenRecount.accounting.resolveEntries.selectedPaths.lookupBatch.fallback",
                    fields: selectedPathsDebugState.snapshot().merging([
                        "fallbackLookups": "\(selectedPathFallbackLookups)",
                        "selectedPaths": "\(selection.selectedPaths.count)"
                    ]) { current, _ in current }
                )
            }
        #endif

        let directlySelectedFileIDs = Set(selectedPathResultsByIndex.values.compactMap { $0.file?.id })
        let sliceLookupRequests = orderedSlicePaths.compactMap { path -> WorkspacePathLookupRequest? in
            guard selection.slices[path]?.isEmpty == false, selectedPathResultsByPath[path] == nil else {
                return nil
            }
            return WorkspacePathLookupRequest(userPath: path, profile: profile, rootScope: rootScope)
        }
        let sliceLookupResults = await store.lookupPaths(sliceLookupRequests)
        var slicePathResults: [String: WorkspacePathLookupResult] = [:]
        var sliceRangesByFileID: [UUID: [LineRange]] = [:]
        for path in orderedSlicePaths {
            guard let ranges = selection.slices[path], !ranges.isEmpty else { continue }
            let result: WorkspacePathLookupResult? = if let cached = selectedPathResultsByPath[path]
                ?? sliceLookupResults[path]
            {
                cached
            } else {
                await store.lookupPath(path, profile: profile, rootScope: rootScope)
            }
            guard let result else { continue }
            slicePathResults[path] = result
            if let file = result.file {
                StoredSelectionPathNormalization.mergeSliceRanges(
                    ranges,
                    for: file.id,
                    into: &sliceRangesByFileID
                )
            }
        }

        var operationSourceFileIDs: [UUID] = []
        var seenOperationSourceFileIDs = Set<UUID>()
        func appendOperationSource(_ file: WorkspaceFileRecord) {
            if seenOperationSourceFileIDs.insert(file.id).inserted {
                operationSourceFileIDs.append(file.id)
            }
        }
        for selectedPathIndex in selectedPathResultsByIndex.keys.sorted() {
            guard let result = selectedPathResultsByIndex[selectedPathIndex] else { continue }
            if let file = result.file {
                appendOperationSource(file)
            } else if let folder = result.folder {
                let prefix = folder.standardizedRelativePath
                let files = await store.files(inRoot: folder.rootID)
                for file in files where prefix.isEmpty || file.standardizedRelativePath == prefix || file.standardizedRelativePath.hasPrefix(prefix + "/") {
                    appendOperationSource(file)
                }
            }
        }
        for path in orderedSlicePaths {
            if let file = slicePathResults[path]?.file {
                appendOperationSource(file)
            }
        }
        var manualCodemapFileIDs: [UUID] = []
        if codeMapUsage == .selected || (codeMapUsage == .auto && !selection.codemapAutoEnabled) {
            let manualRequests = selection.manualCodemapPaths.map {
                WorkspacePathLookupRequest(userPath: $0, profile: profile, rootScope: rootScope)
            }
            let manualResults = await store.lookupPaths(manualRequests)
            var seenManualIDs = Set<UUID>()
            for path in selection.manualCodemapPaths {
                if let file = manualResults[path]?.file, seenManualIDs.insert(file.id).inserted {
                    manualCodemapFileIDs.append(file.id)
                }
            }
        }
        var completeCodemapFileIDs: [UUID] = []
        if codeMapUsage == .complete {
            for root in await store.rootRefs(scope: rootScope) {
                for file in await store.files(inRoot: root.id) {
                    let fileExtension = (file.name as NSString).pathExtension.lowercased()
                    if !fileExtension.isEmpty,
                       SyntaxManager.supportsCodeMap(fileExtension: fileExtension)
                    {
                        completeCodemapFileIDs.append(file.id)
                    }
                }
            }
        }
        if frozenPresentation == nil {
            let intent: WorkspaceCodemapOperationPresentationIntent = switch codeMapUsage {
            case .none:
                .none
            case .selected:
                .exact(
                    fileIDs: operationSourceFileIDs + manualCodemapFileIDs.filter {
                        !operationSourceFileIDs.contains($0)
                    },
                    completeRootSet: false
                )
            case .auto:
                selection.codemapAutoEnabled
                    ? .automatic(sourceFileIDs: operationSourceFileIDs)
                    : .exact(fileIDs: manualCodemapFileIDs, completeRootSet: false)
            case .complete:
                .exact(fileIDs: completeCodemapFileIDs, completeRootSet: true)
            }
            let preflightIssues: [WorkspaceCodemapOperationIssue] = []
            do {
                let presentation = try await WorkspaceCodemapPresentationCoordinator(store: store)
                    .presentation(
                        for: intent,
                        rootScope: rootScope,
                        logicalRootDisplayNamesByRootID: codemapLogicalRootDisplayNamesByRootID
                    )
                codemapPresentation = WorkspaceCodemapPresentationIntentResolver.merging(
                    presentation,
                    preflightIssues: preflightIssues
                )
            } catch {
                let issue: WorkspaceCodemapOperationIssue = if Task.isCancelled || error is CancellationError {
                    .cancelled
                } else {
                    .coordinationUnavailable
                }
                codemapPresentation = WorkspaceCodemapOperationPresentation(
                    orderedEntries: [],
                    coverage: .unavailable([issue]),
                    issues: [issue],
                    publicationReceipt: nil
                )
                if issue == .cancelled {
                    return PromptContextEntryResolution(
                        entries: [],
                        missingPaths: [],
                        invalidPaths: [],
                        codemapPresentation: codemapPresentation
                    )
                }
            }
        }

        var selectedFileReadRequests: [SelectedFileAccountingReadRequest] = []
        var selectedCodemapReadSkips = 0
        for (selectedPathIndex, path) in selection.selectedPaths.enumerated() {
            guard !Task.isCancelled else {
                return PromptContextEntryResolution(entries: entries, missingPaths: missingPaths, invalidPaths: invalidPaths, codemapPresentation: codemapPresentation)
            }
            #if DEBUG
                selectedPathsDebugState.beginPath(index: selectedPathIndex, path: path)
                PromptTokenRecountDiagnostics.event(
                    "tokenRecount.accounting.resolveEntries.selectedPath.begin",
                    fields: selectedPathsDebugState.snapshot()
                )
            #endif
            guard let result = selectedPathResultsByIndex[selectedPathIndex] else {
                #if DEBUG
                    let issue = await store.exactPathResolutionIssue(for: path, kind: .either, rootScope: rootScope)
                    selectedPathsDebugState.resolutionEnd(resolvedKind: PromptTokenRecountDiagnostics.SelectedPathsState.resolvedKind(for: issue))
                    PromptTokenRecountDiagnostics.event(
                        "tokenRecount.accounting.resolveEntries.selectedPath.resolution.end",
                        fields: selectedPathsDebugState.snapshot()
                    )
                #endif
                continue
            }
            #if DEBUG
                let resolvedKind = result.file != nil ? "file" : (result.folder != nil ? "folder" : "unresolved")
                selectedPathsDebugState.resolutionEnd(resolvedKind: resolvedKind)
                PromptTokenRecountDiagnostics.event(
                    "tokenRecount.accounting.resolveEntries.selectedPath.resolution.end",
                    fields: selectedPathsDebugState.snapshot()
                )
            #endif
            if let file = result.file {
                let useSelectedCodemap = codeMapUsage == .selected && codemapPresentation.renderedEntriesByFileID[file.id] != nil
                if useSelectedCodemap {
                    selectedCodemapReadSkips += 1
                } else {
                    selectedFileReadRequests.append(
                        SelectedFileAccountingReadRequest(
                            selectedPathIndex: selectedPathIndex,
                            selectedPath: path,
                            file: file
                        )
                    )
                }
            }
        }

        #if DEBUG
            let selectedFileReadBatchStartMS = PromptTokenRecountDiagnostics.start()
            selectedPathsDebugState.beginReadBatch(
                scheduled: selectedFileReadRequests.count,
                limit: Self.selectedFileAccountingReadConcurrencyLimit
            )
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.accounting.resolveEntries.selectedPaths.readBatch.begin",
                fields: selectedPathsDebugState.snapshot().merging([
                    "scheduledReads": "\(selectedFileReadRequests.count)",
                    "concurrencyLimit": "\(Self.selectedFileAccountingReadConcurrencyLimit)",
                    "selectedFileResults": "\(selectedFileReadRequests.count + selectedCodemapReadSkips)",
                    "skippedCodemapReads": "\(selectedCodemapReadSkips)"
                ]) { current, _ in current }
            )
        #endif
        let selectedFileReadResults = await withTaskGroup(
            of: SelectedFileAccountingReadResult.self,
            returning: [Int: SelectedFileAccountingReadResult].self
        ) { group in
            let concurrencyLimit = Self.selectedFileAccountingReadConcurrencyLimit
            var iterator = selectedFileReadRequests.makeIterator()
            var activeReads = 0
            var results: [Int: SelectedFileAccountingReadResult] = [:]

            func enqueueNextReadIfAvailable() {
                guard !Task.isCancelled,
                      activeReads < concurrencyLimit,
                      let request = iterator.next()
                else {
                    return
                }
                activeReads += 1
                group.addTask {
                    guard !Task.isCancelled else {
                        return SelectedFileAccountingReadResult(
                            selectedPathIndex: request.selectedPathIndex,
                            content: nil,
                            errorDescription: "cancelled"
                        )
                    }
                    #if DEBUG
                        selectedPathsDebugState.beginBatchRead(index: request.selectedPathIndex, path: request.selectedPath, file: request.file)
                    #endif
                    let content: String?
                    let errorDescription: String?
                    switch contentPolicy {
                    case .loadContent:
                        do {
                            content = try await store.readContent(
                                rootID: request.file.rootID,
                                relativePath: request.file.standardizedRelativePath,
                                workloadClass: .promptAccounting
                            )
                            errorDescription = nil
                        } catch {
                            content = nil
                            errorDescription = String(String(describing: error).prefix(120))
                        }
                    case .cachedOnly:
                        content = await store.cachedSearchContentSnapshot(for: request.file).content
                        errorDescription = nil
                    }
                    #if DEBUG
                        selectedPathsDebugState.finishBatchRead(errorDescription: errorDescription)
                        if let errorDescription {
                            PromptTokenRecountDiagnostics.event(
                                "tokenRecount.accounting.resolveEntries.selectedPath.read.error",
                                fields: selectedPathsDebugState.snapshot().merging([
                                    "batch": "true",
                                    "error": errorDescription
                                ]) { current, _ in current }
                            )
                        }
                        if selectedPathsDebugState.shouldLogReadProgress() {
                            PromptTokenRecountDiagnostics.event(
                                "tokenRecount.accounting.resolveEntries.selectedPaths.read.progress",
                                fields: selectedPathsDebugState.snapshot().merging(["batch": "true"]) { current, _ in current }
                            )
                        }
                    #endif
                    return SelectedFileAccountingReadResult(
                        selectedPathIndex: request.selectedPathIndex,
                        content: content,
                        errorDescription: errorDescription
                    )
                }
            }

            for _ in 0 ..< concurrencyLimit {
                enqueueNextReadIfAvailable()
            }

            while let result = await group.next() {
                activeReads -= 1
                results[result.selectedPathIndex] = result
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                enqueueNextReadIfAvailable()
            }

            return results
        }
        guard !Task.isCancelled else {
            return PromptContextEntryResolution(entries: entries, missingPaths: missingPaths, invalidPaths: invalidPaths, codemapPresentation: codemapPresentation)
        }
        #if DEBUG
            let readBatchErrors = selectedFileReadResults.values.reduce(into: 0) { count, result in
                if result.errorDescription != nil {
                    count += 1
                }
            }
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.accounting.resolveEntries.selectedPaths.readBatch.end",
                fields: selectedPathsDebugState.snapshot().merging([
                    "scheduledReads": "\(selectedFileReadRequests.count)",
                    "completedReads": "\(selectedFileReadResults.count)",
                    "errorReads": "\(readBatchErrors)",
                    "concurrencyLimit": "\(Self.selectedFileAccountingReadConcurrencyLimit)",
                    "duration": selectedFileReadBatchStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]) { current, _ in current }
            )
        #endif

        for (selectedPathIndex, path) in selection.selectedPaths.enumerated() {
            guard !Task.isCancelled else {
                return PromptContextEntryResolution(entries: entries, missingPaths: missingPaths, invalidPaths: invalidPaths, codemapPresentation: codemapPresentation)
            }
            guard let result = selectedPathResultsByIndex[selectedPathIndex] else {
                #if DEBUG
                    selectedPathsDebugState.beginAssembly(index: selectedPathIndex, path: path, resolvedKind: "missing")
                #endif
                missingPaths.append(path)
                #if DEBUG
                    PromptTokenRecountDiagnostics.event(
                        "tokenRecount.accounting.resolveEntries.selectedPath.end",
                        fields: selectedPathsDebugState.snapshot().merging(["outcome": "missing"]) { current, _ in current }
                    )
                #endif
                continue
            }

            if let file = result.file {
                #if DEBUG
                    selectedPathsDebugState.beginAssembly(index: selectedPathIndex, path: path, resolvedKind: "file")
                #endif
                selectedFileIDs.insert(file.id)
                let ranges = sliceRangesByFileID[file.id]
                let useSelectedCodemap = codeMapUsage == .selected && codemapPresentation.renderedEntriesByFileID[file.id] != nil
                let content = useSelectedCodemap ? nil : selectedFileReadResults[selectedPathIndex]?.content
                if codeMapUsage == .selected,
                   !useSelectedCodemap,
                   case .loadContent = contentPolicy,
                   content == nil
                {
                    missingPaths.append(file.standardizedRelativePath)
                    continue
                }
                let entry = ResolvedPromptFileEntry(
                    file: file,
                    isCodemap: useSelectedCodemap,
                    lineRanges: useSelectedCodemap ? nil : ranges,
                    mode: useSelectedCodemap ? .codemap : ((ranges?.isEmpty == false) ? .sliced : .fullFile),
                    loadedContent: content ?? nil,
                    rootFolderPath: result.location.rootPath
                )
                append(entry, to: &entries, seenAccountingIdentities: &seenAccountingIdentities)
                #if DEBUG
                    PromptTokenRecountDiagnostics.event(
                        "tokenRecount.accounting.resolveEntries.selectedPath.end",
                        fields: selectedPathsDebugState.snapshot().merging(["outcome": "file"]) { current, _ in current }
                    )
                #endif
            } else if let folder = result.folder {
                #if DEBUG
                    selectedPathsDebugState.beginAssembly(index: selectedPathIndex, path: path, resolvedKind: "folder")
                    selectedPathsDebugState.setPhase("folderList")
                #endif
                let files = await store.files(inRoot: folder.rootID)
                let prefix = folder.standardizedRelativePath
                #if DEBUG
                    let descendantCount = files.reduce(into: 0) { count, file in
                        if prefix.isEmpty || file.standardizedRelativePath == prefix || file.standardizedRelativePath.hasPrefix(prefix + "/") {
                            count += 1
                        }
                    }
                    selectedPathsDebugState.folderExpansionEnd(descendantCount: descendantCount)
                    PromptTokenRecountDiagnostics.event(
                        "tokenRecount.accounting.resolveEntries.selectedPath.folderExpansion.end",
                        fields: selectedPathsDebugState.snapshot().merging(["descendantCount": "\(descendantCount)"]) { current, _ in current }
                    )
                #endif
                for file in files where prefix.isEmpty || file.standardizedRelativePath == prefix || file.standardizedRelativePath.hasPrefix(prefix + "/") {
                    guard !Task.isCancelled else {
                        return PromptContextEntryResolution(entries: entries, missingPaths: missingPaths, invalidPaths: invalidPaths, codemapPresentation: codemapPresentation)
                    }
                    guard !directlySelectedFileIDs.contains(file.id) else { continue }
                    selectedFileIDs.insert(file.id)
                    let ranges = sliceRangesByFileID[file.id]
                    let useSelectedCodemap = codeMapUsage == .selected && codemapPresentation.renderedEntriesByFileID[file.id] != nil
                    let content: String?
                    if useSelectedCodemap {
                        content = nil
                    } else {
                        #if DEBUG
                            selectedPathsDebugState.beginRead(file: file)
                        #endif
                        do {
                            content = switch contentPolicy {
                            case .loadContent:
                                try await store.readContent(
                                    rootID: file.rootID,
                                    relativePath: file.standardizedRelativePath,
                                    workloadClass: .promptAccounting
                                )
                            case .cachedOnly:
                                await store.cachedSearchContentSnapshot(for: file).content
                            }
                        } catch {
                            content = nil
                            #if DEBUG
                                PromptTokenRecountDiagnostics.event(
                                    "tokenRecount.accounting.resolveEntries.selectedPath.read.error",
                                    fields: selectedPathsDebugState.snapshot().merging(["error": String(String(describing: error).prefix(120))]) { current, _ in current }
                                )
                            #endif
                        }
                        #if DEBUG
                            selectedPathsDebugState.finishRead()
                            if selectedPathsDebugState.shouldLogReadProgress() {
                                PromptTokenRecountDiagnostics.event(
                                    "tokenRecount.accounting.resolveEntries.selectedPaths.read.progress",
                                    fields: selectedPathsDebugState.snapshot()
                                )
                            }
                        #endif
                    }
                    if codeMapUsage == .selected,
                       !useSelectedCodemap,
                       case .loadContent = contentPolicy,
                       content == nil
                    {
                        // Folder descendants are derived context, so unreadable descendants stay
                        // best-effort instead of being reported as missing explicit selections.
                        continue
                    }
                    let entry = ResolvedPromptFileEntry(
                        file: file,
                        isCodemap: useSelectedCodemap,
                        lineRanges: useSelectedCodemap ? nil : ranges,
                        mode: useSelectedCodemap ? .codemap : ((ranges?.isEmpty == false) ? .sliced : .fullFile),
                        loadedContent: content ?? nil,
                        rootFolderPath: result.location.rootPath
                    )
                    append(entry, to: &entries, seenAccountingIdentities: &seenAccountingIdentities)
                }
                #if DEBUG
                    PromptTokenRecountDiagnostics.event(
                        "tokenRecount.accounting.resolveEntries.selectedPath.end",
                        fields: selectedPathsDebugState.snapshot().merging(["outcome": "folder"]) { current, _ in current }
                    )
                #endif
            } else {
                #if DEBUG
                    selectedPathsDebugState.beginAssembly(index: selectedPathIndex, path: path, resolvedKind: "unresolved")
                #endif
                invalidPaths.append(path)
                #if DEBUG
                    PromptTokenRecountDiagnostics.event(
                        "tokenRecount.accounting.resolveEntries.selectedPath.end",
                        fields: selectedPathsDebugState.snapshot().merging(["outcome": "invalid"]) { current, _ in current }
                    )
                #endif
            }
        }

        #if DEBUG
            selectedPathsDebugState.finish()
            selectedPathsWatchdog.cancel()
            var selectedPathsEndFields = selectedPathsDebugState.snapshot()
            selectedPathsEndFields.merge(PromptTokenRecountDiagnostics.selectionFields(selection)) { current, _ in current }
            selectedPathsEndFields.merge([
                "entries": "\(entries.count)",
                "selectedFileIDs": "\(selectedFileIDs.count)",
                "missingPaths": "\(missingPaths.count)",
                "invalidPaths": "\(invalidPaths.count)",
                "duration": selectedPathsStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"
            ]) { current, _ in current }
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.accounting.resolveEntries.selectedPaths.end",
                fields: selectedPathsEndFields
            )
            let slicesStartMS = PromptTokenRecountDiagnostics.start()
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.accounting.resolveEntries.slices.begin",
                fields: ["sliceFiles": "\(selection.slices.count)"]
            )
        #endif
        for path in orderedSlicePaths {
            guard selection.slices[path]?.isEmpty == false else { continue }
            guard !Task.isCancelled else {
                return PromptContextEntryResolution(entries: entries, missingPaths: missingPaths, invalidPaths: invalidPaths, codemapPresentation: codemapPresentation)
            }
            guard let result = slicePathResults[path] else {
                missingPaths.append(path)
                continue
            }
            guard let file = result.file else {
                invalidPaths.append(path)
                continue
            }
            guard !selectedFileIDs.contains(file.id),
                  let ranges = sliceRangesByFileID[file.id]
            else { continue }
            selectedFileIDs.insert(file.id)
            let content: String? = switch contentPolicy {
            case .loadContent:
                try? await store.readContent(
                    rootID: file.rootID,
                    relativePath: file.standardizedRelativePath,
                    workloadClass: .promptAccounting
                )
            case .cachedOnly:
                await store.cachedSearchContentSnapshot(for: file).content
            }
            let hasSelectedCodemap = codeMapUsage == .selected
                && codemapPresentation.renderedEntriesByFileID[file.id] != nil
            if codeMapUsage == .selected,
               !hasSelectedCodemap,
               case .loadContent = contentPolicy,
               content == nil
            {
                missingPaths.append(file.standardizedRelativePath)
                continue
            }
            let entry = ResolvedPromptFileEntry(file: file, lineRanges: ranges, mode: .sliced, loadedContent: content ?? nil, rootFolderPath: result.location.rootPath)
            append(entry, to: &entries, seenAccountingIdentities: &seenAccountingIdentities)
        }

        #if DEBUG
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.accounting.resolveEntries.slices.end",
                fields: [
                    "entries": "\(entries.count)",
                    "selectedFileIDs": "\(selectedFileIDs.count)",
                    "missingPaths": "\(missingPaths.count)",
                    "invalidPaths": "\(invalidPaths.count)",
                    "duration": slicesStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        if codeMapUsage == .auto || codeMapUsage == .complete {
            let rootsByID = await Dictionary(uniqueKeysWithValues: store.rootRefs(scope: rootScope).map { ($0.id, $0) })
            for rendered in codemapPresentation.orderedEntries {
                guard !Task.isCancelled else {
                    return PromptContextEntryResolution(
                        entries: entries,
                        missingPaths: missingPaths,
                        invalidPaths: invalidPaths,
                        codemapPresentation: codemapPresentation
                    )
                }
                guard !selectedFileIDs.contains(rendered.fileID),
                      let file = await store.file(
                          rootID: rendered.rootEpoch.rootID,
                          relativePath: rendered.logicalPath.standardizedRelativePath
                      ),
                      file.id == rendered.fileID
                else { continue }
                let entry = ResolvedPromptFileEntry(
                    file: file,
                    isCodemap: true,
                    mode: .codemap,
                    loadedContent: nil,
                    rootFolderPath: rootsByID[file.rootID]?.fullPath
                )
                append(entry, to: &entries, seenAccountingIdentities: &seenAccountingIdentities)
            }
        }

        let uniqueMissingPaths = Array(Set(missingPaths)).sorted()
        let uniqueInvalidPaths = Array(Set(invalidPaths)).sorted()
        #if DEBUG
            PromptTokenRecountDiagnostics.event(
                "tokenRecount.accounting.resolveEntries.finish",
                fields: [
                    "entries": "\(entries.count)",
                    "selectedFileIDs": "\(selectedFileIDs.count)",
                    "missingPaths": "\(uniqueMissingPaths.count)",
                    "invalidPaths": "\(uniqueInvalidPaths.count)",
                    "duration": resolveStartMS.map { PromptTokenRecountDiagnostics.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        return PromptContextEntryResolution(entries: entries, missingPaths: uniqueMissingPaths, invalidPaths: uniqueInvalidPaths, codemapPresentation: codemapPresentation)
    }

    private func entriesLoadingContentIfNeeded(
        _ entries: [ResolvedPromptFileEntry],
        store: WorkspaceFileContextStore
    ) async -> [ResolvedPromptFileEntry] {
        let readRequests = entries.enumerated().compactMap { index, entry -> ResolvedEntryAccountingReadRequest? in
            guard !entry.isCodemap, entry.loadedContent == nil else { return nil }
            return ResolvedEntryAccountingReadRequest(entryIndex: index, entry: entry)
        }
        guard !readRequests.isEmpty else { return entries }

        let readResults = await withTaskGroup(
            of: ResolvedEntryAccountingReadResult.self,
            returning: [Int: ResolvedEntryAccountingReadResult].self
        ) { group in
            let concurrencyLimit = Self.selectedFileAccountingReadConcurrencyLimit
            var iterator = readRequests.makeIterator()
            var activeReads = 0
            var results: [Int: ResolvedEntryAccountingReadResult] = [:]

            func enqueueNextReadIfAvailable() {
                guard !Task.isCancelled,
                      activeReads < concurrencyLimit,
                      let request = iterator.next()
                else {
                    return
                }
                activeReads += 1
                group.addTask {
                    guard !Task.isCancelled else {
                        return ResolvedEntryAccountingReadResult(entryIndex: request.entryIndex, content: nil)
                    }
                    let content = try? await store.readContent(
                        rootID: request.entry.file.rootID,
                        relativePath: request.entry.file.standardizedRelativePath,
                        workloadClass: .promptAccounting
                    )
                    return ResolvedEntryAccountingReadResult(entryIndex: request.entryIndex, content: content)
                }
            }

            for _ in 0 ..< concurrencyLimit {
                enqueueNextReadIfAvailable()
            }

            while let result = await group.next() {
                activeReads -= 1
                results[result.entryIndex] = result
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                enqueueNextReadIfAvailable()
            }

            return results
        }
        guard !Task.isCancelled else { return entries }

        return entries.enumerated().map { index, entry in
            guard let content = readResults[index]?.content else { return entry }
            return ResolvedPromptFileEntry(
                file: entry.file,
                isCodemap: entry.isCodemap,
                lineRanges: entry.lineRanges,
                mode: entry.mode,
                loadedContent: content,
                rootFolderPath: entry.rootFolderPath,
                role: entry.role
            )
        }
    }

    private nonisolated func makeEntryMetricsSnapshot(
        from entries: [ResolvedPromptFileEntry],
        tokenResult: TokenCalculationResult
    ) -> PromptContextEntryMetricsSnapshot {
        let denominator = tokenResult.totalTokenCountFilesOnly + tokenResult.codeMapTokenCount
        let metrics = entries.compactMap { entry -> PromptContextEntryMetric? in
            guard let entryResult = tokenResult.entryResultsByFileID[entry.file.id] else { return nil }
            let percentage = denominator > 0 ? Double(entryResult.displayTokens) / Double(denominator) : 0
            return PromptContextEntryMetric(
                fileID: entry.file.id,
                standardizedFullPath: entry.file.standardizedFullPath,
                renderedDisplayPath: entryResult.renderedDisplayPath,
                renderMode: entryResult.renderMode,
                displayTokenCount: entryResult.displayTokens,
                displayPercentage: percentage,
                includedLineCount: entryResult.displayLineCount
            )
        }
        return PromptContextEntryMetricsSnapshot(totalSelectedDisplayTokens: denominator, metrics: metrics)
    }

    private func incrementalFullTokenCountsByFileID(
        for entries: [ResolvedPromptFileEntry],
        store: WorkspaceFileContextStore
    ) async -> [UUID: Int] {
        let countInputs: [(fileID: UUID, content: String)] = entries.compactMap { entry in
            guard let content = entry.loadedContent else { return nil }
            return (entry.file.id, content)
        }
        guard !countInputs.isEmpty else { return [:] }
        guard let dispositions = try? await store.tokenCounts(for: countInputs, priority: .demand) else {
            return [:]
        }
        var counts: [UUID: Int] = [:]
        counts.reserveCapacity(dispositions.count)
        for (fileID, disposition) in dispositions {
            if case let .ready(result) = disposition {
                counts[fileID] = result.tokenCount
            }
        }
        return counts
    }

    func makePromptFileEntrySnapshots(
        from entries: [ResolvedPromptFileEntry],
        codemapPresentation: WorkspaceCodemapOperationPresentation,
        filePathDisplay: FilePathDisplay = .relative,
        displayPathResolver: ((ResolvedPromptFileEntry) -> String?)? = nil,
        cachedFullTokenCountsByFileID: [UUID: Int] = [:]
    ) -> [PromptFileEntrySnapshot] {
        let hasMultipleRoots = Set(entries.map(\.file.rootID)).count > 1
        return entries.map { entry in
            let renderedDisplayPath = displayPathResolver?(entry)
                ?? selectedDisplayPath(for: entry, filePathDisplay: filePathDisplay, hasMultipleRoots: hasMultipleRoots)
            let codeMapContent: String?
            let availableCodeMapTokenCount: Int
            if let rendered = codemapPresentation.renderedEntriesByFileID[entry.file.id] {
                availableCodeMapTokenCount = rendered.tokenCount
                codeMapContent = entry.isCodemap ? rendered.text : nil
            } else {
                availableCodeMapTokenCount = 0
                codeMapContent = nil
            }
            let cachedFullTokenCount = cachedFullTokenCountsByFileID[entry.file.id]
                ?? entry.loadedContent.map(TokenCalculationService.estimateTokens(for:))
            return PromptFileEntrySnapshot(
                fileID: entry.file.id,
                relativePath: entry.file.relativePath,
                renderedDisplayPath: renderedDisplayPath,
                isCodemapRequested: entry.isCodemap,
                ranges: entry.lineRanges,
                cachedFullTokenCount: cachedFullTokenCount,
                loadedContent: entry.loadedContent,
                codeMapContent: codeMapContent,
                availableCodeMapTokenCount: availableCodeMapTokenCount
            )
        }
    }

    private nonisolated func selectedDisplayPath(
        for entry: ResolvedPromptFileEntry,
        filePathDisplay: FilePathDisplay,
        hasMultipleRoots: Bool
    ) -> String {
        if filePathDisplay == .relative {
            if hasMultipleRoots,
               let rootFolderPath = entry.rootFolderPath,
               !rootFolderPath.isEmpty
            {
                let rootFolderName = (StandardizedPath.absolute(rootFolderPath) as NSString).lastPathComponent
                return rootFolderName.isEmpty ? entry.file.relativePath : "\(rootFolderName)/\(entry.file.relativePath)"
            }
            return entry.file.relativePath
        }
        return entry.file.fullPath
    }

    private nonisolated func uniquePhysicalEntries(
        _ entries: [ResolvedPromptFileEntry]
    ) -> [ResolvedPromptFileEntry] {
        var identities = PromptContextAccountingIdentitySet()
        return entries.filter { identities.insert($0) }
    }

    private nonisolated func uniquePhysicalEntries(
        _ entries: [PromptContextResolvedContentMetricsEntry]
    ) -> [PromptContextResolvedContentMetricsEntry] {
        var identities = PromptContextAccountingIdentitySet()
        return entries.filter { entry in
            identities.insert(
                fileID: entry.fileID,
                standardizedFullPath: StandardizedPath.absolute(entry.location.resolvedFileURL.path)
            )
        }
    }

    private func append(
        _ entry: ResolvedPromptFileEntry,
        to entries: inout [ResolvedPromptFileEntry],
        seenAccountingIdentities: inout PromptContextAccountingIdentitySet
    ) {
        guard seenAccountingIdentities.insert(entry) else { return }
        entries.append(entry)
    }
}
