import CoreServices
import Dispatch
import Foundation
import OSLog
import RepoPromptCodeMapCore
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceCore
#if DEBUG
    import CryptoKit
#endif

extension WorkspaceFileContextStore {
    package func makeFileTreePresentation(
        selection: StoredSelection,
        request: WorkspaceFileTreePresentationRequest,
        lookupContext: WorkspaceLookupContext,
        codemapPresentation: WorkspaceCodemapOperationPresentation,
        profile: PathLocateProfile = .uiAssisted
    ) async -> WorkspaceFileTreePresentation {
        await makeFileTreePresentation(
            selection: selection,
            request: request,
            lookupContext: lookupContext,
            renderableCodemapFileIDs: Set(codemapPresentation.renderedEntriesByFileID.keys),
            codemapCoverage: codemapPresentation.coverage,
            codemapIssues: codemapPresentation.issues,
            profile: profile
        )
    }

    /// Renders file-tree codemap markers from the actor's current ready snapshot only.
    /// This path intentionally performs no artifact demand, readiness wait, or presentation freeze.
    package func makeCurrentSnapshotFileTreePresentation(
        selection: StoredSelection,
        request: WorkspaceFileTreePresentationRequest,
        lookupContext: WorkspaceLookupContext,
        profile: PathLocateProfile = .uiAssisted
    ) async -> WorkspaceFileTreePresentation {
        #if DEBUG
            let benchmarkMetricTag = WorkspaceContextStartupInstrumentation.currentBenchmarkMetricTag
            let benchmarkStarted = DispatchTime.now().uptimeNanoseconds
            defer {
                let benchmarkFinished = DispatchTime.now().uptimeNanoseconds
                WorkspaceContextStartupInstrumentation.recordBenchmarkPassiveTree(
                    tag: benchmarkMetricTag,
                    durationMicroseconds: (benchmarkFinished - benchmarkStarted) / 1000
                )
            }
        #endif
        let unmarkedSnapshot = await makeFileTreeSelectionSnapshot(
            selection: request.mode == .none ? StoredSelection() : selection,
            request: request,
            renderableCodemapFileIDs: [],
            profile: profile
        )
        let rootDisplayNames = await lookupContext.logicalRootDisplayNamesByRootID(store: self)
        let renderableCodemapFileIDs = request.showCodeMapMarkers && !Task.isCancelled
            ? currentRenderableCodemapFileIDs(rootScope: request.rootScope)
            : Set<UUID>()
        let snapshot = fileTreeSnapshot(
            unmarkedSnapshot,
            renderableCodemapFileIDs: renderableCodemapFileIDs,
            showCodeMapMarkers: request.showCodeMapMarkers
        )
        let logicalSnapshot = snapshot.logicalized(
            roots: rootRefs(scope: request.rootScope),
            rootDisplayNamesByRootID: rootDisplayNames
        )
        return WorkspaceFileTreePresentation(
            content: WorkspaceFileTreePresentationRenderer.render(logicalSnapshot),
            rootCount: logicalSnapshot.candidateRootCount,
            usesLegend: logicalSnapshot.includeLegend,
            codemapCoverage: .complete,
            codemapIssues: []
        )
    }

    func makeFileTreePresentation(
        selection: StoredSelection,
        request: WorkspaceFileTreePresentationRequest,
        lookupContext: WorkspaceLookupContext,
        renderableCodemapFileIDs: Set<UUID>,
        codemapCoverage: WorkspaceCodemapOperationPresentationCoverage,
        codemapIssues: [WorkspaceCodemapOperationIssue],
        profile: PathLocateProfile
    ) async -> WorkspaceFileTreePresentation {
        let snapshot = await makeFileTreeSelectionSnapshot(
            selection: request.mode == .none ? StoredSelection() : selection,
            request: request,
            renderableCodemapFileIDs: renderableCodemapFileIDs,
            profile: profile
        )
        let roots = rootRefs(scope: request.rootScope)
        let rootDisplayNames = await lookupContext.logicalRootDisplayNamesByRootID(store: self)
        let logicalSnapshot = snapshot.logicalized(
            roots: roots,
            rootDisplayNamesByRootID: rootDisplayNames
        )
        return WorkspaceFileTreePresentation(
            content: WorkspaceFileTreePresentationRenderer.render(logicalSnapshot),
            rootCount: logicalSnapshot.candidateRootCount,
            usesLegend: logicalSnapshot.includeLegend,
            codemapCoverage: codemapCoverage,
            codemapIssues: codemapIssues
        )
    }

    func currentRenderableCodemapFileIDs(
        rootScope: WorkspaceLookupRootScope
    ) -> Set<UUID> {
        var fileIDs = Set<UUID>()
        for root in rootRefs(scope: rootScope) {
            guard let state = rootStatesByID[root.id] else { continue }
            let rootEpoch = WorkspaceCodemapRootEpoch(
                rootID: root.id,
                rootLifetimeID: state.lifetimeID
            )
            guard let session = codemapSessionsByRootEpoch[rootEpoch],
                  codemapAuthorityIsCurrent(session.authority)
            else { continue }
            fileIDs.formUnion(session.markerReadinessByFileID.keys)
        }
        return fileIDs
    }

    func fileTreeSnapshot(
        _ snapshot: FileTreeSelectionSnapshot,
        renderableCodemapFileIDs: Set<UUID>,
        showCodeMapMarkers: Bool
    ) -> FileTreeSelectionSnapshot {
        let roots: [FileTreeFolderSnapshot] = if Task.isCancelled {
            []
        } else {
            snapshot.roots.compactMap {
                fileTreeFolderSnapshot($0, renderableCodemapFileIDs: renderableCodemapFileIDs)
            }
        }
        // A later root can be interrupted after earlier roots were mapped.
        let isCancelled = Task.isCancelled
        return FileTreeSelectionSnapshot(
            roots: isCancelled ? [] : roots,
            selectedFileIDs: isCancelled ? [] : snapshot.selectedFileIDs,
            mode: snapshot.mode,
            showFullPaths: snapshot.showFullPaths,
            onlyIncludeRootsWithSelectedFiles: snapshot.onlyIncludeRootsWithSelectedFiles,
            includeLegend: snapshot.includeLegend,
            showCodeMapMarkers: showCodeMapMarkers,
            maxDepth: snapshot.maxDepth,
            candidateRootCount: isCancelled ? 0 : snapshot.candidateRootCount
        )
    }

