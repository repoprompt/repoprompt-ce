import Combine
import CryptoKit
import Foundation
import os
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension WorkspaceManagerViewModel {
    // MARK: - INDEX LOAD/SAVE

    func loadWorkspaceIndex() -> [WorkspaceIndexEntry] {
        Self.loadWorkspaceIndex(from: workspaceIndexFileURL)
    }

    nonisolated static func loadWorkspaceIndex(from indexURL: URL) -> [WorkspaceIndexEntry] {
        guard FileManager.default.fileExists(atPath: indexURL.path) else { return [] }

        do {
            let data = try Data(contentsOf: indexURL)
            return try JSONDecoder().decode([WorkspaceIndexEntry].self, from: data)
        } catch {
            print("Failed to load workspaceIndex.json: \(error)")
            return []
        }
    }

    private func saveWorkspaceIndex(_ entries: [WorkspaceIndexEntry]) throws {
        guard domainWorkspaceAuthorityClient == nil else { return }
        try ensureBaseRootExists(at: currentBaseRoot)
        let data = try JSONEncoder().encode(entries)
        try data.write(to: workspaceIndexFileURL, options: .atomic)
    }

    private func saveWorkspaceIndexAsync(_ entries: [WorkspaceIndexEntry]) async throws {
        guard domainWorkspaceAuthorityClient == nil else { return }
        try ensureBaseRootExists(at: currentBaseRoot)
        let data = try JSONEncoder().encode(entries)
        await workspaceDiskWriter.enqueue(data: data, url: workspaceIndexFileURL)
    }

    /// Reloads the workspace list from disk, preserving the active workspace
    func reloadWorkspacesFromDisk() {
        if let domainWorkspaceAuthorityClient {
            reloadWorkspacesTask?.cancel()
            let token = UUID()
            reloadWorkspacesToken = token
            reloadWorkspacesTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { if reloadWorkspacesToken == token { reloadWorkspacesTask = nil } }
                let attempt = beginDomainCatalogAttempt()
                let snapshot = await domainWorkspaceAuthorityClient.snapshot()
                guard !Task.isCancelled, !isPreparingForWindowClose else { return }
                let loaded: [WorkspaceModel]
                do {
                    loaded = try snapshot.workspaces.map { try decodeDomainWorkspaceCatalogRecord($0) }
                } catch {
                    // All-or-nothing: a partially decoded catalog must never remove membership.
                    reportDomainCatalogFailure(
                        .modelProjection(error.localizedDescription), error: error, snapshot: snapshot, attempt: attempt
                    )
                    return
                }
                applyDomainWorkspaceCatalog(
                    snapshot, projection: .full(loaded), preferredActiveWorkspaceID: activeWorkspaceID,
                    rootMapPolicy: .decodedModels, attempt: attempt
                )
            }
            return
        }
        let currentActiveID = activeWorkspaceID
        let base = currentBaseRoot
        let indexURL = workspaceIndexFileURL

        // Cancel any existing task and start a fresh one
        reloadWorkspacesTask?.cancel()
        let token = UUID()
        reloadWorkspacesToken = token

        let diskWriter = workspaceDiskWriter
        reloadWorkspacesTask = Task.detached(priority: .utility) { [weak self, indexURL, base, currentActiveID, token, diskWriter] in
            let indexEntries = Self.loadWorkspaceIndex(from: indexURL)
            var loadedMutable: [WorkspaceModel] = []

            for entry in indexEntries {
                if Task.isCancelled {
                    return
                }

                let wURL: URL
                if let customURL = entry.customStoragePath {
                    wURL = customURL.appendingPathComponent("workspace.json")
                } else {
                    let folder = base.appendingPathComponent(
                        DomainWorkspaceStoragePath.directoryName(name: entry.name, id: entry.id)
                    )
                    wURL = folder.appendingPathComponent("workspace.json")
                }

                if FileManager.default.fileExists(atPath: wURL.path) {
                    do {
                        if let workspace = try Self.loadPersistedWorkspaceFromFile(
                            at: wURL,
                            scheduleNormalizationWriteback: true,
                            workspaceDiskWriter: diskWriter
                        ) {
                            loadedMutable.append(workspace)
                        }
                    } catch {
                        print("Error loading workspace from new scheme: \(error)")
                    }
                } else {
                    print("No workspace.json found for \(entry.name) at \(wURL.path)")
                }
            }

            // Freeze mutable collection before crossing actor boundary
            let loaded = loadedMutable
            if Task.isCancelled {
                return
            }

            await MainActor.run { [weak self, loaded, token, currentActiveID] in
                guard let self else { return }
                // Only apply if this is the latest issued task
                guard reloadWorkspacesToken == token else { return }

                workspaces = loaded
                recordRepoPathBaselines(for: loaded)
                if let currentActiveID,
                   activeWorkspaceID == currentActiveID,
                   loaded.contains(where: { $0.id == currentActiveID })
                {
                    setActiveWorkspaceID(currentActiveID)
                }

                // Clear running task reference
                reloadWorkspacesTask = nil
            }
        }
    }

    func postWorkspaceRepoPathsDidChange(for workspaceID: UUID) {
        NotificationCenter.default.post(
            name: .workspaceRepoPathsDidChange,
            object: nil,
            userInfo: [
                "managerID": instanceID,
                "workspaceID": workspaceID
            ]
        )
    }

    func scheduleRootNotificationRefresh(workspaceID: UUID) {
        guard !rootReconciliationClosing, rootNotificationTasks[workspaceID] == nil else { return }
        rootNotificationTasks[workspaceID] = Task { @MainActor [weak self] in
            await self?.mergeRepoPathsFromDisk(for: workspaceID)
            self?.rootNotificationTasks.removeValue(forKey: workspaceID)
            #if DEBUG
                self?.rootNotificationDidFinishForTesting?(workspaceID)
            #endif
        }
    }

    private func mergeRepoPathsFromDisk(for workspaceID: UUID) async {
        if domainWorkspaceAuthorityClient != nil {
            await refreshCanonicalRootState(workspaceID: workspaceID)
            guard !rootReconciliationClosing, workspace(withID: workspaceID) != nil else { return }
            if activeWorkspaceID != workspaceID || isRefreshing || isSwitchingWorkspace {
                pendingRepoPathSyncWorkspaceIDs.insert(workspaceID)
                return
            }
            guard let ticket = requestRootReconciliation(workspaceID: workspaceID) else { return }
            do { _ = try await awaitRootReconciliationCompletion(ticket: ticket) }
            catch {
                if !Task.isCancelled, !rootReconciliationClosing, activeWorkspaceID == workspaceID {
                    reportRootEditFailure(error, workspaceID: workspaceID, source: .directUnknown)
                }
            }
            return
        }
        guard let index = workspaceIndex(for: workspaceID) else { return }
        let fileURL = workspaceFileURL(for: workspaces[index])
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }

        do {
            let diskWorkspace = try await Self.loadWorkspaceFromFileAsync(at: fileURL, scheduleNormalizationWriteback: false)
            guard let latestIndex = workspaceIndex(for: workspaceID) else { return }
            guard !hasLocalRepoPathEdit(for: workspaces[latestIndex]) else { return }
            workspaces[latestIndex].repoPaths = diskWorkspace.repoPaths
            workspaces[latestIndex].dateModified = diskWorkspace.dateModified
            recordRepoPathBaseline(for: workspaces[latestIndex])

            acceptRootReconciliationTarget(workspaceID: workspaceID, repoPaths: diskWorkspace.repoPaths)
            if activeWorkspaceID == workspaceID {
                if isRefreshing || isSwitchingWorkspace {
                    pendingRepoPathSyncWorkspaceIDs.insert(workspaceID)
                } else {
                    await syncLoadedRootsWithWorkspace(workspaces[latestIndex])
                }
            }
        } catch {
            print("Failed to merge workspace root paths from disk: \(error)")
        }
    }

    /// Loads a fresh snapshot from the owning persistence authority. Runtime-owned managers use
    /// the bootstrapped domain catalog; the complete legacy index/file loader remains the fallback
    /// while that authority is not yet bootstrapped and for isolated legacy managers.
    func loadWorkspaceSnapshotFromDisk() async -> [WorkspaceModel] {
        if let domainWorkspaceAuthorityClient {
            let snapshot = await domainWorkspaceAuthorityClient.snapshot()
            if snapshot.isBootstrapped {
                var unavailableWorkspaceIDs = snapshot.unavailableWorkspaceIDs
                let loaded = snapshot.workspaces.compactMap { authoritative -> WorkspaceModel? in
                    do {
                        return try decodeDomainWorkspaceCatalogRecord(authoritative)
                    } catch {
                        unavailableWorkspaceIDs.insert(authoritative.document.workspaceID)
                        reportDomainProjectionFailure(error)
                        return nil
                    }
                }
                let fileURLs = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
                    ($0.document.workspaceID, $0.document.fileURL)
                })
                let revisions = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
                    ($0.document.workspaceID, $0.revisions)
                })
                let classification = await refreshAuthorityIncompleteRestoreClassification(
                    workspaces: loaded, fileURLsByWorkspaceID: fileURLs, revisionsByWorkspaceID: revisions,
                    publicationSequence: snapshot.publicationSequence, unavailableWorkspaceIDs: unavailableWorkspaceIDs
                )
                if case .superseded = classification {
                    // One bounded attempt reuses this inventory. Refusal or another supersession
                    // intentionally returns the existing inventory for liveness, without waiting or spinning.
                    await refreshAuthorityIncompleteRestoreClassification(
                        workspaces: loaded, fileURLsByWorkspaceID: fileURLs, revisionsByWorkspaceID: revisions,
                        publicationSequence: snapshot.publicationSequence, unavailableWorkspaceIDs: unavailableWorkspaceIDs,
                        preservingCurrentCoverage: true
                    )
                }
                return loaded
            }
        }

        let base = currentBaseRoot
        let indexURL = workspaceIndexFileURL
        return await Task.detached(priority: .utility) {
            let indexEntries = Self.loadWorkspaceIndex(from: indexURL)
            var loaded: [WorkspaceModel] = []

            for entry in indexEntries {
                let wURL: URL
                if let customURL = entry.customStoragePath {
                    wURL = customURL.appendingPathComponent("workspace.json")
                } else {
                    let folder = base.appendingPathComponent(
                        DomainWorkspaceStoragePath.directoryName(name: entry.name, id: entry.id)
                    )
                    wURL = folder.appendingPathComponent("workspace.json")
                }

                if FileManager.default.fileExists(atPath: wURL.path) {
                    do {
                        if let ws = try Self.loadPersistedWorkspaceFromFile(
                            at: wURL,
                            scheduleNormalizationWriteback: false
                        ) {
                            print("[WorkspaceSnapshot] Loaded \(ws.name): \(ws.repoPaths.count) repoPaths")
                            loaded.append(ws)
                        }
                    } catch {
                        print("[WorkspaceSnapshot] Failed to load from \(wURL.path): \(error)")
                    }
                } else {
                    print("[WorkspaceSnapshot] File not found: \(wURL.path)")
                }
            }

            return loaded
        }.value
    }

    /// Reloads only the presets for all workspaces from disk
    func reloadPresetsFromDisk() {
        let base = currentBaseRoot
        let indexURL = workspaceIndexFileURL

        // Cancel any prior run and install a new token
        reloadPresetsTask?.cancel()
        let token = UUID()
        reloadPresetsToken = token

        reloadPresetsTask = Task.detached(priority: .utility) { [weak self, indexURL, base, token] in
            let indexEntries = Self.loadWorkspaceIndex(from: indexURL)
            var updatesMutable: [(id: UUID, presets: [WorkspacePreset], activePresetID: UUID?)] = []

            for entry in indexEntries {
                if Task.isCancelled {
                    return
                }

                let wURL: URL
                if let customURL = entry.customStoragePath {
                    wURL = customURL.appendingPathComponent("workspace.json")
                } else {
                    let folder = base.appendingPathComponent(
                        DomainWorkspaceStoragePath.directoryName(name: entry.name, id: entry.id)
                    )
                    wURL = folder.appendingPathComponent("workspace.json")
                }

                guard FileManager.default.fileExists(atPath: wURL.path) else {
                    continue
                }

                do {
                    if let ws = try Self.loadPersistedWorkspaceFromFile(
                        at: wURL,
                        scheduleNormalizationWriteback: false
                    ) {
                        updatesMutable.append((entry.id, ws.presets, ws.activePresetID))
                    }
                } catch {
                    print("Error reloading presets for workspace \(entry.name): \(error)")
                }
            }

            // Freeze mutable collection before crossing actor boundary
            let updates = updatesMutable
            if Task.isCancelled {
                return
            }

            await MainActor.run { [weak self, updates, token] in
                guard let self else { return }
                // Ensure this result is from the latest task
                guard reloadPresetsToken == token else { return }

                // Recompute the current index map (state may have changed since task started)
                // Defensive: workspace IDs should be unique, but use a
                // duplicate-tolerant (last-wins) init so a stray duplicate
                // ID never SIGTRAPs during a background reload. Last-wins
                // matches the array order semantics below.
                let indexMap = Dictionary(
                    workspaces.enumerated().map { ($1.id, $0) },
                    uniquingKeysWith: { _, last in last }
                )

                for update in updates {
                    guard let idx = indexMap[update.id],
                          workspaces.indices.contains(idx) else { continue }
                    workspaces[idx].presets = update.presets
                    workspaces[idx].activePresetID = update.activePresetID
                }

                if activeWorkspace != nil {
                    checkIfActivePresetIsDirty(with: fileManager.selectedFiles)
                }

                // Clear running task reference
                reloadPresetsTask = nil
            }
        }
    }

    /// Legacy synchronous version - only used during initialization
    func rebuildAndSaveIndex() {
        // Exclude ephemeral workspaces from the index
        let entries: [WorkspaceIndexEntry] = workspaces
            .filter { !$0.isEphemeral }
            .map {
                WorkspaceIndexEntry(
                    id: $0.id,
                    name: $0.name,
                    customStoragePath: $0.customStoragePath,
                    isSystemWorkspace: $0.isSystemWorkspace,
                    isHiddenInMenus: $0.isHiddenInMenus
                )
            }
        do {
            try saveWorkspaceIndex(entries)
        } catch {
            print("Error saving index: \(error)")
        }
    }

    func rebuildAndSaveIndexAsync() async {
        // Exclude ephemeral workspaces from the index
        let entries: [WorkspaceIndexEntry] = workspaces
            .filter { !$0.isEphemeral }
            .map {
                WorkspaceIndexEntry(
                    id: $0.id,
                    name: $0.name,
                    customStoragePath: $0.customStoragePath,
                    isSystemWorkspace: $0.isSystemWorkspace,
                    isHiddenInMenus: $0.isHiddenInMenus
                )
            }
        do {
            try await saveWorkspaceIndexAsync(entries)
        } catch {
            print("Error saving index: \(error)")
        }
    }

    // MARK: - DRAFT

    func createWorkspaceFromDraft() -> WorkspaceModel? {
        let finalName = creationDraft.name.trimmingCharacters(in: .whitespacesAndNewlines)

        // If name is empty but we have paths, generate a name from the paths
        let workspaceName: String
        if finalName.isEmpty {
            if !creationDraft.selectedRepoPaths.isEmpty {
                // Generate name from last components of paths
                let lastComponents = creationDraft.selectedRepoPaths.map { path in
                    URL(fileURLWithPath: path).lastPathComponent
                }
                workspaceName = lastComponents.joined(separator: ", ")
            } else {
                // No name and no paths - can't create workspace
                return nil
            }
        } else {
            workspaceName = finalName
        }

        let newWorkspace = createWorkspace(
            name: workspaceName,
            repoPaths: creationDraft.selectedRepoPaths
        )
        creationDraft = WorkspaceCreationDraft()
        return newWorkspace
    }

    struct WorkspaceCreationDraft {
        var name: String = ""
        var selectedRepoPaths: [String] = []
    }

    // MARK: - CREATE

    func pendingPersistentWorkspacePublication(
        workspaceID: UUID,
        exactRoot: WorkspaceRootSetKey
    ) -> PendingPersistentWorkspacePublication? {
        guard !exactRoot.isEmpty else { return nil }
        let key = PendingPersistentWorkspacePublicationKey(
            workspaceID: workspaceID,
            exactRoot: exactRoot
        )
        guard let publication = pendingPersistentWorkspacePublications[key],
              publication.workspaceID == workspaceID,
              publication.expectedRoot == exactRoot
        else { return nil }
        return publication
    }

    private func registerPendingPersistentWorkspacePublications(
        for workspace: WorkspaceModel,
        operationID: UUID,
        creationTask: Task<DomainCommandOutcome, Error>
    ) -> PendingPersistentWorkspaceCreation? {
        if let existing = pendingPersistentWorkspaceCreationsByWorkspaceID[workspace.id] {
            // A live creation retains ownership of the workspace identity until it completes.
            guard existing.operationID == operationID else { return nil }
            return existing
        }
        let creation = PendingPersistentWorkspaceCreation(
            workspace: workspace,
            operationID: operationID,
            creationTask: creationTask
        )
        pendingPersistentWorkspaceCreationsByWorkspaceID[workspace.id] = creation

        for path in workspace.repoPaths {
            let exactRoot = WorkspaceRootSetKey(paths: [path])
            guard !exactRoot.isEmpty else { continue }
            let key = PendingPersistentWorkspacePublicationKey(
                workspaceID: workspace.id,
                exactRoot: exactRoot
            )
            if let existing = pendingPersistentWorkspacePublications[key] {
                guard existing.operationID == operationID else {
                    // A live creation keeps ownership of this identity/root until it completes.
                    continue
                }
                continue
            }
            pendingPersistentWorkspacePublications[key] = PendingPersistentWorkspacePublication(
                expectedRoot: exactRoot,
                creation: creation
            )
        }
        return creation
    }

    private func removePendingPersistentWorkspacePublications(operationID: UUID) {
        pendingPersistentWorkspacePublications = pendingPersistentWorkspacePublications.filter {
            $0.value.operationID != operationID
        }
        pendingPersistentWorkspaceCreationsByWorkspaceID =
            pendingPersistentWorkspaceCreationsByWorkspaceID.filter {
                $0.value.operationID != operationID
            }
    }

    @discardableResult
    func createWorkspace(name: String, repoPaths: [String], ephemeral: Bool = false, savedInLibrary: Bool = true) -> WorkspaceModel {
        beginWorkspaceCreation(name: name, repoPaths: repoPaths, ephemeral: ephemeral, savedInLibrary: savedInLibrary).workspace
    }

    /// Capture the exact creation in the same actor turn, before notifications or any await.
    /// Legacy/UI callers keep their synchronous model API; authority callers cannot use it as a receipt.
    func createPersistentWorkspace(name: String, repoPaths: [String], savedInLibrary: Bool = true) throws -> PendingPersistentWorkspaceCreation {
        guard domainWorkspaceAuthorityClient != nil else {
            throw PersistentWorkspaceCreationError.authorityUnavailable
        }
        let started = beginWorkspaceCreation(name: name, repoPaths: repoPaths, ephemeral: false, savedInLibrary: savedInLibrary)
        guard let creation = started.creation else {
            throw PersistentWorkspaceCreationError.missingHandle(started.workspace.id)
        }
        return creation
    }

    private func beginWorkspaceCreation(name: String, repoPaths: [String], ephemeral: Bool, savedInLibrary: Bool) -> (workspace: WorkspaceModel, creation: PendingPersistentWorkspaceCreation?) {
        var newWorkspace = WorkspaceModel(name: name, repoPaths: repoPaths, isSavedWorkspace: savedInLibrary)
        var retainedCreation: PendingPersistentWorkspaceCreation?

        // Mark as ephemeral if needed
        newWorkspace.isEphemeral = ephemeral

        if !ephemeral, domainWorkspaceAuthorityClient != nil {
            let fileURL = workspaceFileURL(for: newWorkspace)
            let operationID = UUID()
            let creationTask = Task<DomainCommandOutcome, Error> { @MainActor [self] in
                defer { removePendingPersistentWorkspacePublications(operationID: operationID) }
                do {
                    #if DEBUG
                        try await persistentWorkspaceCreationWillExecuteHandlerForTesting?(newWorkspace.id, operationID)
                    #endif
                    _ = try ensureWorkspaceDirectoryExists(for: newWorkspace)
                    let result = try await persistWorkspaceThroughDomainAuthority(
                        newWorkspace,
                        targetURL: fileURL,
                        preserveDiskRepoPathsIfUnchangedSinceBaseline: false,
                        source: .createWorkspace,
                        remainingRetryCount: 1,
                        creationOperationID: operationID
                    )
                    lastSavedVersionByWorkspaceID[newWorkspace.id] = result.savedStateVersion
                    await workspaceDiskWriter.flush(url: result.fileURL)
                    recordRepoPathBaseline(for: newWorkspace)
                    await rebuildAndSaveIndexAsync()
                    await workspaceDiskWriter.flush(url: workspaceIndexFileURL)
                    NotificationCenter.default.post(
                        name: .workspaceListDidChange,
                        object: nil,
                        userInfo: ["managerID": instanceID]
                    )
                    return result.outcome
                } catch {
                    reportDomainAuthorityFailure(
                        error,
                        workspaceID: newWorkspace.id,
                        operation: "create_workspace"
                    )
                    throw error
                }
            }
            retainedCreation = registerPendingPersistentWorkspacePublications(
                for: newWorkspace,
                operationID: operationID,
                creationTask: creationTask
            )
        }

        workspaces.append(newWorkspace)
        recordRepoPathBaseline(for: newWorkspace)

        // Notify for auto-apply recommendations (non-ephemeral only)
        if !ephemeral {
            NotificationCenter.default.post(
                name: .workspaceDidCreate,
                object: nil,
                userInfo: ["workspaceID": newWorkspace.id]
            )
        }

        // Legacy persistence has no runtime publication to expose or join.
        if !ephemeral, domainWorkspaceAuthorityClient == nil {
            workspaceCreationTasksByID[newWorkspace.id] = Task {
                defer { workspaceCreationTasksByID.removeValue(forKey: newWorkspace.id) }
                do {
                    _ = try ensureWorkspaceDirectoryExists(for: newWorkspace)
                    // Persist this new workspace file and flush before proceeding
                    let finalURL = try await saveWorkspaceToFileAsync(newWorkspace, preserveDiskRepoPathsIfUnchangedSinceBaseline: false, source: .createWorkspace)
                    await self.workspaceDiskWriter.flush(url: finalURL)
                    await MainActor.run { self.recordRepoPathBaseline(for: newWorkspace) }

                    await rebuildAndSaveIndexAsync()
                    await self.workspaceDiskWriter.flush(url: workspaceIndexFileURL)

                    // Notify other windows after disk commits
                    await MainActor.run {
                        NotificationCenter.default.post(
                            name: .workspaceListDidChange,
                            object: nil,
                            userInfo: ["managerID": instanceID]
                        )
                    }
                } catch {
                    Self.logger.error(
                        "Legacy workspace creation failed: \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
        } else if ephemeral {
            // For ephemeral workspaces, notify immediately since there's no disk write
            NotificationCenter.default.post(
                name: .workspaceListDidChange,
                object: nil,
                userInfo: ["managerID": instanceID]
            )
        }

        return (newWorkspace, retainedCreation)
    }

    /// Drain creation for teardown only. This nonthrowing API does not authorize activation.
    func finishWorkspaceCreation(workspaceIDs: Set<UUID>) async {
        for workspaceID in workspaceIDs {
            if let creation = pendingPersistentWorkspaceCreationsByWorkspaceID[workspaceID] {
                _ = try? await creation.join()
            }
            await workspaceCreationTasksByID[workspaceID]?.value
        }
    }

    func workspaceCreationBarrierResult(workspaceID: UUID) async -> WorkspaceSwitchResult? {
        if let creation = pendingPersistentWorkspaceCreationsByWorkspaceID[workspaceID] {
            do {
                _ = try await creation.publishedWorkspace()
            } catch {
                let message = "Workspace \(creation.workspaceID) creation operation \(creation.operationID) did not complete successfully: \(error.localizedDescription)"
                return error is CancellationError ? .cancelled(message) : .blocked(message)
            }
        }
        await workspaceCreationTasksByID[workspaceID]?.value
        guard !Task.isCancelled else {
            return .cancelled("Workspace switch to \(workspaceID) was cancelled before activation.")
        }
        return nil
    }
}
