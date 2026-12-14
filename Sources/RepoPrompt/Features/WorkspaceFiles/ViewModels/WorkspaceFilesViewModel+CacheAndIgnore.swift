import AppKit
import Combine
import Foundation
import RepoPromptDesignSystem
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
extension WorkspaceFilesViewModel {
    /// O(1) lookup for files based on absolute-path index
    func findFileByRelativePath(_ relativePath: String) -> FileViewModel? {
        findFileByRelativePath(relativePath, scope: .allLoaded)
    }

    func findFileByRelativePath(
        _ relativePath: String,
        scope: LookupRootScope
    ) -> FileViewModel? {
        let standardizedRel = StandardizedPath.relative(relativePath)
        for absPath in absolutePathCandidates(forRelativePath: standardizedRel, scope: scope) {
            if let vm = fileHierarchyIndex.filesByFullPath[absPath] {
                return vm
            }
        }
        return nil
    }

    /// O(1) lookup for folders based on absolute-path index
    func findFolderByRelativePath(_ relativePath: String) -> FolderViewModel? {
        findFolderByRelativePath(relativePath, scope: .allLoaded)
    }

    func findFolderByRelativePath(
        _ relativePath: String,
        scope: LookupRootScope
    ) -> FolderViewModel? {
        let standardizedRel = StandardizedPath.relative(relativePath)
        for absPath in absolutePathCandidates(forRelativePath: standardizedRel, scope: scope) {
            if let vm = fileHierarchyIndex.foldersByFullPath[absPath] {
                return vm
            }
        }
        return nil
    }

    /// Unchanged: direct full-path lookup for files
    func findFileByFullPath(_ fullPath: String) -> FileViewModel? {
        let key = StandardizedPath.absolute(fullPath)
        return fileHierarchyIndex.filesByFullPath[key]
    }

    func resolveWorkspaceFileForTaggedPath(_ rawPath: String) -> FileViewModel? {
        let normalizedPath = normalizeUserInputPath(rawPath)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPath.isEmpty else { return nil }

        let standardizedPath = (normalizedPath as NSString).standardizingPath
        if standardizedPath.hasPrefix("/") {
            return findFileByFullPath(standardizedPath)
        }

        if taggedPathLooksRootQualified(standardizedPath),
           let exactUnique = findFileByUniqueRelativePath(standardizedPath)
        {
            return exactUnique
        }

        if let exactRelative = findFileByRelativePath(standardizedPath) {
            return exactRelative
        }

        return findFileByUniqueRelativePath(standardizedPath)
    }

    /// Unchanged: direct full-path lookup for folders
    func findFolderByFullPath(_ fullPath: String) -> FolderViewModel? {
        let key = StandardizedPath.absolute(fullPath)
        return fileHierarchyIndex.foldersByFullPath[key]
    }

    private func findFileByUniqueRelativePath(_ path: String) -> FileViewModel? {
        let standardizedPath = StandardizedPath.relative(path)
        let matches = fileHierarchyIndex.filesByFullPath.values.filter {
            ($0.uniqueRelativePath as NSString).standardizingPath == standardizedPath
        }
        guard matches.count == 1 else { return nil }
        return matches[0]
    }

    private func taggedPathLooksRootQualified(_ path: String) -> Bool {
        guard let firstComponent = StandardizedPath.relative(path).split(separator: "/").first else {
            return false
        }
        let rootAlias = String(firstComponent)
        return visibleRootFolders.contains { $0.name == rootAlias }
    }

    @MainActor
    func findFolder(atPath path: String) -> FolderViewModel? {
        let normalized = normalizeUserInputPath(path)
        let standardized = (normalized as NSString).standardizingPath
        let isAbsolute = standardized.hasPrefix("/")
        if isAbsolute {
            return findFolderByFullPath(standardized)
        } else {
            return findFolderByRelativePath(standardized)
        }
    }

    @MainActor
    func materializeFileForUserInput(
        _ userPath: String,
        profile: PathLocateProfile = .mcpRead,
        rootScopeOverride: LookupRootScope? = nil
    ) async -> FileViewModel? {
        let trimmed = normalizeUserInputPath(userPath)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let hits = await findFiles(
            atPaths: [trimmed],
            profile: profile,
            rootScopeOverride: rootScopeOverride,
            materializeMissing: true
        )
        return hits[trimmed]
    }

    @MainActor
    func resolveFileForUserInput(
        _ userPath: String,
        profile: PathLocateProfile = .mcpRead,
        rootScopeOverride: LookupRootScope? = nil
    ) async -> FileViewModel? {
        await materializeFileForUserInput(
            userPath,
            profile: profile,
            rootScopeOverride: rootScopeOverride
        )
    }

    @MainActor
    func resolveReadableFileForUserInput(
        _ userPath: String,
        profile: PathLocateProfile = .mcpRead,
        rootScopeOverride: LookupRootScope? = nil
    ) async -> ReadableFileHandle? {
        let trimmed = normalizeUserInputPath(userPath)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if profile == .mcpRead, let explicitSystemFile = resolveExplicitSystemFile(trimmed) {
            return .workspace(explicitSystemFile)
        }

        if let workspaceFile = await resolveFileForUserInput(
            trimmed,
            profile: profile,
            rootScopeOverride: rootScopeOverride
        ) {
            return .workspace(workspaceFile)
        }

        guard trimmed.hasPrefix("/") else { return nil }
        return resolveAlwaysReadableExternalFile(atAbsolutePath: trimmed).map { .external($0) }
    }

    @MainActor
    func resolveAlwaysReadableExternalFolderDisplayPath(_ userPath: String) -> String? {
        let normalized = normalizeUserInputPath(userPath).trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.hasPrefix("/") else { return nil }
        guard isAlwaysReadableExternalPath(normalized) else { return nil }

        let absolutePath = normalizedAlwaysReadableAbsolutePath(for: normalized)
        guard isAlwaysReadableExternalPath(absolutePath) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: absolutePath, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        return AgentSupportDirectoryCatalog.displayPath(
            for: absolutePath,
            homeDirectoryURL: alwaysReadableHomeDirectoryURL
        )
    }

    @MainActor
    func displayPath(forExternalPath userPath: String) -> String {
        AgentSupportDirectoryCatalog.displayPath(
            for: normalizeUserInputPath(userPath),
            homeDirectoryURL: alwaysReadableHomeDirectoryURL
        )
    }

    @MainActor
    func isAlwaysReadableExternalPath(_ userPath: String) -> Bool {
        let normalized = normalizeUserInputPath(userPath).trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.hasPrefix("/") else { return false }
        let directories = AgentSupportDirectoryCatalog.effectiveAlwaysReadableDirectories(
            homeDirectoryURL: alwaysReadableHomeDirectoryURL
        )
        return directories.contains {
            AgentSupportDirectoryCatalog.contains(
                absolutePath: normalized,
                in: $0
            )
        }
    }