    func fileTreeFolderSnapshot(
        _ folder: FileTreeFolderSnapshot,
        renderableCodemapFileIDs: Set<UUID>
    ) -> FileTreeFolderSnapshot? {
        guard !Task.isCancelled else { return nil }
        var mappedChildren: [FileTreeNodeSnapshot] = []
        mappedChildren.reserveCapacity(folder.children.count)
        for child in folder.children {
            guard !Task.isCancelled else { return nil }
            switch child {
            case let .folder(childFolder):
                guard let mappedFolder = fileTreeFolderSnapshot(
                    childFolder,
                    renderableCodemapFileIDs: renderableCodemapFileIDs
                ) else { return nil }
                mappedChildren.append(.folder(mappedFolder))
            case let .file(file):
                mappedChildren.append(.file(FileTreeFileSnapshot(
                    id: file.id,
                    name: file.name,
                    fileExtension: file.fileExtension,
                    hasCodeMap: renderableCodemapFileIDs.contains(file.id)
                )))
            }
        }
        return FileTreeFolderSnapshot(
            id: folder.id,
            name: folder.name,
            fullPath: folder.fullPath,
            standardizedFullPath: folder.standardizedFullPath,
            standardizedRootPath: folder.standardizedRootPath,
            children: mappedChildren
        )
    }

    package func makeFileTreeSelectionSnapshot(
        selection: StoredSelection,
        request: WorkspaceFileTreeSnapshotRequest,
        profile: PathLocateProfile = .uiAssisted
    ) async -> FileTreeSelectionSnapshot {
        let renderableCodemapFileIDs = Set<UUID>()
        return await makeFileTreeSelectionSnapshot(
            selection: selection,
            request: request,
            renderableCodemapFileIDs: renderableCodemapFileIDs,
            profile: profile
        )
    }

    package func makeFileTreeSelectionSnapshot(
        selection: StoredSelection,
        request: WorkspaceFileTreeSnapshotRequest,
        renderableCodemapFileIDs: Set<UUID>,
        profile: PathLocateProfile = .uiAssisted
    ) async -> FileTreeSelectionSnapshot {
        var selectedStoreFileIDs = Set<UUID>()
        for path in selection.selectedPaths {
            if Task.isCancelled { break }
            guard let result = await lookupSelectionPath(path, profile: profile, rootScope: request.rootScope) else { continue }
            if Task.isCancelled { break }
            if let file = result.file {
                selectedStoreFileIDs.insert(file.id)
            }
            if let folder = result.folder,
               let state = rootStatesByID[folder.rootID]
            {
                selectedStoreFileIDs.formUnion(descendantFileIDs(in: folder.id, state: state, checksCancellation: true))
            }
        }
        for (path, _) in selection.slices {
            if Task.isCancelled { break }
            guard let result = await lookupSelectionPath(path, profile: profile, rootScope: request.rootScope),
                  let file = result.file
            else { continue }
            selectedStoreFileIDs.insert(file.id)
        }
        return await makeFileTreeSelectionSnapshot(
            request,
            selectedStoreFileIDs: selectedStoreFileIDs,
            renderableCodemapFileIDs: renderableCodemapFileIDs,
            profile: profile
        )
    }

    package func lookupSelectionPaths(_ requests: [WorkspacePathLookupRequest]) async -> [String: WorkspacePathLookupResult] {
        var results: [String: WorkspacePathLookupResult] = [:]
        results.reserveCapacity(requests.count)
        for request in requests {
            guard let result = await lookupSelectionPath(
                request.userPath,
                profile: request.profile,
                rootScope: request.rootScope
            ) else { continue }
            results[request.userPath] = result
        }
        return results
    }

    func lookupSelectionPath(
        _ userPath: String,
        profile: PathLocateProfile,
        rootScope: WorkspaceLookupRootScope
    ) async -> WorkspacePathLookupResult? {
        switch lookupCatalogFileForExplicitRequest(userPath, rootScope: rootScope) {
        case let .matched(file):
            return lookupPath(rootID: file.rootID, relativePath: file.standardizedRelativePath)
        case .ambiguous, .blocked:
            return nil
        case .noCandidate:
            break
        }
        do {
            switch try await materializeExplicitlyRequestedFile(userPath, rootScope: rootScope) {
            case let .materialized(file):
                return lookupPath(rootID: file.rootID, relativePath: file.standardizedRelativePath)
            case .ambiguous, .blocked, .unavailable:
                return nil
            case .noCandidate:
                break
            }
        } catch is CancellationError {
            return nil
        } catch {
            // Selection lookup remains best-effort for ordinary materialization failures.
        }
        if let direct = directAbsoluteLookup(userPath, rootScope: rootScope), isDiscoverableLookupResult(direct) {
            return direct
        }
        if let direct = directUnambiguousRelativeLookup(userPath, rootScope: rootScope), isDiscoverableLookupResult(direct) {
            return direct
        }
        return await lookupPath(userPath, profile: profile, rootScope: rootScope)
    }

