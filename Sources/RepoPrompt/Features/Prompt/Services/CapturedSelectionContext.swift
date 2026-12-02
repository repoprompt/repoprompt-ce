import Foundation
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Frozen copy settings for context rendering without an active window or published UI metrics.
@MainActor
struct CapturedSelectionContext {
    let codeMapsGloballyDisabled: Bool
    let config: PromptContextResolved
    let metaText: String
    let missingMeta: Bool
    let duplicatePrompt: Bool
    let onlyIncludeSelectedRoots: Bool

    func render(
        selection: StoredSelection,
        prompt: String,
        tabID: UUID,
        files: WorkspaceFileContextStore,
        lookup: WorkspaceLookupContext,
        reviewGitContext: FrozenPromptGitReviewContext,
        include: Set<String>,
        display: FilePathDisplay
    ) async throws -> ToolResultDTOs.PromptContextDTO {
        let git = AutomaticReviewGitDiffCoordinator(dependencies: .live(store: files))
        let request = PromptContextPreAssemblyRequest(
            cfg: config,
            selection: selection,
            store: files,
            lookupContext: lookup,
            filePathDisplay: display,
            onlyIncludeRootsWithSelectedFiles: onlyIncludeSelectedRoots,
            showCodeMapMarkers: !codeMapsGloballyDisabled,
            codeMapUsage: codeMapsGloballyDisabled ? CodeMapUsage.none : .auto,
            selectedGitDiffFolderPolicy: .expandFolders,
            reviewGitContext: reviewGitContext,
            sourceTabID: tabID,
            selectedGitDiffProvider: { await git.resolve($0) },
            completeGitDiffProvider: {
                let roots = await files.rootRefs(scope: lookup.rootScope.excludingWorkspaceGitData)
                guard let rootPath = reviewGitContext.completeDiffRootPath,
                      roots.contains(where: { StandardizedPath.isDescendant(rootPath, of: GitRepoRootAuthorization.canonicalPath($0.standardizedFullPath)) })
                else { return PromptContextGitDiffPolicy.unavailableCompleteGitDiffMessage }
                return await OraclePromptPackaging.resolveCompleteGitDiff(rootPath: rootPath, compareIntent: reviewGitContext.compareIntent, requiresExactRoot: true)
            }
        )
        try await PromptSelectedFileContentRequirement.awaitAppliedIngress(selection: selection, lookupContext: lookup, store: files)
        return try await PromptContextPreAssemblyService.withResolved(request) { assembly in
            func displayPath(_ entry: ResolvedPromptFileEntry) -> String {
                assembly.artifactDisplayAliases[entry.file.standardizedFullPath] ?? assembly.displayPath(for: entry) ?? entry.file.standardizedRelativePath
            }
            let blocks = PromptPackagingService.generateFileBlocksDetailed(
                files: assembly.entries,
                filePathDisplay: display,
                codemapPresentation: assembly.codemapPresentation,
                displayPathResolver: displayPath
            )
            let snapshots = await PromptContextAccountingService().makePromptFileEntrySnapshots(from: assembly.entries, codemapPresentation: assembly.codemapPresentation, filePathDisplay: display, displayPathResolver: displayPath)
            let evaluation = await TokenCalculationService().evaluatePromptEntries(snapshots)
            try Task.checkCancellation()
            let content = blocks.filter { !$0.isCodemap }.map(\.text)
            let maps = blocks.filter(\.isCodemap).map(\.text)
            let infos = assembly.entries.map { entry in
                let metric = evaluation.entryResultsByFileID[entry.file.id]
                let mode = metric?.renderMode.rawValue ?? "full"
                return ToolResultDTOs.SelectedFileInfo(
                    path: displayPath(entry),
                    tokens: metric?.displayTokens ?? 0,
                    renderMode: mode,
                    ranges: entry.lineRanges?.map(ToolResultDTOs.LineRangeDTO.init(range:)),
                    isAuto: entry.isCodemap && !assembly.physicalSelection.manualCodemapPaths.contains(entry.file.standardizedFullPath),
                    codemapOrigin: nil,
                    copyPreset: .copyProjection(renderMode: mode, usage: config.codeMapUsage, codemapTokens: metric?.codemapTokens ?? 0)
                )
            }
            let fileSlices = infos.compactMap { info in info.ranges.map { ToolResultDTOs.FileSliceDTO(path: info.path, ranges: $0) } }
            var selected = ToolResultDTOs.SelectedFilesReply.accounted(files: infos, slices: fileSlices, usage: codeMapsGloballyDisabled ? .none : .auto, copyUsage: config.codeMapUsage == .auto ? nil : config.codeMapUsage)
            selected.projectCopyPreset(includeFiles: config.includeFiles, usage: config.codeMapUsage)
            let selectedTokens = selected.totalTokens
            let userFileTokens = selected.userCopyTokens.flatMap { $0 != selectedTokens ? $0 : nil }
            let components = TokenCalculationService.calculateComponentBreakdown(
                promptText: config.includeUserPrompt ? prompt : "", selectedInstructionsText: metaText,
                fileTreeText: assembly.fileTreeContent ?? "", gitDiffText: assembly.gitDiff, metadataText: nil,
                duplicateUserInstructionsAtTop: duplicatePrompt
            )
            let missing = PromptSelectedFileContentRequirement.unavailablePaths(in: assembly) + assembly.rejectedArtifactDiagnostics
            var incomplete: [String] = []
            if !missing.isEmpty { incomplete.append("files") }
            if missingMeta { incomplete.append("meta") }
            if !codeMapsGloballyDisabled, !assembly.codemapPresentation.issues.isEmpty { incomplete.append("codemaps") }
            let accounting = ToolResultDTOs.TokenAccountingDTO(
                status: incomplete.isEmpty ? "fresh" : "incomplete",
                source: "captured_selection",
                refreshPending: false,
                incompleteComponents: incomplete.isEmpty ? nil : incomplete
            )
            var notes: [String] = []
            if !missing.isEmpty { notes.append("Unavailable selected paths: " + missing.joined(separator: ", ")) }
            if !incomplete.isEmpty { notes.append("Partial token estimate for " + incomplete.joined(separator: ", ")) }
            if let userFileTokens {
                notes.append("Your copy preset uses \(userFileTokens) file tokens. The normalized selection uses \(selectedTokens).")
            }
            let contentTokens = (selected.summary?.fullTokens ?? 0) + (selected.summary?.sliceTokens ?? 0)
            func stats(_ files: Int, _ content: Int?, _ maps: Int?) -> ToolResultDTOs.TokenStats {
                .from(breakdown: components, files: files, content: content.flatMap { $0 > 0 ? $0 : nil }, codemaps: maps.flatMap { $0 > 0 ? $0 : nil })
            }
            let scope = ToolResultDTOs.WorktreeScopeDTO.sessionBound(from: lookup.bindingProjection)
            return .init(
                prompt: include.contains("prompt") ? prompt : "",
                selection: include.contains("selection") ? selected : nil,
                fileBlocks: include.contains("files") ? content : nil,
                codeStructure: include.contains("code") && !codeMapsGloballyDisabled ? .init(fileCount: maps.count, content: maps.joined(separator: "\n\n"), worktreeScope: scope) : nil,
                fileTree: include.contains("tree") ? .init(rootsCount: assembly.roots.count, usesLegend: true, tree: assembly.fileTreeContent ?? "", note: nil, worktreeScope: scope) : nil,
                tokenStats: include.contains("tokens") ? stats(selectedTokens, contentTokens, selected.summary?.codemapTokens) : nil,
                userTokenStats: include.contains("tokens") ? userFileTokens.map { stats($0, selected.userCopyContentTokens, selected.userCopyCodemapTokens) } : nil,
                tokenStatsNote: notes.isEmpty ? nil : notes.joined(separator: ". "), tokenAccounting: accounting,
                copyPreset: nil,
                copyPresets: nil,
                worktreeScope: scope
            )
        }
    }
}

extension ToolResultDTOs.PromptContextDTO {
    func selectionReply(status: String, invalid: [String], autoEnabled: Bool) -> ToolResultDTOs.SelectionReply {
        let diagnostics = invalid + [tokenStatsNote].compactMap(\.self)
        return .init(
            files: selection?.files,
            totalTokens: selection?.totalTokens,
            status: status,
            invalidPaths: diagnostics.isEmpty ? nil : diagnostics,
            blocks: fileBlocks,
            codeStructure: codeStructure,
            fileSlices: selection?.fileSlices,
            codemapAutoEnabled: autoEnabled,
            summary: selection?.summary,
            codeMapUsage: selection?.codeMapUsage,
            userCopyCodeMapUsage: selection?.userCopyCodeMapUsage,
            userCopyTokens: selection?.userCopyTokens,
            tokenStats: tokenStats,
            tokenAccounting: tokenAccounting,
            copyPresetProjection: selection?.copyPresetProjection
        )
    }
}