    func readAlwaysReadableExternalFile(_ file: ExternalReadableFile) async throws -> String {
        let path = file.absolutePath
        return try await Task.detached(priority: .userInitiated) {
            let url = URL(fileURLWithPath: path)
            let data = try Data(contentsOf: url)
            if let decoded = String(data: data, encoding: .utf8) {
                return decoded
            }
            if let decoded = String(data: data, encoding: .unicode) {
                return decoded
            }
            return String(decoding: data, as: UTF8.self)
        }.value
    }

    @MainActor
    private func resolveAlwaysReadableExternalFile(atAbsolutePath path: String) -> ExternalReadableFile? {
        guard isAlwaysReadableExternalPath(path) else { return nil }
        let absolutePath = normalizedAlwaysReadableAbsolutePath(for: path)
        guard isAlwaysReadableExternalPath(absolutePath) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: absolutePath, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return nil
        }
        return ExternalReadableFile(
            absolutePath: absolutePath,
            displayPath: AgentSupportDirectoryCatalog.displayPath(
                for: absolutePath,
                homeDirectoryURL: alwaysReadableHomeDirectoryURL
            )
        )
    }

    @MainActor
    private func normalizedAlwaysReadableAbsolutePath(for path: String) -> String {
        let normalized = AgentSupportDirectoryCatalog.normalizedPath(for: path)
        if FileManager.default.fileExists(atPath: normalized) {
            return AgentSupportDirectoryCatalog.normalizedPath(
                for: URL(fileURLWithPath: normalized).resolvingSymlinksInPath().standardizedFileURL.path
            )
        }
        return normalized
    }

    @MainActor
    func openFileForMarkdownLink(_ target: MarkdownFileLinkTarget) async -> Bool {
        if let file = await resolveFileForMarkdownLink(target) {
            return await file.openInDefaultApp(using: defaultApplicationOpener)
        }

        let standardizedPath = (target.normalizedPath as NSString).standardizingPath
        guard standardizedPath.hasPrefix("/") else { return false }

        let fileURL = URL(fileURLWithPath: standardizedPath)
        return await defaultApplicationOpener.open(fileURL)
    }

    @MainActor
    private func resolveFileForMarkdownLink(_ target: MarkdownFileLinkTarget) async -> FileViewModel? {
        let normalizedPath = normalizeUserInputPath(target.normalizedPath)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPath.isEmpty else { return nil }

        if let selected = resolveSelectedFileFirst(normalizedPath) {
            return selected
        }

        if normalizedPath.hasPrefix("/") {
            let standardizedPath = (normalizedPath as NSString).standardizingPath
            if let exact = findFileByFullPath(standardizedPath) {
                return exact
            }
        } else if let exact = findFileByRelativePath(normalizedPath) {
            return exact
        }

        if let matched = await resolveFileForUserInput(normalizedPath, profile: .uiAssisted) {
            return matched
        }

        guard !normalizedPath.hasPrefix("/") else { return nil }
        return await searchFallbackCandidates(for: normalizedPath).first
    }

    @MainActor
    private func resolveSelectedFileFirst(_ normalizedPath: String) -> FileViewModel? {
        let standardizedPath = (normalizedPath as NSString).standardizingPath

        if standardizedPath.hasPrefix("/") {
            if let exact = selectedFiles.first(where: { $0.standardizedFullPath == standardizedPath }) {
                return exact
            }
        } else {
            if let exactRelative = selectedFiles.first(where: { $0.standardizedRelativePath == standardizedPath }) {
                return exactRelative
            }
            if let exactUnique = selectedFiles.first(where: {
                ($0.uniqueRelativePath as NSString).standardizingPath == standardizedPath
            }) {
                return exactUnique
            }
        }

        let basename = URL(fileURLWithPath: standardizedPath).lastPathComponent
        guard !basename.isEmpty else { return nil }

        let basenameMatches = selectedFiles.filter { $0.name.caseInsensitiveCompare(basename) == .orderedSame }
        return basenameMatches.count == 1 ? basenameMatches[0] : nil
    }

    @MainActor
    private func ensureMarkdownPathSearchIndex() async {
        let generation = currentHierarchyGenerationSignature()
        guard markdownPathSearchGeneration != generation || markdownPathSearchIndex == nil else {
            return
        }

        let files = fileHierarchyIndex.filesByFullPath.values.sorted {
            $0.standardizedFullPath.localizedStandardCompare($1.standardizedFullPath) == .orderedAscending
        }

        var entries: [MarkdownPathSearchEntry] = []
        entries.reserveCapacity(files.count * 2)

        for file in files {
            let relativePath = file.standardizedRelativePath
            entries.append(MarkdownPathSearchEntry(queryPath: relativePath, fileFullPath: file.standardizedFullPath))

            let uniqueRelativePath = (file.uniqueRelativePath as NSString).standardizingPath
            if uniqueRelativePath != relativePath {
                entries.append(MarkdownPathSearchEntry(queryPath: uniqueRelativePath, fileFullPath: file.standardizedFullPath))
            }
        }

        markdownPathSearchEntries = entries
        markdownPathSearchIndex = await PathSearchIndex.build(paths: entries.map(\.queryPath))
        markdownPathSearchGeneration = generation
    }

    @MainActor
    private func searchFallbackCandidates(for normalizedPath: String) async -> [FileViewModel] {
        await ensureMarkdownPathSearchIndex()
        guard let markdownPathSearchIndex else { return [] }

        var queries: [String] = []
        let standardizedPath = (normalizedPath as NSString).standardizingPath
        if !standardizedPath.isEmpty {
            queries.append(standardizedPath)
        }

        let basename = URL(fileURLWithPath: standardizedPath).lastPathComponent
        if !basename.isEmpty, !queries.contains(basename) {
            queries.append(basename)
        }

        var bestRankByFullPath: [String: Int] = [:]
        for query in queries {
            let results = await markdownPathSearchIndex.search(query, limit: 64)
            for (rank, candidate) in results.enumerated() {
                guard candidate.index >= 0, candidate.index < markdownPathSearchEntries.count else { continue }
                let entry = markdownPathSearchEntries[candidate.index]
                let currentRank = bestRankByFullPath[entry.fileFullPath] ?? .max
                if rank < currentRank {
                    bestRankByFullPath[entry.fileFullPath] = rank
                }
            }
        }

        let selectedPaths = Set(selectedFiles.map(\.standardizedFullPath))
        let selectedRootIDs = Set(selectedFiles.map(\.rootIdentifier))
        let rankedCandidates: [(file: FileViewModel, isSelected: Bool, inSelectedRoot: Bool, rank: Int)] = bestRankByFullPath.compactMap { fullPath, rank in
            guard let file = fileHierarchyIndex.filesByFullPath[fullPath] else { return nil }
            return (
                file: file,
                isSelected: selectedPaths.contains(file.standardizedFullPath),
                inSelectedRoot: selectedRootIDs.contains(file.rootIdentifier),
                rank: rank
            )
        }

        return rankedCandidates
            .sorted { lhs, rhs in
                if lhs.isSelected != rhs.isSelected {
                    return lhs.isSelected && !rhs.isSelected
                }
                if lhs.inSelectedRoot != rhs.inSelectedRoot {
                    return lhs.inSelectedRoot && !rhs.inSelectedRoot
                }
                if lhs.rank != rhs.rank {
                    return lhs.rank < rhs.rank
                }
                return lhs.file.standardizedFullPath.localizedStandardCompare(rhs.file.standardizedFullPath) == .orderedAscending
            }
            .map(\.file)
    }

    @MainActor
    func resolveFolderForUserInput(
        _ userPath: String,
        rootScope: LookupRootScope = .visibleWorkspace
    ) -> FolderViewModel? {
        resolveFolderInput(userPath, rootScope: rootScope).folder
    }

    @MainActor
    func resolveFolderInput(
        _ path: String,
        rootScope: LookupRootScope = .visibleWorkspace
    ) -> (folder: FolderViewModel?, displayPath: String?, issue: PathResolutionIssue?) {
        let normalized = normalizeUserInputPath(path)
        let cleaned = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return (nil, nil, .emptyInput) }

        if let explicitResolution = resolveExplicitSystemPath(cleaned),
           let folder = findFolderByFullPath(explicitResolution.standardizedAbsolutePath)
        {
            return (folder, mcpDisplayPath(for: folder), nil)
        }

        if let issue = exactPathResolutionIssue(for: cleaned, kind: .folder, rootScope: rootScope) {
            return (nil, nil, issue)
        }

        if cleaned.hasPrefix("/") {
            let standardized = (cleaned as NSString).standardizingPath
            if let folder = findFolderByFullPath(standardized) {
                return (folder, clientDisplayPath(for: folder), nil)
            }
            if let aliasResolution = resolveLeadingSlashRootAlias(from: standardized, requireRemainder: false) {
                switch aliasResolution {
                case let .bareRoot(root, _):
                    if let folder = rootFolders.first(where: { $0.id == root.id }) {
                        return (folder, clientDisplayPath(root: root, relativePath: ""), nil)
                    }
                case let .prefixed(root, _, remainder):
                    let abs = ((root.standardizedFullPath as NSString).appendingPathComponent(remainder) as NSString).standardizingPath
                    if let folder = findFolderByFullPath(abs) {
                        return (folder, clientDisplayPath(root: root, relativePath: folder.relativePath), nil)
                    }
                case let .ambiguous(alias, matchingRoots):
                    return (nil, nil, .ambiguousAlias(alias: alias, matchingRoots: matchingRoots))
                case .notAliasPrefixed:
                    break
                }
            }
            let absoluteIssue = unmatchedAbsolutePathIssue(for: standardized, rawInput: path)
            switch absoluteIssue {
            case .pathOutsideWorkspace:
                return (nil, nil, absoluteIssue)
            case .ambiguousAlias, .unresolved, .unsupportedPseudoAbsoluteAlias:
                break
            default:
                break
            }
        }

        switch resolveVisibleRootAlias(cleaned, requireRemainder: false, disambiguateRealSubpath: false) {
        case let .bareRoot(root, _):
            if let folder = rootFolders.first(where: { $0.id == root.id }) {
                return (folder, clientDisplayPath(root: root, relativePath: ""), nil)
            }
        case let .prefixed(root, _, remainder):
            let abs = ((root.standardizedFullPath as NSString).appendingPathComponent(remainder) as NSString).standardizingPath
            if let folder = findFolderByFullPath(abs) {
                return (folder, clientDisplayPath(root: root, relativePath: folder.relativePath), nil)
            }
            let literalMatches = literalRelativeFolderMatches(for: cleaned)
            if literalMatches.count == 1, let folder = literalMatches.first {
                return (folder, clientDisplayPath(for: folder), nil)
            }
        case let .ambiguous(alias, matchingRoots):
            return (nil, nil, .ambiguousAlias(alias: alias, matchingRoots: matchingRoots))
        case .notAliasPrefixed:
            break
        }

        if let folder = findFolderByRelativePath(cleaned, scope: rootScope) {
            return (folder, mcpDisplayPath(for: folder), nil)
        }

        return (nil, nil, nil)
    }

    @MainActor
    func resolveFilesForFolderInput(
        _ path: String,
        rootScope: LookupRootScope = .visibleWorkspace
    ) async -> FolderInputResolution {
        let direct = resolveFolderInput(path, rootScope: rootScope)
        if let folder = direct.folder {
            return FolderInputResolution(
                files: getFilesRecursively(under: folder),
                handled: true,
                displayPath: direct.displayPath,
                issue: nil
            )
        }
        if let issue = direct.issue {
            return FolderInputResolution(files: [], handled: false, displayPath: nil, issue: issue)
        }

        let cleaned = normalizeUserInputPath(path).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return FolderInputResolution(files: [], handled: false, displayPath: nil, issue: .emptyInput)
        }

        if let issue = exactPathResolutionIssue(for: cleaned, kind: .folder, rootScope: rootScope) {
            return FolderInputResolution(files: [], handled: false, displayPath: nil, issue: issue)
        }

        if let loc = await pathLocation(
            cleaned,
            exactMatchOnly: false,
            profile: .mcpSelection,
            rootScopeOverride: rootScope
        ),
            let folder = resolveFolder(at: loc)
        {
            return FolderInputResolution(
                files: getFilesRecursively(under: folder),
                handled: true,
                displayPath: mcpDisplayPath(for: folder),
                issue: nil
            )
        }

        return FolderInputResolution(files: [], handled: false, displayPath: nil, issue: .unresolved(input: path))
    }

    @MainActor
    func applyCodemapOnlySelection(paths: [String]) async {
        guard !paths.isEmpty else { return }

        for raw in paths {
            if let file = await resolveFileForUserInput(raw) {
                setFileAsCodemap(file)
                continue
            }
            let folderResolution = await resolveFilesForFolderInput(raw, rootScope: .visibleWorkspace)
            if folderResolution.handled {
                for file in folderResolution.files {
                    let fileExtension = (file.name as NSString).pathExtension
                    if SyntaxManager.supportsCodeMap(fileExtension: fileExtension) {
                        setFileAsCodemap(file)
                    }
                }
            }
        }
    }
}

