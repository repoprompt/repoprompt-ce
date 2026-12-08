import CryptoKit
import Foundation
import RepoPromptAgentRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

struct AgentContextExportSource: Equatable {
    let tabID: UUID?
    let promptText: String
    let selection: StoredSelection
    let selectedMetaPromptIDs: [UUID]
    let tabName: String?
    let activeAgentSessionID: UUID?
    let worktreeBindings: [AgentSessionWorktreeBinding]

    var hasWorktreeBindings: Bool {
        activeAgentSessionID != nil && !worktreeBindings.isEmpty
    }

    var exportContextIdentity: AgentContextExportIdentity {
        AgentContextExportIdentity(
            tabID: tabID,
            selection: selection,
            activeAgentSessionID: activeAgentSessionID,
            worktreeBindingFingerprint: Self.worktreeBindingFingerprint(worktreeBindings)
        )
    }

    static func worktreeBindingFingerprint(_ bindings: [AgentSessionWorktreeBinding]) -> String {
        AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(bindings)
    }
}

struct AgentContextExportIdentity: Equatable, Hashable {
    let tabID: UUID?
    let selection: StoredSelection
    let activeAgentSessionID: UUID?
    let worktreeBindingFingerprint: String
}

struct AgentContextSelectionSummary: Equatable {
    let totalExplicitFileCount: Int
    let fullFileCount: Int
    let slicedFileCount: Int
    let codemapFileCount: Int
    let sliceRangeCount: Int

    static func filesOnly(_ count: Int) -> AgentContextSelectionSummary {
        AgentContextSelectionSummary(
            totalExplicitFileCount: count,
            fullFileCount: count,
            slicedFileCount: 0,
            codemapFileCount: 0,
            sliceRangeCount: 0
        )
    }

    var compactText: String {
        fileCountText
    }

    var headlineText: String {
        guard let sliceCountText else { return fileCountText }
        return "\(fileCountText) · \(sliceCountText)"
    }

    private var fileCountText: String {
        "\(totalExplicitFileCount) file\(totalExplicitFileCount == 1 ? "" : "s")"
    }

    private var sliceCountText: String? {
        guard sliceRangeCount > 0 else { return nil }
        return "\(sliceRangeCount) slice\(sliceRangeCount == 1 ? "" : "s")"
    }
}

struct AgentContextExportSourceBuildRequest {
    let requestedTabID: UUID?
    let activeComposeTabID: UUID?
    let activePromptText: String
    let selectionSnapshot: WorkspaceSelectionCoordinator.Snapshot?
    let composeTabs: [ComposeTabState]
    let explicitActiveAgentSessionID: UUID?
    let worktreeBindingsProvider: (UUID, UUID?) -> [AgentSessionWorktreeBinding]
}

enum AgentContextExportSourceBuilder {
    static func makeSource(_ request: AgentContextExportSourceBuildRequest) -> AgentContextExportSource {
        let resolvedTabID = request.requestedTabID
            ?? request.selectionSnapshot?.tabID
            ?? request.activeComposeTabID
        let tab = resolvedTabID.flatMap { tabID in
            request.composeTabs.first { $0.id == tabID }
        }
        let selectionSnapshotApplies = request.selectionSnapshot?.tabID == resolvedTabID
        let selection = selectionSnapshotApplies
            ? request.selectionSnapshot?.selection ?? StoredSelection()
            : tab?.selection ?? StoredSelection()
        let promptText = resolvedTabID == request.activeComposeTabID
            ? request.activePromptText
            : tab?.promptText ?? request.activePromptText
        let sessionID = request.explicitActiveAgentSessionID ?? tab?.activeAgentSessionID
        let bindings = sessionID.map { request.worktreeBindingsProvider($0, resolvedTabID) } ?? []

        return AgentContextExportSource(
            tabID: resolvedTabID,
            promptText: promptText,
            selection: selection,
            selectedMetaPromptIDs: tab?.selectedMetaPromptIDs ?? [],
            tabName: tab?.name,
            activeAgentSessionID: sessionID,
            worktreeBindings: bindings
        )
    }
}

struct AgentContextExportModel: Equatable {
    let source: AgentContextExportSource
    let lookupContext: WorkspaceLookupContext
    let rows: [AgentContextExportRow]
    let totalSelectedDisplayTokens: Int
    let missingPaths: [String]
    let invalidPaths: [String]
    let codemapPresentation: WorkspaceCodemapOperationPresentation

    var fileCount: Int {
        rows.count
    }

    var codemapCoverage: WorkspaceCodemapOperationPresentationCoverage {
        codemapPresentation.coverage
    }