    func directAbsoluteLookup(_ userPath: String, rootScope: WorkspaceLookupRootScope) -> WorkspacePathLookupResult? {
        let expanded = (userPath as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        let standardizedPath = StandardizedPath.absolute(expanded)
        guard let root = rootsForPathLookup(scope: rootScope)
            .filter({ candidate in
                standardizedPath == candidate.standardizedFullPath
                    || standardizedPath.hasPrefix(candidate.standardizedFullPath + "/")
            })
            .max(by: { $0.standardizedFullPath.count < $1.standardizedFullPath.count })
        else { return nil }
        let relativePath = relativePath(for: standardizedPath, rootPath: root.standardizedFullPath)
        return lookupPath(rootID: root.id, relativePath: relativePath)
    }

    func directUnambiguousRelativeLookup(_ userPath: String, rootScope: WorkspaceLookupRootScope) -> WorkspacePathLookupResult? {
        let expanded = (userPath as NSString).expandingTildeInPath
        guard !expanded.hasPrefix("/") else { return nil }
        let relativePath = StandardizedPath.relative(expanded)
        guard !relativePath.isEmpty else { return nil }
        let matches = rootsForPathLookup(scope: rootScope).compactMap { root in
            lookupPath(rootID: root.id, relativePath: relativePath)
        }
        return matches.count == 1 ? matches[0] : nil
    }

    func isDiscoverableLookupResult(_ result: WorkspacePathLookupResult) -> Bool {
        if let file = result.file, !isDiscoverableFileID(file.id) { return false }
        if let folder = result.folder, !isDiscoverableFolderID(folder.id) { return false }
        return true
    }

    /// Directory expansion promises a complete result. Only a speculative tree walk can bail out.
    func descendantFileIDs(in folderID: UUID, state: RootState, checksCancellation: Bool = false) -> Set<UUID> {
        if checksCancellation, Task.isCancelled { return [] }
        var fileIDs = Set((state.childFileIDsByFolderID[folderID] ?? []).filter(isDiscoverableFileID))
        for childFolderID in (state.childFolderIDsByFolderID[folderID] ?? []).filter(isDiscoverableFolderID) {
            if checksCancellation, Task.isCancelled { return [] }
            fileIDs.formUnion(descendantFileIDs(in: childFolderID, state: state, checksCancellation: checksCancellation))
        }
        return checksCancellation && Task.isCancelled ? [] : fileIDs
    }

    func makeFileTreeSelectionSnapshot(
        _ request: WorkspaceFileTreeSnapshotRequest,
        selectedStoreFileIDs: Set<UUID>,
        renderableCodemapFileIDs: Set<UUID>
    ) -> FileTreeSelectionSnapshot {
        makeFileTreeSelectionSnapshot(
            request,
            selectedStoreFileIDs: selectedStoreFileIDs,
            renderableCodemapFileIDs: renderableCodemapFileIDs,
            startFolder: nil
        )
    }

    func makeFileTreeSelectionSnapshot(
        _ request: WorkspaceFileTreeSnapshotRequest,
        selectedStoreFileIDs: Set<UUID>,
        renderableCodemapFileIDs: Set<UUID>,
        profile: PathLocateProfile
    ) async -> FileTreeSelectionSnapshot {
        if Task.isCancelled { return cancelledFileTreeSnapshot(for: request) }
        let trimmedStartPath = request.startPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmedStartPath, !trimmedStartPath.isEmpty else {
            return makeFileTreeSelectionSnapshot(
                request,
                selectedStoreFileIDs: selectedStoreFileIDs,
                renderableCodemapFileIDs: renderableCodemapFileIDs,
                startFolder: nil
            )
        }
        let startFolder = await resolveFileTreeStartFolder(
            trimmedStartPath,
            request: request,
            profile: profile
        )
        return makeFileTreeSelectionSnapshot(
            request,
            selectedStoreFileIDs: selectedStoreFileIDs,
            renderableCodemapFileIDs: renderableCodemapFileIDs,
            startFolder: startFolder
        )
    }

    func resolveFileTreeStartFolder(
        _ trimmedStartPath: String,
        request: WorkspaceFileTreeSnapshotRequest,
        profile: PathLocateProfile
    ) async -> WorkspaceFolderRecord? {
        let roots = rootRefs(scope: request.rootScope)
        let resolution = await resolveFolderInput(
            trimmedStartPath,
            rootScope: request.rootScope,
            profile: profile,
            rootRefs: roots,
            validateIssue: true,
            allowGeneralLookupFallback: false
        )
        return resolution.folder
    }

    func makeFileTreeSelectionSnapshot(
        _ request: WorkspaceFileTreeSnapshotRequest,
        selectedStoreFileIDs: Set<UUID>,
        renderableCodemapFileIDs: Set<UUID>,
        startFolder: WorkspaceFolderRecord?
    ) -> FileTreeSelectionSnapshot {
        if Task.isCancelled { return cancelledFileTreeSnapshot(for: request) }
        let selectedFileIDs = selectedStoreFileIDs
        let explicitlyIncludedManagedOnlyFileIDs = request.mode == .selected
            ? Set(selectedFileIDs.filter { managedOnlyFileIDs.contains($0) })
            : []
        let explicitlyIncludedManagedOnlyFolderIDs = managedOnlyAncestorFolderIDs(for: explicitlyIncludedManagedOnlyFileIDs)
        // Mirror WorkspaceFileTreePresentationRenderer.render so roots that the renderer
        // will immediately discard are never walked or sorted on the store actor.
        let shouldFilterRootsToSelection = request.onlyIncludeRootsWithSelectedFiles
            && (request.mode != .full || !selectedFileIDs.isEmpty)
        let selectedOnlyBranchPrune = request.mode == .selected
        let includedSelectedAncestorFolderIDs: Set<UUID> = if shouldFilterRootsToSelection || selectedOnlyBranchPrune {
            selectedAncestorFolderIDs(
                for: selectedFileIDs,
                explicitlyIncludedManagedOnlyFileIDs: explicitlyIncludedManagedOnlyFileIDs,
                explicitlyIncludedManagedOnlyFolderIDs: explicitlyIncludedManagedOnlyFolderIDs
            )
        } else {
            []
        }
        let allowedFolderIDs: Set<UUID>? = selectedOnlyBranchPrune ? includedSelectedAncestorFolderIDs : nil
        let allowedFileIDs: Set<UUID>? = selectedOnlyBranchPrune ? selectedFileIDs : nil
        let candidateRootCount: Int
        let roots: [FileTreeFolderSnapshot]
        if let startFolder,
           let state = rootStatesByID[startFolder.rootID],
           let root = rootStatesByID[startFolder.rootID]?.root
        {
            candidateRootCount = 1
            if request.mode == .none || (shouldFilterRootsToSelection && !includedSelectedAncestorFolderIDs.contains(startFolder.id)) {
                roots = []
            } else {
                var visited = Set<UUID>()
                roots = makeFileTreeFolderSnapshot(
                    startFolder,
                    rootStandardizedPath: root.standardizedFullPath,
                    state: state,
                    visited: &visited,
                    renderableCodemapFileIDs: renderableCodemapFileIDs,
                    explicitlyIncludedManagedOnlyFileIDs: explicitlyIncludedManagedOnlyFileIDs,
                    explicitlyIncludedManagedOnlyFolderIDs: explicitlyIncludedManagedOnlyFolderIDs,
                    allowedFolderIDs: allowedFolderIDs,
                    allowedFileIDs: allowedFileIDs
                ).map { [$0] } ?? []
            }
        } else if request.startPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            candidateRootCount = 0
            roots = []
        } else {
            let candidateRoots: [(root: WorkspaceRootRecord, state: RootState, folder: WorkspaceFolderRecord)] =
                rootsForPathLookup(scope: request.rootScope).compactMap { root in
                    guard let state = rootStatesByID[root.id],
                          let rootFolderID = state.folderIDsByRelativePath[""],
                          let rootFolder = foldersByID[rootFolderID]
                    else { return nil }
                    return (root, state, rootFolder)
                }
            candidateRootCount = candidateRoots.count
            if request.mode == .none {
                roots = []
            } else {
                var builtRoots: [FileTreeFolderSnapshot] = []
                builtRoots.reserveCapacity(candidateRoots.count)
                for candidate in candidateRoots {
                    if Task.isCancelled { break }
                    if shouldFilterRootsToSelection, !includedSelectedAncestorFolderIDs.contains(candidate.folder.id) {
                        continue
                    }
                    var visited = Set<UUID>()
                    if let snapshot = makeFileTreeFolderSnapshot(
                        candidate.folder,
                        rootStandardizedPath: candidate.root.standardizedFullPath,
                        state: candidate.state,
                        visited: &visited,
                        renderableCodemapFileIDs: renderableCodemapFileIDs,
                        explicitlyIncludedManagedOnlyFileIDs: explicitlyIncludedManagedOnlyFileIDs,
                        explicitlyIncludedManagedOnlyFolderIDs: explicitlyIncludedManagedOnlyFolderIDs,
                        allowedFolderIDs: allowedFolderIDs,
                        allowedFileIDs: allowedFileIDs
                    ) {
                        builtRoots.append(snapshot)
                    }
                }
                roots = builtRoots
            }
        }

        if Task.isCancelled { return cancelledFileTreeSnapshot(for: request) }
        return FileTreeSelectionSnapshot(
            roots: roots,
            selectedFileIDs: selectedFileIDs,
            mode: request.mode.rawValue,
            showFullPaths: request.filePathDisplay == .full,
            onlyIncludeRootsWithSelectedFiles: request.onlyIncludeRootsWithSelectedFiles,
            includeLegend: request.includeLegend,
            showCodeMapMarkers: request.showCodeMapMarkers,
            maxDepth: request.maxDepth,
            candidateRootCount: candidateRootCount
        )
    }

