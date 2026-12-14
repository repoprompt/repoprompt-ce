import AppKit
import Combine
import Foundation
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
    func subscribeToWorkspaceStoreDeltaEvents() {
        // Capture the store (not self) and re-acquire self per event so a
        // closed window's view model is released once nothing else retains it;
        // deinit then cancels this task, which finishes the stream iterator.
        // The per-iteration `guard let self` is load-bearing: buffered events
        // can still be delivered after cancellation, and must not reach a dead
        // VM. These tasks are only ever cancelled from deinit — never cancel
        // them while the VM is alive (a mid-apply cancel could half-apply a
        // projection).
        let store = workspaceFileContextStore
        workspaceStoreDeltaBridgeTask = Task { [weak self, store] in
            let stream = await store.appliedIndexEvents()
            for await event in stream {
                guard let self, !Task.isCancelled, workspaceFileContextStore === store else { return }
                await handleWorkspaceAppliedIndexEvent(event)
            }
        }
    }

    func subscribeToCodemapMarkerReadinessUpdates() {
        let store = workspaceFileContextStore
        codemapMarkerReadinessTask = Task { [weak self, store] in
            let stream = await store.codemapMarkerReadinessUpdates()
            for await event in stream {
                guard let self, !Task.isCancelled, workspaceFileContextStore === store else { return }
                handleCodemapMarkerReadiness(event)
            }
        }
    }

    func subscribeToCodemapRootStatusUpdates() {
        let store = workspaceFileContextStore
        codemapRootStatusTask = Task { [weak self, store] in
            let stream = await store.codemapRootStatusUpdates()
            for await update in stream {
                guard let self, !Task.isCancelled, workspaceFileContextStore === store else { return }
                handleCodemapRootStatus(update)
            }
        }
    }

    struct WorkspaceAppliedIndexModificationTargets {
        let filesByID: [UUID: FileViewModel]
        let foldersByID: [UUID: FolderViewModel]
    }

    private enum WorkspaceAppliedIndexModificationResolution {
        case targets(WorkspaceAppliedIndexModificationTargets)
        case requiresCanonicalResync
        case rootNoLongerCurrent
    }

    @MainActor
    func handleWorkspaceAppliedIndexEvent(_ event: WorkspaceAppliedIndexBatchEvent) async {
        #if DEBUG
            if let appliedIndexProjectionWillHandleHandler {
                await appliedIndexProjectionWillHandleHandler(event.rootID, event.generation)
            }
        #endif

        guard !Task.isCancelled else { return }
        _ = await handleHiddenSessionRootAppliedIndexEvent(event)
        guard let (rootKey, targetRootVM) = currentWorkspaceAppliedIndexRoot(for: event) else { return }
        let handledGeneration = appliedIndexProjectionHandledGenerationByRootID[event.rootID] ?? 0
        guard event.generation > handledGeneration else { return }

        if event.isRootUnload {
            _ = detachRootShellReferences(targetRootVM)
            recordHandledWorkspaceAppliedIndexEvent()
            return
        }

        let nextExpectedGeneration = handledGeneration &+ 1
        if event.requiresFullResync || event.generation != nextExpectedGeneration {
            _ = await resyncAndRecordWorkspaceAppliedIndexProjection(
                for: event,
                rootKey: rootKey,
                targetRootVM: targetRootVM
            )
            return
        }

        let modificationTargets: WorkspaceAppliedIndexModificationTargets
        switch await resolveContiguousWorkspaceAppliedIndexModificationTargets(
            for: event,
            rootKey: rootKey,
            targetRootVM: targetRootVM
        ) {
        case let .targets(resolvedTargets):
            modificationTargets = resolvedTargets
        case .requiresCanonicalResync:
            _ = await resyncAndRecordWorkspaceAppliedIndexProjection(
                for: event,
                rootKey: rootKey,
                targetRootVM: targetRootVM
            )
            return
        case .rootNoLongerCurrent:
            return
        }

        guard await applyWorkspaceAppliedIndexEvent(
            event,
            rootKey: rootKey,
            targetRootVM: targetRootVM,
            useCanonicalSnapshotMetadata: false,
            modificationTargets: modificationTargets
        ) else { return }
        #if DEBUG
            MCPApplyEditsRebaseProbeRecorder.recordProjectionModification(
                rootID: event.rootID,
                fileIDs: event.modifiedFileIDs,
                generation: event.generation
            )
        #endif
        appliedIndexProjectionHandledGenerationByRootID[event.rootID] = event.generation
        recordHandledWorkspaceAppliedIndexEvent()
    }

    @MainActor
    private func handleHiddenSessionRootAppliedIndexEvent(
        _ event: WorkspaceAppliedIndexBatchEvent
    ) async -> Bool {
        guard let rootLifetimeID = event.rootLifetimeID else { return false }
        let lifetimeKey = HiddenSessionRootLifetimeKey(
            rootID: event.rootID,
            rootLifetimeID: rootLifetimeID
        )
        if event.isRootUnload {
            cancelHiddenSessionSliceRebases(for: lifetimeKey)
            hiddenSessionHandledGenerationByRootLifetime.removeValue(forKey: lifetimeKey)
            return true
        }
        guard let root = await workspaceFileContextStore.roots().first(where: { $0.id == event.rootID }),
              root.kind == .sessionWorktree,
              root.standardizedFullPath == StandardizedPath.absolute(event.rootPath)
        else { return false }

        let handled = hiddenSessionHandledGenerationByRootLifetime[lifetimeKey] ?? 0
        guard event.generation > handled else { return true }
        guard let records = await workspaceFileContextStore.appliedIndexRecordLookup(
            rootID: event.rootID,
            fileIDs: event.modifiedFileIDs,
            folderIDs: []
        ) else { return false }
        let expected = handled &+ 1
        guard event.generation == expected, !event.requiresFullResync else {
            cancelHiddenSessionSliceRebases(for: lifetimeKey)
            hiddenSessionHandledGenerationByRootLifetime[lifetimeKey] = event.generation
            return true
        }

        let modifiedFilesByID = records.filesByID
        let targetsByFileID = await hiddenSessionSliceRebaseTargets(
            physicalRootPath: root.standardizedFullPath,
            modifiedFilesByID: modifiedFilesByID
        ) ?? [:]

        for fileID in event.modifiedFileIDs {
            guard let file = modifiedFilesByID[fileID],
                  let targets = targetsByFileID[fileID],
                  !targets.isEmpty
            else { continue }
            let eventSource = event.modifiedFileSourceSnapshotsByID[fileID]
            let sourceSnapshot: SliceRebaseSourceSnapshot? = eventSource.flatMap { source in
                guard source.rootID == event.rootID,
                      source.rootLifetimeID == rootLifetimeID,
                      source.fileID == fileID,
                      source.relativePath == file.standardizedRelativePath,
                      source.fullPath == file.standardizedFullPath
                else { return nil }
                return SliceRebaseSourceSnapshot(
                    text: source.text,
                    modificationTime: source.modificationTime
                )
            }
            scheduleHiddenSessionSliceRebase(HiddenSessionSliceRebaseRequest(
                rootID: event.rootID,
                rootLifetimeID: rootLifetimeID,
                fileID: fileID,
                physicalRootPath: root.standardizedFullPath,
                physicalFullPath: file.standardizedFullPath,
                relativePath: file.standardizedRelativePath,
                sourceSnapshot: sourceSnapshot,
                targets: targets
            ))
        }
        hiddenSessionHandledGenerationByRootLifetime[lifetimeKey] = event.generation
        return true
    }

    @MainActor
    private func hiddenSessionSliceRebaseTargets(
        physicalRootPath: String,
        modifiedFilesByID: [UUID: WorkspaceFileRecord]
    ) async -> [UUID: [HiddenSessionSliceRebaseTarget]]? {
        guard let provider = sessionWorktreeBindingStatesProvider,
              let workspace = workspaceManager?.activeWorkspace,
              !modifiedFilesByID.isEmpty
        else { return nil }

        // Slice presence and relative-path eligibility are independent of binding
        // authority. Apply them first so the expensive global binding snapshot is
        // requested only for tabs that can target at least one modified file.
        let pathIndex = HiddenSessionSlicePathIndex(
            relativePathsByFileID: modifiedFilesByID.mapValues { $0.standardizedRelativePath }
        )
        let candidateTabs = workspace.composeTabs.compactMap { tab -> (
            tab: ComposeTabState,
            sessionID: UUID,
            slices: [String: [LineRange]],
            candidateFileIDs: Set<UUID>
        )? in
            guard let sessionID = tab.activeAgentSessionID else { return nil }
            let slices = StoredSelectionPathNormalization.standardizedSlices(tab.selection.slices)
            guard !slices.isEmpty else { return nil }
            let candidateFileIDs = pathIndex.matchingFileIDs(for: Array(slices.keys))
            guard !candidateFileIDs.isEmpty else { return nil }
            return (tab, sessionID, slices, candidateFileIDs)
        }
        guard !candidateTabs.isEmpty else { return [:] }

        let bindingStates = provider(Set(candidateTabs.map(\.sessionID)))
        var targetsByFileID: [UUID: [HiddenSessionSliceRebaseTarget]] = [:]
        for candidate in candidateTabs {
            guard case let .hydrated(bindings) = bindingStates[candidate.sessionID] else { continue }
            let matchingBindings = bindings.filter {
                StandardizedPath.absolute(($0.worktreeRootPath as NSString).expandingTildeInPath) == physicalRootPath
            }
            guard matchingBindings.count == 1, let binding = matchingBindings.first else { continue }
            let physicalRootPaths = Set(bindings.map {
                StandardizedPath.absolute(($0.worktreeRootPath as NSString).expandingTildeInPath)
            })
            let fingerprint = AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(bindings)
            guard await workspaceFileContextStore.sessionWorktreeOwnershipCovers(
                ownerID: candidate.sessionID,
                bindingFingerprint: fingerprint,
                physicalRootPaths: physicalRootPaths
            ) else { continue }

            for fileID in candidate.candidateFileIDs {
                guard let file = modifiedFilesByID[fileID],
                      let logicalFullPath = WorkspaceRootBindingProjection.logicalAbsolutePath(
                          forPhysicalPath: file.standardizedFullPath,
                          binding: binding
                      ),
                      candidate.slices[logicalFullPath]?.isEmpty == false
                else { continue }
                targetsByFileID[fileID, default: []].append(HiddenSessionSliceRebaseTarget(
                    identity: WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: candidate.tab.id),
                    logicalFullPath: logicalFullPath,
                    agentSessionID: candidate.sessionID,
                    bindingFingerprint: fingerprint,
                    physicalRootPaths: physicalRootPaths
                ))
            }
        }
        return targetsByFileID
    }

    @MainActor
    private func scheduleHiddenSessionSliceRebase(_ request: HiddenSessionSliceRebaseRequest) {
        let fullPath = request.physicalFullPath
        if sliceRebaseSourceSnapshotByFullPath[fullPath] == nil, let sourceSnapshot = request.sourceSnapshot {
            sliceRebaseSourceSnapshotByFullPath[fullPath] = sourceSnapshot
        }
        guard sliceRebaseSourceSnapshotByFullPath[fullPath] != nil else { return }
        let lifetimeKey = HiddenSessionRootLifetimeKey(
            rootID: request.rootID,
            rootLifetimeID: request.rootLifetimeID
        )
        hiddenSessionRootLifetimeByPhysicalPath[fullPath] = lifetimeKey
        registerSliceRebaseTask(fullPath: fullPath) { [weak self] taskID in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, !Task.isCancelled else { return }
            if let commitTask = sliceRebaseCommitTasksByFullPath[fullPath] {
                await commitTask.value
            }
            let registrationGeneration = sliceRebaseRegistrationGenerationByFullPath[fullPath, default: 0]
            guard await isHiddenSessionSliceRebaseCurrent(
                request,
                taskID: taskID,
                registrationGeneration: registrationGeneration
            ), let sourceSnapshot = sliceRebaseSourceSnapshotByFullPath[fullPath],
            let loadedSnapshot = await stableSliceRebaseSnapshot(
                rootID: request.rootID,
                relativePath: request.relativePath
            ), await isHiddenSessionSliceRebaseCurrent(
                request,
                taskID: taskID,
                registrationGeneration: registrationGeneration
            )
            else { return }

            var currentTargets: [HiddenSessionSliceRebaseTarget] = []
            for target in request.targets where await isHiddenSessionSliceRebaseTargetCurrent(target) {
                currentTargets.append(target)
            }
            guard !currentTargets.isEmpty else { return }

            var partitionCommits: [SlicePartitionRebaseCommit] = []
            for target in currentTargets {
                guard let expectedLogicalRanges = await hiddenSessionSliceRangesIfTargetCurrent(target) else {
                    continue
                }
                let scope = PartitionScope(
                    workspaceID: target.identity.workspaceID,
                    tabID: target.identity.tabID
                )
                let data = await selectionSliceCoordinator.loadSlices(
                    forRootPath: request.physicalRootPath,
                    scope: scope
                )
                guard let stored = data[request.relativePath], !stored.ranges.isEmpty else { continue }
                let oldText = sliceRebaseSourceText(
                    sourceSnapshot: sourceSnapshot,
                    stored: stored,
                    currentText: loadedSnapshot.text
                )
                guard oldText != loadedSnapshot.text else { continue }
                let computed = await Self.computeSliceRebaseConsumer(
                    oldText: oldText,
                    newText: loadedSnapshot.text,
                    stored: stored,
                    fullPath: fullPath,
                    scope: "hidden-partition"
                )
                guard !computed.isStale else { continue }
                partitionCommits.append(SlicePartitionRebaseCommit(
                    scope: scope,
                    ranges: computed.ranges,
                    anchors: computed.anchors,
                    expectedStoredSlices: stored,
                    hiddenSessionTarget: target,
                    expectedLogicalRanges: expectedLogicalRanges
                ))
            }

            #if DEBUG
                if let hiddenSessionSliceRebaseWillCommitHandler {
                    await hiddenSessionSliceRebaseWillCommitHandler(fullPath)
                }
            #endif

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
                guard await isHiddenSessionSliceRebaseCurrent(
                    request,
                    taskID: taskID,
                    registrationGeneration: registrationGeneration
                ) else { return }
                for commit in partitionCommits {
                    guard await isHiddenSessionSliceRebaseCurrent(
                        request,
                        taskID: taskID,
                        registrationGeneration: registrationGeneration
                    ) else { return }
                    if let target = commit.hiddenSessionTarget,
                       let expectedLogicalRanges = commit.expectedLogicalRanges
                    {
                        guard await hiddenSessionSliceRangesIfTargetCurrent(target) == expectedLogicalRanges else {
                            continue
                        }
                    }
                    do {
                        guard try await selectionSliceCoordinator.applyPartitionUpdatesIfCurrent(
                            forRootPath: request.physicalRootPath,
                            scope: commit.scope,
                            updates: [
                                request.relativePath: PartitionStore.SliceUpdate(
                                    ranges: commit.ranges,
                                    fileModificationTime: loadedSnapshot.modificationTime,
                                    anchors: commit.anchors
                                )
                            ],
                            mode: .setPaths,
                            expectedCurrent: [request.relativePath: commit.expectedStoredSlices]
                        ) != nil else {
                            return
                        }
                    } catch {
                        return
                    }
                }
                var stillCurrentTargets: [HiddenSessionSliceRebaseTarget] = []
                for target in currentTargets where await isHiddenSessionSliceRebaseTargetCurrent(target) {
                    stillCurrentTargets.append(target)
                }
                guard !stillCurrentTargets.isEmpty else { return }
                let targets = stillCurrentTargets.map { (identity: $0.identity, fullPath: $0.logicalFullPath) }
                await workspaceManager?.rebaseSlicesForFilesAcrossTabs(
                    targets: targets,
                    asyncTransform: { identity, logicalFullPath, currentRanges in
                        if let commit = partitionCommits.first(where: { commit in
                            guard let target = commit.hiddenSessionTarget else { return false }
                            return target.identity == identity && target.logicalFullPath == logicalFullPath
                        }), let expectedLogicalRanges = commit.expectedLogicalRanges {
                            let normalizedCurrent = SliceRangeMath.normalize(currentRanges)
                            let normalizedCommitted = SliceRangeMath.normalize(commit.ranges)
                            if normalizedCurrent == normalizedCommitted {
                                return normalizedCurrent
                            }
                            if normalizedCurrent == SliceRangeMath.normalize(expectedLogicalRanges) {
                                return normalizedCommitted
                            }
                        }

                        return await Task.detached(priority: .utility) {
                            let engineStartedMS = ProcessInfo.processInfo.systemUptime * 1000
                            let result = SliceRebaseEngine.rebase(
                                oldText: sourceSnapshot.text,
                                newText: loadedSnapshot.text,
                                oldRanges: currentRanges,
                                anchors: nil
                            )
                            #if DEBUG
                                MCPApplyEditsRebaseProbeRecorder.recordEngineCall(
                                    fullPath: logicalFullPath,
                                    durationMS: ProcessInfo.processInfo.systemUptime * 1000 - engineStartedMS,
                                    scope: "hidden-tab"
                                )
                            #endif
                            return result.isStale ? currentRanges : result.rebased
                        }.value
                    }
                )
                guard await isHiddenSessionSliceRebaseCurrent(
                    request,
                    taskID: taskID,
                    registrationGeneration: registrationGeneration
                ) else { return }
                sliceRebaseSourceSnapshotByFullPath[fullPath] = loadedSnapshot
            }
            sliceRebaseCommitTasksByFullPath[fullPath] = commitTask
            await commitTask.value
        }
    }

    @MainActor
    private func isHiddenSessionSliceRebaseCurrent(
        _ request: HiddenSessionSliceRebaseRequest,
        taskID: UUID,
        registrationGeneration: UInt64
    ) async -> Bool {
        guard !Task.isCancelled,
              sliceRebaseTaskIDsByFullPath[request.physicalFullPath] == taskID,
              sliceRebaseRegistrationGenerationByFullPath[request.physicalFullPath, default: 0] == registrationGeneration,
              hiddenSessionRootLifetimeByPhysicalPath[request.physicalFullPath] == HiddenSessionRootLifetimeKey(
                  rootID: request.rootID,
                  rootLifetimeID: request.rootLifetimeID
              ), await workspaceFileContextStore.sliceRebaseFileIsCurrent(
                  rootID: request.rootID,
                  rootLifetimeID: request.rootLifetimeID,
                  fileID: request.fileID,
                  relativePath: request.relativePath,
                  fullPath: request.physicalFullPath
              )
        else { return false }
        return true
    }

    @MainActor
    private func isHiddenSessionSliceRebaseTargetCurrent(
        _ target: HiddenSessionSliceRebaseTarget
    ) async -> Bool {
        await hiddenSessionSliceRangesIfTargetCurrent(target) != nil
    }

    @MainActor
    private func hiddenSessionSliceRangesIfTargetCurrent(
        _ target: HiddenSessionSliceRebaseTarget
    ) async -> [LineRange]? {
        guard let manager = workspaceManager,
              let tab = manager.composeTab(for: target.identity),
              tab.activeAgentSessionID == target.agentSessionID,
              let ranges = StoredSelectionPathNormalization.standardizedSlices(tab.selection.slices)[target.logicalFullPath],
              !ranges.isEmpty,
              case let .hydrated(bindings) = sessionWorktreeBindingState(for: target.agentSessionID)
        else { return nil }
        guard AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(bindings) == target.bindingFingerprint,
              Set(bindings.map {
                  StandardizedPath.absolute(($0.worktreeRootPath as NSString).expandingTildeInPath)
              }) == target.physicalRootPaths,
              await workspaceFileContextStore.sessionWorktreeOwnershipCovers(
                  ownerID: target.agentSessionID,
                  bindingFingerprint: target.bindingFingerprint,
                  physicalRootPaths: target.physicalRootPaths
              )
        else { return nil }
        return SliceRangeMath.normalize(ranges)
    }

    @MainActor
    private func cancelHiddenSessionSliceRebases(for lifetimeKey: HiddenSessionRootLifetimeKey) {
        let paths = hiddenSessionRootLifetimeByPhysicalPath.compactMap { path, key in
            key == lifetimeKey ? path : nil
        }
        for path in paths {
            sliceRebaseTasksByFullPath.removeValue(forKey: path)?.cancel()
            sliceRebaseCommitTasksByFullPath.removeValue(forKey: path)?.cancel()
            sliceRebaseTaskIDsByFullPath.removeValue(forKey: path)
            sliceRebaseCommitIDsByFullPath.removeValue(forKey: path)
            sliceRebaseSourceSnapshotByFullPath.removeValue(forKey: path)
            hiddenSessionRootLifetimeByPhysicalPath.removeValue(forKey: path)
        }
    }

    @MainActor
    private func currentWorkspaceAppliedIndexRoot(
        for event: WorkspaceAppliedIndexBatchEvent
    ) -> (rootKey: RootKey, root: FolderViewModel)? {
        let rootKey = rootKey(forPath: event.rootPath)
        guard workspaceFileContextRootsByRootKey[rootKey]?.id == event.rootID,
              let root = rootFolders.first(where: { $0.id == event.rootID }),
              root.standardizedFullPath == rootKey,
              fileHierarchyIndex.foldersByID[event.rootID] === root
        else {
            return nil
        }
        return (rootKey, root)
    }

    @MainActor
    private func isCurrentWorkspaceAppliedIndexRoot(
        for event: WorkspaceAppliedIndexBatchEvent,
        targetRootVM: FolderViewModel
    ) -> Bool {
        guard !Task.isCancelled,
              let current = currentWorkspaceAppliedIndexRoot(for: event)
        else {
            return false
        }
        return current.root === targetRootVM
    }

    @MainActor
    func isCurrentAttachedRoot(
        _ root: FolderViewModel,
        expectedRootID: UUID? = nil
    ) -> Bool {
        guard !Task.isCancelled else { return false }
        let rootKey = StandardizedPath.absolute(root.standardizedFullPath)
        let rootID = expectedRootID ?? root.id
        return root.id == rootID
            && workspaceFileContextRootsByRootKey[rootKey]?.id == rootID
            && rootFolders.contains(where: { $0 === root })
            && fileHierarchyIndex.foldersByID[rootID] === root
            && fileHierarchyIndex.foldersByFullPath[rootKey] === root
    }

    @MainActor
    private func recordHandledWorkspaceAppliedIndexEvent() {
        #if DEBUG
            appliedIndexProjectionHandledEventCount += 1
            notifyAppliedIndexProjectionStateChanged()
        #endif
    }

    @MainActor
    private func resyncAndRecordWorkspaceAppliedIndexProjection(
        for event: WorkspaceAppliedIndexBatchEvent,
        rootKey: RootKey,
        targetRootVM: FolderViewModel
    ) async -> Bool {
        guard let resyncedGeneration = await resyncWorkspaceAppliedIndexProjection(
            for: event,
            rootKey: rootKey,
            targetRootVM: targetRootVM
        ) else {
            return false
        }
        appliedIndexProjectionHandledGenerationByRootID[event.rootID] = resyncedGeneration
        #if DEBUG
            appliedIndexProjectionCanonicalResyncCount += 1
        #endif
        recordHandledWorkspaceAppliedIndexEvent()
        return true
    }

    @MainActor
    private func resolveContiguousWorkspaceAppliedIndexModificationTargets(
        for event: WorkspaceAppliedIndexBatchEvent,
        rootKey: RootKey,
        targetRootVM: FolderViewModel
    ) async -> WorkspaceAppliedIndexModificationResolution {
        var filesByID: [UUID: FileViewModel] = [:]
        filesByID.reserveCapacity(event.modifiedFileIDs.count)
        var missingFileIDs: [UUID] = []
        missingFileIDs.reserveCapacity(event.modifiedFileIDs.count)
        for fileID in event.modifiedFileIDs {
            guard let file = projectedFileForAppliedIndexModification(id: fileID) else {
                missingFileIDs.append(fileID)
                continue
            }
            guard isConsistentProjectedFile(file, id: fileID, rootKey: rootKey) else {
                return .requiresCanonicalResync
            }
            filesByID[fileID] = file
        }

        var foldersByID: [UUID: FolderViewModel] = [:]
        foldersByID.reserveCapacity(event.modifiedFolderIDs.count)
        var missingFolderIDs: [UUID] = []
        missingFolderIDs.reserveCapacity(event.modifiedFolderIDs.count)
        for folderID in event.modifiedFolderIDs {
            guard let folder = projectedFolderForAppliedIndexModification(id: folderID) else {
                missingFolderIDs.append(folderID)
                continue
            }
            guard isConsistentProjectedFolder(folder, id: folderID, rootKey: rootKey) else {
                return .requiresCanonicalResync
            }
            foldersByID[folderID] = folder
        }

        guard !missingFileIDs.isEmpty || !missingFolderIDs.isEmpty else {
            return .targets(WorkspaceAppliedIndexModificationTargets(
                filesByID: filesByID,
                foldersByID: foldersByID
            ))
        }

        guard let lookup = await workspaceFileContextStore.appliedIndexRecordLookup(
            rootID: event.rootID,
            fileIDs: missingFileIDs,
            folderIDs: missingFolderIDs
        ),
            lookup.root.id == event.rootID,
            lookup.root.standardizedFullPath == rootKey,
            lookup.generation >= event.generation
        else {
            return .requiresCanonicalResync
        }
        guard !Task.isCancelled,
              let current = currentWorkspaceAppliedIndexRoot(for: event),
              current.root === targetRootVM
        else {
            return .rootNoLongerCurrent
        }

        for (fileID, file) in filesByID {
            guard isConsistentProjectedFile(file, id: fileID, rootKey: rootKey) else {
                return .requiresCanonicalResync
            }
        }
        for (folderID, folder) in foldersByID {
            guard isConsistentProjectedFolder(folder, id: folderID, rootKey: rootKey) else {
                return .requiresCanonicalResync
            }
        }

        for fileID in missingFileIDs {
            guard let record = lookup.filesByID[fileID] else {
                return .requiresCanonicalResync
            }
            let fileByID = fileHierarchyIndex.filesByID[fileID]
            let fileByPath = fileHierarchyIndex.filesByFullPath[record.standardizedFullPath]
            switch (fileByID, fileByPath) {
            case (nil, nil):
                continue
            case let (idFile?, pathFile?) where idFile === pathFile
                && isConsistentProjectedFile(
                    idFile,
                    id: fileID,
                    rootKey: rootKey,
                    expectedFullPath: record.standardizedFullPath
                ):
                filesByID[fileID] = idFile
            default:
                return .requiresCanonicalResync
            }
        }

        for folderID in missingFolderIDs {
            guard let record = lookup.foldersByID[folderID] else {
                return .requiresCanonicalResync
            }
            let folderByID = fileHierarchyIndex.foldersByID[folderID]
            let folderByPath = fileHierarchyIndex.foldersByFullPath[record.standardizedFullPath]
            switch (folderByID, folderByPath) {
            case (nil, nil):
                continue
            case let (idFolder?, pathFolder?) where idFolder === pathFolder
                && isConsistentProjectedFolder(
                    idFolder,
                    id: folderID,
                    rootKey: rootKey,
                    expectedFullPath: record.standardizedFullPath
                ):
                foldersByID[folderID] = idFolder
            default:
                return .requiresCanonicalResync
            }
        }

        return .targets(WorkspaceAppliedIndexModificationTargets(
            filesByID: filesByID,
            foldersByID: foldersByID
        ))
    }

    @MainActor
    private func resolveStrictWorkspaceAppliedIndexModificationTargets(
        for event: WorkspaceAppliedIndexBatchEvent,
        rootKey: RootKey
    ) -> WorkspaceAppliedIndexModificationTargets? {
        var filesByID: [UUID: FileViewModel] = [:]
        filesByID.reserveCapacity(event.modifiedFileIDs.count)
        for fileID in event.modifiedFileIDs {
            guard let file = projectedFileForAppliedIndexModification(id: fileID),
                  isConsistentProjectedFile(file, id: fileID, rootKey: rootKey)
            else {
                return nil
            }
            filesByID[fileID] = file
        }

        var foldersByID: [UUID: FolderViewModel] = [:]
        foldersByID.reserveCapacity(event.modifiedFolderIDs.count)
        for folderID in event.modifiedFolderIDs {
            guard let folder = projectedFolderForAppliedIndexModification(id: folderID),
                  isConsistentProjectedFolder(folder, id: folderID, rootKey: rootKey)
            else {
                return nil
            }
            foldersByID[folderID] = folder
        }
        return WorkspaceAppliedIndexModificationTargets(filesByID: filesByID, foldersByID: foldersByID)
    }

    @MainActor
    private func isConsistentProjectedFile(
        _ file: FileViewModel,
        id: UUID,
        rootKey: RootKey,
        expectedFullPath: String? = nil
    ) -> Bool {
        file.id == id
            && file.standardizedRootFolderPath == rootKey
            && (expectedFullPath.map { file.standardizedFullPath == $0 } ?? true)
            && fileHierarchyIndex.filesByID[id] === file
            && fileHierarchyIndex.filesByFullPath[file.standardizedFullPath] === file
    }

    @MainActor
    private func isConsistentProjectedFolder(
        _ folder: FolderViewModel,
        id: UUID,
        rootKey: RootKey,
        expectedFullPath: String? = nil
    ) -> Bool {
        folder.id == id
            && StandardizedPath.absolute(folder.rootPath) == rootKey
            && (expectedFullPath.map { folder.standardizedFullPath == $0 } ?? true)
            && fileHierarchyIndex.foldersByID[id] === folder
            && fileHierarchyIndex.foldersByFullPath[folder.standardizedFullPath] === folder
    }

    @MainActor
    private func resyncWorkspaceAppliedIndexProjection(
        for event: WorkspaceAppliedIndexBatchEvent,
        rootKey: RootKey,
        targetRootVM: FolderViewModel
    ) async -> UInt64? {
        guard let snapshot = await workspaceFileContextStore.appliedIndexRootSnapshot(rootID: event.rootID),
              snapshot.root.id == event.rootID,
              snapshot.root.standardizedFullPath == rootKey,
              snapshot.generation >= event.generation,
              let current = currentWorkspaceAppliedIndexRoot(for: event),
              current.root === targetRootVM
        else {
            return nil
        }

        rebuildFileHierarchyIndex(for: targetRootVM)

        let canonicalFilePaths = Set(snapshot.files.map(\.standardizedFullPath))
        let canonicalFolderPaths = Set(snapshot.folders.map(\.standardizedFullPath)).union([rootKey])
        let currentFilePaths = fileHierarchyIndex.filePathsByRoot[rootKey]
            ?? Set(fileHierarchyIndex.filesByFullPath.keys.filter { StandardizedPath.isDescendant($0, of: rootKey) })
        let currentFolderPaths = fileHierarchyIndex.folderPathsByRoot[rootKey]
            ?? Set(fileHierarchyIndex.foldersByFullPath.keys.filter { StandardizedPath.isDescendant($0, of: rootKey) })

        let upsertedFiles = snapshot.files.filter { record in
            fileHierarchyIndex.filesByFullPath[record.standardizedFullPath]?.id != record.id
        }
        let upsertedFolders = snapshot.folders.filter { record in
            !record.standardizedRelativePath.isEmpty
                && fileHierarchyIndex.foldersByFullPath[record.standardizedFullPath]?.id != record.id
        }
        let modifiedFileIDs = snapshot.files.compactMap { record -> UUID? in
            guard let modificationDate = record.modificationDate,
                  let currentFile = fileHierarchyIndex.filesByFullPath[record.standardizedFullPath],
                  currentFile.id == record.id,
                  currentFile.modificationDate != modificationDate
            else {
                return nil
            }
            return record.id
        }
        let modifiedFolderIDs = snapshot.folders.compactMap { record -> UUID? in
            guard !record.standardizedRelativePath.isEmpty,
                  let modificationDate = record.modificationDate,
                  let currentFolder = fileHierarchyIndex.foldersByFullPath[record.standardizedFullPath],
                  currentFolder.id == record.id,
                  currentFolder.modificationDate != modificationDate
            else {
                return nil
            }
            return record.id
        }
        let removedFilePaths = currentFilePaths.subtracting(canonicalFilePaths).map {
            StandardizedPath.relative(String($0.dropFirst(rootKey.count)))
        }
        let removedFolderPaths = currentFolderPaths.subtracting(canonicalFolderPaths).map {
            StandardizedPath.relative(String($0.dropFirst(rootKey.count)))
        }

        guard !upsertedFiles.isEmpty || !upsertedFolders.isEmpty
            || !removedFilePaths.isEmpty || !removedFolderPaths.isEmpty
            || !modifiedFileIDs.isEmpty || !modifiedFolderIDs.isEmpty
        else {
            return snapshot.generation
        }

        let resyncEvent = WorkspaceAppliedIndexBatchEvent(
            rootID: event.rootID,
            rootPath: rootKey,
            generation: snapshot.generation,
            upsertedFiles: upsertedFiles,
            upsertedFolders: upsertedFolders,
            removedFilePaths: removedFilePaths,
            removedFolderPaths: removedFolderPaths,
            modifiedFileIDs: modifiedFileIDs,
            modifiedFolderIDs: modifiedFolderIDs
        )
        guard let modificationTargets = resolveStrictWorkspaceAppliedIndexModificationTargets(
            for: resyncEvent,
            rootKey: rootKey
        ), await applyWorkspaceAppliedIndexEvent(
            resyncEvent,
            rootKey: rootKey,
            targetRootVM: targetRootVM,
            useCanonicalSnapshotMetadata: true,
            modificationTargets: modificationTargets
        ) else {
            return nil
        }
        return snapshot.generation
    }

    @MainActor
    private func applyWorkspaceAppliedIndexEvent(
        _ event: WorkspaceAppliedIndexBatchEvent,
        rootKey: RootKey,
        targetRootVM: FolderViewModel,
        useCanonicalSnapshotMetadata: Bool,
        modificationTargets: WorkspaceAppliedIndexModificationTargets
    ) async -> Bool {
        guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
            return false
        }

        var needsIndexRebuild = useCanonicalSnapshotMetadata
        var topologyChanged = false
        var dirtyFolders: [UUID: FolderViewModel] = [:]
        var removedSubtrees: [RemovedFolderSubtree] = []
        let sortedFolders = WorkspaceAppliedIndexFolderOrdering.sorted(event.upsertedFolders)
        for folder in sortedFolders where folder.rootID == event.rootID && !folder.standardizedRelativePath.isEmpty {
            if let outcome = handleNewFolder(record: folder, onRootFolder: targetRootVM) {
                topologyChanged = true
                if let parent = outcome.parentFolderForStateRecompute {
                    dirtyFolders[parent.id] = parent
                }
            }
        }
        for file in event.upsertedFiles where file.rootID == event.rootID {
            guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
                return false
            }
            let outcome = await handleNewFile(
                record: file,
                onRootFolder: targetRootVM,
                useRecordModificationDateForExistingFile: useCanonicalSnapshotMetadata
            )
            guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
                return false
            }
            if let outcome {
                topologyChanged = true
                if let parent = outcome.parentFolderForStateRecompute {
                    dirtyFolders[parent.id] = parent
                }
            }
        }

        var removedFileFullPaths = Set(event.removedFilePaths.map {
            StandardizedPath.join(standardizedRoot: rootKey, standardizedRelativePath: $0)
        })
        for fileID in event.removedFileIDs {
            if let file = fileHierarchyIndex.filesByID[fileID], file.standardizedRootFolderPath == rootKey {
                removedFileFullPaths.insert(file.standardizedFullPath)
            }
        }
        for fullPath in removedFileFullPaths {
            guard let fileVM = findFileByFullPath(fullPath) else { continue }
            let formerParent = fileVM.parentFolder ?? parentFolderForRelativePath(fileVM.relativePath, under: targetRootVM)
            removeFileFromParentChildrenArray(fileVM)
            fileHierarchyIndex.removeFile(forKey: fullPath, expectedRootKey: rootKey)
            topologyChanged = true
            if let formerParent { dirtyFolders[formerParent.id] = formerParent }
        }

        var removedFolderRelativePaths = Set(event.removedFolderPaths.map(StandardizedPath.relative))
        for folderID in event.removedFolderIDs {
            if let folder = fileHierarchyIndex.foldersByID[folderID],
               folder !== targetRootVM,
               StandardizedPath.absolute(folder.rootPath) == rootKey
            {
                removedFolderRelativePaths.insert(folder.relativePath)
            }
        }
        var unmatchedRemovedFolderFullPaths = Set<String>()
        for path in removedFolderRelativePaths.sorted(by: { $0.count > $1.count }) where !path.isEmpty {
            if let removed = removeFolderRecursive(in: targetRootVM, relativePath: path) {
                removedSubtrees.append(removed)
                topologyChanged = true
                if let parent = removed.formerParentFolder ?? parentFolderForRelativePath(path, under: targetRootVM) {
                    dirtyFolders[parent.id] = parent
                }
            } else {
                let fullPath = StandardizedPath.join(
                    standardizedRoot: rootKey,
                    standardizedRelativePath: path
                )
                unmatchedRemovedFolderFullPaths.insert(fullPath)
            }
        }
        if !needsIndexRebuild,
           fileHierarchyIndex.hasIndexedPaths(inRemovedFolders: unmatchedRemovedFolderFullPaths, rootKey: rootKey)
        {
            needsIndexRebuild = true
        }
        if !removedSubtrees.isEmpty {
            let cleanupOutcome = performBatchedIncrementalRemovedSubtreeCleanup(removedSubtrees, rootKey: rootKey)
            if !cleanupOutcome.succeeded {
                needsIndexRebuild = true
            }
        }

        for fileID in event.modifiedFileIDs {
            guard let fileVM = modificationTargets.filesByID[fileID] else { continue }
            let sourceSnapshot = await trustworthySliceRebaseSourceSnapshot(for: fileVM)
            let date: Date
            do {
                date = try await workspaceFileContextStore.fileModificationDate(
                    rootID: event.rootID,
                    relativePath: fileVM.relativePath
                )
            } catch {
                date = Date()
            }
            guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
                return false
            }
            await fileVM.setModificationDate(date, forceInvalidation: true)
            guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
                return false
            }
            scheduleSliceRebasesForModifiedFiles([
                ReplaySliceRebaseRequest(
                    file: fileVM,
                    relativePath: fileVM.relativePath,
                    sourceSnapshot: sourceSnapshot
                )
            ])
        }
        for folderID in event.modifiedFolderIDs {
            guard let folderVM = modificationTargets.foldersByID[folderID] else { continue }
            let date = try? await workspaceFileContextStore.itemModificationDateIfAvailable(
                rootID: event.rootID,
                relativePath: folderVM.relativePath
            )
            guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
                return false
            }
            if let date {
                folderVM.setModificationDate(date)
            }
        }

        guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
            return false
        }
        flushPendingInserts()
        if topologyChanged {
            if dirtyFolders.isEmpty {
                _ = updateFolderStateRecursive(targetRootVM)
            } else {
                recomputeAncestorStates(startingAtFolders: Array(dirtyFolders.values))
            }
        }
        if needsIndexRebuild {
            rebuildFileHierarchyIndex(for: targetRootVM)
        }
        publishRootFoldersChanged()
        fileSystemDeltasAppliedPublisher.send(FileSystemDeltasAppliedEvent(rootKey: rootKey, deltas: []))
        invalidateStaticSnapshot(forRootFullPath: targetRootVM.standardizedFullPath)
        return true
    }

    @MainActor
    private func projectedFileForAppliedIndexModification(id: UUID) -> FileViewModel? {
        #if DEBUG
            appliedIndexProjectionDirectFileIDLookupCount += 1
        #endif
        let file = fileHierarchyIndex.filesByID[id]
        #if DEBUG
            if file == nil { appliedIndexProjectionDirectIDLookupMissCount += 1 }
        #endif
        return file
    }

    @MainActor
    private func projectedFolderForAppliedIndexModification(id: UUID) -> FolderViewModel? {
        #if DEBUG
            appliedIndexProjectionDirectFolderIDLookupCount += 1
        #endif
        let folder = fileHierarchyIndex.foldersByID[id]
        #if DEBUG
            if folder == nil { appliedIndexProjectionDirectIDLookupMissCount += 1 }
        #endif
        return folder
    }

    @MainActor
    func handleCodemapMarkerReadiness(
        _ event: WorkspaceCodemapMarkerReadinessEvent
    ) {
        guard visibleRootFolders.contains(where: { $0.id == event.rootEpoch.rootID }) else { return }
        incrementCodemapMarkerReadinessRevision()
        guard codemapAutoEnabled, autoCodemapReadinessRetryPending,
              event.changes.contains(where: { change in
                  change.state == .ready && autoCodemapPendingMarkers.contains(
                      AutomaticCodemapPendingMarker(
                          rootEpoch: event.rootEpoch,
                          fileID: change.fileID,
                          requestGeneration: change.requestGeneration
                      )
                  ) && change.pathGeneration == change.requestGeneration
              })
        else { return }
        scheduleAutoCodemapSync(readinessTriggered: true)
    }

    @MainActor
    func handleCodemapRootStatus(_ update: WorkspaceCodemapRootStatusUpdate) {
        if let acceptedCodemapRootStatusRevision,
           update.revision <= acceptedCodemapRootStatusRevision
        {
            return
        }
        acceptedCodemapRootStatusRevision = update.revision
        let next = Dictionary(uniqueKeysWithValues: update.roots.map {
            ($0.rootEpoch.rootID, $0)
        })
        guard next != codemapRootStatusesByRootID else { return }
        codemapRootStatusesByRootID = next
        codemapRootStatusesChangedSubject.send(())
        if codemapAutoEnabled, autoCodemapReadinessRetryPending,
           update.roots.contains(where: { root in
               visibleRootFolders.contains(where: { $0.id == root.rootEpoch.rootID }) &&
                   (
                       root.availability == .ready || root.availability == .updating ||
                           root.availability == .reconciling
                   )
           })
        {
            scheduleAutoCodemapSync(readinessTriggered: true)
        }
    }

    func cancelAllLoadingTasks() {
        invalidateAllRootLoadTokens()
        // Cancel the currently running folder loading task, if any.
        currentFolderLoadingTask?.cancel()
        currentFolderLoadingTask = nil
        currentFolderLoadingTaskID = nil

        // Remove any partially added folder.
        removeFolderBeingAdded()

        // Update the loading state.
        setIsLoading(false)
    }

    func waitForAllLoadsToFinish() async {
        print("waitForAllLoadsToFinish() is now a no-op in the absence of tracked tasks.")
        await MainActor.run {
            setIsLoading(false)
        }
    }
}