    var codemapIssues: [WorkspaceCodemapOperationIssue] {
        codemapPresentation.issues
    }
}

struct AgentContextExportRow: Identifiable, Equatable {
    enum Metrics: Equatable {
        struct Known: Equatable {
            let tokenCount: Int
            let tokenPercentage: Double
            let lineCount: Int?
        }

        case unknown
        case known(Known)

        static func known(tokenCount: Int, tokenPercentage: Double, lineCount: Int?) -> Metrics {
            .known(Known(tokenCount: tokenCount, tokenPercentage: tokenPercentage, lineCount: lineCount))
        }

        var knownValues: Known? {
            guard case let .known(values) = self else { return nil }
            return values
        }

        var tokenSortKey: Int {
            knownValues?.tokenCount ?? 0
        }
    }

    enum Kind: Int, Equatable {
        case codemap = 0
        case slices = 1
        case full = 2

        var iconName: String {
            switch self {
            case .codemap: "square.grid.2x2"
            case .slices: "scissors"
            case .full: "doc.text"
            }
        }

        var badgeText: String? {
            switch self {
            case .codemap: "Codemap"
            case .slices: "Slices"
            case .full: nil
            }
        }
    }

    let id: ResolvedPromptFileEntryID
    let kind: Kind
    let rootID: UUID
    let relativePath: String
    let displayPath: String
    let displayName: String
    let physicalPath: String?
    let directoryDisplay: String?
    let lineRanges: [LineRange]?
    let metrics: Metrics
    let rootDisplayName: String
    let rootColorKey: String
    let showRootPill: Bool
    let canRemove: Bool
    let resolvedContentLocation: ResolvedFileContentLocation?
    let removesAutomaticSourceIntent: Bool

    init(
        id: ResolvedPromptFileEntryID,
        kind: Kind,
        rootID: UUID,
        relativePath: String,
        displayPath: String,
        displayName: String,
        physicalPath: String? = nil,
        directoryDisplay: String?,
        lineRanges: [LineRange]?,
        metrics: Metrics = .unknown,
        rootDisplayName: String = "",
        rootColorKey: String = "",
        showRootPill: Bool = false,
        canRemove: Bool,
        resolvedContentLocation: ResolvedFileContentLocation? = nil,
        removesAutomaticSourceIntent: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.rootID = rootID
        self.relativePath = relativePath
        self.displayPath = displayPath
        self.displayName = displayName
        self.physicalPath = physicalPath
        self.directoryDisplay = directoryDisplay
        self.lineRanges = lineRanges
        self.metrics = metrics
        self.rootDisplayName = rootDisplayName
        self.rootColorKey = rootColorKey
        self.showRootPill = showRootPill
        self.canRemove = canRemove
        self.resolvedContentLocation = resolvedContentLocation
        self.removesAutomaticSourceIntent = removesAutomaticSourceIntent
    }
}

extension AgentContextExportRow {
    enum ContentPurpose {
        case preview
        case copy
    }

    func withMetricsAndRootMetadata(
        metrics: Metrics,
        rootMetadata: AgentContextExportResolver.RowRootMetadata?
    ) -> AgentContextExportRow {
        AgentContextExportRow(
            id: id,
            kind: kind,
            rootID: rootID,
            relativePath: relativePath,
            displayPath: displayPath,
            displayName: displayName,
            physicalPath: physicalPath,
            directoryDisplay: directoryDisplay,
            lineRanges: lineRanges,
            metrics: metrics,
            rootDisplayName: rootMetadata?.displayName ?? rootDisplayName,
            rootColorKey: rootMetadata?.colorKey ?? rootColorKey,
            showRootPill: rootMetadata?.showPill ?? showRootPill,
            canRemove: canRemove,
            resolvedContentLocation: resolvedContentLocation,
            removesAutomaticSourceIntent: removesAutomaticSourceIntent
        )
    }

    func withMetrics(_ metrics: Metrics) -> AgentContextExportRow {
        withMetricsAndRootMetadata(metrics: metrics, rootMetadata: nil)
    }

    var canPromoteToFullFile: Bool {
        kind == .codemap
    }

    var canDemoteToCodemap: Bool {
        kind != .codemap
    }

    var canClearSlices: Bool {
        kind == .slices
    }
}

enum AgentContextPreviewContentPolicy {
    static let maximumBytes = 256_000
    static let maximumCharacters = 200_000

    static func boundedPreviewText(_ text: String, wasTruncated: Bool = false) -> String {
        let exceedsCharacterLimit = text.count > maximumCharacters
        guard wasTruncated || exceedsCharacterLimit else { return text }
        let preview = exceedsCharacterLimit ? String(text.prefix(maximumCharacters)) : text
        return """
        \(preview)

        … Preview truncated to avoid retaining large file content. Copy the file content for the full text.
        """
    }
}