@MainActor
extension WorkspaceFilesViewModel {
    /// Appends `fullPath` (converted to a root-relative path) to the owning
    /// folder’s **.repo_ignore** file, creating it when necessary.
    /// The operation is carried out by the workspace file context store;
    /// the UI layer never touches the file-system directly.
    @MainActor
    func ignorePath(fullPath: String, isDirectory: Bool) async {
        let standardizedFullPath = StandardizedPath.absolute(fullPath)

        // (1) Find the *deepest* root that owns this path
        guard let root = rootFolders
            .filter({ StandardizedPath.isDescendant(standardizedFullPath, of: $0.standardizedFullPath) })
            .sorted(by: { $0.standardizedFullPath.count > $1.standardizedFullPath.count })
            .first
        else { return }

        let rel = StandardizedPath.relative(
            String(standardizedFullPath.dropFirst(root.standardizedFullPath.count))
        )

        // If empty, user tried to ignore the root itself – bail out
        guard !rel.isEmpty else { return }

        let finalLine = isDirectory ? rel + "/" : rel
        let svcRelPath = ".repo_ignore"

        let rootKey = root.standardizedFullPath
        guard let workspaceRoot = workspaceFileContextRootsByRootKey[rootKey] else { return }

        do {
            let ignoreExists = try await workspaceFileContextStore.fileExistsOnDisk(rootID: workspaceRoot.id, relativePath: svcRelPath)

            if ignoreExists {
                // Read current content (might be nil for binary / empty)
                let existing = try await (workspaceFileContextStore.readContent(rootID: workspaceRoot.id, relativePath: svcRelPath)) ?? ""
                // Check duplication
                let alreadyPresent = existing
                    .components(separatedBy: .newlines)
                    .contains { $0.trimmingCharacters(in: .whitespaces) == finalLine }

                if alreadyPresent { return } // nothing to do

                let needsNL = existing.isEmpty ? "" :
                    (existing.hasSuffix("\n") ? "" : "\n")

                let newContent = existing + needsNL + finalLine + "\n"
                try await workspaceFileContextStore.editFile(rootID: workspaceRoot.id, relativePath: svcRelPath, newContent: newContent)

            } else {
                let newContent = finalLine + "\n"
                try await workspaceFileContextStore.createFile(rootID: workspaceRoot.id, relativePath: svcRelPath, content: newContent)
            }

            // Refresh ignore rules for this root immediately through the store-owned service.
            try await workspaceFileContextStore.refreshIgnoreRules(rootID: workspaceRoot.id)
            // Let the rest of the app know something changed
            requestRefresh()

        } catch {
            print("Failed to update .repo_ignore – \(error)")
        }
    }

