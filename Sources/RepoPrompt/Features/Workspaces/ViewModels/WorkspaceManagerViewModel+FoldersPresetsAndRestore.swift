import Combine
import CryptoKit
import Foundation
import os
import RepoPromptDesignSystem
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
    // MARK: - Folder Management

    func unloadAllFolders(from workspace: WorkspaceModel) async {
        if workspace.id == activeWorkspace?.id {
            await fileManager.unloadAllRootFolders()
        }
    }

    func updateGlobalStoragePath(_ selectedURL: URL) throws {
        let locations = AppProfileLocations.current
        let newURL = locations.identity.buildFlavor == .debug
            ? try locations.customWorkspaceRoot(selectedDirectory: selectedURL) : selectedURL
        let oldBase = currentBaseRoot
        try locations.validateMetadataFile(oldBase)
        try locations.validateMetadataFile(newURL)
        try domainWorkspaceAuthorityClient?.admitStorageRoot(newURL)
        try FileManager.default.createDirectory(at: newURL, withIntermediateDirectories: true)
        for ws in workspaces {
            let oldFolder = oldBase.appendingPathComponent(directoryName(for: ws))
            let newFolder = newURL.appendingPathComponent(directoryName(for: ws))
            try locations.validateMetadataFile(oldFolder)
            try locations.validateMetadataFile(newFolder)
            if FileManager.default.fileExists(atPath: oldFolder.path) {
                try FileManager.default.moveItem(at: oldFolder, to: newFolder)
            }
        }

        globalCustomStorageURL = newURL

        // Schedule async index save
        Task {
            await rebuildAndSaveIndexAsync()
        }
    }

    @MainActor
    func refreshWorkspace(soft: Bool, for workspace: WorkspaceModel) async {
        let wsID = workspace.id
        guard wsID == activeWorkspaceID else { return }
        guard !isRefreshing, !isSwitchingWorkspace else { return }

        stopPollTimer()
        let operationID = UUID()
        rootRefreshOperationID = operationID
        isRefreshing = true
        cancelRootReconciliationForLifecycleTransition()
        let activationGeneration = rootActivationGeneration

        // Track which tab we suspended so we can ALWAYS resume even if we early-return.
        var suspendedTabID: UUID?

        defer {
            if let tabID = suspendedTabID {
                setSnapshotsSuspended(false, forTabID: tabID)
            }
            if rootRefreshOperationID == operationID {
                rootRefreshOperationID = nil
                isRefreshing = false
                drainPendingRepoPathSyncIfNeeded()
                startPollTimer()
                promptViewModel.startTokenCountUpdateTimer()
            }
        }

        await awaitRootReconciliationShutdown()
        guard rootRefreshOperationID == operationID, activeWorkspaceID == wsID,
              rootActivationGeneration == activationGeneration, !Task.isCancelled,
              !rootReconciliationClosing else { return }
        await promptViewModel.stopTokenCountUpdateTimer()

        // Helper: refetch workspace after each await to avoid stale indices.
        func currentWorkspaceForRefresh() -> WorkspaceModel? {
            guard rootRefreshOperationID == operationID, !Task.isCancelled, !rootReconciliationClosing,
                  rootActivationGeneration == activationGeneration, !isSwitchingWorkspace else { return nil }
            guard activeWorkspaceID == wsID else { return nil } // deleted or switched
            guard let idx = workspaceIndex(for: wsID) else { return nil }
            return workspaces[idx]
        }

        // Capture snapshot with a fresh index (workspace could be deleted during the await above).
        guard let snapIdx = workspaceIndex(for: wsID) else { return }
        captureActiveTabSnapshotForWorkspaceIndex(snapIdx)
        guard let capturedWorkspace = currentWorkspaceForRefresh() else { return }
        let saveFileURL = workspaceFileURL(for: capturedWorkspace)

        // An unchanged capture does not publish a snapshot, but refresh must still protect
        // the exact active tab from temporary selection clears while roots reload. Only
        // release a suspension acquired here; another owner may already hold the tab.
        if let tabID = capturedWorkspace.activeComposeTabID,
           capturedWorkspace.composeTabs.contains(where: { $0.id == tabID }),
           !isSnapshotCommitSuspended(forTabID: tabID)
        {
            setSnapshotsSuspended(true, forTabID: tabID)
            suspendedTabID = tabID
        }

        // Reconcile loaded roots with desired workspace repoPaths
        guard let ws0 = currentWorkspaceForRefresh() else { return }
        guard await syncLoadedRootsWithWorkspace(ws0, allowsRefresh: true) else { return }

        // Refresh watchers/filters for roots that are already loaded
        guard let ws1 = currentWorkspaceForRefresh() else { return }
        await fileManager.refreshContents(model: ws1, forceRefresh: !soft)

        // Enforce final order after any reloads
        guard let ws2 = currentWorkspaceForRefresh() else { return }
        guard await syncLoadedRootsWithWorkspace(ws2, allowsRefresh: true) else { return }

        // Restore UI state (selection, expanded folders, presets, etc)
        guard let ws3 = currentWorkspaceForRefresh() else { return }
        await restoreWorkspaceState(ws3)

        // Final save only if still the same active workspace.
        guard currentWorkspaceForRefresh() != nil else { return }
        await saveWorkspaceAsync(
            workspaceID: wsID,
            fileURL: saveFileURL,
            source: .refreshWorkspace
        )
    }

    @MainActor
    @discardableResult
    func syncLoadedRootsWithWorkspace(_ workspace: WorkspaceModel, allowsRefresh: Bool = false) async -> Bool {
        let wsID = workspace.id
        guard activeWorkspaceID == wsID, workspaceIndex(for: wsID) != nil, !Task.isCancelled else { return false }
        if domainWorkspaceAuthorityClient != nil {
            await refreshCanonicalRootState(workspaceID: wsID)
        } else if let baseline = lastSyncedRepoPathsByWorkspaceID[wsID] {
            acceptRootReconciliationTarget(workspaceID: wsID, repoPaths: baseline)
        }
        guard activeWorkspaceID == wsID, !Task.isCancelled,
              let ticket = requestRootReconciliation(workspaceID: wsID, allowsRefresh: allowsRefresh) else { return false }
        do {
            _ = try await awaitRootReconciliationCompletion(ticket: ticket)
            return true
        } catch {
            // A superseded waiter can settle before its worker's cooperative cleanup.
            // Refresh retains lifecycle ownership until that cleanup has joined.
            if allowsRefresh {
                await awaitRootReconciliationShutdown()
            }
            if !Task.isCancelled, !rootReconciliationClosing, activeWorkspaceID == wsID {
                reportRootEditFailure(error, workspaceID: wsID, source: allowsRefresh ? .refreshWorkspace : .directUnknown)
            }
            return false
        }
    }

    func handleAllFoldersUnloaded() {
        guard let active = activeWorkspace, !isRefreshing, !isSwitchingWorkspace else { return }

        if active.repoPaths.isEmpty {
            Task {
                // Switch teardown also unloads roots; a delayed publication must not replace
                // a workspace the user activated while the fallback was being prepared.
                guard let fallback = await findOrCreatePublishedDefaultWorkspace(),
                      activeWorkspaceID == active.id,
                      activeWorkspace?.repoPaths.isEmpty == true,
                      !isSwitchingWorkspace,
                      fallback.id != active.id
                else { return }
                await switchWorkspace(to: fallback, saveState: false)
            }
        }
    }

    @MainActor
    func removeActiveWorkspaceRoot(path: String) async {
        if isRefreshing {
            return
        }
        await removeFolder(path)
    }

    @MainActor
    func moveActiveWorkspaceRoot(
        path: String,
        direction: WorkspaceRootMoveDirection,
        visibleRootOrder: [String]
    ) async {
        guard !Task.isCancelled, !isRefreshing,
              let activeWS = activeWorkspace,
              let index = workspaces.firstIndex(where: { $0.id == activeWS.id }) else { return }

        let reorderedRepoPaths = WorkspaceRootActions.movedRepoPaths(
            repoPaths: workspaces[index].repoPaths,
            movingRootPath: path,
            direction: direction,
            visibleRootPaths: visibleRootOrder
        )
        guard !Self.repoPathsEquivalent(workspaces[index].repoPaths, reorderedRepoPaths) else { return }

        do {
            try await performExplicitRootEdit(
                proposedPaths: reorderedRepoPaths,
                workspaceID: activeWS.id,
                source: .rootReorder
            )
        } catch {
            reportRootEditFailure(error, workspaceID: activeWS.id, source: .rootReorder)
        }
    }

    private func performExplicitRootEdit(
        proposedPaths: [String],
        workspaceID: UUID,
        source: WorkspaceSaveSource
    ) async throws {
        guard let index = workspaceIndex(for: workspaceID) else {
            throw rootFailure(.workspaceUnavailable)
        }

        let edit = beginExplicitRootEdit(workspaces[index], proposedPaths: proposedPaths)
        defer { endExplicitRootEdit(edit) }
        workspaces[index].repoPaths = proposedPaths
        workspaces[index].dateModified = Date()
        bumpStateVersion(for: workspaceID)
        #if DEBUG
            await rootEditDidApplyHandlerForTesting?(workspaceID, source)
        #endif
        try await persistAndReconcileRootEdit(edit, source: source)
    }

    private func persistAndReconcileRootEdit(_ context: RootEditSaveContext, source: WorkspaceSaveSource) async throws {
        defer { endExplicitRootEdit(context) }
        var persistenceError: Error?
        do {
            try Task.checkCancellation()
            guard rootEditIsCurrent(context), let current = workspace(withID: context.workspaceID) else {
                throw rootFailure(workspace(withID: context.workspaceID) == nil ? .workspaceUnavailable : .staleInvocation)
            }
            let finalURL = try await saveWorkspaceToFileAsync(current, preserveDiskRepoPathsIfUnchangedSinceBaseline: false, source: source, rootEditContext: context)
            await workspaceDiskWriter.flush(url: finalURL)
            if source == .rootAdd {
                await rebuildAndSaveIndexAsync()
                await workspaceDiskWriter.flush(url: workspaceIndexFileURL)
            }
            postWorkspaceRepoPathsDidChange(for: context.workspaceID)
        } catch { persistenceError = error }

        // Cancellation after submission does not imply rollback. Read canonical working state.
        if domainWorkspaceAuthorityClient != nil {
            await refreshCanonicalRootState(workspaceID: context.workspaceID)
        } else if let index = workspaceIndex(for: context.workspaceID), rootEditIsCurrent(context) {
            if persistenceError != nil {
                workspaces[index].repoPaths = context.previousPaths
            }
            recordRepoPathBaseline(for: workspaces[index])
            acceptRootReconciliationTarget(workspaceID: context.workspaceID, repoPaths: workspaces[index].repoPaths)
        }
        let remainedCurrent = rootEditIsCurrent(context)
        endExplicitRootEdit(context)
        if Task.isCancelled, let persistenceError {
            reportRootEditFailure(persistenceError, workspaceID: context.workspaceID, source: source)
        }
        let completionError: Error? = Task.isCancelled ? CancellationError() : persistenceError
        // Release the edit blocker before immediately registering the operation-owned waiter.
        if context.activationGeneration != nil {
            guard activeWorkspaceID == context.workspaceID,
                  rootActivationGeneration == context.activationGeneration
            else {
                throw completionError ?? rootFailure(workspace(withID: context.workspaceID) == nil ? .workspaceUnavailable : .staleInvocation)
            }
            guard let ticket = requestRootReconciliation(workspaceID: context.workspaceID) else {
                throw completionError ?? rootFailure(.workspaceUnavailable)
            }
            do { _ = try await awaitRootReconciliationCompletion(ticket: ticket) }
            catch {
                if Task.isCancelled {
                    if let persistenceError {
                        reportRootEditFailure(persistenceError, workspaceID: context.workspaceID, source: source)
                    }
                    throw CancellationError()
                }
                throw completionError ?? error
            }
        } else {
            pendingRepoPathSyncWorkspaceIDs.insert(context.workspaceID)
        }
        try Task.checkCancellation()
        if let completionError {
            throw completionError
        }
        guard remainedCurrent, rootEditGenerationByWorkspaceID[context.workspaceID] == context.generation else { throw rootFailure(.staleInvocation) }
    }

    func reportRootEditFailure(_ error: Error, workspaceID: UUID, source: WorkspaceSaveSource) {
        if let authorityError = error as? DomainWorkspaceAuthorityOperationError {
            reportDomainAuthorityIssue(authorityError.outcome, operation: source.rawValue)
        } else if domainWorkspaceAuthorityIssue == nil {
            reportDomainAuthorityFailure(error, workspaceID: workspaceID, operation: source.rawValue)
        }
    }

    func removeFolder(_ folderPath: String) async {
        guard let activeWS = activeWorkspace else { return }
        await removeFolder(folderPath, from: activeWS)
    }

    func removeFolder(_ folderPath: String, from workspace: WorkspaceModel) async {
        guard !Task.isCancelled, let target = fileManager.workspaceRootIdentity(for: folderPath),
              let current = self.workspace(withID: workspace.id) else { return }
        let remainingPaths = current.repoPaths.filter { fileManager.workspaceRootIdentity(for: $0) != target }
        guard remainingPaths.count != current.repoPaths.count else { return }
        if remainingPaths.isEmpty {
            await removeFinalFolder(folderPath, from: workspace)
            return
        }

        if activeWorkspaceID == workspace.id {
            // The explicit root edit below owns this removal's persistence. Scheduling
            // another ordinary save here would let the same root intent bypass fail-closed CAS.
            _ = captureActiveWorkspaceForSave(source: .rootRemove)
        }
        // Capture/listeners can update the manager. Never apply the caller's stale value.
        guard let index = workspaceIndex(for: workspace.id) else { return }
        let newPaths = workspaces[index].repoPaths.filter { fileManager.workspaceRootIdentity(for: $0) != target }
        guard newPaths.count != workspaces[index].repoPaths.count else { return }
        if newPaths.isEmpty {
            await removeFinalFolder(folderPath, from: workspace)
            return
        }
        do {
            try await performExplicitRootEdit(
                proposedPaths: newPaths,
                workspaceID: workspace.id,
                source: .rootRemove
            )
        } catch {
            reportRootEditFailure(error, workspaceID: workspace.id, source: .rootRemove)
        }
    }

    private func removeFinalFolder(_ folderPath: String, from workspace: WorkspaceModel) async {
        guard activeWorkspaceID == workspace.id else { return }
        let activationGeneration = rootActivationGeneration
        guard let fallback = await findOrCreatePublishedDefaultWorkspace(),
              !Task.isCancelled, activeWorkspaceID == workspace.id,
              rootActivationGeneration == activationGeneration,
              let current = self.workspace(withID: workspace.id),
              let target = fileManager.workspaceRootIdentity(for: folderPath) else { return }
        let remainingPaths = current.repoPaths.filter { fileManager.workspaceRootIdentity(for: $0) != target }
        guard remainingPaths.count != current.repoPaths.count else { return }
        if remainingPaths.isEmpty {
            await switchWorkspace(to: fallback)
        } else {
            // Publishing Default can suspend while a root edit changes this workspace.
            // Re-enter the normal removal path so capture and persistence use that new state.
            await removeFolder(folderPath, from: current)
        }
    }

    @MainActor
    func addFolder(_ folderURL: URL, to workspace: WorkspaceModel) async throws {
        try Task.checkCancellation()
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }

        let path = (folderURL.path as NSString).standardizingPath
        try validateNewRootPath(path, against: workspaces[index].repoPaths)
        let alreadyHas = workspaces[index].repoPaths.contains {
            let normalized = ($0 as NSString).standardizingPath
            return normalized.caseInsensitiveCompare(path) == .orderedSame
        }
        if !alreadyHas {
            let proposedPaths = workspaces[index].repoPaths + [path]
            do {
                try await performExplicitRootEdit(
                    proposedPaths: proposedPaths,
                    workspaceID: workspace.id,
                    source: .rootAdd
                )
            } catch {
                reportRootEditFailure(error, workspaceID: workspace.id, source: .rootAdd)
                throw error
            }
        } else if workspace.id == activeWorkspaceID {
            // Duplicate add is a no-write explicit attachment/readiness retry.
            guard let ticket = requestRootReconciliation(workspaceID: workspace.id) else { throw rootFailure(.workspaceUnavailable) }
            _ = try await awaitRootReconciliationCompletion(ticket: ticket)
        }
    }

    enum AddFolderError: LocalizedError {
        case nestedWithinExisting(candidate: String, existing: String)
        case containsExisting(candidate: String, existing: String)

        var agentMessage: String {
            switch self {
            case let .nestedWithinExisting(candidate, existing):
                "Cannot add folder. Candidate '\(candidate)' is inside existing workspace root '\(existing)'. Remove the existing root or choose a different folder."
            case let .containsExisting(candidate, existing):
                "Cannot add folder. Candidate '\(candidate)' contains existing workspace root '\(existing)'. Remove the existing root or choose a different folder."
            }
        }

        var errorDescription: String? {
            switch self {
            case let .nestedWithinExisting(candidate, existing):
                "Folder \"\(candidate)\" is inside existing workspace root \"\(existing)\". Choose a different folder or remove the existing root first."
            case let .containsExisting(candidate, existing):
                "Folder \"\(candidate)\" contains existing workspace root \"\(existing)\". Remove the existing root first or choose a different folder."
            }
        }
    }

    private func validateNewRootPath(_ path: String, against existingPaths: [String]) throws {
        let candidate = normalizedRootPath(path)
        for existing in existingPaths {
            let normalizedExisting = normalizedRootPath(existing)
            if candidate.caseInsensitiveCompare(normalizedExisting) == .orderedSame {
                continue
            }
            if isDescendantPath(candidate, of: normalizedExisting) {
                throw AddFolderError.nestedWithinExisting(candidate: candidate, existing: normalizedExisting)
            }
            if isDescendantPath(normalizedExisting, of: candidate) {
                throw AddFolderError.containsExisting(candidate: candidate, existing: normalizedExisting)
            }
        }
    }

    private func normalizedRootPath(_ path: String) -> String {
        var normalized = (path as NSString).standardizingPath
        while normalized.count > 1, normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    private func isDescendantPath(_ path: String, of ancestor: String) -> Bool {
        let normalizedPath = normalizedRootPath(path)
        let normalizedAncestor = normalizedRootPath(ancestor)
        if normalizedPath.caseInsensitiveCompare(normalizedAncestor) == .orderedSame {
            return false
        }
        let ancestorPrefix = normalizedAncestor.hasSuffix("/") ? normalizedAncestor : normalizedAncestor + "/"
        return normalizedPath.lowercased().hasPrefix(ancestorPrefix.lowercased())
    }

    @MainActor
    func addFolder(_ folderURL: URL) async throws {
        if activeWorkspace == nil ||
            (activeWorkspace?.name == "Default" && activeWorkspace?.repoPaths.isEmpty == true)
        {
            let folderName = folderURL.lastPathComponent
            let finalName = uniqueWorkspaceName(baseName: folderName)
            let normalizedPath = (folderURL.path as NSString).standardizingPath
            let newWS = createWorkspace(name: finalName, repoPaths: [normalizedPath])
            let pendingCreation = pendingPersistentWorkspaceCreationsByWorkspaceID[newWS.id]
            let switchResult = await switchWorkspace(to: newWS, saveState: false)
            switch switchResult {
            case .switched:
                return
            case let .cancelled(reason):
                throw await WorkspaceOpenError.activationCancelled(
                    workspaceID: newWS.id,
                    creationCommitted: persistentCreationCommitted(pendingCreation),
                    reason: reason
                )
            case let .blocked(reason):
                throw await WorkspaceOpenError.activationBlocked(
                    workspaceID: newWS.id,
                    creationCommitted: persistentCreationCommitted(pendingCreation),
                    reason: reason
                )
            }
        }

        guard let activeWS = activeWorkspace else { return }
        try await addFolder(folderURL, to: activeWS)
    }

    private func persistentCreationCommitted(
        _ creation: PendingPersistentWorkspaceCreation?
    ) async -> Bool {
        guard let creation else { return false }
        do {
            return try await Self.isSuccessfulDomainOutcome(creation.join())
        } catch {
            return false
        }
    }

    @MainActor
    func workspacesForMenu(_ query: WorkspaceMenuQuery = .init()) -> [WorkspaceModel] {
        guard case let .ready(catalog, _) = workspaceChooserPresentation else { return [] }
        return WorkspaceMenuPolicy.items(in: catalog.selectableWorkspaces, query: query)
    }

    /// Only explicit UI opens advance library recency; autosave and MCP activity do not.
    @discardableResult
    func openWorkspaceFromLibrary(_ workspace: WorkspaceModel) async -> WorkspaceSwitchResult {
        let unavailable = WorkspaceOpeningAvailability.documentUnavailable
        func refuse(_ reason: WorkspaceOpeningAvailability) -> WorkspaceSwitchResult {
            refreshWorkspaceOpeningAvailability()
            return userVisibleWorkspaceSwitchResult(.blocked(reason.errorDescription ?? "This workspace is unavailable."))
        }

        guard acceptedCatalogMembership?.unavailable.contains(workspace.id) != true,
              let current = self.workspace(withID: workspace.id)
        else { return refuse(unavailable) }
        var target = openingTarget(for: current, checkingDocument: true)
        if let authority = domainWorkspaceAuthorityClient, !current.isEphemeral {
            guard let snapshot = await authority.canonicalWorkspaceSnapshot(current.id),
                  snapshot.health.acceptsMutations else { return refuse(unavailable) }
            target = .init(snapshot)
        }
        do {
            let availability = try await WorkspaceOpeningAvailability.inspect(target)
            if availability != .available { return refuse(availability) }
        } catch {
            return .cancelled("Workspace opening was cancelled.")
        }
        guard let latest = self.workspace(withID: workspace.id),
              openingTarget(for: latest).folders == target.folders,
              !isPreparingForWindowClose else { return refuse(unavailable) }

        let result = await requestWorkspaceSwitch(to: latest, reason: "user")
        if result.didSwitch, let index = workspaceIndex(for: workspace.id) {
            workspaces[index].lastUsed = Date()
            bumpStateVersion(for: workspace.id)
            await saveWorkspaceAsync(workspaceID: workspace.id, fileURL: workspaceFileURL(for: workspaces[index]), source: "libraryOpen")
        }
        return result
    }

    func setWorkspaceLibraryMembership(_ workspace: WorkspaceModel, saved: Bool) async {
        guard let index = workspaceIndex(for: workspace.id), !workspaces[index].isEphemeral else { return }
        workspaces[index].isSavedWorkspace = saved
        bumpStateVersion(for: workspace.id)
        await saveWorkspaceAsync(workspaceID: workspace.id, fileURL: workspaceFileURL(for: workspaces[index]), source: "libraryMembership")
    }

    @MainActor
    func resolveOrCreatePersistentWorkspace(
        fromFolderURL url: URL
    ) async throws -> PersistentFolderOpenResolution {
        let resolution = try await resolveOrCreatePersistentWorkspaceWithProvenance(
            fromFolderURL: url
        )
        return switch resolution.provenance {
        case .reused:
            .reused(resolution.workspace)
        case .created:
            .created(resolution.workspace)
        }
    }

    @MainActor
    func resolveOrCreatePersistentWorkspaceWithProvenance(
        fromFolderURL url: URL
    ) async throws -> PersistentFolderOpenResolutionDetails {
        let activationState = captureFolderOpenActivationState()
        let folderURL = url.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            throw PersistentFolderOpenError.invalidFolder
        }

        let operationID = UUID()
        guard let domainWorkspaceAuthorityClient else {
            if let existing = WorkspaceFolderOpenResolver.bestEligibleMatch(
                forFolderPath: folderURL.path,
                in: workspaces
            ) {
                return PersistentFolderOpenResolutionDetails(
                    workspace: existing,
                    provenance: .reused,
                    operationID: operationID,
                    creationCommitted: false,
                    activationState: activationState
                )
            }
            let workspace = createWorkspace(
                name: uniqueWorkspaceName(baseName: folderURL.lastPathComponent),
                repoPaths: [folderURL.path]
            )
            return PersistentFolderOpenResolutionDetails(
                workspace: workspace,
                provenance: .created,
                operationID: operationID,
                creationCommitted: false,
                activationState: activationState
            )
        }

        let resolved: PersistentFolderWorkspaceResolver.Resolution
        do {
            resolved = try await PersistentFolderWorkspaceResolver.resolve(
                folderURL: folderURL, client: domainWorkspaceAuthorityClient,
                fileURL: { self.workspaceFileURL(for: $0) },
                afterSnapshot: {
                    #if DEBUG
                        await self.persistentFolderOpenDidSnapshotHandlerForTesting?()
                    #endif
                }, operationID: operationID
            )
        } catch let failure as PersistentFolderWorkspaceResolver.Failure {
            switch failure {
            case let .snapshot(error), let .projection(error): reportDomainProjectionFailure(error)
            case let .command(id, error): reportDomainAuthorityFailure(error, workspaceID: id, operation: "open_folder_resolve_or_create")
            case let .outcome(id, outcome):
                if !Self.isSuccessfulDomainOutcome(outcome) || outcome.workspace == nil { applyDomainAuthorityOutcome(outcome, workspaceID: id) }
                reportDomainAuthorityIssue(outcome, operation: "open_folder_resolve_or_create")
            }
            throw failure.underlying
        }
        let outcome = resolved.outcome
        let outcomeWorkspace = resolved.snapshot
        let canonical = resolved.workspace
        let provenance = resolved.provenance
        applyDomainAuthorityOutcome(outcome, workspaceID: canonical.id)
        domainWorkspaceFileURLsByID[canonical.id] = outcomeWorkspace.document.fileURL
        var projected = canonical
        projected.activeComposeTabID = projectedComposeTabSelection(in: canonical)
        if let index = workspaceIndex(for: canonical.id) {
            workspaces[index] = projected
        } else {
            workspaces.append(projected)
        }
        recordRepoPathBaseline(for: canonical)

        if provenance == .created {
            NotificationCenter.default.post(
                name: .workspaceDidCreate,
                object: nil,
                userInfo: ["workspaceID": canonical.id]
            )
        }
        return PersistentFolderOpenResolutionDetails(
            workspace: projected,
            provenance: provenance,
            operationID: operationID,
            creationCommitted: provenance == .created,
            activationState: activationState
        )
    }

    private func persistentFolderOpenCandidates(
        from snapshot: DomainWorkspaceCatalogSnapshot
    ) throws -> [WorkspaceModel] {
        guard let candidates = decodeDomainWorkspaceRoutingSnapshot(snapshot) else {
            let error = PersistentFolderOpenError.authoritySnapshotUnavailable
            reportDomainProjectionFailure(error)
            throw error
        }
        return candidates
    }

    @MainActor
    func pickFolderAndOpenWorkspace(
        title: String,
        message: String,
        behavior: WorkspaceOpenBehavior = .addToActiveOrCreateNew
    ) async throws {
        guard let url = await OpenPanelService.shared.pickFolder(title: title, message: message) else { return }
        try await openWorkspace(fromFolderURL: url, behavior: behavior)
    }

    @MainActor
    func openWorkspace(
        fromFolderURL url: URL,
        behavior: WorkspaceOpenBehavior
    ) async throws {
        let isFallback = (activeWorkspace == nil || activeWorkspace?.isSystemWorkspace == true)

        switch behavior {
        case .addToActiveOrCreateNew:
            if isFallback {
                let resolution = try await resolveOrCreatePersistentWorkspaceWithProvenance(
                    fromFolderURL: url
                )
                try await activatePersistentFolderOpenResolution(
                    resolution,
                    folderPath: url.path
                )
            } else {
                try await addFolder(url)
            }
        case .createNewWorkspace:
            let resolution = try await resolveOrCreatePersistentWorkspaceWithProvenance(
                fromFolderURL: url
            )
            try await activatePersistentFolderOpenResolution(
                resolution,
                folderPath: url.path
            )
        case .addToActiveOnly:
            guard !isFallback else { throw WorkspaceOpenError.noActiveWorkspace }
            try await addFolder(url)
        }
    }

    func captureFolderOpenActivationState() -> FolderOpenActivationState {
        FolderOpenActivationState(
            workspaceID: activeWorkspaceID,
            declaredRoots: WorkspaceRootSetKey(paths: activeWorkspace?.repoPaths ?? []),
            loadedRoots: WorkspaceRootSetKey(paths: fileManager.rootFolders.map(\.standardizedFullPath))
        )
    }

    func activateFolderOpenWorkspace(
        _ workspace: WorkspaceModel,
        expectedRoot: WorkspaceRootSetKey,
        activationState: FolderOpenActivationState,
        policy: FolderOpenActivationPolicy
    ) async -> WorkspaceSwitchResult {
        guard !Task.isCancelled else {
            return .cancelled("Folder workspace activation was cancelled.")
        }
        let currentState = captureFolderOpenActivationState()
        if currentState.workspaceID == workspace.id {
            // Canonical publication must not erase evidence of stale active roots.
            let wasStale = activationState.workspaceID == workspace.id && !activationState.contains(expectedRoot)
            if !wasStale, currentState.contains(expectedRoot) {
                return .switched
            }
            return await reactivateWorkspaceAfterReplacement(
                workspace,
                reason: policy == .appCommand
                    ? "appCommandFolderOpenAuthorityProjection"
                    : "openFolderReuseAuthorityProjection"
            )
        }
        switch policy {
        case .interactiveCreate:
            return await switchWorkspace(to: workspace, saveState: false, reason: "openFolderCreate")
        case .interactiveReuse, .appCommand:
            return await requestWorkspaceSwitch(
                to: workspace,
                saveState: true,
                reason: policy == .appCommand ? "appCommandFolderOpen" : "openFolderReuse"
            )
        }
    }

    private func activatePersistentFolderOpenResolution(
        _ resolution: PersistentFolderOpenResolutionDetails,
        folderPath: String
    ) async throws {
        let workspace = resolution.workspace
        let switchResult = await activateFolderOpenWorkspace(
            workspace,
            expectedRoot: WorkspaceRootSetKey(paths: [folderPath]),
            activationState: resolution.activationState,
            policy: resolution.provenance == .created ? .interactiveCreate : .interactiveReuse
        )

        switch switchResult {
        case .switched:
            return
        case let .cancelled(reason):
            throw WorkspaceOpenError.activationCancelled(
                workspaceID: workspace.id,
                creationCommitted: resolution.creationCommitted,
                reason: reason
            )
        case let .blocked(reason):
            throw WorkspaceOpenError.activationBlocked(
                workspaceID: workspace.id,
                creationCommitted: resolution.creationCommitted,
                reason: reason
            )
        }
    }

    func uniqueWorkspaceName(baseName: String) -> String {
        uniqueWorkspaceName(baseName: baseName, in: workspaces)
    }

    private func uniqueWorkspaceName(
        baseName: String,
        in candidates: [WorkspaceModel]
    ) -> String {
        if !candidates.contains(where: { $0.name == baseName }) {
            return baseName
        }
        var counter = 1
        var attempt = "\(baseName) (\(counter))"
        while candidates.contains(where: { $0.name == attempt }) {
            counter += 1
            attempt = "\(baseName) (\(counter))"
        }
        return attempt
    }

    func finishSystemWorkspaceCreation(workspaceID: UUID) {
        guard let waiters = systemWorkspaceCreationWaiters.removeValue(forKey: workspaceID) else { return }
        for waiter in waiters.values {
            waiter.resume()
        }
    }

    func waitForSystemWorkspaceCreation(workspaceID: UUID) async throws {
        if systemWorkspaceCreationWaiters[workspaceID] != nil {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled, !isPreparingForWindowClose, systemWorkspaceCreationWaiters[workspaceID] != nil else {
                        continuation.resume()
                        return
                    }
                    systemWorkspaceCreationWaiters[workspaceID]?[waiterID] = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.systemWorkspaceCreationWaiters[workspaceID]?.removeValue(forKey: waiterID)?.resume()
                }
            }
        }
        try Task.checkCancellation()
        guard !isPreparingForWindowClose else { throw CancellationError() }
    }

    func systemWorkspaceActivationSnapshot(
        for workspace: WorkspaceModel, using client: DomainWorkspaceAuthorityClient
    ) async throws -> DomainWorkspaceActivationSnapshot {
        try await waitForSystemWorkspaceCreation(workspaceID: workspace.id)
        return await client.activationSnapshot(workspaceID: workspace.id, fileURL: workspaceFileURL(for: workspace))
    }

    func findOrCreatePublishedDefaultWorkspace() async -> WorkspaceModel? {
        guard let domainWorkspaceAuthorityClient else {
            return getOrCreateSystemWorkspace()
        }
        let authorityWaitSpan = StartupPhaseLog.begin(
            .authorityBootstrapWait,
            window: domainWorkspaceAuthorityClient.windowID
        )
        defer { authorityWaitSpan.end() }

        let fallback: WorkspaceModel
        if let existing = workspaces.first(where: { $0.isSystemWorkspace }) {
            fallback = existing
        } else {
            // Authority-backed windows skip synchronous legacy corpus traversal during init.
            // Try a point-read activation for any indexed System workspace off MainActor first so
            // cold launch activates Default without forcing whole-catalog bootstrap.
            let indexURL = workspaceIndexFileURL
            let baseRoot = currentBaseRoot
            let indexedSystemEntry = await Task.detached(priority: .userInitiated) {
                Self.loadWorkspaceIndex(from: indexURL).first(where: \.isSystemWorkspace)
            }.value
            guard !isPreparingForWindowClose else { return nil }

            if let projected = workspaces.first(where: { $0.isSystemWorkspace }) {
                fallback = projected
            } else if let indexedSystemEntry {
                let fileURL: URL = if let customURL = indexedSystemEntry.customStoragePath {
                    customURL.appendingPathComponent("workspace.json")
                } else {
                    baseRoot
                        .appendingPathComponent(
                            DomainWorkspaceStoragePath.directoryName(
                                name: indexedSystemEntry.name,
                                id: indexedSystemEntry.id
                            )
                        )
                        .appendingPathComponent("workspace.json")
                }
                let activation = await domainWorkspaceAuthorityClient.activationSnapshot(
                    workspaceID: indexedSystemEntry.id,
                    fileURL: fileURL
                )
                guard !isPreparingForWindowClose else { return nil }
                if let authoritative = activation.workspace,
                   authoritative.document.metadata.isSystemWorkspace
                {
                    return adoptAuthoritativeSystemWorkspace(
                        authoritative,
                        catalogRevision: activation.catalogRevision
                    )
                }
                let catalog = await domainWorkspaceAuthorityClient.snapshot()
                guard !isPreparingForWindowClose else { return nil }
                if let projected = workspaces.first(where: { $0.isSystemWorkspace }) {
                    fallback = projected
                } else if let authoritative = catalog.workspaces.first(where: {
                    $0.document.metadata.isSystemWorkspace && $0.health.acceptsMutations
                }) {
                    return adoptAuthoritativeSystemWorkspace(
                        authoritative,
                        catalogRevision: catalog.catalogRevision
                    )
                } else if catalog.isBootstrapped,
                          catalog.unavailableWorkspaceIDs.isEmpty,
                          !catalog.workspaces.contains(where: \.document.metadata.isSystemWorkspace)
                {
                    fallback = getOrCreateSystemWorkspace()
                } else {
                    return nil
                }
            } else {
                let catalog = await domainWorkspaceAuthorityClient.snapshot()
                guard !isPreparingForWindowClose else { return nil }
                if let projected = workspaces.first(where: { $0.isSystemWorkspace }) {
                    fallback = projected
                } else if let authoritative = catalog.workspaces.first(where: {
                    $0.document.metadata.isSystemWorkspace && $0.health.acceptsMutations
                }) {
                    return adoptAuthoritativeSystemWorkspace(
                        authoritative,
                        catalogRevision: catalog.catalogRevision
                    )
                } else if catalog.isBootstrapped,
                          catalog.unavailableWorkspaceIDs.isEmpty,
                          !catalog.workspaces.contains(where: \.document.metadata.isSystemWorkspace)
                {
                    fallback = getOrCreateSystemWorkspace()
                } else {
                    return nil
                }
            }
        }

        guard let snapshot = try? await systemWorkspaceActivationSnapshot(for: fallback, using: domainWorkspaceAuthorityClient),
              let authoritative = snapshot.workspace,
              workspace(withID: fallback.id)?.isSystemWorkspace == true
        else { return nil }
        return adoptAuthoritativeSystemWorkspace(
            authoritative,
            catalogRevision: snapshot.catalogRevision,
            requireExistingIndex: true
        )
    }

    private func adoptAuthoritativeSystemWorkspace(
        _ authoritative: DomainWorkspaceSnapshot,
        catalogRevision: UInt64,
        requireExistingIndex: Bool = false
    ) -> WorkspaceModel? {
        let canonical: WorkspaceModel
        do {
            canonical = try Self.decodeDomainWorkspaceProjection(
                documentBytes: authoritative.document.documentBytes,
                fileURL: authoritative.document.fileURL
            )
        } catch {
            reportDomainProjectionFailure(error)
            return nil
        }
        applyDomainAuthorityBaseline(
            workspaceID: canonical.id,
            revisions: authoritative.revisions,
            digest: authoritative.document.contentDigest,
            health: authoritative.health,
            catalogRevision: catalogRevision
        )
        domainWorkspaceFileURLsByID[canonical.id] = authoritative.document.fileURL
        if let index = workspaceIndex(for: canonical.id) {
            workspaces[index] = canonical
        } else if requireExistingIndex {
            return nil
        } else {
            workspaces.append(canonical)
        }
        invalidateFullDocumentAdoption(workspaceID: canonical.id)
        adoptFullDocumentBaseline(
            workspaceID: canonical.id,
            revisions: authoritative.revisions,
            digest: authoritative.document.contentDigest,
            fileURL: authoritative.document.fileURL
        )
        return canonical
    }

    @MainActor
    func getOrCreateSystemWorkspace() -> WorkspaceModel {
        if let existing = workspaces.first(where: { $0.isSystemWorkspace }) {
            return existing
        }
        var ws = WorkspaceModel(name: "Default", repoPaths: [])
        ws.isSystemWorkspace = true
        workspaces.append(ws)

        if let domainWorkspaceAuthorityClient {
            let fileURL = workspaceFileURL(for: ws)
            let operationID = UUID()
            systemWorkspaceCreationWaiters[ws.id] = [:]
            Task { @MainActor [self] in
                defer { finishSystemWorkspaceCreation(workspaceID: ws.id) }
                do {
                    #if DEBUG
                        await systemWorkspaceCreationWillPublishHandlerForTesting?(ws.id)
                    #endif
                    let outcome = try await domainWorkspaceAuthorityClient.create(
                        ws,
                        fileURL: fileURL,
                        operationID: operationID
                    )
                    guard !isPreparingForWindowClose else { return }
                    applyDomainAuthorityOutcome(outcome, workspaceID: ws.id)
                    if Self.isSuccessfulDomainOutcome(outcome) { return }
                    reportDomainAuthorityIssue(outcome, operation: "create_default")
                } catch {
                    guard !isPreparingForWindowClose else { return }
                    reportDomainAuthorityFailure(
                        error,
                        workspaceID: ws.id,
                        operation: "create_default"
                    )
                }
                // A failed command may still have a canonical record from the presentation bridge.
                if await domainWorkspaceAuthorityClient.canonicalWorkspaceSnapshot(ws.id) == nil {
                    guard !isPreparingForWindowClose else { return }
                    workspaces.removeAll { $0.id == ws.id }
                }
            }
            return ws
        }

        do {
            _ = try ensureWorkspaceDirectoryExists(for: ws)
            _ = try saveWorkspaceToFile(ws, source: .createDefaultWorkspace)
        } catch {
            Self.logger.error("Error while creating default workspace: \(error.localizedDescription, privacy: .public)")
        }
        rebuildAndSaveIndex()
        return ws
    }

    // MARK: - Preset Operations

    func createPreset(for workspace: WorkspaceModel, name: String) async {
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }

        let selectedPaths = fileManager.selectedFiles.map(\.fullPath)
        let newPreset = WorkspacePreset(
            name: name,
            capturesFileSelection: true,
            capturesFileTreeExpansion: false,
            capturesSelectedPrompts: false,
            selectedFilePaths: selectedPaths,
            expandedFolders: [],
            selectedPromptIDs: [],
            lastUpdated: Date()
        )

        workspaces[index].presets.append(newPreset)
        workspaces[index].activePresetID = newPreset.id
        workspaces[index].dateModified = Date()

        // Save asynchronously and notify after disk commit
        do {
            let finalURL = try await saveWorkspaceToFileAsync(workspaces[index], source: .createPreset)
            await workspaceDiskWriter.flush(url: finalURL)

            // The selection now matches the preset; not dirty.
            activePresetIsDirty = false

            NotificationCenter.default.post(
                name: .workspacePresetsDidChange,
                object: nil,
                userInfo: ["managerID": instanceID]
            )
        } catch {
            print("Error saving workspace after creating preset: \(error)")
        }
    }

    func createPreset(for workspace: WorkspaceModel, name: String, selectedPaths: [String]) async {
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }

        let newPreset = WorkspacePreset(
            name: name,
            capturesFileSelection: true,
            capturesFileTreeExpansion: false,
            capturesSelectedPrompts: false,
            selectedFilePaths: selectedPaths,
            expandedFolders: [],
            selectedPromptIDs: [],
            lastUpdated: Date()
        )

        workspaces[index].presets.append(newPreset)
        workspaces[index].activePresetID = newPreset.id
        workspaces[index].dateModified = Date()

        // Save this workspace (not only the active one), flush, then notify
        do {
            let finalURL = try await saveWorkspaceToFileAsync(workspaces[index], source: .createPresetWithPaths)
            await workspaceDiskWriter.flush(url: finalURL)

            // The selection now matches the preset; not dirty.
            activePresetIsDirty = false

            NotificationCenter.default.post(
                name: .workspacePresetsDidChange,
                object: nil,
                userInfo: ["managerID": instanceID]
            )
        } catch {
            print("Error saving workspace after creating preset: \(error)")
        }
    }

    /// Creates a new preset with auto-numbered name (Preset #1, #2, etc.)
    func createNumericPreset(for workspace: WorkspaceModel) async {
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }

        // Find the next available number
        var highestNumber = 0
        for preset in workspaces[index].presets {
            if preset.name.hasPrefix("Preset #") {
                let numStr = preset.name.dropFirst(8).description
                if let num = Int(numStr) {
                    highestNumber = max(highestNumber, num)
                }
            }
        }

        let nextNumber = highestNumber + 1
        let presetName = "Preset #\(nextNumber)"

        await createPreset(for: workspace, name: presetName)
        // Notification is already sent by createPreset after disk write
    }

    func applyPreset(_ presetID: UUID) async {
        guard let active = activeWorkspace,
              let wsIndex = workspaces.firstIndex(where: { $0.id == active.id }),
              let preset = workspaces[wsIndex].presets.first(where: { $0.id == presetID })
        else {
            print("No such preset or no active workspace")
            return
        }

        workspaces[wsIndex].activePresetID = presetID
        let workspaceID = active.id
        let fileURL = workspaceFileURL(for: workspaces[wsIndex])

        if preset.capturesFileSelection {
            await fileManager.selectFiles(withPaths: preset.selectedFilePaths, allowEmpty: true)
        }

        // Save the workspace state
        await saveWorkspaceAsync(
            workspaceID: workspaceID,
            fileURL: fileURL,
            source: .applyPreset
        )

        // Reset the dirty flag since we just applied exactly this preset
        activePresetIsDirty = false
    }

    func saveCurrentPreset() async {
        guard let active = activeWorkspace,
              let wsIndex = workspaces.firstIndex(where: { $0.id == active.id }),
              let pid = workspaces[wsIndex].activePresetID,
              let presetIdx = workspaces[wsIndex].presets.firstIndex(where: { $0.id == pid })
        else {
            return
        }

        // Always save full, absolute paths
        let selectedPaths = fileManager.selectedFiles.map(\.fullPath)
        workspaces[wsIndex].presets[presetIdx].selectedFilePaths = selectedPaths
        workspaces[wsIndex].presets[presetIdx].lastUpdated = Date()

        // Save, flush, and notify other windows so they reload presets immediately
        do {
            let finalURL = try await saveWorkspaceToFileAsync(workspaces[wsIndex], source: .saveCurrentPreset)
            await workspaceDiskWriter.flush(url: finalURL)

            // The selection now matches the preset; not dirty
            activePresetIsDirty = false
            NotificationCenter.default.post(
                name: .workspacePresetsDidChange,
                object: nil,
                userInfo: ["managerID": instanceID]
            )
        } catch {
            print("Error saving preset: \(error)")
        }
    }

    func updatePromptText(_ newText: String) {
        guard let active = activeWorkspace,
              let index = workspaces.firstIndex(where: { $0.id == active.id })
        else {
            return
        }
        workspaces[index].currentPromptText = newText
        bumpStateVersion(for: active.id)
        scheduleSave(
            workspaceID: active.id,
            fileURL: workspaceFileURL(for: workspaces[index]),
            source: .updatePromptText
        )
    }

    func updateSelectedMetaPromptIDs(_ newIDs: [UUID]) {
        guard let active = activeWorkspace,
              let index = workspaces.firstIndex(where: { $0.id == active.id })
        else {
            return
        }
        workspaces[index].selectedMetaPromptIDs = newIDs
        bumpStateVersion(for: active.id)
        scheduleSave(
            workspaceID: active.id,
            fileURL: workspaceFileURL(for: workspaces[index]),
            source: .updateSelectedMetaPromptIDs
        )
    }

    /// Sets a workspace's ephemeral property by ID
    func setWorkspaceEphemeral(_ workspaceID: UUID, _ value: Bool) {
        if let idx = workspaces.firstIndex(where: { $0.id == workspaceID }) {
            workspaces[idx].isEphemeral = value
        }
    }

    // MARK: - Workspace and Preset Convenience Methods

    /// Creates a new workspace from a name and repo paths, then immediately switches to it.
    /// Optionally performs a closure (e.g., close a sheet) before switching.
    @MainActor
    func createAndActivateWorkspace(
        name: String,
        repoPaths: [String],
        beforeSwitch: (() -> Void)? = nil
    ) async {
        // (Optional) do something UI-related before switching, e.g. close a sheet
        beforeSwitch?()

        let newWS = createWorkspace(name: name, repoPaths: repoPaths)
        _ = await requestWorkspaceSwitch(to: newWS, saveState: false)
    }

    /// Switches to a preset by index (1-based).
    /// This was moved from ContentView so the UI only calls this in one place.
    @MainActor
    func switchToPreset(_ index: Int, isWindowFocused: Bool) async {
        guard isWindowFocused else { return }
        guard let ws = activeWorkspace,
              index > 0,
              index <= ws.presets.count
        else { return }

        let preset = ws.presets[index - 1]
        await applyPreset(preset.id)
    }

    /// Saves the current selection to a preset by index (1-based).
    /// Previously in ContentView; now resides in the manager.
    @MainActor
    func saveToPreset(_ index: Int, isWindowFocused: Bool) {
        guard isWindowFocused else { return }
        guard let ws = activeWorkspace else { return }

        let presets = ws.presets
        if index <= presets.count, index > 0 {
            // Overwrite existing preset
            let oldPreset = presets[index - 1]
            // Store absolute full paths to avoid cross-root ambiguity
            let selection = fileManager.selectedFiles.map(\.fullPath)

            guard let i = ws.presets.firstIndex(where: { $0.id == oldPreset.id }),
                  let wsIndex = workspaces.firstIndex(where: { $0.id == ws.id }) else { return }

            workspaces[wsIndex].presets[i].selectedFilePaths = selection
            workspaces[wsIndex].presets[i].lastUpdated = Date()

            // Save, flush, and notify other windows so they reload presets
            Task {
                do {
                    let finalURL = try await saveWorkspaceToFileAsync(workspaces[wsIndex], source: .savePresetShortcut)
                    await self.workspaceDiskWriter.flush(url: finalURL)
                    await MainActor.run {
                        NotificationCenter.default.post(
                            name: .workspacePresetsDidChange,
                            object: nil,
                            userInfo: ["managerID": instanceID]
                        )
                    }
                } catch {
                    print("Error saving workspace after updating preset: \(error)")
                }
            }
        } else {
            // Create a new preset if there's no preset at this index
            Task {
                await createNumericPreset(for: ws)
            }
        }
    }

    /// Creates an ephemeral workspace (non-persisted)
    func createEphemeralWorkspace(name: String, repoPaths: [String]) -> WorkspaceModel {
        createWorkspace(name: name, repoPaths: repoPaths, ephemeral: true)
    }

    @MainActor
    @discardableResult
    func saveAndExitToFallback() async -> WorkspaceSwitchResult {
        let signpost = WorkspaceManagerExitPerf.begin("saveAndExitToFallback")
        defer { WorkspaceManagerExitPerf.end("saveAndExitToFallback", signpost) }
        guard !isPreparingForWindowClose else { return .cancelled("The window is closing.") }
        let fallback = getOrCreateSystemWorkspace()
        return await requestWorkspaceSwitch(to: fallback, reason: "saveAndExitToFallback")
    }

    func performCheckIfActivePresetIsDirty(with newSelection: [FileViewModel]) {
        guard let ws = activeWorkspace,
              let pid = ws.activePresetID,
              let preset = ws.presets.first(where: { $0.id == pid })
        else {
            activePresetIsDirty = false
            return
        }

        let selectionPaths = newSelection.map {
            (absolute: $0.standardizedFullPath, relative: $0.standardizedRelativePath)
        }
        activePresetIsDirty = Self.isPresetSelectionDirty(
            presetPaths: preset.selectedFilePaths,
            selectionPaths: selectionPaths
        )
    }

    func restoreChatSessionState(_ session: ChatSession, restoreSelection: Bool = true) async {
        // File selection is gated by restoreSelection flag
        if restoreSelection {
            await fileManager.selectFiles(
                withPaths: session.selectedFilePaths,
                allowEmpty: true, // tolerate empty selections
                clear: true // start from a clean slate
            )
        }

        // Restore per-session chat preset (overrides workspace-level selection)
        if let selectedChatPreset = session.selectedChatPresetID {
            promptViewModel.selectChatPreset(selectedChatPreset)
        }

        promptViewModel.restorePreferredModelForSession(session.preferredAIModel)

        // Always restore per-session prompt selection (independent of file restore)
        // This ensures the Prompts button and UI reflect the correct session state
        promptViewModel.restoreChatPromptSelectionFromSession(session.selectedPromptIDs)
    }

    func deletePreset(_ preset: WorkspacePreset, from workspace: WorkspaceModel) {
        guard let widx = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }
        workspaces[widx].presets.removeAll { $0.id == preset.id }

        // Schedule async save of the mutated workspace and notify after flush
        Task {
            do {
                let finalURL = try await saveWorkspaceToFileAsync(workspaces[widx], source: .deletePreset)
                await self.workspaceDiskWriter.flush(url: finalURL)
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .workspacePresetsDidChange,
                        object: nil,
                        userInfo: ["managerID": instanceID]
                    )
                }
            } catch {
                print("Error saving workspace after deleting preset: \(error)")
            }
        }
    }

    func renamePreset(_ preset: WorkspacePreset, newName: String, in workspace: WorkspaceModel) {
        guard let widx = workspaces.firstIndex(where: { $0.id == workspace.id }),
              let pidx = workspaces[widx].presets.firstIndex(where: { $0.id == preset.id })
        else {
            return
        }
        workspaces[widx].presets[pidx].name = newName
        workspaces[widx].presets[pidx].lastUpdated = Date()

        // Schedule async save of the mutated workspace and notify after flush
        Task {
            do {
                let finalURL = try await saveWorkspaceToFileAsync(workspaces[widx], source: .renamePreset)
                await self.workspaceDiskWriter.flush(url: finalURL)
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .workspacePresetsDidChange,
                        object: nil,
                        userInfo: ["managerID": instanceID]
                    )
                }
            } catch {
                print("Error saving workspace after renaming preset: \(error)")
            }
        }
    }

    /// Reorders presets in a workspace
    func reorderPresets(for workspace: WorkspaceModel, newPresets: [WorkspacePreset]) {
        // Find the workspace in our array
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else {
            return
        }

        // Update presets and modify timestamp in place
        workspaces[index].presets = newPresets
        workspaces[index].dateModified = Date()

        // Persist this workspace and notify other windows to reload presets
        Task {
            do {
                let finalURL = try await saveWorkspaceToFileAsync(workspaces[index], source: .reorderPresets)
                await self.workspaceDiskWriter.flush(url: finalURL)
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .workspacePresetsDidChange,
                        object: nil,
                        userInfo: ["managerID": instanceID]
                    )
                }
            } catch {
                print("Error saving workspace after preset reorder: \(error)")
            }
        }
    }

    // MARK: - Public API to handle user data migration

    /// =========================================================================
    /// Called by AppDelegate *after* security checks, etc.
    /// Loads prompts into memory, then runs export + optional restore if user toggled it.
    @MainActor
    func handleUserDataExportAndRestore() async {
        /*
         // 1) Ensure we have the latest stored prompts in memory.
         promptViewModel.loadStoredPrompts()

         // 2) Perform the export
         do {
         try await exportUserDataToDownloadsFolderIfNeeded()
         print("Data exported to ~/Downloads/RepoPrompt-Backup successfully.")
         } catch {
         print("Warning: Failed to export user data to Downloads folder: \(error)")
         }
         */

        // 3) Check if user toggled "shouldAutoRestoreFromDownloads"; if so, restore
        if shouldAutoRestoreFromDownloads {
            do {
                try await restoreUserDataFromDownloadsFolder()
                print("Auto-restore from ~/Downloads/RepoPrompt-Backup completed.")

                // Reload prompts if they were overwritten
                promptViewModel.loadStoredPrompts()

                // Set to false after successful restore to skip in the future
                shouldAutoRestoreFromDownloads = false
            } catch {
                print("Warning: Auto-restore from ~/Downloads/RepoPrompt-Backup failed: \(error)")
            }
        }
    }

    // MARK: - Exports

    @MainActor
    func exportUserDataToDownloadsFolderIfNeeded() async throws {
        // 1) Check if we have any workspaces
        guard !workspaces.isEmpty else {
            print("No workspaces found; skipping export.")
            return
        }
        // 2) Check if we have stored prompts
        guard let promptData = UserDefaults.standard.data(forKey: "StoredPrompts"),
              !promptData.isEmpty
        else {
            print("No stored prompts found; skipping export.")
            return
        }

        let localWorkspaceIndexFileURL = workspaceIndexFileURL
        let localWorkspaces = Array(workspaces)

        let localWorkspaceDirs: [(wsId: UUID, workspaceDir: URL)] = localWorkspaces.map { ws in
            (ws.id, self.workspaceDirectory(for: ws))
        }

        try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first else {
                throw NSError(domain: "WorkspaceManager", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Could not find the user's Downloads folder."
                ])
            }
            let exportFolder = downloads.appendingPathComponent(WorkspaceStoragePaths.userDataBackupDirectoryName, isDirectory: true)

            if !fm.fileExists(atPath: exportFolder.path) {
                try fm.createDirectory(
                    at: exportFolder,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
            }

            // 1) Export stored prompts
            let promptsDest = exportFolder.appendingPathComponent("StoredPrompts.json")
            try promptData.write(to: promptsDest)

            // 2) Export workspace index
            let workspaceIndexDest = exportFolder.appendingPathComponent("workspacesIndex.json")
            if fm.fileExists(atPath: localWorkspaceIndexFileURL.path) {
                if fm.fileExists(atPath: workspaceIndexDest.path) {
                    try fm.removeItem(at: workspaceIndexDest)
                }
                try fm.copyItem(at: localWorkspaceIndexFileURL, to: workspaceIndexDest)
            }

            // 3) Export each workspace folder
            for info in localWorkspaceDirs {
                let backupDir = exportFolder.appendingPathComponent("Workspace-\(info.wsId)")
                if fm.fileExists(atPath: info.workspaceDir.path) {
                    if fm.fileExists(atPath: backupDir.path) {
                        try fm.removeItem(at: backupDir)
                    }
                    try fm.copyItem(at: info.workspaceDir, to: backupDir)
                }
            }

        }.value
    }

    // MARK: - RESTORE LOGIC

    // =========================================================================
    // CHANGED: Always restore from backup; remove skip logic. Then reload workspaces,
    // and re-activate whichever was active (if still present). Finally, remove the backup folder.
    @MainActor
    func restoreUserDataFromDownloadsFolder() async throws {
        let fm = FileManager.default
        guard let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first else {
            throw NSError(
                domain: "WorkspaceManager",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Could not find the user's Downloads folder."]
            )
        }
        let exportFolder = downloads.appendingPathComponent(WorkspaceStoragePaths.userDataBackupDirectoryName, isDirectory: true)
        guard fm.fileExists(atPath: exportFolder.path) else {
            print("No RepoPrompt-Backup folder found in ~/Downloads. Nothing to restore.")
            return
        }

        try ensureBaseRootExists(at: currentBaseRoot)

        // 1) Always restore StoredPrompts if found
        let promptsFile = exportFolder.appendingPathComponent("StoredPrompts.json")
        if fm.fileExists(atPath: promptsFile.path) {
            let data = try Data(contentsOf: promptsFile)
            UserDefaults.standard.set(data, forKey: "StoredPrompts")
            print("Restored stored prompts from backup.")
        }

        // 2) Attempt to restore workspace index if it exists
        let indexSource = exportFolder.appendingPathComponent("workspacesIndex.json")
        if fm.fileExists(atPath: indexSource.path) {
            try AppProfileLocations.current.validateMetadataFile(workspaceIndexFileURL)
            if fm.fileExists(atPath: workspaceIndexFileURL.path) {
                try fm.removeItem(at: workspaceIndexFileURL)
            }
            try fm.copyItem(at: indexSource, to: workspaceIndexFileURL)
            print("Restored workspace index from backup.")

            // Validate that the restored index file can be parsed
            do {
                let data = try Data(contentsOf: workspaceIndexFileURL)
                _ = try JSONDecoder().decode([WorkspaceIndexEntry].self, from: data)
            } catch {
                print("Warning: Could not parse newly restored index file. \(error)")
            }
        } else {
            print("No workspacesIndex.json found in backup; skipping workspace index restore.")
        }

        // 3) Keep track of old active so we can attempt to restore that
        let oldActiveID = activeWorkspaceID

        // 4) In parallel, copy each "Workspace-<Name>-<UUID>" subfolder from the backup folder into local storage
        //    Also parse them into memory.
        let workspaceDirectories = try fm.contentsOfDirectory(at: exportFolder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("Workspace-") && $0.hasDirectoryPath }

        // We'll hold onto newly loaded workspaces in memory
        var newlyLoadedWorkspaces: [WorkspaceModel] = []

        for backupWsDir in workspaceDirectories {
            // Inside this folder, we expect a "workspace.json"
            let potentialWorkspaceFile = backupWsDir.appendingPathComponent("workspace.json")
            guard fm.fileExists(atPath: potentialWorkspaceFile.path) else {
                print("No workspace.json in \(backupWsDir.path). Skipping.")
                continue
            }

            // We read workspace.json to figure out the workspace's ID, name, etc.
            let data = try Data(contentsOf: potentialWorkspaceFile)
            let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: data)

            // Build the local folder path, e.g. ~/Library/Application Support/RepoPrompt CE/Workspaces/Workspace-Name-UUID
            let localWsDir: URL = if let customURL = workspace.customStoragePath {
                customURL
            } else {
                defaultWorkspaceRoot()
                    .appendingPathComponent("Workspace-\(workspace.name)-\(workspace.id)")
            }

            // Imported metadata must not direct debug cleanup into release state.
            if workspace.customStoragePath != nil {
                try AppProfileLocations.current.validateCustomWorkspaceDirectory(localWsDir)
            }
            try AppProfileLocations.current.validateMetadataFile(localWsDir)
            // If it already exists, remove it to avoid partial merges
            if fm.fileExists(atPath: localWsDir.path) {
                try fm.removeItem(at: localWsDir)
            }

            // Copy the entire folder from backup into local
            try fm.copyItem(at: backupWsDir, to: localWsDir)

            // Now load the final workspace from disk again
            // (We do this so we confirm it's in the correct location + we store it with local paths).
            let finalWorkspaceFile = localWsDir.appendingPathComponent("workspace.json")
            let finalData = try Data(contentsOf: finalWorkspaceFile)
            let finalWorkspace = try JSONDecoder().decode(WorkspaceModel.self, from: finalData)

            newlyLoadedWorkspaces.append(finalWorkspace)
        }

        // 5) Replace your in-memory array with newly loaded (or appended) ones
        //    or you can union them if you want to keep older existing ones.
        replaceWorkspacesFromUnacceptedImport(newlyLoadedWorkspaces)

        // Rebuild and save the index to reflect the newly loaded sets
        await rebuildAndSaveIndexAsync()
        print("Finished restoring and reloading workspace list from backup.")

        // Notify that workspace list has changed
        NotificationCenter.default.post(
            name: .workspaceListDidChange,
            object: nil,
            userInfo: ["managerID": instanceID]
        )

        // 6) Restore a usable active workspace. Replacing the active model with the same
        // ID must still unload and hydrate its restored root/model state.
        let workspaceToActivate: WorkspaceModel
        let shouldReloadSameID: Bool
        if let oldID = oldActiveID,
           let restoredActive = workspaces.first(where: { $0.id == oldID })
        {
            workspaceToActivate = restoredActive
            shouldReloadSameID = activeWorkspaceID == restoredActive.id
        } else if let firstWorkspace = workspaces.first {
            workspaceToActivate = firstWorkspace
            shouldReloadSameID = activeWorkspaceID == firstWorkspace.id
        } else {
            let fallback = getOrCreateSystemWorkspace()
            workspaceToActivate = fallback
            shouldReloadSameID = activeWorkspaceID == fallback.id
        }

        let activationResult = if shouldReloadSameID {
            await reactivateWorkspaceAfterReplacement(
                workspaceToActivate,
                reason: "backupRestoreSameIDReload"
            )
        } else {
            await switchWorkspace(
                to: workspaceToActivate,
                saveState: false,
                reason: "backupRestoreActivation"
            )
        }
        guard activationResult.didSwitch,
              activeWorkspaceID == workspaceToActivate.id
        else {
            throw NSError(
                domain: "WorkspaceManager.BackupRestore",
                code: 3,
                userInfo: [
                    NSLocalizedDescriptionKey: activationResult.message
                        ?? "The restored workspace could not be activated."
                ]
            )
        }

        // 7) If you have chat sessions you want to restore, do it now per workspace
        // e.g.: for ws in self.workspaces {
        //          chatManager.loadChats(for: ws)
        //      }

        // 8) Finally, remove the entire backup folder if you want
        do {
            try fm.removeItem(at: exportFolder)
            print("Removed RepoPrompt-Backup folder after successful restore.")

            // Mark restoration as complete by setting flag to false
            // This prevents auto-restoring in future launches
            shouldAutoRestoreFromDownloads = false
        } catch {
            print("Warning: Could not remove RepoPrompt-Backup folder: \(error)")
        }
    }
}