struct AgentContextClipboardRequest {
    let cfg: PromptContextResolved
    let source: AgentContextExportSource
    let store: WorkspaceFileContextStore
    let lookupContext: WorkspaceLookupContext
    let filePathDisplay: FilePathDisplay
    let onlyIncludeRootsWithSelectedFiles: Bool
    let showCodeMapMarkers: Bool
    let metaInstructions: [MetaInstruction]
    let includeDatetimeInUserInstructions: Bool
    let promptSectionsOrder: [PromptSection]
    let disabledPromptSections: Set<PromptSection>
    let duplicateUserInstructionsAtTop: Bool
    let reviewGitContext: FrozenPromptGitReviewContext
    let completeGitDiffProvider: () async -> String
}

typealias AgentCodemapPresentationPlan = WorkspaceCodemapOperationPresentationPlan

enum AgentContextExportResolver {
    enum ResolutionPhase {
        case codemapFileRecords
        case metricsAssembly
        case finalModelAssembly
    }

    typealias ResolutionPhaseDidBegin = @Sendable (ResolutionPhase) -> Void

    static func checkCancellation() throws(CancellationError) {
        guard !Task.isCancelled else { throw CancellationError() }
    }

    struct RowResolutionEntry {
        let entry: ResolvedPromptFileEntry
        let canRemove: Bool
        let removesAutomaticSourceIntent: Bool
    }

    struct RowResolution {
        let rows: [RowResolutionEntry]
        let selectedFileIDs: Set<UUID>
        let missingPaths: [String]
        let invalidPaths: [String]
    }

    struct PresentationAuthoritySnapshot {
        let lookupContext: WorkspaceLookupContext
        let physicalSelection: StoredSelection
        let rootScope: WorkspaceLookupRootScope
        let roots: [WorkspaceRootRef]
        let logicalRootDisplayNamesByRootID: [UUID: String]
        let presentationPlan: AgentCodemapPresentationPlan
    }

    struct ModelPresentationAttempt {
        let authority: PresentationAuthoritySnapshot
        let resolution: RowResolution
    }

    struct RowRootMetadata {
        let displayName: String
        let colorKey: String
        let showPill: Bool
    }

    static func selectionSummary(for selection: StoredSelection) -> AgentContextSelectionSummary {
        let selectedFileKeys = Set(selection.selectedPaths.map(normalizedSelectionKey))
        let manualCodemapKeys = Set(selection.manualCodemapPaths.map(normalizedSelectionKey))
        var explicitFileKeys = selectedFileKeys.union(manualCodemapKeys)
        var slicedFileKeys = Set<String>()
        var sliceRangeCount = 0

        for (path, ranges) in selection.slices where !ranges.isEmpty {
            let key = normalizedSelectionKey(path)
            explicitFileKeys.insert(key)
            slicedFileKeys.insert(key)
            sliceRangeCount += ranges.count
        }

        let fullFileKeys = selectedFileKeys.subtracting(slicedFileKeys)
        let codemapFileKeys = manualCodemapKeys
            .subtracting(selectedFileKeys)
            .subtracting(slicedFileKeys)

        return AgentContextSelectionSummary(
            totalExplicitFileCount: explicitFileKeys.count,
            fullFileCount: fullFileKeys.count,
            slicedFileCount: slicedFileKeys.count,
            codemapFileCount: codemapFileKeys.count,
            sliceRangeCount: sliceRangeCount
        )
    }

    static func explicitSelectionFileCount(_ selection: StoredSelection) -> Int {
        selectionSummary(for: selection).totalExplicitFileCount
    }

    static func displayFileCount(
        resolvedModel _: AgentContextExportModel?,
        sourceSelection: StoredSelection
    ) -> Int {
        selectionSummary(for: sourceSelection).totalExplicitFileCount
    }

    static func selectionNeedsResolution(_ selection: StoredSelection, codeMapUsage: CodeMapUsage) -> Bool {
        if !selection.selectedPaths.isEmpty { return true }
        if selection.slices.contains(where: { !$0.value.isEmpty }) { return true }
        switch codeMapUsage {
        case .auto:
            return !selection.manualCodemapPaths.isEmpty
        case .complete:
            return true
        case .none, .selected:
            return false
        }
    }

    static func shouldEmitInterimFileRows(for selection: StoredSelection, codeMapUsage: CodeMapUsage) -> Bool {
        guard hasExplicitFileRows(selection) else { return false }
        switch codeMapUsage {
        case .auto:
            return selection.codemapAutoEnabled || !selection.manualCodemapPaths.isEmpty
        case .complete:
            return true
        case .none, .selected:
            return false
        }
    }