    @MainActor
    func registerSliceRebaseTask(
        fullPath: String,
        operation: @escaping @MainActor (UUID) async -> Void
    ) {
        let replaced = sliceRebaseTasksByFullPath[fullPath] != nil
        sliceRebaseTasksByFullPath[fullPath]?.cancel()
        sliceRebaseCommitTasksByFullPath[fullPath]?.cancel()

        let taskID = UUID()
        sliceRebaseTaskIDsByFullPath[fullPath] = taskID
        sliceRebaseRegistrationGenerationByFullPath[fullPath, default: 0] &+= 1
        #if DEBUG
            MCPApplyEditsRebaseProbeRecorder.recordRebaseRegistration(
                fullPath: fullPath,
                replaced: replaced,
                generation: sliceRebaseRegistrationGenerationByFullPath[fullPath, default: 0]
            )
        #endif

        let task = Task { @MainActor [weak self] in
            #if DEBUG
                MCPApplyEditsRebaseProbeRecorder.recordRebaseTaskStart(fullPath: fullPath)
            #endif
            defer {
                #if DEBUG
                    MCPApplyEditsRebaseProbeRecorder.recordRebaseCompletion(
                        fullPath: fullPath,
                        cancelled: Task.isCancelled
                    )
                #endif
                if let self,
                   self.sliceRebaseTaskIDsByFullPath[fullPath] == taskID
                {
                    self.sliceRebaseTasksByFullPath.removeValue(forKey: fullPath)
                    self.sliceRebaseTaskIDsByFullPath.removeValue(forKey: fullPath)
                }
            }
            await operation(taskID)
        }
        sliceRebaseTasksByFullPath[fullPath] = task
    }

    @MainActor
    func trustworthySliceRebaseSourceSnapshot(for file: FileViewModel) async -> SliceRebaseSourceSnapshot? {
        let snapshot = await file.cachedContentSnapshot()
        guard snapshot.isFresh, let content = snapshot.content else { return nil }
        return SliceRebaseSourceSnapshot(
            text: content,
            modificationTime: snapshot.modificationDate.timeIntervalSince1970
        )
    }

    @MainActor
    func scheduleSliceRebaseForModifiedFile(
        _ file: FileViewModel,
        relativePath: String,
        sourceSnapshot: SliceRebaseSourceSnapshot?
    ) {
        let fullPath = file.standardizedFullPath
        let shouldSchedule = shouldScheduleSliceRebase(for: file, fullPath: fullPath)
        #if DEBUG
            MCPApplyEditsRebaseProbeRecorder.recordRebaseScheduleDecision(
                fileID: file.id,
                fullPath: fullPath,
                relativePath: relativePath,
                shouldSchedule: shouldSchedule
            )
        #endif
        guard shouldSchedule else { return }

        if sliceRebaseSourceSnapshotByFullPath[fullPath] == nil, let sourceSnapshot {
            sliceRebaseSourceSnapshotByFullPath[fullPath] = sourceSnapshot
        }

        registerSliceRebaseTask(fullPath: fullPath) { [weak self, weak file] taskID in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, let file, !Task.isCancelled else { return }
            if let commitTask = sliceRebaseCommitTasksByFullPath[fullPath] {
                await commitTask.value
            }
            guard !Task.isCancelled, sliceRebaseTaskIDsByFullPath[fullPath] == taskID else { return }
            let hasSlices = await hasAnySlicesForFile(file)
            guard !Task.isCancelled else { return }
            guard sliceRebaseTaskIDsByFullPath[fullPath] == taskID else {
                #if DEBUG
                    MCPApplyEditsRebaseProbeRecorder.recordRebaseStaleExit(fullPath: fullPath)
                #endif
                return
            }
            #if DEBUG
                MCPApplyEditsRebaseProbeRecorder.recordRebaseExecution(
                    fullPath: fullPath,
                    generation: sliceRebaseRegistrationGenerationByFullPath[fullPath, default: 0]
                )
            #endif
            guard hasSlices else {
                noSlicesKnownRevisionByFullPath[fullPath] = partitionSliceSaveRevision
                sliceRebaseSourceSnapshotByFullPath.removeValue(forKey: fullPath)
                return
            }
            noSlicesKnownRevisionByFullPath.removeValue(forKey: fullPath)
            let retainedSourceSnapshot = sliceRebaseSourceSnapshotByFullPath[fullPath]
            let registrationGeneration = sliceRebaseRegistrationGenerationByFullPath[fullPath, default: 0]
            await rebaseSlicesForModifiedFile(
                file,
                relativePath: relativePath,
                sourceSnapshot: retainedSourceSnapshot,
                expectedTaskID: taskID,
                expectedRegistrationGeneration: registrationGeneration
            )
        }
    }