    private func cancelledFileTreeSnapshot(for request: WorkspaceFileTreeSnapshotRequest) -> FileTreeSelectionSnapshot {
        FileTreeSelectionSnapshot(
            roots: [],
            selectedFileIDs: [],
            mode: request.mode.rawValue,
            showFullPaths: request.filePathDisplay == .full,
            onlyIncludeRootsWithSelectedFiles: request.onlyIncludeRootsWithSelectedFiles,
            includeLegend: request.includeLegend,
            showCodeMapMarkers: request.showCodeMapMarkers,
            maxDepth: request.maxDepth,
            candidateRootCount: 0
        )
    }

    private func selectedAncestorFolderIDs(
        for selectedFileIDs: Set<UUID>,
        explicitlyIncludedManagedOnlyFileIDs: Set<UUID>,
        explicitlyIncludedManagedOnlyFolderIDs: Set<UUID>
    ) -> Set<UUID> {
        guard !selectedFileIDs.isEmpty else { return [] }
        var ancestorFolderIDs = Set<UUID>()
        for fileID in selectedFileIDs {
            if Task.isCancelled { return [] }
            guard isDiscoverableFileID(fileID) || explicitlyIncludedManagedOnlyFileIDs.contains(fileID),
                  let file = filesByID[fileID]
            else { continue }
            var currentFolderID = file.parentFolderID
            var seen = Set<UUID>()
            while let folderID = currentFolderID, seen.insert(folderID).inserted {
                guard isDiscoverableFolderID(folderID) || explicitlyIncludedManagedOnlyFolderIDs.contains(folderID) else {
                    break
                }
                ancestorFolderIDs.insert(folderID)
                currentFolderID = foldersByID[folderID]?.parentFolderID
            }
        }
        return ancestorFolderIDs
    }

