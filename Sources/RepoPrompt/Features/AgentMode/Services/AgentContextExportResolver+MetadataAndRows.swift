import CryptoKit
import Foundation
import RepoPromptAgentRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension AgentContextExportResolver {
    static func resolveMetadataOnlyWorktreeModel(
        source: AgentContextExportSource,
        filePathDisplay: FilePathDisplay,
        codeMapUsage: CodeMapUsage,
        perfRecorder: any AgentModePerfRecording,
        entryMetricsSnapshot: PromptContextEntryMetricsSnapshot?,
        accountingService: PromptContextAccountingService,
        phaseDidBeginForTesting: ResolutionPhaseDidBegin?,
        totalStartMS: Double?,
        fields startFields: [String: String]
    ) async throws -> AgentContextExportModel? {
        let startMS = AgentSelectedFilesDiagnostics(perfRecorder: perfRecorder).timestampMSIfEnabled()
        guard source.hasWorktreeBindings,
              source.worktreeBindings.count >= 1,
              metadataOnlyBindingsAreSafe(source.worktreeBindings),
              codeMapUsage == .none,
              let sessionID = source.activeAgentSessionID
        else { return nil }

        guard let projection = lightweightProjection(
            sessionID: sessionID,
            bindings: source.worktreeBindings
        ) else { return nil }

        let lookupContext = WorkspaceLookupContext(
            rootScope: projection.lookupRootScope,
            bindingProjection: projection
        )
        var rows: [AgentContextExportRow] = []
        var missingPaths: [String] = []
        var invalidPaths: [String] = []
        var seenPhysicalPaths = Set<String>()
        try checkCancellation()

        func appendMetadataRow(path: String, translatedPath: String, ranges: [LineRange]?) throws -> Bool {
            var requiresStoreFallback = false
            guard let row = metadataOnlyRow(
                originalPath: path,
                translatedPath: translatedPath,
                lineRanges: ranges,
                projection: projection,
                filePathDisplay: filePathDisplay,
                missingPaths: &missingPaths,
                invalidPaths: &invalidPaths,
                requiresStoreFallback: &requiresStoreFallback
            ) else {
                if requiresStoreFallback || metadataOnlyPathRequiresStoreFallback(translatedPath, projection: projection) {
                    return false
                }
                return true
            }
            guard let location = row.resolvedContentLocation,
                  seenPhysicalPaths.insert(location.resolvedFileURL.path).inserted
            else { return true }
            rows.append(row)
            try checkCancellation()
            return true
        }

        let selectedPaths = source.selection.selectedPaths
        for path in selectedPaths {
            try checkCancellation()
            let translatedPath = lookupContext.translateInputPath(path)
            guard try appendMetadataRow(
                path: path, translatedPath: translatedPath,
                ranges: sliceRanges(forOriginalPath: path, translatedPath: translatedPath, selection: source.selection)
            ) else { return nil }
        }

        for (path, ranges) in source.selection.slices where !ranges.isEmpty && !selectedPaths.contains(where: { normalizedSelectionKey($0) == normalizedSelectionKey(path) }) {
            try checkCancellation()
            let translatedPath = lookupContext.translateInputPath(path)
            guard try appendMetadataRow(path: path, translatedPath: translatedPath, ranges: ranges) else { return nil }
        }

        let directMetricsSnapshot: PromptContextEntryMetricsSnapshot
        if let entryMetricsSnapshot {
            directMetricsSnapshot = entryMetricsSnapshot
        } else {
            let metricEntries = rows.map { row in
                PromptContextResolvedContentMetricsEntry(
                    fileID: row.id.fileID,
                    rootID: row.rootID,
                    location: row.resolvedContentLocation!,
                    renderedDisplayPath: row.displayPath,
                    lineRanges: row.lineRanges
                )
            }
            directMetricsSnapshot = try await accountingService.calculateEntryMetricsSnapshot(
                resolvedContentEntries: metricEntries
            )
        }
        try checkCancellation()
        let selectedPhysicalRootIDs = Set(rows.map(\.rootID))
        let rootMetadata = rootMetadataByPhysicalRootID(
            for: projection,
            selectedPhysicalRootIDs: selectedPhysicalRootIDs
        )
        rows = rows.map { row in
            row.withMetricsAndRootMetadata(
                metrics: metrics(from: directMetricsSnapshot.metric(forFileID: row.id.fileID)),
                rootMetadata: rootMetadata[row.rootID]
            )
        }
        rows.sort(by: rowSort)
        try checkCancellation()
        AgentSelectedFilesDiagnostics(perfRecorder: perfRecorder).durationEvent(
            "resolver.metadataOnlyWorktreeModel",
            startMS: startMS,
            fields: [
                "rowCount": String(rows.count),
                "missingPaths": String(missingPaths.count),
                "invalidPaths": String(invalidPaths.count),
                "bindingCount": String(source.worktreeBindings.count)
            ]
        )
        var completeFields = startFields
        completeFields["rowCount"] = String(rows.count)
        completeFields["missingPaths"] = String(missingPaths.count)
        completeFields["invalidPaths"] = String(invalidPaths.count)
        completeFields["hasProjection"] = "true"
        completeFields["metadataOnly"] = "true"
        AgentSelectedFilesDiagnostics(perfRecorder: perfRecorder).durationEvent(
            "resolver.resolveModel.complete",
            startMS: totalStartMS,
            fields: completeFields
        )
        try checkCancellation()
        phaseDidBeginForTesting?(.finalModelAssembly)
        try checkCancellation()
        return AgentContextExportModel(
            source: source,
            lookupContext: lookupContext,
            rows: rows,
            totalSelectedDisplayTokens: directMetricsSnapshot.totalSelectedDisplayTokens,
            missingPaths: Array(Set(missingPaths)).sorted(),
            invalidPaths: Array(Set(invalidPaths)).sorted(),
            codemapPresentation: .empty
        )
    }

    static func codemapPresentationPlan(
        codeMapUsage: CodeMapUsage,
        selection: StoredSelection,
        store: WorkspaceFileContextStore,
        rootScope: WorkspaceLookupRootScope,
        profile: PathLocateProfile
    ) async -> AgentCodemapPresentationPlan {
        await WorkspaceCodemapPresentationIntentResolver.plan(
            codeMapUsage: codeMapUsage,
            selection: selection,
            store: store,
            rootScope: rootScope,
            profile: profile
        )
    }

    static func merging(
        _ presentation: WorkspaceCodemapOperationPresentation,
        preflightIssues: [WorkspaceCodemapOperationIssue]
    ) -> WorkspaceCodemapOperationPresentation {
        WorkspaceCodemapPresentationIntentResolver.merging(
            presentation,
            preflightIssues: preflightIssues
        )
    }

    static func makeModel(
        source: AgentContextExportSource,
        lookupContext: WorkspaceLookupContext,
        resolution: RowResolution,
        roots: [WorkspaceRootRef],
        codemapFilesByID: [UUID: WorkspaceFileRecord],
        store: WorkspaceFileContextStore,
        filePathDisplay: FilePathDisplay,
        codeMapUsage: CodeMapUsage,
        codemapPresentation: WorkspaceCodemapOperationPresentation,
        logicalRootDisplayNamesByRootID: [UUID: String],
        entryMetricsSnapshot: PromptContextEntryMetricsSnapshot?,
        phaseDidBeginForTesting: ResolutionPhaseDidBegin?
    ) async throws(CancellationError) -> AgentContextExportModel {
        var rowEntries = resolution.rows
        if codeMapUsage == .selected {
            rowEntries = rowEntries.map { rowEntry in
                guard let rendered = codemapPresentation.renderedEntriesByFileID[rowEntry.entry.file.id],
                      rendered.rootEpoch.rootID == rowEntry.entry.file.rootID
                else { return rowEntry }
                return RowResolutionEntry(
                    entry: ResolvedPromptFileEntry(
                        file: rowEntry.entry.file,
                        isCodemap: true,
                        mode: .codemap,
                        loadedContent: nil,
                        rootFolderPath: rowEntry.entry.rootFolderPath
                    ),
                    canRemove: rowEntry.canRemove,
                    removesAutomaticSourceIntent: rowEntry.removesAutomaticSourceIntent
                )
            }
        } else if codeMapUsage == .auto || codeMapUsage == .complete {
            var seenAccountingIdentities = PromptContextAccountingIdentitySet()
            for rowEntry in rowEntries {
                _ = seenAccountingIdentities.insert(rowEntry.entry)
            }
            let rootsByID = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0) })
            for rendered in codemapPresentation.orderedEntries {
                guard !resolution.selectedFileIDs.contains(rendered.fileID),
                      let file = codemapFilesByID[rendered.fileID],
                      file.rootID == rendered.rootEpoch.rootID
                else { continue }
                let rootPath = rootsByID[file.rootID]?.standardizedFullPath
                append(
                    ResolvedPromptFileEntry(
                        file: file,
                        isCodemap: true,
                        mode: .codemap,
                        loadedContent: nil,
                        rootFolderPath: rootPath
                    ),
                    canRemove: codeMapUsage == .auto,
                    removesAutomaticSourceIntent: codeMapUsage == .auto,
                    to: &rowEntries,
                    seenAccountingIdentities: &seenAccountingIdentities
                )
            }
        }
        try checkCancellation()
        phaseDidBeginForTesting?(.metricsAssembly)
        let metricsSnapshot: PromptContextEntryMetricsSnapshot = if let entryMetricsSnapshot {
            entryMetricsSnapshot
        } else {
            await PromptContextAccountingService().calculateEntryMetricsSnapshot(
                entries: rowEntries.map(\.entry),
                store: store,
                codemapPresentation: codemapPresentation,
                filePathDisplay: filePathDisplay,
                displayPathResolver: { entry in
                    displayPath(
                        for: entry,
                        roots: roots,
                        lookupContext: lookupContext,
                        logicalRootDisplayNamesByRootID: logicalRootDisplayNamesByRootID,
                        filePathDisplay: filePathDisplay
                    )
                }
            )
        }
        let selectedPhysicalRootIDs = Set(rowEntries.map(\.entry.file.rootID))
        let rootMetadata = rootMetadataByPhysicalRootID(
            roots: roots,
            lookupContext: lookupContext,
            logicalRootDisplayNamesByRootID: logicalRootDisplayNamesByRootID,
            selectedPhysicalRootIDs: selectedPhysicalRootIDs
        )
        let rows = rowEntries.map { rowEntry in
            row(
                from: rowEntry.entry,
                roots: roots,
                lookupContext: lookupContext,
                logicalRootDisplayNamesByRootID: logicalRootDisplayNamesByRootID,
                filePathDisplay: filePathDisplay,
                canRemove: rowEntry.canRemove,
                removesAutomaticSourceIntent: rowEntry.removesAutomaticSourceIntent,
                metricsSnapshot: metricsSnapshot,
                rootMetadata: rootMetadata[rowEntry.entry.file.rootID]
            )
        }.sorted(by: rowSort)
        try checkCancellation()
        phaseDidBeginForTesting?(.finalModelAssembly)
        return AgentContextExportModel(
            source: source,
            lookupContext: lookupContext,
            rows: rows,
            totalSelectedDisplayTokens: metricsSnapshot.totalSelectedDisplayTokens,
            missingPaths: logicalizedIssuePaths(
                resolution.missingPaths,
                roots: roots,
                lookupContext: lookupContext,
                logicalRootDisplayNamesByRootID: logicalRootDisplayNamesByRootID
            ),
            invalidPaths: logicalizedIssuePaths(
                resolution.invalidPaths,
                roots: roots,
                lookupContext: lookupContext,
                logicalRootDisplayNamesByRootID: logicalRootDisplayNamesByRootID
            ),
            codemapPresentation: codemapPresentation
        )
    }

    static func codemapFileRecordsByID(
        for presentation: WorkspaceCodemapOperationPresentation,
        resolution: RowResolution,
        roots: [WorkspaceRootRef],
        store: WorkspaceFileContextStore,
        codeMapUsage: CodeMapUsage
    ) async -> [UUID: WorkspaceFileRecord] {
        guard codeMapUsage == .auto || codeMapUsage == .complete else { return [:] }

        var wantedIDsByRootID: [UUID: Set<UUID>] = [:]
        for rendered in presentation.orderedEntries where !resolution.selectedFileIDs.contains(rendered.fileID) {
            wantedIDsByRootID[rendered.rootEpoch.rootID, default: []].insert(rendered.fileID)
        }
        guard !wantedIDsByRootID.isEmpty else { return [:] }

        let allowedRootIDs = Set(roots.map(\.id))
        let wantedFileCount = wantedIDsByRootID.values.reduce(0) { $0 + $1.count }
        var filesByID: [UUID: WorkspaceFileRecord] = [:]
        var skippedOutOfScopeCount = 0
        for (rootID, wantedIDs) in wantedIDsByRootID {
            guard allowedRootIDs.contains(rootID) else {
                skippedOutOfScopeCount += wantedIDs.count
                continue
            }
            for fileID in wantedIDs {
                guard let file = await store.file(id: fileID), file.rootID == rootID else { continue }
                filesByID[fileID] = file
            }
        }
        AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).event(
            "resolver.codemapFileRecords",
            fields: [
                "wantedFiles": String(wantedFileCount),
                "resolvedFiles": String(filesByID.count),
                "skippedOutOfScope": String(skippedOutOfScopeCount)
            ]
        )
        return filesByID
    }

    static func rootMetadataByPhysicalRootID(
        for projection: WorkspaceRootBindingProjection,
        selectedPhysicalRootIDs: Set<UUID>
    ) -> [UUID: RowRootMetadata] {
        let boundRoots = projection.boundRootsForMetadata
        let logicalRootPathsByPhysicalRootID = Dictionary(uniqueKeysWithValues: boundRoots.map { boundRoot in
            (boundRoot.physicalRoot.id, boundRoot.logicalRoot.standardizedFullPath)
        })
        let selectedLogicalRootPaths = Set(selectedPhysicalRootIDs.compactMap { logicalRootPathsByPhysicalRootID[$0] })
        let showRootPill = selectedLogicalRootPaths.count > 1
        return Dictionary(uniqueKeysWithValues: boundRoots.map { boundRoot in
            (
                boundRoot.physicalRoot.id,
                RowRootMetadata(
                    displayName: boundRoot.logicalRoot.name,
                    colorKey: boundRoot.logicalRoot.standardizedFullPath,
                    showPill: showRootPill
                )
            )
        })
    }

    static func rootMetadataByPhysicalRootID(
        roots: [WorkspaceRootRef],
        lookupContext: WorkspaceLookupContext,
        logicalRootDisplayNamesByRootID: [UUID: String],
        selectedPhysicalRootIDs: Set<UUID>
    ) -> [UUID: RowRootMetadata] {
        let boundRootsByPhysicalRootID = Dictionary(
            (lookupContext.bindingProjection?.boundRootsForMetadata ?? []).map { ($0.physicalRoot.id, $0) },
            uniquingKeysWith: { current, _ in current }
        )
        let logicalRootPathsByPhysicalRootID = Dictionary(uniqueKeysWithValues: roots.map { root in
            (root.id, boundRootsByPhysicalRootID[root.id]?.logicalRoot.standardizedFullPath ?? root.standardizedFullPath)
        })
        let selectedLogicalRootPaths = Set(selectedPhysicalRootIDs.compactMap { logicalRootPathsByPhysicalRootID[$0] })
        let showRootPill = selectedLogicalRootPaths.count > 1
        return Dictionary(uniqueKeysWithValues: roots.map { root in
            let boundRoot = boundRootsByPhysicalRootID[root.id]
            return (
                root.id,
                RowRootMetadata(
                    displayName: logicalRootDisplayNamesByRootID[root.id] ?? boundRoot?.logicalRoot.name ?? root.name,
                    colorKey: logicalRootPathsByPhysicalRootID[root.id] ?? root.standardizedFullPath,
                    showPill: showRootPill
                )
            )
        })
    }

    static func metrics(from metric: PromptContextEntryMetric?) -> AgentContextExportRow.Metrics {
        guard let metric else { return .unknown }
        return .known(
            tokenCount: metric.displayTokenCount,
            tokenPercentage: metric.displayPercentage,
            lineCount: metric.includedLineCount
        )
    }

    static func unavailablePresentation(
        _ issue: WorkspaceCodemapOperationIssue
    ) -> WorkspaceCodemapOperationPresentation {
        WorkspaceCodemapOperationPresentation(
            orderedEntries: [],
            coverage: .unavailable([issue]),
            issues: [issue],
            publicationReceipt: nil
        )
    }

    static func assembleClipboardContent(
        _ request: AgentContextClipboardRequest,
        codemapPresentation: WorkspaceCodemapOperationPresentation
    ) async -> String {
        let cfg = request.cfg
        let coordinator = AutomaticReviewGitDiffCoordinator()
        let preAssembly = await PromptContextPreAssemblyService.resolve(
            PromptContextPreAssemblyRequest(
                cfg: cfg,
                selection: request.source.selection,
                store: request.store,
                lookupContext: request.lookupContext,
                filePathDisplay: request.filePathDisplay,
                onlyIncludeRootsWithSelectedFiles: request.onlyIncludeRootsWithSelectedFiles,
                showCodeMapMarkers: request.showCodeMapMarkers,
                selectedGitDiffFolderPolicy: .filesOnly,
                selectedGitDiffLookupProfile: .mcpSelection,
                selectedGitDiffArtifactPolicy: .respectGitInclusion,
                reviewGitContext: request.reviewGitContext,
                selectedGitDiffProvider: { automaticRequest in
                    await coordinator.resolve(automaticRequest)
                },
                completeGitDiffProvider: {
                    await request.completeGitDiffProvider()
                }
            ),
            codemapPresentation: codemapPresentation
        )
        return await PromptPackagingService.generateClipboardContent(
            metaInstructions: request.metaInstructions,
            userInstructions: cfg.includeUserPrompt ? request.source.promptText : "",
            files: preAssembly.entries,
            fileTreeContent: preAssembly.fileTreeContent,
            gitDiff: preAssembly.gitDiff,
            includeSavedPrompts: !request.metaInstructions.isEmpty,
            includeFiles: cfg.includeFiles,
            includeUserPrompt: cfg.includeUserPrompt,
            filePathDisplay: request.filePathDisplay,
            codemapPresentation: preAssembly.codemapPresentation,
            includeDatetimeInUserInstructions: request.includeDatetimeInUserInstructions,
            promptSectionsOrder: request.promptSectionsOrder,
            disabledPromptSections: request.disabledPromptSections,
            duplicateUserInstructionsAtTop: request.duplicateUserInstructionsAtTop,
            displayPathResolver: { entry in
                preAssembly.displayPath(for: entry)
            }
        )
    }

    static func metadataOnlyBindingsAreSafe(_ bindings: [AgentSessionWorktreeBinding]) -> Bool {
        do {
            try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(bindings)
        } catch {
            return false
        }
        return bindings.allSatisfy { binding in
            guard let logicalPath = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.logicalRootPath),
                  let worktreePath = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.worktreeRootPath)
            else { return false }
            return logicalPath != worktreePath
        }
    }

    static func lightweightProjection(
        sessionID: UUID,
        bindings: [AgentSessionWorktreeBinding]
    ) -> WorkspaceRootBindingProjection? {
        guard !bindings.isEmpty else { return nil }
        let boundRoots = bindings.map { binding in
            let logicalPath = StandardizedPath.absolute((binding.logicalRootPath as NSString).expandingTildeInPath)
            let physicalPath = StandardizedPath.absolute((binding.worktreeRootPath as NSString).expandingTildeInPath)
            let logicalRoot = WorkspaceRootRef(
                id: stableUUID(namespace: "agent-selected-files-logical-root", rawValue: logicalPath),
                name: binding.logicalRootName ?? URL(fileURLWithPath: logicalPath).lastPathComponent,
                fullPath: logicalPath
            )
            let physicalRoot = WorkspaceRootRef(
                id: stableUUID(namespace: "agent-selected-files-physical-root", rawValue: physicalPath),
                name: logicalRoot.name,
                fullPath: physicalPath
            )
            return WorkspaceRootBindingProjection.BoundRoot(
                logicalRoot: logicalRoot,
                physicalRoot: physicalRoot,
                binding: binding,
                sessionRootAuthorization: nil
            )
        }
        return WorkspaceRootBindingProjection(
            sessionID: sessionID,
            boundRoots: boundRoots,
            visibleLogicalRoots: boundRoots.map(\.logicalRoot),
            lookupPhysicalRootPaths: []
        )
    }

    static func metadataOnlyRow(
        originalPath: String,
        translatedPath: String,
        lineRanges: [LineRange]?,
        projection: WorkspaceRootBindingProjection,
        filePathDisplay: FilePathDisplay,
        missingPaths: inout [String],
        invalidPaths: inout [String],
        requiresStoreFallback: inout Bool
    ) -> AgentContextExportRow? {
        let trimmed = translatedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            invalidPaths.append(originalPath)
            return nil
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        let physicalPath = StandardizedPath.absolute(expanded)
        guard let boundRoot = projection.boundRoot(containingPhysicalAbsolutePath: physicalPath) else {
            return nil
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: physicalPath, isDirectory: &isDirectory) else {
            missingPaths.append(physicalPath)
            return nil
        }
        guard !isDirectory.boolValue else { return nil }
        guard let resolvedContentLocation = safeDirectContentLocation(
            physicalPath,
            boundRoot: boundRoot
        ) else {
            requiresStoreFallback = true
            return nil
        }

        let relativePath = StandardizedPath.relative(
            String(physicalPath.dropFirst(boundRoot.physicalRoot.standardizedFullPath.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        )
        let displayPath = projection.projectedLogicalDisplayPath(
            forPhysicalPath: physicalPath,
            display: filePathDisplay
        ) ?? originalPath
        let displayName = URL(fileURLWithPath: displayPath).lastPathComponent
        let mode: PromptFileEntryMode = lineRanges?.isEmpty == false ? .sliced : .fullFile
        return AgentContextExportRow(
            id: ResolvedPromptFileEntryID(
                fileID: stableUUID(namespace: "agent-selected-files-row", rawValue: physicalPath),
                mode: mode,
                lineRanges: lineRanges
            ),
            kind: mode == .sliced ? .slices : .full,
            rootID: boundRoot.physicalRoot.id,
            relativePath: relativePath,
            displayPath: displayPath,
            displayName: displayName.isEmpty ? URL(fileURLWithPath: physicalPath).lastPathComponent : displayName,
            physicalPath: physicalPath,
            directoryDisplay: directoryDisplay(for: displayPath, fallbackRootName: boundRoot.logicalRoot.name),
            lineRanges: lineRanges,
            canRemove: true,
            resolvedContentLocation: resolvedContentLocation
        )
    }

    static func safeDirectContentLocation(
        _ physicalPath: String,
        boundRoot: WorkspaceRootBindingProjection.BoundRoot
    ) -> ResolvedFileContentLocation? {
        let resolvedRootURL = URL(
            fileURLWithPath: boundRoot.physicalRoot.standardizedFullPath,
            isDirectory: true
        ).resolvingSymlinksInPath().standardizedFileURL
        let resolvedFileURL = URL(fileURLWithPath: physicalPath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let resolvedRootPath = StandardizedPath.absolute(resolvedRootURL.path)
        let resolvedFilePath = StandardizedPath.absolute(resolvedFileURL.path)
        guard StandardizedPath.isDescendant(resolvedFilePath, of: resolvedRootPath) else {
            return nil
        }
        let relativePath = StandardizedPath.relative(
            String(resolvedFilePath.dropFirst(resolvedRootPath.count + 1))
        )
        return ResolvedFileContentLocation(
            resolvedRootURL: resolvedRootURL,
            resolvedFileURL: resolvedFileURL,
            relativePath: relativePath
        )
    }

    static func metadataOnlyPathRequiresStoreFallback(
        _ translatedPath: String,
        projection: WorkspaceRootBindingProjection
    ) -> Bool {
        let trimmed = translatedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return true }
        let physicalPath = StandardizedPath.absolute(expanded)
        guard projection.boundRoot(containingPhysicalAbsolutePath: physicalPath) != nil else { return true }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: physicalPath, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    static func sliceRanges(
        forOriginalPath originalPath: String,
        translatedPath: String,
        selection: StoredSelection
    ) -> [LineRange]? {
        let candidateKeys = [
            originalPath,
            normalizedSelectionKey(originalPath),
            translatedPath,
            normalizedSelectionKey(translatedPath)
        ]
        for key in candidateKeys {
            if let ranges = selection.slices[key], !ranges.isEmpty {
                return ranges
            }
        }
        return nil
    }

    static func stableUUID(namespace: String, rawValue: String) -> UUID {
        var digest = Array(SHA256.hash(data: Data("\(namespace)|\(rawValue)".utf8)))
        digest[6] = (digest[6] & 0x0F) | 0x50
        digest[8] = (digest[8] & 0x3F) | 0x80
        let bytes: uuid_t = (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        )
        return UUID(uuid: bytes)
    }

    static func decodeText(_ data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let unicode = String(data: data, encoding: .unicode) {
            return unicode
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func resolveRows(
        selection: StoredSelection,
        store: WorkspaceFileContextStore,
        rootScope: WorkspaceLookupRootScope,
        profile: PathLocateProfile
    ) async -> RowResolution {
        let totalStartMS = AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).timestampMSIfEnabled()
        AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).event(
            "resolver.resolveRows.start",
            fields: [
                "selectedPaths": String(selection.selectedPaths.count),
                "sliceFiles": String(selection.slices.count(where: { !$0.value.isEmpty })),
                "manualCodemapPaths": String(selection.manualCodemapPaths.count),
                "rootScope": String(describing: rootScope)
            ]
        )
        var rows: [RowResolutionEntry] = []
        var missingPaths: [String] = []
        var invalidPaths: [String] = []
        var seenAccountingIdentities = PromptContextAccountingIdentitySet()
        var selectedFileIDs = Set<UUID>()

        let selectedRequests = selection.selectedPaths.map {
            WorkspacePathLookupRequest(userPath: $0, profile: profile, rootScope: rootScope)
        }
        let selectedLookupStartMS = AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).timestampMSIfEnabled()
        let selectedLookupResults = await store.lookupSelectionPaths(selectedRequests)
        AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).durationEvent(
            "resolver.lookupSelectedPaths",
            startMS: selectedLookupStartMS,
            fields: [
                "requestCount": String(selectedRequests.count),
                "resultCount": String(selectedLookupResults.count)
            ]
        )

        var selectedPathResultsByPath = selectedLookupResults
        for path in selection.selectedPaths where selectedPathResultsByPath[path] == nil {
            if let result = await store.lookupPath(path, profile: profile, rootScope: rootScope) {
                selectedPathResultsByPath[path] = result
            }
        }
        let directlySelectedFileIDs = Set(selectedPathResultsByPath.values.compactMap { $0.file?.id })

        let orderedSlicePaths = StoredSelectionPathNormalization.orderedSlicePaths(selection.slices)
        let slicePaths = orderedSlicePaths.filter { path in
            selection.slices[path]?.isEmpty == false && selectedPathResultsByPath[path] == nil
        }
        let sliceLookupRequests = slicePaths.map {
            WorkspacePathLookupRequest(userPath: $0, profile: profile, rootScope: rootScope)
        }
        let sliceLookupStartMS = AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).timestampMSIfEnabled()
        let sliceLookupResults: [String: WorkspacePathLookupResult] = if sliceLookupRequests.isEmpty {
            [:]
        } else {
            await store.lookupSelectionPaths(sliceLookupRequests)
        }
        AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).durationEvent(
            "resolver.lookupSlicePaths",
            startMS: sliceLookupStartMS,
            fields: [
                "requestCount": String(sliceLookupRequests.count),
                "resultCount": String(sliceLookupResults.count)
            ]
        )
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

        for path in selection.selectedPaths {
            let result = selectedPathResultsByPath[path]
            guard let result else {
                if await appendDirectoryRows(
                    for: path,
                    store: store,
                    rootScope: rootScope,
                    directlySelectedFileIDs: directlySelectedFileIDs,
                    sliceRangesByFileID: sliceRangesByFileID,
                    selectedFileIDs: &selectedFileIDs,
                    rows: &rows,
                    seenAccountingIdentities: &seenAccountingIdentities
                ) {
                    continue
                }
                missingPaths.append(path)
                continue
            }

            if let file = result.file {
                appendSelectedFile(
                    file, rootPath: result.location.rootPath, ranges: sliceRangesByFileID[file.id],
                    directlySelected: true, selectedFileIDs: &selectedFileIDs,
                    rows: &rows, seenAccountingIdentities: &seenAccountingIdentities
                )
            } else if let folder = result.folder {
                let files = await store.files(inRoot: folder.rootID)
                let prefix = folder.standardizedRelativePath
                for file in files where prefix.isEmpty || file.standardizedRelativePath == prefix || file.standardizedRelativePath.hasPrefix(prefix + "/") {
                    guard !directlySelectedFileIDs.contains(file.id) else { continue }
                    appendSelectedFile(
                        file, rootPath: result.location.rootPath, ranges: sliceRangesByFileID[file.id],
                        directlySelected: false, selectedFileIDs: &selectedFileIDs,
                        rows: &rows, seenAccountingIdentities: &seenAccountingIdentities
                    )
                }
            } else {
                invalidPaths.append(path)
            }
        }

        for path in orderedSlicePaths {
            guard selection.slices[path]?.isEmpty == false else { continue }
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
            let entry = ResolvedPromptFileEntry(
                file: file,
                lineRanges: ranges,
                mode: .sliced,
                loadedContent: nil,
                rootFolderPath: result.location.rootPath
            )
            append(entry, canRemove: true, to: &rows, seenAccountingIdentities: &seenAccountingIdentities)
        }

        AgentSelectedFilesDiagnostics(perfRecorder: store.perfRecorder).durationEvent(
            "resolver.resolveRows.complete",
            startMS: totalStartMS,
            fields: [
                "rowEntries": String(rows.count),
                "selectedFileIDs": String(selectedFileIDs.count),
                "missingPaths": String(Set(missingPaths).count),
                "invalidPaths": String(Set(invalidPaths).count)
            ]
        )
        return RowResolution(
            rows: rows,
            selectedFileIDs: selectedFileIDs,
            missingPaths: Array(Set(missingPaths)).sorted(),
            invalidPaths: Array(Set(invalidPaths)).sorted()
        )
    }

    static func row(
        from entry: ResolvedPromptFileEntry,
        roots: [WorkspaceRootRef],
        lookupContext: WorkspaceLookupContext,
        logicalRootDisplayNamesByRootID: [UUID: String],
        filePathDisplay: FilePathDisplay,
        canRemove: Bool,
        removesAutomaticSourceIntent: Bool,
        metricsSnapshot: PromptContextEntryMetricsSnapshot,
        rootMetadata: RowRootMetadata?
    ) -> AgentContextExportRow {
        let displayPath = displayPath(
            for: entry,
            roots: roots,
            lookupContext: lookupContext,
            logicalRootDisplayNamesByRootID: logicalRootDisplayNamesByRootID,
            filePathDisplay: filePathDisplay
        )
        let kind: AgentContextExportRow.Kind = if entry.isCodemap {
            .codemap
        } else if entry.lineRanges?.isEmpty == false {
            .slices
        } else {
            .full
        }
        let displayName = URL(fileURLWithPath: displayPath).lastPathComponent
        let fallbackRootName = logicalRootDisplayNamesByRootID[entry.file.rootID]
        let directory = directoryDisplay(for: displayPath, fallbackRootName: fallbackRootName)
        return AgentContextExportRow(
            id: entry.id,
            kind: kind,
            rootID: entry.file.rootID,
            relativePath: entry.file.standardizedRelativePath,
            displayPath: displayPath,
            displayName: displayName.isEmpty ? entry.file.name : displayName,
            physicalPath: entry.file.standardizedFullPath,
            directoryDisplay: directory,
            lineRanges: entry.lineRanges,
            metrics: metrics(
                from: metricsSnapshot.metric(forFileID: entry.file.id)
                    ?? metricsSnapshot.metric(forStandardizedFullPath: entry.file.standardizedFullPath)
            ),
            rootDisplayName: rootMetadata?.displayName ?? fallbackRootName ?? "",
            rootColorKey: rootMetadata?.colorKey ?? entry.rootFolderPath ?? entry.file.standardizedFullPath,
            showRootPill: rootMetadata?.showPill ?? false,
            canRemove: canRemove,
            removesAutomaticSourceIntent: removesAutomaticSourceIntent
        )
    }

    static func displayPath(
        for entry: ResolvedPromptFileEntry,
        roots: [WorkspaceRootRef],
        lookupContext: WorkspaceLookupContext,
        logicalRootDisplayNamesByRootID: [UUID: String],
        filePathDisplay: FilePathDisplay
    ) -> String {
        lookupContext.logicalDisplayPath(
            for: entry.file,
            roots: roots,
            rootDisplayNamesByRootID: logicalRootDisplayNamesByRootID,
            display: filePathDisplay
        ) ?? entry.file.standardizedRelativePath
    }

    static func directoryDisplay(for displayPath: String, fallbackRootName: String?) -> String? {
        let directory = (displayPath as NSString).deletingLastPathComponent
        if directory != ".", !directory.isEmpty {
            return directory
        }
        guard let fallbackRootName, !fallbackRootName.isEmpty else { return nil }
        return fallbackRootName
    }

    static func logicalizedIssuePaths(
        _ paths: [String],
        roots: [WorkspaceRootRef],
        lookupContext: WorkspaceLookupContext,
        logicalRootDisplayNamesByRootID: [UUID: String]
    ) -> [String] {
        Array(Set(paths.map { path in
            if let projected = lookupContext.bindingProjection?.projectedLogicalDisplayPath(
                forPhysicalPath: path,
                display: .relative
            ) {
                return projected
            }
            let absolute = StandardizedPath.absolute(path)
            if path.hasPrefix("/"), let root = roots.first(where: {
                absolute == $0.standardizedFullPath || absolute.hasPrefix($0.standardizedFullPath + "/")
            }), let label = logicalRootDisplayNamesByRootID[root.id] {
                let relative = String(absolute.dropFirst(root.standardizedFullPath.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                return relative.isEmpty ? label : "\(label)/\(relative)"
            }
            return path.hasPrefix("/") ? "unmapped:\(URL(fileURLWithPath: path).lastPathComponent)" : path
        })).sorted()
    }

    static func rowSort(_ lhs: AgentContextExportRow, _ rhs: AgentContextExportRow) -> Bool {
        if lhs.metrics.tokenSortKey != rhs.metrics.tokenSortKey {
            return lhs.metrics.tokenSortKey > rhs.metrics.tokenSortKey
        }
        if lhs.kind != rhs.kind { return lhs.kind.rawValue < rhs.kind.rawValue }
        if lhs.displayName != rhs.displayName {
            return lhs.displayName.utf8.lexicographicallyPrecedes(rhs.displayName.utf8)
        }
        if lhs.displayPath != rhs.displayPath {
            return lhs.displayPath.utf8.lexicographicallyPrecedes(rhs.displayPath.utf8)
        }
        if lhs.rootID != rhs.rootID { return lhs.rootID.uuidString < rhs.rootID.uuidString }
        return lhs.id.fileID.uuidString < rhs.id.fileID.uuidString
    }

    static func appendSelectedFile(
        _ file: WorkspaceFileRecord, rootPath: String, ranges: [LineRange]?,
        directlySelected: Bool, selectedFileIDs: inout Set<UUID>,
        rows: inout [RowResolutionEntry], seenAccountingIdentities: inout PromptContextAccountingIdentitySet
    ) {
        selectedFileIDs.insert(file.id)
        let entry = ResolvedPromptFileEntry(
            file: file, lineRanges: ranges,
            mode: (ranges?.isEmpty == false) ? .sliced : .fullFile,
            loadedContent: nil, rootFolderPath: rootPath
        )
        append(
            entry, canRemove: directlySelected || ranges?.isEmpty == false,
            to: &rows, seenAccountingIdentities: &seenAccountingIdentities
        )
    }

    static func appendDirectoryRows(
        for path: String,
        store: WorkspaceFileContextStore,
        rootScope: WorkspaceLookupRootScope,
        directlySelectedFileIDs: Set<UUID>,
        sliceRangesByFileID: [UUID: [LineRange]],
        selectedFileIDs: inout Set<UUID>,
        rows: inout [RowResolutionEntry],
        seenAccountingIdentities: inout PromptContextAccountingIdentitySet
    ) async -> Bool {
        let roots = await store.rootRefs(scope: rootScope)
        var handled = false
        for root in roots {
            guard let relativePrefix = directoryRelativePrefix(path, in: root) else { continue }
            let absoluteDirectory = ((root.standardizedFullPath as NSString).appendingPathComponent(relativePrefix) as NSString).standardizingPath
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: absoluteDirectory, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            handled = true
            let files = await store.files(inRoot: root.id)
            for file in files where relativePrefix.isEmpty || file.standardizedRelativePath.hasPrefix(relativePrefix + "/") {
                guard !directlySelectedFileIDs.contains(file.id) else { continue }
                appendSelectedFile(
                    file, rootPath: root.standardizedFullPath, ranges: sliceRangesByFileID[file.id],
                    directlySelected: false, selectedFileIDs: &selectedFileIDs,
                    rows: &rows, seenAccountingIdentities: &seenAccountingIdentities
                )
            }
        }
        return handled
    }

    static func directoryRelativePrefix(_ path: String, in root: WorkspaceRootRef) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            let standardized = StandardizedPath.absolute(expanded)
            guard standardized == root.standardizedFullPath || StandardizedPath.isDescendant(standardized, of: root.standardizedFullPath) else { return nil }
            if standardized == root.standardizedFullPath { return "" }
            return StandardizedPath.relative(String(standardized.dropFirst(root.standardizedFullPath.count + 1)))
        }
        return StandardizedPath.relative(expanded)
    }

    static func append(
        _ entry: ResolvedPromptFileEntry,
        canRemove: Bool,
        removesAutomaticSourceIntent: Bool = false,
        to rows: inout [RowResolutionEntry],
        seenAccountingIdentities: inout PromptContextAccountingIdentitySet
    ) {
        guard seenAccountingIdentities.insert(entry) else { return }
        rows.append(RowResolutionEntry(
            entry: entry,
            canRemove: canRemove,
            removesAutomaticSourceIntent: removesAutomaticSourceIntent
        ))
    }

    static func physicalizedKey(_ path: String, lookupContext: WorkspaceLookupContext) -> String {
        let translated = lookupContext.translateInputPath(path)
        if translated.hasPrefix("/") {
            return StandardizedPath.absolute(translated)
        }
        return StandardizedPath.relative(translated)
    }

    static func normalizedSelectionKey(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = (trimmed as NSString).expandingTildeInPath
        return expanded.hasPrefix("/") ? StandardizedPath.absolute(expanded) : StandardizedPath.relative(expanded)
    }

    static func utf8Precedes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }
}