    #if DEBUG
        @MainActor
        struct HiddenSessionSliceRebaseDebugSnapshot: Equatable {
            let handledGeneration: UInt64
            let registrationGeneration: UInt64
            let hasPendingTask: Bool
            let hasSourceSnapshot: Bool
            let hasLifetimeMapping: Bool
        }

        func hiddenSessionSliceRebaseDebugSnapshotForTesting(
            fullPath: String,
            rootID: UUID,
            rootLifetimeID: UUID
        ) -> HiddenSessionSliceRebaseDebugSnapshot {
            let standardized = StandardizedPath.absolute(fullPath)
            let key = HiddenSessionRootLifetimeKey(rootID: rootID, rootLifetimeID: rootLifetimeID)
            return HiddenSessionSliceRebaseDebugSnapshot(
                handledGeneration: hiddenSessionHandledGenerationByRootLifetime[key] ?? 0,
                registrationGeneration: sliceRebaseRegistrationGenerationByFullPath[standardized, default: 0],
                hasPendingTask: sliceRebaseTasksByFullPath[standardized] != nil,
                hasSourceSnapshot: sliceRebaseSourceSnapshotByFullPath[standardized] != nil,
                hasLifetimeMapping: hiddenSessionRootLifetimeByPhysicalPath[standardized] == key
            )
        }

        func debugRegisterSliceRebaseTask(
            fullPath: String,
            operation: @escaping @MainActor () async -> Void
        ) {
            guard let standardizedFullPath = StoredSelectionPathNormalization.standardizedPath(fullPath) else { return }
            registerSliceRebaseTask(fullPath: standardizedFullPath) { _ in
                await operation()
            }
        }
    #endif

    /// Waits for pending slice-rebase tasks that affect currently selected files.
    /// Used by selection/reporting paths so line-range metadata reflects post-edit rebases.
    @MainActor
    func waitForPendingSliceRebasesAffectingSelection() async {
        let selectedFullPaths = Set(selectedFiles.map(\.standardizedFullPath))
        await waitForPendingSliceRebases(affectingFullPaths: selectedFullPaths)
    }

    /// Waits for currently pending slice-rebase work, then captures the exact path set whose
    /// quiescence must be revalidated before authoritative selection verification completes.
    @MainActor
    func waitForPendingSliceRebasesAndCaptureFence(
        affectingCandidatePaths candidatePaths: [String]
    ) async -> WorkspaceSliceRebaseFence {
        let unresolvedAppliedIndexPaths = await waitForAppliedIndexConsumers(
            affectingCandidatePaths: candidatePaths
        )
        let normalized = normalizedFullPathsForSliceRebaseWait(from: candidatePaths)
        await waitForPendingSliceRebases(affectingFullPaths: normalized.fullPaths)
        return WorkspaceSliceRebaseFence(
            registrationGenerationsByFullPath: Dictionary(uniqueKeysWithValues: normalized.fullPaths.map {
                ($0, sliceRebaseRegistrationGenerationByFullPath[$0, default: 0])
            }),
            unresolvedCandidatePaths: normalized.unresolved.union(unresolvedAppliedIndexPaths)
        )
    }

    @MainActor
    func isSliceRebaseFenceCurrent(_ fence: WorkspaceSliceRebaseFence) -> Bool {
        guard fence.unresolvedCandidatePaths.isEmpty else { return false }
        return fence.registrationGenerationsByFullPath.allSatisfy { fullPath, capturedGeneration in
            sliceRebaseTasksByFullPath[fullPath] == nil
                && sliceRebaseRegistrationGenerationByFullPath[fullPath, default: 0] == capturedGeneration
        }
    }