    package func codemapMarkerReadinessUpdates() -> AsyncStream<WorkspaceCodemapMarkerReadinessEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            codemapMarkerReadinessContinuations[id] = continuation
            continuation.onTermination = { _ in
                Task { await self.removeCodemapMarkerReadinessContinuation(id) }
            }
        }
    }

    func removeCodemapMarkerReadinessContinuation(_ id: UUID) {
        codemapMarkerReadinessContinuations.removeValue(forKey: id)
    }

    package func codemapRootStatusUpdates() -> AsyncStream<WorkspaceCodemapRootStatusUpdate> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            codemapRootStatusContinuations[id] = continuation
            continuation.yield(currentCodemapRootStatusUpdate())
            continuation.onTermination = { _ in
                Task { await self.removeCodemapRootStatusContinuation(id) }
            }
        }
    }

    func codemapRootStatusSnapshot(rootID: UUID) -> WorkspaceCodemapRootStatusSnapshot? {
        guard let state = rootStatesByID[rootID] else { return nil }
        return makeCodemapRootStatusSnapshot(
            rootEpoch: WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: state.lifetimeID)
        )
    }

    package func setCodemapGenerationSuspended(
        rootID: UUID,
        suspended: Bool
    ) async -> WorkspaceCodemapRootSuspensionUpdateResult {
        guard let state = rootStatesByID[rootID] else { return .rootUnavailable }
        let rootEpoch = WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: state.lifetimeID)

        restoreCodemapPausePolicyIfNeeded(rootEpoch: rootEpoch)
        if suspended {
            let cancelledResume = codemapResumeTransitionIDsByRootEpoch.removeValue(forKey: rootEpoch) != nil
            let inserted = codemapSuspendedRootEpochs.insert(rootEpoch).inserted
            codemapRootPausePolicy.setPaused(true, rootPath: state.root.standardizedFullPath)
            guard inserted || cancelledResume else { return .unchanged }
            codemapGraphIndexBuildReschedulePendingRootEpochs.remove(rootEpoch)
            publishCodemapRootStatusesIfChanged()
            if inserted {
                let engine = codemapSessionsByRootEpoch[rootEpoch]?.engine
                _ = detachCodemapSession(rootEpoch: rootEpoch)
                if let engine {
                    await engine.cancelGraphIndex(rootEpoch: rootEpoch)
                }
            }
            return .changed
        }

        guard codemapSuspendedRootEpochs.contains(rootEpoch),
              codemapResumeTransitionIDsByRootEpoch[rootEpoch] == nil
        else { return .unchanged }
        let resumeID = UUID()
        codemapResumeTransitionIDsByRootEpoch[rootEpoch] = resumeID
        if let cleanup = codemapCleanupFlightsByRootID[rootID] {
            await cleanup.task.value
        }
        guard rootStatesByID[rootID]?.lifetimeID == rootEpoch.rootLifetimeID else {
            if codemapResumeTransitionIDsByRootEpoch[rootEpoch] == resumeID {
                codemapResumeTransitionIDsByRootEpoch.removeValue(forKey: rootEpoch)
            }
            return .rootUnavailable
        }
        guard codemapResumeTransitionIDsByRootEpoch[rootEpoch] == resumeID,
              codemapSuspendedRootEpochs.remove(rootEpoch) != nil
        else { return .unchanged }
        codemapResumeTransitionIDsByRootEpoch.removeValue(forKey: rootEpoch)
        codemapRootPausePolicy.setPaused(false, rootPath: state.root.standardizedFullPath)
        // The suspension detached this root's authority recovery, but not the requirement it ran
        // for. Restart it before scheduling anything: the schedule below is a no-op while that
        // requirement is registered, and the recovery reschedules the build itself once its scan
        // has actually reconciled the replacement inventory.
        restartCodemapCatalogRecoveryIfPending(rootEpoch: rootEpoch)
        scheduleCodemapGraphIndexBuildAfterRootReady(rootEpoch: rootEpoch)
        publishCodemapRootStatusesIfChanged()
        return .changed
    }

    static let codemapAgentRetryMinimumIntervalNanoseconds: UInt64 = 60 * 1_000_000_000

    /// Agent-facing form of Code Map Retry.
    ///
    /// Unlike the user's button it acts only where a retry can help, at most once a minute per root,
    /// so an agent that sends the request on every call cannot keep restarting the same work. A
    /// pause belongs to the user and is never lifted here.
    package func retryCodemapIndexForAgent(rootID: UUID) async -> WorkspaceCodemapIndexRetryOutcome {
        guard let state = rootStatesByID[rootID] else { return .unavailable }
        let rootEpoch = WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: state.lifetimeID)
        let status = makeCodemapRootStatusSnapshot(rootEpoch: rootEpoch)
        guard !status.isGenerationSuspended else { return .paused }
        switch status.unavailableReason {
        case .retryExhausted, .workerRecoveryExhausted:
            break
        case .budgetLimited:
            return .budgetLimited
        case .sourceRootUnavailable, .setupFailed, .graphUnavailable:
            return .unavailable
        case nil:
            guard status.availability == .ready, !status.graphIndexExclusions.isEmpty else { return .notStopped }
        }
        let now = codemapGraphIndexBuildRetryPolicy.nowNanoseconds()
        if let last = codemapAgentRetryUptimesByRootEpoch[rootEpoch] {
            let elapsed = now - min(last, now)
            guard elapsed >= Self.codemapAgentRetryMinimumIntervalNanoseconds else {
                let remaining = Self.codemapAgentRetryMinimumIntervalNanoseconds - elapsed
                return .rateLimited(retryAfterMilliseconds: Int(clamping: remaining / 1_000_000))
            }
        }
        // Recorded before the await, so concurrent requests for one root cannot both start it.
        codemapAgentRetryUptimesByRootEpoch[rootEpoch] = now
        switch await prioritizeCodemapGraphIndexNow(rootID: rootID) {
        case .scheduled, .restarted, .promoted:
            return .started
        case .alreadyComplete:
            return .notStopped
        case .unavailable:
            return .unavailable
        }
    }

    package func prioritizeCodemapGraphIndexNow(
        rootID: UUID
    ) async -> WorkspaceCodemapGraphIndexPrioritizeDisposition {
        guard let state = rootStatesByID[rootID] else { return .unavailable }
        let rootEpoch = WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: state.lifetimeID)
        guard !codemapGenerationIsSuspended(rootEpoch: rootEpoch) else { return .unavailable }
        let retrySetup = codemapGraphIndexRetryExhaustionByRootEpoch[rootEpoch] != nil ||
            codemapGraphIndexBuildRetriesByRootEpoch[rootEpoch] != nil
        clearCodemapRetryExhaustion(rootEpoch: rootEpoch)
        codemapGraphIndexBuildRetriesByRootEpoch.removeValue(forKey: rootEpoch)?.task.cancel()
        recordCodemapGraphIndexBuildStoreEvent(
            .prioritizeNow,
            rootEpoch: rootEpoch,
            phase: codemapGraphIndexBuildLaunchesByRootEpoch[rootEpoch]?.phase ?? .notScheduled
        )
        if codemapCatalogRecoveryRequirementsByRootEpoch[rootEpoch]?.retryExhausted == true {
            // Retry the catalog scan, not the graph: the retained requirement keeps every
            // admission route fenced until reconciliation actually succeeds. The flight waiting on
            // its slow schedule is replaced, so the scan starts now with a fresh fast budget.
            codemapRootAuthorityRecoveryFlightsByRootEpoch.removeValue(forKey: rootEpoch)?.task.cancel()
            restartCodemapCatalogRecoveryIfPending(rootEpoch: rootEpoch)
            return codemapRootAuthorityRecoveryFlightsByRootEpoch[rootEpoch] == nil
                ? .unavailable : .scheduled
        }
        if retrySetup {
            await restartCodemapIndexSetup(rootEpoch: rootEpoch)
            publishCodemapRootStatusesIfChanged()
            return codemapGraphIndexBuildLaunchesByRootEpoch[rootEpoch] == nil ? .unavailable : .scheduled
        }
        if let session = codemapSessionsByRootEpoch[rootEpoch], case .ready? = session.setupDisposition,
           let engine = session.engine
        {
            // Only the execution stream may clear a terminal state. A worker can publish a
            // newer terminal result while this actor is suspended in the prioritize call.
            return await engine.prioritizeGraphIndexNow(rootEpoch: rootEpoch)
        }
        if let launch = codemapGraphIndexBuildLaunchesByRootEpoch[rootEpoch] {
            switch launch.phase {
            case .transientRetry, .retryExhausted, .cancelled, .superseded:
                codemapGraphIndexBuildLaunchesByRootEpoch.removeValue(forKey: rootEpoch)
            case .notScheduled, .eligibilityQueued, .setupJoining, .engineScheduling,
                 .handedOff, .terminalUnavailable:
                return .promoted
            }
        }
        scheduleCodemapGraphIndexBuildAfterRootReady(rootEpoch: rootEpoch)
        publishCodemapRootStatusesIfChanged()
        return codemapGraphIndexBuildLaunchesByRootEpoch[rootEpoch] == nil ? .unavailable : .scheduled
    }

    func removeCodemapRootStatusContinuation(_ id: UUID) {
        codemapRootStatusContinuations.removeValue(forKey: id)
    }

    /// Changing the opt-in revokes prior filesystem capabilities before admitting new work.
    /// Git-root sessions are not affected by this compatibility setting.
    package func setNonGitCodeMapsEnabled(_ enabled: Bool, settingsRevision: UInt64? = nil) async {
        if let settingsRevision {
            guard settingsRevision > nonGitSettingRevision else { return }
            nonGitSettingRevision = settingsRevision
        }
        guard nonGitCodeMapsEnabled != enabled else { return }
        nonGitCodeMapsEnabled = enabled
        var affectedRootIDs: [UUID] = []
        for (rootID, state) in rootStatesByID {
            guard case .nonGitRoot = state.service.ignoreRulePolicy,
                  rootStatesByID[rootID]?.lifetimeID == state.lifetimeID,
                  nonGitCodeMapsEnabled == enabled
            else { continue }
            let rootEpoch = WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: state.lifetimeID)
            _ = detachCodemapSession(rootEpoch: rootEpoch)
            filesystemCodemapEvidenceByRootEpoch.removeValue(forKey: rootEpoch)
            affectedRootIDs.append(rootID)
        }
        // Policy-only changes must reach the sidebar even when no index job is admitted.
        publishCodemapRootStatusesIfChanged()
        await awaitCodemapCleanupFlights(rootIDs: Set(affectedRootIDs))
        guard nonGitCodeMapsEnabled == enabled else { return }
        if enabled {
            for rootID in affectedRootIDs {
                guard let state = rootStatesByID[rootID] else { continue }
                scheduleCodemapGraphIndexBuildAfterRootReady(rootEpoch: WorkspaceCodemapRootEpoch(
                    rootID: rootID,
                    rootLifetimeID: state.lifetimeID
                ))
            }
        }
        publishCodemapRootStatusesIfChanged()
    }

    /// Global suspension is independent of user-paused roots, so OFF never resumes a manual pause.
    package func setCodeMapsGloballyDisabled(_ disabled: Bool, settingsRevision: UInt64? = nil) async {
        if let settingsRevision {
            guard settingsRevision > codeMapsGlobalSettingRevision else { return }
            codeMapsGlobalSettingRevision = settingsRevision
        }
        // An OFF delivery can overtake ON in this store while the process-wide engine
        // already cancelled its graph. Even an unchanged enabled flag must resume work.
        guard codeMapsGloballyDisabled != disabled || !disabled else { return }
        codeMapsGloballyDisabled = disabled
        let transitionID = UUID()
        codeMapsGlobalTransitionID = transitionID
        let epochs = rootStatesByID.map { rootID, state in
            WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: state.lifetimeID)
        }
        // Retire stale handed-off launches on OFF too: the engine's independent ON
        // observer may have cancelled them without this store ever receiving ON.
        for rootEpoch in epochs {
            codemapResumeTransitionIDsByRootEpoch.removeValue(forKey: rootEpoch)
            codemapGraphIndexBuildReschedulePendingRootEpochs.remove(rootEpoch)
            _ = detachCodemapSession(rootEpoch: rootEpoch)
            filesystemCodemapEvidenceByRootEpoch.removeValue(forKey: rootEpoch)
        }
        publishCodemapRootStatusesIfChanged()
        await awaitCodemapCleanupFlights(rootIDs: Set(epochs.map(\.rootID)))
        guard codeMapsGlobalTransitionID == transitionID, !codeMapsGloballyDisabled else { return }
        // Re-enable the shared engine from the live setting before admitting setup;
        // its subscription may deliver OFF after this window's subscription does.
        if !epochs.isEmpty, let engine = try? codemapRuntimeProvider().bindingEngine() {
            await engine.refreshGlobalCodeMapsDisabled()
        }
        guard codeMapsGlobalTransitionID == transitionID, !codeMapsGloballyDisabled else { return }
        for rootEpoch in epochs {
            guard rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID else { continue }
            restartCodemapCatalogRecoveryIfPending(rootEpoch: rootEpoch)
            scheduleCodemapGraphIndexBuildAfterRootReady(rootEpoch: rootEpoch)
        }
        publishCodemapRootStatusesIfChanged()
    }

    func restoreCodemapPausePolicyIfNeeded(rootEpoch: WorkspaceCodemapRootEpoch) {
        guard let state = rootStatesByID[rootEpoch.rootID],
              state.lifetimeID == rootEpoch.rootLifetimeID,
              codemapPauseRestoredRootEpochs.insert(rootEpoch).inserted
        else { return }
        if codemapRootPausePolicy.isPaused(rootPath: state.root.standardizedFullPath) {
            codemapSuspendedRootEpochs.insert(rootEpoch)
        }
    }

    func codemapGenerationIsSuspended(rootEpoch: WorkspaceCodemapRootEpoch) -> Bool {
        restoreCodemapPausePolicyIfNeeded(rootEpoch: rootEpoch)
        return codeMapsGloballyDisabled || codemapSuspendedRootEpochs.contains(rootEpoch) ||
            repositoryExcludeObservations[rootEpoch.rootID]?.isBlocked == true
    }

    /// True when the deltas being applied on *this* call chain are the ones produced by the root's
    /// own authority recovery.
    ///
    /// Those deltas belong to the recovery that already owns this epoch: its session is revoked and
    /// every admission entrance is fenced by `codemapRootWorkIsFenced`. Applying them must therefore
    /// stay inside that barrier instead of opening a second root-authority detach or waiting on a
    /// cleanup flight — either would make the recovery wait on work that is waiting for it.
    ///
    /// Provenance comes from the task local, so ingress that merely runs concurrently keeps its
    /// normal fencing. Currency requires the same loaded lifetime and rejects an application whose
    /// epoch has since been taken over by a different recovery flight.
    func codemapRecoveryOwnsCatalogApplication(rootID: UUID) -> Bool {
        guard let application = Self.activeCodemapRecoveryApplication,
              application.rootEpoch.rootID == rootID,
              rootStatesByID[rootID]?.lifetimeID == application.rootEpoch.rootLifetimeID
        else { return false }
        guard let flight = codemapRootAuthorityRecoveryFlightsByRootEpoch[application.rootEpoch]
        else { return true }
        return flight.id == application.flightID
    }

    /// Root-level fence shared by every codemap admission entrance: setup, interactive demand and
    /// each graph-build launch route.
    ///
    /// Cleanup, a root mutation fence, a running authority recovery and an outstanding catalog
    /// recovery requirement all mean the root's session or catalog is mid-transition. Admitting
    /// work during any of them would run against a retired inventory, so they are checked in one
    /// place rather than repeated per entrance. The last one is what survives a non-terminal detach
    /// that cancels the recovery task, so cancelling recovery can never open this barrier.
    func codemapRootWorkIsFenced(rootEpoch: WorkspaceCodemapRootEpoch) -> Bool {
        codemapCleanupFlightsByRootID[rootEpoch.rootID] != nil ||
            codemapRootMutationFenceTokensByRootEpoch[rootEpoch] != nil ||
            codemapRootAuthorityRecoveryFlightsByRootEpoch[rootEpoch] != nil ||
            codemapCatalogRecoveryRequirementsByRootEpoch[rootEpoch] != nil
    }

    package func currentCodemapRootStatusUpdate() -> WorkspaceCodemapRootStatusUpdate {
        WorkspaceCodemapRootStatusUpdate(
            revision: codemapRootStatusRevision,
            roots: currentCodemapRootStatusSnapshots()
        )
    }

    func currentCodemapRootStatusSnapshots() -> [WorkspaceCodemapRootStatusSnapshot] {
        rootLoadOrder.compactMap { rootID in
            guard let state = rootStatesByID[rootID] else { return nil }
            return makeCodemapRootStatusSnapshot(
                rootEpoch: WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: state.lifetimeID)
            )
        }
    }

    func codemapNonGitPolicyIsDisabled(rootEpoch: WorkspaceCodemapRootEpoch) -> Bool {
        guard !nonGitCodeMapsEnabled,
              let state = rootStatesByID[rootEpoch.rootID],
              state.lifetimeID == rootEpoch.rootLifetimeID,
              case .nonGitRoot = state.service.ignoreRulePolicy
        else { return false }
        return true
    }

    func makeCodemapRootStatusSnapshot(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> WorkspaceCodemapRootStatusSnapshot {
        let suspended = codemapGenerationIsSuspended(rootEpoch: rootEpoch)
        let accounting = codemapGraphAccountingByRootEpoch[rootEpoch]
        let launchPhase = codemapGraphIndexBuildLaunchesByRootEpoch[rootEpoch]?.phase
        let executionReport = codemapGraphIndexExecutionStatesByRootEpoch[rootEpoch]
        let executionState = executionReport?.state
        let stoppedSetup = codemapGraphIndexRetryExhaustionByRootEpoch[rootEpoch]
        let stoppedRecovery = codemapCatalogRecoveryRequirementsByRootEpoch[rootEpoch].flatMap {
            $0.retryExhausted ? $0 : nil
        }
        let unavailableReason: WorkspaceCodemapRootStatusUnavailableReason? = if stoppedRecovery != nil {
            .retryExhausted
        } else if executionState == .retryExhausted {
            .retryExhausted
        } else if executionState == .exhausted {
            .workerRecoveryExhausted
        } else if executionState?.budget != nil {
            .budgetLimited
        } else {
            switch launchPhase {
            case .terminalUnavailable: .sourceRootUnavailable
            case .retryExhausted: .retryExhausted
            // A demand can retire the failed launch while its stopped setup still waits to retry.
            default: stoppedSetup == nil ? nil : .retryExhausted
            }
        }
        let availability: WorkspaceCodemapRootAvailability = if accounting?.revocationReason != nil {
            .revoked
        } else if unavailableReason != nil {
            .unavailable
        } else if accounting == nil || accounting?.graphRevision == 0 {
            switch launchPhase {
            case .eligibilityQueued, .setupJoining, .engineScheduling, .handedOff, .transientRetry:
                .indexing
            case .terminalUnavailable, .retryExhausted:
                .unavailable
            case .notScheduled, .cancelled, .superseded, nil:
                .notInitialized
            }
        } else if accounting?.reconciling == true {
            .reconciling
        } else if accounting?.coverage?.isComplete != true {
            .indexing
        } else if accounting?.activeApply == true || accounting?.updatesPending == true {
            .updating
        } else {
            .ready
        }
        let stopFailure = stoppedRecovery == nil
            ? executionReport?.failure ?? stoppedSetup?.failure
            : WorkspaceCodemapGraphIndexFailure(.catalogReconciliationFailed)
        let nextRetryUptimeNanoseconds = stoppedRecovery?.nextRetryUptimeNanoseconds
            ?? executionReport?.nextRetryUptimeNanoseconds
            ?? stoppedSetup?.nextRetryUptimeNanoseconds
        let zeroGeneration = WorkspaceCodemapSelectionGraphContributionGeneration(rawValue: 0)
        return WorkspaceCodemapRootStatusSnapshot(
            rootEpoch: rootEpoch,
            availability: availability,
            isGenerationSuspended: suspended,
            isNonGitCodeMapsPolicyDisabled: codemapNonGitPolicyIsDisabled(rootEpoch: rootEpoch),
            coverage: accounting?.coverage,
            graphRevision: accounting.flatMap { $0.graphRevision == 0 ? nil : $0.graphRevision },
            appliedGeneration: accounting?.appliedGeneration ?? zeroGeneration,
            observedGeneration: accounting?.observedGeneration ?? zeroGeneration,
            updatesPending: accounting?.updatesPending ?? false,
            reconciliationAttempt: accounting?.reconciliationAttempt,
            reconciliationDeadlineUptimeNanoseconds: accounting?.reconciliationDeadlineUptimeNanoseconds,
            commitCadence: WorkspaceCodemapGraphCommitCadence(
                successfulCommitCount: accounting?.successfulCommitCount ?? 0,
                resyncCommitCount: accounting?.resyncCommitCount ?? 0,
                lastCommittedUptimeNanoseconds: accounting?.lastCommittedUptimeNanoseconds,
                lastCommitIntervalMilliseconds: accounting?.lastCommitIntervalMilliseconds
            ),
            diagnostics: WorkspaceCodemapGraphRootDiagnostics(
                rejectedApplyCount: accounting?.rejectedApplyCount ?? 0,
                fencedFileCount: accounting?.fencedFileCount ?? 0,
                activeApply: accounting?.activeApply ?? false,
                safetyCounter: accounting?.safetyCounter ?? 0,
                revocationReason: accounting?.revocationReason,
                diffPullCount: accounting?.diffPullCount ?? 0,
                resyncPullCount: accounting?.resyncPullCount ?? 0,
                revokedPullCount: accounting?.revokedPullCount ?? 0,
                lastChangedFileCount: accounting?.lastChangedFileCount ?? 0,
                lastAffectedSourceCount: accounting?.lastAffectedSourceCount ?? 0,
                totalChangedFileCount: accounting?.totalChangedFileCount ?? 0,
                totalAffectedSourceCount: accounting?.totalAffectedSourceCount ?? 0,
                currentQueryCount: accounting?.currentQueryCount ?? 0,
                pendingQueryCount: accounting?.pendingQueryCount ?? 0,
                partialCoverageQueryCount: accounting?.partialCoverageQueryCount ?? 0,
                reconciliationStartedCount: accounting?.reconciliationStartedCount ?? 0,
                reconciliationCoalescedCount: accounting?.reconciliationCoalescedCount ?? 0,
                reconciliationCommittedCount: accounting?.reconciliationCommittedCount ?? 0,
                reconciliationRetryCount: accounting?.reconciliationRetryCount ?? 0,
                reconciliationRevokedCount: accounting?.reconciliationRevokedCount ?? 0,
                receiptValidationCount: accounting?.receiptValidationCount ?? 0,
                receiptRejectionCount: accounting?.receiptRejectionCount ?? 0,
                lastApplyDurationMilliseconds: accounting?.lastApplyDurationMilliseconds,
                maximumApplyDurationMilliseconds: accounting?.maximumApplyDurationMilliseconds,
                highFanoutApplyCount: accounting?.highFanoutApplyCount ?? 0,
                observedToAppliedGenerationLag: accounting?.observedToAppliedGenerationLag ?? 0
            ),
            unavailableReason: unavailableReason,
            graphIndexBudget: executionState?.budget,
            graphIndexFailure: unavailableReason == .retryExhausted ? stopFailure : nil,
            graphIndexExclusions: executionReport?.exclusions ?? [],
            graphIndexNextRetryUptimeNanoseconds: nextRetryUptimeNanoseconds
        )
    }

    /// Logged above info level so the reason outlives the in-memory log buffer.
    func logCodemapSetupStop(
        rootEpoch: WorkspaceCodemapRootEpoch,
        failure: WorkspaceCodemapGraphIndexFailure,
        attempts: Int
    ) {
        WorkspaceCodemapBindingEngine.graphIndexLogger.error(
            """
            graph index setup stopped: cause=\(failure.cause.rawValue, privacy: .public) \
            attempts=\(attempts, privacy: .public) \
            root=\(rootEpoch.rootID.uuidString, privacy: .public)
            """
        )
    }

    func publishCodemapRootStatusesIfChanged() {
        let roots = currentCodemapRootStatusSnapshots()
        guard roots != lastPublishedCodemapRootStatuses else { return }
        lastPublishedCodemapRootStatuses = roots
        codemapRootStatusRevision &+= 1
        let update = WorkspaceCodemapRootStatusUpdate(revision: codemapRootStatusRevision, roots: roots)
        for continuation in codemapRootStatusContinuations.values {
            continuation.yield(update)
        }
    }

    // Non-presentation primary-root join/load for independent Agent host retention.
    // Enforces `.primaryWorkspace` kind isolation fail-closed, joins already-loaded or in-flight
    // primary roots without reattaching detached presentations (`deferredRootUnloads` stays intact),
    // and loads absent roots using the caller's authoritative file-system settings.
}