    static func hasExplicitFileRows(_ selection: StoredSelection) -> Bool {
        if !selection.selectedPaths.isEmpty { return true }
        return selection.slices.contains { !$0.value.isEmpty }
    }

    static func lookupContext(
        source: AgentContextExportSource,
        store: WorkspaceFileContextStore
    ) async -> WorkspaceLookupContext {
        let startMS = AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).timestampMSIfEnabled()
        AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).event("resolver.lookupContext.start", fields: AgentSelectedFilesDiagnostics.sourceFields(source))
        let context = await AgentWorkspaceLookupContextResolver.lookupContext(
            source: AgentWorkspaceLookupContextSource(
                activeAgentSessionID: source.activeAgentSessionID,
                worktreeBindings: source.worktreeBindings
            ),
            store: store
        )
        var fields = AgentSelectedFilesDiagnostics.sourceFields(source)
        fields["rootScope"] = String(describing: context.rootScope)
        fields["hasProjection"] = String(context.bindingProjection != nil)
        AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).durationEvent("resolver.lookupContext", startMS: startMS, fields: fields)
        return context
    }

    static func resolveModel(
        source: AgentContextExportSource,
        store: WorkspaceFileContextStore,
        filePathDisplay: FilePathDisplay,
        codeMapUsage: CodeMapUsage,
        entryMetricsSnapshot: PromptContextEntryMetricsSnapshot? = nil,
        accountingService: PromptContextAccountingService = PromptContextAccountingService(),
        presentationCoordinator: WorkspaceCodemapPresentationCoordinator? = nil,
        interimFileRowsHandler: ((AgentContextExportModel) async -> Void)? = nil,
        presentationWillBeginForTesting: (@Sendable () async throws(CancellationError) -> Void)? = nil,
        phaseDidBeginForTesting: ResolutionPhaseDidBegin? = nil
    ) async throws -> AgentContextExportModel {
        try checkCancellation()
        let totalStartMS = AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).timestampMSIfEnabled()
        var startFields = AgentSelectedFilesDiagnostics.sourceFields(source)
        startFields["filePathDisplay"] = String(describing: filePathDisplay)
        startFields["codeMapUsage"] = String(describing: codeMapUsage)
        AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).event("resolver.resolveModel.start", fields: startFields)
        guard selectionNeedsResolution(source.selection, codeMapUsage: codeMapUsage) else {
            AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).durationEvent(
                "resolver.resolveModel.fastEmpty",
                startMS: totalStartMS,
                fields: startFields
            )
            return AgentContextExportModel(
                source: source,
                lookupContext: .visibleWorkspace,
                rows: [],
                totalSelectedDisplayTokens: 0,
                missingPaths: [],
                invalidPaths: [],
                codemapPresentation: .empty
            )
        }

        if let displayModel = try await resolveMetadataOnlyWorktreeModel(
            source: source,
            filePathDisplay: filePathDisplay,
            codeMapUsage: codeMapUsage,
            perfRecorder: store.perfRecorder,
            entryMetricsSnapshot: entryMetricsSnapshot,
            accountingService: accountingService,
            phaseDidBeginForTesting: phaseDidBeginForTesting,
            totalStartMS: totalStartMS,
            fields: startFields
        ) {
            return displayModel
        }

        let lookupContext = await authoritativeLookupContext(
            source: source,
            store: store,
            fallback: .visibleWorkspace
        )
        let physicalizeStartMS = AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).timestampMSIfEnabled()
        let physicalSelection = lookupContext.physicalizeSelection(source.selection)
        var physicalizeFields = AgentSelectedFilesDiagnostics.selectionFields(physicalSelection)
        physicalizeFields["hasProjection"] = String(lookupContext.bindingProjection != nil)
        AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).durationEvent("resolver.physicalizeSelection", startMS: physicalizeStartMS, fields: physicalizeFields)

        let resolveRowsStartMS = AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).timestampMSIfEnabled()
        let resolution = await resolveRows(
            selection: physicalSelection,
            store: store,
            rootScope: lookupContext.rootScope,
            profile: .uiAssisted
        )
        AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).durationEvent(
            "resolver.resolveRows",
            startMS: resolveRowsStartMS,
            fields: [
                "rowEntries": String(resolution.rows.count),
                "missingPaths": String(resolution.missingPaths.count),
                "invalidPaths": String(resolution.invalidPaths.count)
            ]
        )

        let roots = await store.rootRefs(scope: lookupContext.rootScope)
        let logicalRootDisplayNames = await lookupContext.logicalRootDisplayNamesByRootID(store: store)
        if shouldEmitInterimFileRows(for: physicalSelection, codeMapUsage: codeMapUsage), let interimFileRowsHandler {
            let interimModel = try await makeModel(
                source: source,
                lookupContext: lookupContext,
                resolution: resolution,
                roots: roots,
                codemapFilesByID: [:],
                store: store,
                filePathDisplay: filePathDisplay,
                codeMapUsage: .none,
                codemapPresentation: .empty,
                logicalRootDisplayNamesByRootID: logicalRootDisplayNames,
                entryMetricsSnapshot: entryMetricsSnapshot ?? .empty,
                phaseDidBeginForTesting: phaseDidBeginForTesting
            )
            await interimFileRowsHandler(interimModel)
            try checkCancellation()
        }
        if codeMapUsage == .none {
            return try await makeModel(
                source: source,
                lookupContext: lookupContext,
                resolution: resolution,
                roots: roots,
                codemapFilesByID: [:],
                store: store,
                filePathDisplay: filePathDisplay,
                codeMapUsage: codeMapUsage,
                codemapPresentation: .empty,
                logicalRootDisplayNamesByRootID: logicalRootDisplayNames,
                entryMetricsSnapshot: entryMetricsSnapshot,
                phaseDidBeginForTesting: phaseDidBeginForTesting
            )
        }
        @Sendable func model(
            for attempt: ModelPresentationAttempt,
            presentation: WorkspaceCodemapOperationPresentation
        ) async throws -> AgentContextExportModel {
            let presentation = merging(
                presentation,
                preflightIssues: attempt.authority.presentationPlan.preflightIssues
            )
            let resolution = await validatedSelectedFallbackResolution(
                attempt.resolution,
                presentation: presentation,
                store: store,
                codeMapUsage: codeMapUsage
            )
            try checkCancellation()
            phaseDidBeginForTesting?(.codemapFileRecords)
            let codemapFilesByID = await codemapFileRecordsByID(
                for: presentation,
                resolution: resolution,
                roots: attempt.authority.roots,
                store: store,
                codeMapUsage: codeMapUsage
            )
            return try await makeModel(
                source: source,
                lookupContext: attempt.authority.lookupContext,
                resolution: resolution,
                roots: attempt.authority.roots,
                codemapFilesByID: codemapFilesByID,
                store: store,
                filePathDisplay: filePathDisplay,
                codeMapUsage: codeMapUsage,
                codemapPresentation: presentation,
                logicalRootDisplayNamesByRootID: attempt.authority.logicalRootDisplayNamesByRootID,
                entryMetricsSnapshot: entryMetricsSnapshot,
                phaseDidBeginForTesting: phaseDidBeginForTesting
            )
        }
        let coordinator = presentationCoordinator ?? WorkspaceCodemapPresentationCoordinator(store: store)
        do {
            try await presentationWillBeginForTesting?()
            return try await coordinator.withPresentation(
                prepareAttempt: {
                    let attempt = await modelPresentationAttempt(
                        source: source,
                        store: store,
                        codeMapUsage: codeMapUsage
                    )
                    return WorkspaceCodemapPresentationAttempt(
                        context: attempt,
                        intent: attempt.authority.presentationPlan.intent,
                        rootScope: attempt.authority.rootScope,
                        logicalRootDisplayNamesByRootID: attempt.authority.logicalRootDisplayNamesByRootID,
                        requestedCodemapCount: requestedCodemapCount(
                            for: attempt.authority.presentationPlan.intent,
                            codeMapUsage: codeMapUsage
                        )
                    )
                }
            ) { attempt, presentation in
                try await model(for: attempt, presentation: presentation)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let issue: WorkspaceCodemapOperationIssue = if Task.isCancelled || error is CancellationError {
                .cancelled
            } else {
                .coordinationUnavailable
            }
            let attempt = await modelPresentationAttempt(
                source: source,
                store: store,
                codeMapUsage: codeMapUsage
            )
            return try await model(for: attempt, presentation: unavailablePresentation(issue))
        }
    }

    static func buildClipboardContent(
        _ request: AgentContextClipboardRequest,
        presentationCoordinator: WorkspaceCodemapPresentationCoordinator? = nil
    ) async -> String {
        let coordinator = presentationCoordinator ?? WorkspaceCodemapPresentationCoordinator(store: request.store)
        do {
            return try await coordinator.withPresentation(
                prepareAttempt: {
                    let authority = await presentationAuthoritySnapshot(
                        source: request.source,
                        store: request.store,
                        codeMapUsage: request.cfg.codeMapUsage,
                        fallbackLookupContext: request.lookupContext,
                        excludingWorkspaceGitData: true
                    )
                    return WorkspaceCodemapPresentationAttempt(
                        context: authority,
                        intent: authority.presentationPlan.intent,
                        rootScope: authority.rootScope,
                        logicalRootDisplayNamesByRootID: authority.logicalRootDisplayNamesByRootID,
                        requestedCodemapCount: requestedCodemapCount(
                            for: authority.presentationPlan.intent,
                            codeMapUsage: request.cfg.codeMapUsage
                        )
                    )
                }
            ) { authority, presentation in
                await assembleClipboardContent(
                    clipboardRequest(request, lookupContext: authority.lookupContext),
                    codemapPresentation: merging(
                        presentation,
                        preflightIssues: authority.presentationPlan.preflightIssues
                    )
                )
            }
        } catch {
            let issue: WorkspaceCodemapOperationIssue = if Task.isCancelled || error is CancellationError {
                .cancelled
            } else {
                .coordinationUnavailable
            }
            let authority = await presentationAuthoritySnapshot(
                source: request.source,
                store: request.store,
                codeMapUsage: request.cfg.codeMapUsage,
                fallbackLookupContext: request.lookupContext,
                excludingWorkspaceGitData: true
            )
            return await assembleClipboardContent(
                clipboardRequest(request, lookupContext: authority.lookupContext),
                codemapPresentation: merging(
                    unavailablePresentation(issue),
                    preflightIssues: authority.presentationPlan.preflightIssues
                )
            )
        }
    }

    static func loadRowContent(
        for row: AgentContextExportRow,
        model: AgentContextExportModel,
        store: WorkspaceFileContextStore,
        purpose: AgentContextExportRow.ContentPurpose
    ) async -> String? {
        switch row.kind {
        case .codemap:
            guard let entry = model.codemapPresentation.renderedEntriesByFileID[row.id.fileID],
                  entry.rootEpoch.rootID == row.rootID,
                  !entry.text.isEmpty
            else { return nil }
            let text = entry.text
            return purpose == .preview ? AgentContextPreviewContentPolicy.boundedPreviewText(text) : text
        case .full:
            if let resolvedContentLocation = row.resolvedContentLocation {
                return await loadDirectFileContent(
                    location: resolvedContentLocation,
                    lineRanges: nil,
                    purpose: purpose
                )
            }
            if purpose == .preview {
                guard let prefix = try? await store.readContentPrefix(
                    rootID: row.rootID,
                    relativePath: row.relativePath,
                    maximumBytes: AgentContextPreviewContentPolicy.maximumBytes
                ) else {
                    return nil
                }
                return AgentContextPreviewContentPolicy.boundedPreviewText(
                    prefix.content,
                    wasTruncated: prefix.truncated
                )
            }
            return try? await store.readContent(rootID: row.rootID, relativePath: row.relativePath)
        case .slices:
            if let resolvedContentLocation = row.resolvedContentLocation {
                return await loadDirectFileContent(
                    location: resolvedContentLocation,
                    lineRanges: row.lineRanges,
                    purpose: purpose
                )
            }
            guard let content = try? await store.readContent(rootID: row.rootID, relativePath: row.relativePath) else {
                return nil
            }
            let renderedContent: String = if let ranges = row.lineRanges, !ranges.isEmpty {
                SliceAssemblyBuilder.build(from: content, ranges: ranges).combinedText
            } else {
                content
            }
            return purpose == .preview ? AgentContextPreviewContentPolicy.boundedPreviewText(renderedContent) : renderedContent
        }
    }

    static func removeRow(
        _ row: AgentContextExportRow,
        from selection: StoredSelection,
        lookupContext: WorkspaceLookupContext,
        store: WorkspaceFileContextStore
    ) async -> StoredSelection {
        let originalKeys = Array(Set(
            selection.selectedPaths + selection.manualCodemapPaths + selection.slices.keys
        ))
        let physicalKeysByOriginal = Dictionary(uniqueKeysWithValues: originalKeys.map {
            ($0, physicalizedKey($0, lookupContext: lookupContext))
        })
        let requests = Set(physicalKeysByOriginal.values).map { physical in
            WorkspacePathLookupRequest(
                userPath: physical,
                profile: .uiAssisted,
                rootScope: lookupContext.rootScope
            )
        }
        let results = await store.lookupPaths(requests)
        let targetDirectPath = row.physicalPath.map(StandardizedPath.absolute)
        let removedKeys = Set(originalKeys.filter { original in
            guard let physical = physicalKeysByOriginal[original] else { return false }
            if let targetDirectPath, StandardizedPath.absolute(physical) == targetDirectPath {
                return true
            }
            return results[physical]?.file?.id == row.id.fileID
        })
        let selectedPaths = selection.selectedPaths.filter { !removedKeys.contains($0) }
        let manualCodemapPaths = selection.manualCodemapPaths.filter { !removedKeys.contains($0) }
        let slices = selection.slices.filter { path, ranges in
            !ranges.isEmpty && !removedKeys.contains(path)
        }
        return StoredSelection(
            selectedPaths: selectedPaths,
            manualCodemapPaths: manualCodemapPaths,
            slices: slices,
            codemapAutoEnabled: row.removesAutomaticSourceIntent && removedKeys.isEmpty
                ? false
                : selection.codemapAutoEnabled
        )
    }

    static func authoritativeLookupContext(
        source: AgentContextExportSource,
        store: WorkspaceFileContextStore,
        fallback: WorkspaceLookupContext
    ) async -> WorkspaceLookupContext {
        guard source.hasWorktreeBindings else { return fallback }
        return await AgentWorkspaceLookupContextResolver.authoritativeLookupContextOrFailClosed(
            source: AgentWorkspaceLookupContextSource(
                activeAgentSessionID: source.activeAgentSessionID,
                worktreeBindings: source.worktreeBindings
            ),
            store: store
        )
    }

    static func presentationAuthoritySnapshot(
        source: AgentContextExportSource,
        store: WorkspaceFileContextStore,
        codeMapUsage: CodeMapUsage,
        fallbackLookupContext: WorkspaceLookupContext,
        excludingWorkspaceGitData: Bool
    ) async -> PresentationAuthoritySnapshot {
        let lookupContext = await authoritativeLookupContext(
            source: source,
            store: store,
            fallback: fallbackLookupContext
        )
        let physicalSelection = lookupContext.physicalizeSelection(source.selection)
        let rootScope = excludingWorkspaceGitData
            ? lookupContext.rootScope.excludingWorkspaceGitData
            : lookupContext.rootScope
        let roots = await store.rootRefs(scope: rootScope)
        let presentationPlan = await codemapPresentationPlan(
            codeMapUsage: codeMapUsage,
            selection: physicalSelection,
            store: store,
            rootScope: rootScope,
            profile: .uiAssisted
        )
        let logicalRootDisplayNamesByRootID = await lookupContext.logicalRootDisplayNamesByRootID(
            store: store
        )
        return PresentationAuthoritySnapshot(
            lookupContext: lookupContext,
            physicalSelection: physicalSelection,
            rootScope: rootScope,
            roots: roots,
            logicalRootDisplayNamesByRootID: logicalRootDisplayNamesByRootID,
            presentationPlan: presentationPlan
        )
    }

    static func modelPresentationAttempt(
        source: AgentContextExportSource,
        store: WorkspaceFileContextStore,
        codeMapUsage: CodeMapUsage
    ) async -> ModelPresentationAttempt {
        let authority = await presentationAuthoritySnapshot(
            source: source,
            store: store,
            codeMapUsage: codeMapUsage,
            fallbackLookupContext: .visibleWorkspace,
            excludingWorkspaceGitData: false
        )
        let resolution = await resolveRows(
            selection: authority.physicalSelection,
            store: store,
            rootScope: authority.rootScope,
            profile: .uiAssisted
        )
        return ModelPresentationAttempt(authority: authority, resolution: resolution)
    }

    static func requestedCodemapCount(
        for intent: WorkspaceCodemapOperationPresentationIntent,
        codeMapUsage: CodeMapUsage
    ) -> Int? {
        guard codeMapUsage == .selected else { return nil }
        guard case let .exact(fileIDs, _) = intent else { return 0 }
        return Set(fileIDs).count
    }

    static func clipboardRequest(
        _ request: AgentContextClipboardRequest,
        lookupContext: WorkspaceLookupContext
    ) -> AgentContextClipboardRequest {
        AgentContextClipboardRequest(
            cfg: request.cfg,
            source: request.source,
            store: request.store,
            lookupContext: lookupContext,
            filePathDisplay: request.filePathDisplay,
            onlyIncludeRootsWithSelectedFiles: request.onlyIncludeRootsWithSelectedFiles,
            showCodeMapMarkers: request.showCodeMapMarkers,
            metaInstructions: request.metaInstructions,
            includeDatetimeInUserInstructions: request.includeDatetimeInUserInstructions,
            promptSectionsOrder: request.promptSectionsOrder,
            disabledPromptSections: request.disabledPromptSections,
            duplicateUserInstructionsAtTop: request.duplicateUserInstructionsAtTop,
            reviewGitContext: request.reviewGitContext,
            completeGitDiffProvider: request.completeGitDiffProvider
        )
    }

    static func validatedSelectedFallbackResolution(
        _ resolution: RowResolution,
        presentation: WorkspaceCodemapOperationPresentation,
        store: WorkspaceFileContextStore,
        codeMapUsage: CodeMapUsage
    ) async -> RowResolution {
        guard codeMapUsage == .selected else { return resolution }
        guard !Task.isCancelled else {
            return cancelledSelectedFallbackResolution(resolution)
        }
        var rows: [RowResolutionEntry] = []
        rows.reserveCapacity(resolution.rows.count)
        var missingPaths = resolution.missingPaths
        for row in resolution.rows {
            let file = row.entry.file
            if let rendered = presentation.renderedEntriesByFileID[file.id],
               rendered.rootEpoch.rootID == file.rootID
            {
                rows.append(row)
                continue
            }
            do {
                guard try await store.readContent(
                    rootID: file.rootID,
                    relativePath: file.standardizedRelativePath,
                    workloadClass: .promptAccounting
                ) != nil else {
                    missingPaths.append(file.standardizedRelativePath)
                    continue
                }
                rows.append(row)
            } catch {
                if Task.isCancelled || error is CancellationError {
                    return cancelledSelectedFallbackResolution(resolution)
                }
                missingPaths.append(file.standardizedRelativePath)
            }
        }
        return RowResolution(
            rows: rows,
            selectedFileIDs: resolution.selectedFileIDs,
            missingPaths: Array(Set(missingPaths)).sorted(),
            invalidPaths: resolution.invalidPaths
        )
    }

    static func cancelledSelectedFallbackResolution(
        _ resolution: RowResolution
    ) -> RowResolution {
        RowResolution(
            rows: [],
            selectedFileIDs: resolution.selectedFileIDs,
            missingPaths: resolution.missingPaths,
            invalidPaths: resolution.invalidPaths
        )
    }

    static func loadDirectFileContent(
        location: ResolvedFileContentLocation,
        lineRanges: [LineRange]?,
        purpose: AgentContextExportRow.ContentPurpose
    ) async -> String? {
        if purpose == .preview, lineRanges?.isEmpty != false {
            return await Task.detached(priority: .userInitiated) {
                guard let file = try? FileHandle(forReadingFrom: location.resolvedFileURL) else { return nil }
                defer { try? file.close() }
                guard let data = try? file.read(upToCount: AgentContextPreviewContentPolicy.maximumBytes + 1) else {
                    return nil
                }
                let truncated = data.count > AgentContextPreviewContentPolicy.maximumBytes
                let boundedData = truncated ? data.prefix(AgentContextPreviewContentPolicy.maximumBytes) : data[...]
                let text = Self.decodeText(Data(boundedData))
                return AgentContextPreviewContentPolicy.boundedPreviewText(text, wasTruncated: truncated)
            }.value
        }
        guard let content = try? await FileSystemService.loadEntireFileContentOptimized(
            at: location,
            workloadClass: .interactiveRead
        ) else {
            return nil
        }
        let renderedContent: String = if let lineRanges, !lineRanges.isEmpty {
            SliceAssemblyBuilder.build(from: content, ranges: lineRanges).combinedText
        } else {
            content
        }
        return purpose == .preview
            ? AgentContextPreviewContentPolicy.boundedPreviewText(renderedContent)
            : renderedContent
    }

    static func removeSelectionSnapshot(_ snapshot: StoredSelection, from selection: StoredSelection) -> StoredSelection {
        let selectedSnapshotKeys = Set(snapshot.selectedPaths.map(normalizedSelectionKey))
        let manualSnapshotKeys = Set(snapshot.manualCodemapPaths.map(normalizedSelectionKey))
        let sliceSnapshotKeys = Set(snapshot.slices.keys.map(normalizedSelectionKey))
        let selectedPaths = selection.selectedPaths.filter { !selectedSnapshotKeys.contains(normalizedSelectionKey($0)) }
        let manualCodemapPaths = selection.manualCodemapPaths.filter {
            !manualSnapshotKeys.contains(normalizedSelectionKey($0))
        }
        let slices = selection.slices.filter { path, ranges in
            !ranges.isEmpty && !sliceSnapshotKeys.contains(normalizedSelectionKey(path))
        }
        return StoredSelection(
            selectedPaths: selectedPaths,
            manualCodemapPaths: manualCodemapPaths,
            slices: slices,
            codemapAutoEnabled: selection.codemapAutoEnabled
        )
    }
}