    @MainActor
    private func waitForAppliedIndexConsumers(
        affectingCandidatePaths candidatePaths: [String]
    ) async -> Set<String> {
        var required: [(fullPath: String, state: WorkspaceSliceRebasePathState)] = []
        for rawPath in candidatePaths {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("/"),
                  let state = await workspaceFileContextStore.sliceRebasePathState(fullPath: trimmed),
                  state.appliedIndexGeneration > 0
            else { continue }
            required.append((StandardizedPath.absolute(trimmed), state))
        }
        guard !required.isEmpty else { return [] }

        let isCaughtUp: (WorkspaceSliceRebasePathState) -> Bool = { state in
            switch state.rootKind {
            case .sessionWorktree:
                self.hiddenSessionHandledGenerationByRootLifetime[
                    HiddenSessionRootLifetimeKey(
                        rootID: state.rootID,
                        rootLifetimeID: state.rootLifetimeID
                    ),
                    default: 0
                ] >= state.appliedIndexGeneration
            default:
                self.appliedIndexProjectionHandledGenerationByRootID[state.rootID, default: 0]
                    >= state.appliedIndexGeneration
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            if required.allSatisfy({ isCaughtUp($0.state) }) { return [] }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return Set(required.compactMap { isCaughtUp($0.state) ? nil : $0.fullPath })
    }

    @MainActor
    private func waitForPendingSliceRebases(affectingFullPaths fullPaths: Set<String>) async {
        guard !fullPaths.isEmpty else { return }
        for _ in 0 ..< 3 {
            let pending = sliceRebaseTasksByFullPath.compactMap { path, task -> Task<Void, Never>? in
                fullPaths.contains(path) ? task : nil
            }
            guard !pending.isEmpty else { return }

            for task in pending {
                await task.value
            }
            await Task.yield()
        }
    }

    @MainActor
    private func normalizedFullPathsForSliceRebaseWait(
        from candidatePaths: [String]
    ) -> (fullPaths: Set<String>, unresolved: Set<String>) {
        var fullPaths: Set<String> = []
        var unresolved: Set<String> = []
        for raw in candidatePaths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let standardized = (trimmed as NSString).standardizingPath

            if standardized.hasPrefix("/") {
                fullPaths.insert(standardized)
                continue
            }

            if let file = findFileByRelativePath(standardized) {
                fullPaths.insert(file.standardizedFullPath)
                continue
            }

            if let full = findFullPath(for: standardized) {
                fullPaths.insert((full as NSString).standardizingPath)
            } else {
                unresolved.insert(standardized)
            }
        }
        return (fullPaths, unresolved)
    }

    @MainActor
    private func shouldScheduleSliceRebase(for file: FileViewModel, fullPath: String) -> Bool {
        if hasLikelySlicesForFile(file) {
            return true
        }

        // Conservative skip: only skip when this exact file was already confirmed
        // as "no slices" and no partition save has happened since.
        if noSlicesKnownRevisionByFullPath[fullPath] == partitionSliceSaveRevision {
            return false
        }
        return true
    }

    @MainActor
    private func scopesForSliceRebase(workspaceID: UUID) -> [PartitionScope] {
        var scopes: [PartitionScope] = []

        if let activeScope = try? currentPartitionScope() {
            scopes.append(activeScope)
        }
        scopes.append(PartitionScope(workspaceID: workspaceID))
        if let tabs = workspaceManager?.activeWorkspace?.composeTabs {
            for tab in tabs {
                scopes.append(PartitionScope(workspaceID: workspaceID, tabID: tab.id))
            }
        }

        var deduped: [PartitionScope] = []
        for scope in scopes where !deduped.contains(where: { $0 == scope }) {
            deduped.append(scope)
        }
        return deduped
    }

    @MainActor
    private func hasLikelySlicesForFile(_ file: FileViewModel) -> Bool {
        let rootKey = file.standardizedRootFolderPath
        let relKey = file.standardizedRelativePath
        let fullPath = file.standardizedFullPath

        if let inMemory = currentSlicesByRoot[rootKey]?[relKey], !inMemory.ranges.isEmpty {
            return true
        }

        if let tabs = workspaceManager?.activeWorkspace?.composeTabs {
            for tab in tabs {
                if let slices = tab.selection.slices.first(where: { (($0.key as NSString).standardizingPath) == fullPath })?.value,
                   !slices.isEmpty
                {
                    return true
                }
            }
        }

        return false
    }

    @MainActor
    private func hasAnySlicesForFile(_ file: FileViewModel) async -> Bool {
        if hasLikelySlicesForFile(file) {
            return true
        }

        guard let workspaceID = currentWorkspaceID else { return false }
        let rootKey = file.standardizedRootFolderPath
        let relKey = file.standardizedRelativePath

        for scope in scopesForSliceRebase(workspaceID: workspaceID) {
            guard !Task.isCancelled else { return false }
            let data = await selectionSliceCoordinator.loadSlices(forRootPath: rootKey, scope: scope)
            if let stored = data[relKey], !stored.ranges.isEmpty {
                return true
            }
        }

        return false
    }

    @MainActor
    private func rebaseSlicesForModifiedFile(
        _ file: FileViewModel,
        relativePath: String,
        sourceSnapshot: SliceRebaseSourceSnapshot?,
        expectedTaskID: UUID,
        expectedRegistrationGeneration: UInt64
    ) async {
        guard let workspaceID = currentWorkspaceID else { return }

        let rootKey = file.standardizedRootFolderPath
        let relKey = file.standardizedRelativePath
        let fullPath = file.standardizedFullPath
        guard let workspaceRoot = workspaceFileContextRootsByRootKey[rootKey],
              await isSliceRebaseCurrent(
                  workspaceID: workspaceID,
                  rootID: workspaceRoot.id,
                  relativePath: relKey,
                  fullPath: fullPath,
                  fileID: file.id,
                  taskID: expectedTaskID,
                  registrationGeneration: expectedRegistrationGeneration
              )
        else { return }
        let activeScope = try? currentPartitionScope()

        let readStartedMS = ProcessInfo.processInfo.systemUptime * 1000
        let loadedSnapshot = await stableSliceRebaseSnapshot(
            rootID: workspaceRoot.id,
            relativePath: relativePath
        )
        #if DEBUG
            MCPApplyEditsRebaseProbeRecorder.recordFullFileRead(
                fullPath: fullPath,
                durationMS: ProcessInfo.processInfo.systemUptime * 1000 - readStartedMS
            )
        #endif
        guard let loadedSnapshot,
              await isSliceRebaseCurrent(
                  workspaceID: workspaceID,
                  rootID: workspaceRoot.id,
                  relativePath: relKey,
                  fullPath: fullPath,
                  fileID: file.id,
                  taskID: expectedTaskID,
                  registrationGeneration: expectedRegistrationGeneration
              )
        else { return }

        var partitionCommits: [SlicePartitionRebaseCommit] = []
        var encounteredStalePartition = false

        for scope in scopesForSliceRebase(workspaceID: workspaceID) {
            guard await isSliceRebaseCurrent(
                workspaceID: workspaceID,
                rootID: workspaceRoot.id,
                relativePath: relKey,
                fullPath: fullPath,
                fileID: file.id,
                taskID: expectedTaskID,
                registrationGeneration: expectedRegistrationGeneration
            ) else { return }
            #if DEBUG
                MCPApplyEditsRebaseProbeRecorder.recordPartitionInspection(fullPath: fullPath)
            #endif
            let data = await selectionSliceCoordinator.loadSlices(forRootPath: rootKey, scope: scope)
            guard let stored = data[relKey], !stored.ranges.isEmpty else { continue }

            let oldText = sliceRebaseSourceText(
                sourceSnapshot: sourceSnapshot,
                stored: stored,
                currentText: loadedSnapshot.text
            )
            let computed = await Self.computeSliceRebaseConsumer(
                oldText: oldText,
                newText: loadedSnapshot.text,
                stored: stored,
                fullPath: fullPath,
                scope: "partition"
            )
            guard await isSliceRebaseCurrent(
                workspaceID: workspaceID,
                rootID: workspaceRoot.id,
                relativePath: relKey,
                fullPath: fullPath,
                fileID: file.id,
                taskID: expectedTaskID,
                registrationGeneration: expectedRegistrationGeneration
            ) else { return }
            if computed.isStale {
                encounteredStalePartition = true
                continue
            }
            guard computed.ranges != stored.ranges || computed.anchors != stored.anchors else { continue }
            partitionCommits.append(SlicePartitionRebaseCommit(
                scope: scope,
                ranges: computed.ranges,
                anchors: computed.anchors,
                expectedStoredSlices: stored
            ))
        }

        await beginSliceRebaseCommit(
            workspaceID: workspaceID,
            rootID: workspaceRoot.id,
            fileID: file.id,
            taskID: expectedTaskID,
            registrationGeneration: expectedRegistrationGeneration,
            fullPath: fullPath,
            rootKey: rootKey,
            relativePath: relKey,
            activeScope: activeScope,
            partitionCommits: partitionCommits,
            sourceSnapshot: sourceSnapshot,
            loadedSnapshot: loadedSnapshot,
            encounteredStalePartition: encounteredStalePartition
        )
    }

    func sliceRebaseSourceText(
        sourceSnapshot: SliceRebaseSourceSnapshot?,
        stored: PartitionStore.StoredSlices,
        currentText: String
    ) -> String {
        guard let sourceSnapshot else { return currentText }
        let storedVersionMatches = stored.fileModificationTime.map {
            abs($0 - sourceSnapshot.modificationTime) <= Self.sliceTimestampTolerance
        } ?? false
        return storedVersionMatches ? sourceSnapshot.text : currentText
    }

    nonisolated static func computeSliceRebaseConsumer(
        oldText: String,
        newText: String,
        stored: PartitionStore.StoredSlices,
        fullPath: String,
        scope: String
    ) async -> (ranges: [LineRange], anchors: [SliceAnchor]?, isStale: Bool) {
        await Task.detached(priority: .utility) {
            if Task.isCancelled {
                return (stored.ranges, stored.anchors, true)
            }
            let engineStartedMS = ProcessInfo.processInfo.systemUptime * 1000
            let result = SliceRebaseEngine.rebase(
                oldText: oldText,
                newText: newText,
                oldRanges: stored.ranges,
                anchors: stored.anchors
            )
            #if DEBUG
                MCPApplyEditsRebaseProbeRecorder.recordEngineCall(
                    fullPath: fullPath,
                    durationMS: ProcessInfo.processInfo.systemUptime * 1000 - engineStartedMS,
                    scope: scope
                )
            #endif
            guard !result.isStale else {
                return (stored.ranges, stored.anchors, true)
            }

            let normalizedRanges = SliceRangeMath.normalize(result.rebased)
            let nextAnchors: [SliceAnchor]? = {
                guard !normalizedRanges.isEmpty else { return nil }
                if Task.isCancelled { return stored.anchors }
                return SliceRebaseEngine.buildAnchors(content: newText, ranges: normalizedRanges)
            }()
            return (normalizedRanges, nextAnchors, false)
        }.value
    }

    private func isSliceRebaseCurrent(
        workspaceID: UUID,
        rootID: UUID,
        relativePath: String,
        fullPath: String,
        fileID: UUID,
        taskID: UUID,
        registrationGeneration: UInt64
    ) async -> Bool {
        guard !Task.isCancelled,
              currentWorkspaceID == workspaceID,
              sliceRebaseTaskIDsByFullPath[fullPath] == taskID,
              sliceRebaseRegistrationGenerationByFullPath[fullPath, default: 0] == registrationGeneration,
              findFileByFullPath(fullPath)?.id == fileID,
              await workspaceFileContextStore.file(rootID: rootID, relativePath: relativePath)?.id == fileID
        else {
            #if DEBUG
                MCPApplyEditsRebaseProbeRecorder.recordRebaseStaleExit(fullPath: fullPath)
            #endif
            return false
        }
        return true
    }

    @MainActor
    private func beginSliceRebaseCommit(
        workspaceID: UUID,
        rootID: UUID,
        fileID: UUID,
        taskID: UUID,
        registrationGeneration: UInt64,
        fullPath: String,
        rootKey: String,
        relativePath: String,
        activeScope: PartitionScope?,
        partitionCommits: [SlicePartitionRebaseCommit],
        sourceSnapshot: SliceRebaseSourceSnapshot?,
        loadedSnapshot: SliceRebaseSourceSnapshot,
        encounteredStalePartition: Bool
    ) async {
        let commitID = UUID()
        sliceRebaseCommitIDsByFullPath[fullPath] = commitID
        let commitTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if sliceRebaseCommitIDsByFullPath[fullPath] == commitID {
                    sliceRebaseCommitTasksByFullPath.removeValue(forKey: fullPath)
                    sliceRebaseCommitIDsByFullPath.removeValue(forKey: fullPath)
                }
            }
            await commitSliceRebase(
                workspaceID: workspaceID,
                rootID: rootID,
                fileID: fileID,
                taskID: taskID,
                registrationGeneration: registrationGeneration,
                fullPath: fullPath,
                rootKey: rootKey,
                relativePath: relativePath,
                activeScope: activeScope,
                partitionCommits: partitionCommits,
                sourceSnapshot: sourceSnapshot,
                loadedSnapshot: loadedSnapshot,
                encounteredStalePartition: encounteredStalePartition
            )
        }
        sliceRebaseCommitTasksByFullPath[fullPath] = commitTask
        await commitTask.value
    }

    @MainActor
    private func commitSliceRebase(
        workspaceID: UUID,
        rootID: UUID,
        fileID: UUID,
        taskID: UUID,
        registrationGeneration: UInt64,
        fullPath: String,
        rootKey: String,
        relativePath: String,
        activeScope: PartitionScope?,
        partitionCommits: [SlicePartitionRebaseCommit],
        sourceSnapshot: SliceRebaseSourceSnapshot?,
        loadedSnapshot: SliceRebaseSourceSnapshot,
        encounteredStalePartition: Bool
    ) async {
        var activeScopeChanged = false
        var persistenceSucceeded = true

        for commit in partitionCommits {
            guard await isSliceRebaseCurrent(
                workspaceID: workspaceID,
                rootID: rootID,
                relativePath: relativePath,
                fullPath: fullPath,
                fileID: fileID,
                taskID: taskID,
                registrationGeneration: registrationGeneration
            ) else { return }
            do {
                guard let post = try await selectionSliceCoordinator.applyPartitionUpdatesIfCurrent(
                    forRootPath: rootKey,
                    scope: commit.scope,
                    updates: [
                        relativePath: PartitionStore.SliceUpdate(
                            ranges: commit.ranges,
                            fileModificationTime: loadedSnapshot.modificationTime,
                            anchors: commit.anchors
                        )
                    ],
                    mode: .setPaths,
                    expectedCurrent: [relativePath: commit.expectedStoredSlices]
                ) else {
                    persistenceSucceeded = false
                    break
                }
                guard await isSliceRebaseCurrent(
                    workspaceID: workspaceID,
                    rootID: rootID,
                    relativePath: relativePath,
                    fullPath: fullPath,
                    fileID: fileID,
                    taskID: taskID,
                    registrationGeneration: registrationGeneration
                ) else { return }
                #if DEBUG
                    MCPApplyEditsRebaseProbeRecorder.recordPartitionWrite(fullPath: fullPath)
                #endif
                if let activeScope, commit.scope == activeScope {
                    activeScopeChanged = true
                    if post.isEmpty {
                        currentSlicesByRoot.removeValue(forKey: rootKey)
                    } else {
                        currentSlicesByRoot[rootKey] = post
                    }
                }
            } catch {
                persistenceSucceeded = false
                if Self.isLoggingEnabled {
                    print("Failed to rebase slices for \(relativePath) in scope \(String(describing: commit.scope.tabID)) – \(error)")
                }
                break
            }
        }

        if activeScopeChanged {
            requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")
        }

        guard persistenceSucceeded,
              await isSliceRebaseCurrent(
                  workspaceID: workspaceID,
                  rootID: rootID,
                  relativePath: relativePath,
                  fullPath: fullPath,
                  fileID: fileID,
                  taskID: taskID,
                  registrationGeneration: registrationGeneration
              )
        else { return }

        let tabOldText = sourceSnapshot?.text ?? loadedSnapshot.text
        await workspaceManager?.rebaseSlicesForFileAcrossTabs(
            fullPath: fullPath,
            asyncTransform: { _, current in
                await Task.detached(priority: .utility) {
                    let engineStartedMS = ProcessInfo.processInfo.systemUptime * 1000
                    let result = SliceRebaseEngine.rebase(
                        oldText: tabOldText,
                        newText: loadedSnapshot.text,
                        oldRanges: current,
                        anchors: nil
                    )
                    #if DEBUG
                        MCPApplyEditsRebaseProbeRecorder.recordEngineCall(
                            fullPath: fullPath,
                            durationMS: ProcessInfo.processInfo.systemUptime * 1000 - engineStartedMS,
                            scope: "tab"
                        )
                    #endif
                    return result.isStale ? current : result.rebased
                }.value
            }
        )

        guard persistenceSucceeded,
              !encounteredStalePartition,
              sourceSnapshot != nil,
              await isSliceRebaseCurrent(
                  workspaceID: workspaceID,
                  rootID: rootID,
                  relativePath: relativePath,
                  fullPath: fullPath,
                  fileID: fileID,
                  taskID: taskID,
                  registrationGeneration: registrationGeneration
              )
        else { return }
        sliceRebaseSourceSnapshotByFullPath[fullPath] = loadedSnapshot
    }

    func stableSliceRebaseSnapshot(
        rootID: UUID,
        relativePath: String
    ) async -> SliceRebaseSourceSnapshot? {
        for _ in 0 ..< 3 {
            guard !Task.isCancelled else { return nil }
            guard let loaded = try? await workspaceFileContextStore.readValidatedContentSnapshot(
                rootID: rootID,
                relativePath: relativePath,
                workloadClass: .contentSearch
            ), let content = loaded.content
            else { continue }

            return SliceRebaseSourceSnapshot(
                text: content,
                modificationTime: loaded.modificationDate.timeIntervalSince1970
            )
        }
        return nil
    }

    func bindGlobalCodeMapsSetting(_ settings: GlobalSettingsStore) {
        globalCodeMapsSettingCancellable = settings.$codeMapsGloballyDisabled
            .removeDuplicates()
            .sink { [weak self] disabled in
                guard let self else { return }
                let revision = settings.codeMapSettingsSnapshot().globalSettingRevision
                let store = workspaceFileContextStore
                Task { await store.setCodeMapsGloballyDisabled(disabled, settingsRevision: revision) }
            }
    }

    func bindNonGitCodeMapsSetting(_ settings: GlobalSettingsStore) {
        nonGitCodeMapsSettingCancellable = settings.$nonGitCodeMapsEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard let self else { return }
                let revision = settings.codeMapSettingsSnapshot().nonGitSettingRevision
                let store = workspaceFileContextStore
                Task { await store.setNonGitCodeMapsEnabled(enabled, settingsRevision: revision) }
            }
    }

    func subscribeToFileSystemPreferenceChanges() {
        fileSystemSettingsCancellable = NotificationCenter.default
            .publisher(for: .appSettingsFileSystemPreferencesDidChange)
            .sink { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in
                    self.syncFileSystemPreferencesFromGlobalSettings()
                    self.requestFileSystemSettingsRefresh()
                }
            }
    }

    @MainActor
    func syncFileSystemPreferencesFromGlobalSettings() {
        let settings = settingsStore.fileSystemSettingsSnapshot()
        respectRepoIgnore = settings.respectRepoIgnore
        respectCursorignore = settings.respectCursorignore
        enableHierarchicalIgnores = settings.enableHierarchicalIgnores
        skipSymlinks = settings.skipSymlinks
        showEmptyFolders = settings.showEmptyFolders
    }

    func subscribeToPartitionStoreSaves() {
        partitionStoreSaveCancellable = NotificationCenter.default
            .publisher(for: PartitionStore.didSaveNotification)
            .sink { [weak self] note in
                guard let self else { return }
                Task { @MainActor in
                    // Workspace must match
                    guard let wsAny = note.userInfo?[PartitionStore.notifWorkspaceIDKey],
                          let ws = wsAny as? UUID else { return }
                    guard ws == self.currentWorkspaceID else { return }
                    self.partitionSliceSaveRevision &+= 1

                    // Ignore our own writes to avoid redundant reload churn in this VM.
                    if let sourceAny = note.userInfo?[PartitionStore.notifSourceIDKey],
                       let sourceID = sourceAny as? UUID,
                       sourceID == self.selectionSliceCoordinator.notificationSourceID
                    {
                        return
                    }

                    guard let rootAny = note.userInfo?[PartitionStore.notifRootPathKey],
                          let nsRoot = rootAny as? String else { return }
                    let stdRoot = (nsRoot as NSString).standardizingPath
                    // Only refresh if this root folder is actually loaded in this window
                    guard self.isRootFolderLoaded(stdRoot) else { return }

                    // Tab must match (nil == nil is fine)
                    let tabAny = note.userInfo?[PartitionStore.notifTabIDKey]
                    let eventTab = tabAny as? UUID
                    guard eventTab == self.currentTabID else { return }

                    await self.refreshSlicesFromDisk(forRootURL: URL(fileURLWithPath: stdRoot))
                }
            }
    }

    #if DEBUG
        @MainActor
        func _testHasAnySlicesForFile(_ file: FileViewModel) async -> Bool {
            await hasAnySlicesForFile(file)
        }

        @MainActor
        func _testShouldScheduleSliceRebase(_ file: FileViewModel) -> Bool {
            let fullPath = file.standardizedFullPath
            return shouldScheduleSliceRebase(for: file, fullPath: fullPath)
        }

        @MainActor
        func _testMarkKnownNoSlices(_ file: FileViewModel) {
            let fullPath = file.standardizedFullPath
            noSlicesKnownRevisionByFullPath[fullPath] = partitionSliceSaveRevision
        }

        @MainActor
        func _testBumpPartitionSliceSaveRevision() {
            partitionSliceSaveRevision &+= 1
        }

        @MainActor
        func _testLoadSlicesForScope(
            rootPath: String,
            scope: PartitionScope,
            relativePath: String
        ) async -> PartitionStore.StoredSlices? {
            await selectionSliceCoordinator.loadSlices(
                forRootPath: rootPath,
                scope: scope
            )[StandardizedPath.relative(relativePath)]
        }

        @MainActor
        func _testPersistSlicesForScope(
            rootPath: String,
            scope: PartitionScope,
            relativePath: String,
            ranges: [LineRange]
        ) async throws {
            _ = try await selectionSliceCoordinator.applyPartitionUpdates(
                forRootPath: rootPath,
                scope: scope,
                updates: [
                    relativePath: PartitionStore.SliceUpdate(
                        ranges: ranges,
                        fileModificationTime: nil,
                        anchors: nil
                    )
                ],
                mode: .setPaths
            )
        }
    #endif
}
