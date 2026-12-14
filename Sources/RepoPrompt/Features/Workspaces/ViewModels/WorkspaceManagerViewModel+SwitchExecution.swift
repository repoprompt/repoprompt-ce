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
    nonisolated static func qualifiesAsAgentOpenDestination(_ workspace: some WorkspaceMenuItem) -> Bool {
        !workspace.isTemporaryWorkspace && !workspace.isSystemWorkspace
            && !workspace.isHiddenInMenus && workspace.consolidatedIntoWorkspaceID == nil
    }

    private static let agentOpenDirectoryProbe = WorkspaceRootDirectoryProbe()

    static func agentOpenRootsExist(
        _ paths: [String], agentFolder: DomainWorkspaceAuthorityClient.AgentFolder? = nil
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        if paths.isEmpty { return agentFolder == nil }
        let probe = agentOpenDirectoryProbe
        let available = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do { return try await probe.run(paths: paths, attemptID: UUID(), checkpoint: nil) == nil }
                catch { return false }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return false
            }
            let eligible = await group.next() ?? false
            group.cancelAll()
            return eligible && !Task.isCancelled
        }
        guard available else { return false }
        guard let agentFolder else { return true }
        return await agentFolder.isCurrent(in: paths)
    }

    func agentOpenDestinationIsEligible(
        _ workspace: WorkspaceModel, agentFolder: DomainWorkspaceAuthorityClient.AgentFolder? = nil,
        publish: @MainActor @Sendable () -> Bool = { true }
    ) async -> Bool {
        let id = workspace.id
        let paths = workspace.repoPaths
        let requestedName = workspace.name
        guard !Task.isCancelled, Self.qualifiesAsAgentOpenDestination(workspace) else {
            return false
        }
        if let client = domainWorkspaceAuthorityClient {
            #if DEBUG
                await agentOpenPublicationBoundaryForTesting?(id, true)
            #endif
            // The bounded, off-main probe starts only after the catalog gate is held.
            let published = await client.withCanonicalWorkspacePublication(id, validate: { await Self.agentOpenRootsExist(paths, agentFolder: agentFolder) }) { snapshot in
                guard let metadata = snapshot?.document.metadata,
                      metadata.workspaceID == id, metadata.name == requestedName, metadata.repoPaths == paths,
                      !self.pendingConsolidatedRestoreIDs.contains(id), !Task.isCancelled,
                      Self.qualifiesAsAgentOpenDestination(metadata) else { return false }
                return publish()
            }
            #if DEBUG
                await agentOpenPublicationBoundaryForTesting?(id, false)
            #endif
            return published
        }
        let current = try? await Self.loadWorkspaceFromFileAsync(
            at: workspaceFileURL(for: workspace), scheduleNormalizationWriteback: false
        )
        guard let current, current.agentOpenDestination == workspace.agentOpenDestination,
              !pendingConsolidatedRestoreIDs.contains(id), !Task.isCancelled,
              Self.qualifiesAsAgentOpenDestination(current), await Self.agentOpenRootsExist(paths, agentFolder: agentFolder), !Task.isCancelled else { return false }
        return publish()
    }

    private func publishAgentOpenDestination(
        _ workspace: WorkspaceModel,
        matching requested: WorkspaceModel, agentFolder: DomainWorkspaceAuthorityClient.AgentFolder?,
        operationID: UUID,
        publish: @MainActor @Sendable () -> Void
    ) async -> WorkspaceSwitchResult? {
        let accepted = workspace.agentOpenDestination == requested.agentOpenDestination
        if accepted, await agentOpenDestinationIsEligible(workspace, agentFolder: agentFolder, publish: {
            guard self.cancellationResult(
                operationID: operationID, targetWorkspace: requested, boundary: "publishing active workspace"
            ) == nil else { return false }
            publish()
            return true
        }) {
            return nil
        }
        return cancellationResult(operationID: operationID, targetWorkspace: requested, boundary: "publishing active workspace")
            ?? .blocked("Saved workspace is unavailable.")
    }

    private func commitWorkspaceSwitchAndNotifyListeners(_ operationID: UUID, workspace activeWS: WorkspaceModel, reason: String) {
        markWorkspaceSwitchCommitted(operationID)
        let listenerNotifySpan = StartupPhaseLog.begin(.switchListenerNotify, window: promptViewModel.windowID)
        #if DEBUG
            let listenerStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        notifyWorkspaceDidSwitch(activeWorkspace)
        listenerNotifySpan.end()
        #if DEBUG
            if let listenerStartMS {
                restorePerfRecorder.event(
                    "workspaceSwitch.listeners",
                    fields: debugWorkspaceOpenTraceFields().merging([
                        "reason": reason,
                        "restored": "\(reason == "restore")",
                        "workspaceID": restorePerfRecorder.shortID(activeWS.id),
                        "listenerCount": "\(workspaceDidSwitchListeners.count)",
                        "duration": restorePerfRecorder.formatElapsedMS(since: listenerStartMS)
                    ], uniquingKeysWith: { _, new in new })
                )
            }
        #endif
        logWorkspaceSwitch("notifyWorkspaceDidSwitch fired workspace=\"\(activeWS.name)\"")
    }

    @discardableResult
    func switchWorkspace(
        to newWorkspace: WorkspaceModel,
        saveState: Bool = true,
        reason: String = "internal",
        deletionToken: WorkspaceDeletionCancellationToken? = nil
    ) async -> WorkspaceSwitchResult {
        noteNonStartupWorkspaceActivationRequested()
        return await performDirectWorkspaceSwitch(
            to: newWorkspace,
            saveState: saveState,
            reason: reason,
            deletionToken: deletionToken
        )
    }

    @discardableResult
    func exitToEmptyWorkspace(
        saveState: Bool = false,
        reason: String = "exitToEmpty",
        deletionToken: WorkspaceDeletionCancellationToken? = nil
    ) async -> WorkspaceSwitchResult {
        noteNonStartupWorkspaceActivationRequested()
        guard deletionToken?.isActive ?? true else {
            return .cancelled("Workspace exit was cancelled because deletion teardown timed out.")
        }
        if let cancellation = explicitActivationCancellation(targetName: Self.emptyWorkspaceDisplayName) {
            return cancellation
        }
        if let concurrentResult = concurrentWorkspaceSwitchResult(
            requestedTargetID: nil,
            requestedTargetName: Self.emptyWorkspaceDisplayName
        ) {
            return concurrentResult
        }
        if activeWorkspaceID == nil {
            return .switched
        }
        if isRefreshing {
            return .blocked("Cannot exit workspace while refresh is in progress.")
        }
        guard let operationID = beginWorkspaceSwitchOperation(
            to: nil,
            reason: reason,
            deletionToken: deletionToken
        ) else {
            return concurrentWorkspaceSwitchResult(
                requestedTargetID: nil,
                requestedTargetName: Self.emptyWorkspaceDisplayName
            ) ?? .blocked("Workspace switch already in progress.")
        }
        let operationResult = await performExitToEmptyWorkspace(
            saveState: saveState,
            reason: reason,
            operationID: operationID,
            deletionToken: deletionToken
        )
        return await completeWorkspaceSwitchOperation(
            operationID,
            originalResult: operationResult
        )
    }

    /// Shared direct-switch body.
    func performDirectWorkspaceSwitch(
        to newWorkspace: WorkspaceModel,
        saveState: Bool,
        reason: String,
        deletionToken: WorkspaceDeletionCancellationToken?
    ) async -> WorkspaceSwitchResult {
        guard deletionToken?.isActive ?? true else {
            return .cancelled("Workspace switch to \"\(newWorkspace.name)\" was cancelled because deletion teardown timed out.")
        }
        if let interruption = explicitActivationCancellation(for: newWorkspace) {
            return interruption
        }
        if newWorkspace.isSystemWorkspace {
            return .blocked("Legacy system workspace \"\(newWorkspace.name)\" cannot be opened.")
        }
        if let creationResult = await workspaceCreationBarrierResult(workspaceID: newWorkspace.id) {
            return creationResult
        }
        guard deletionToken?.isActive ?? true else {
            return .cancelled("Workspace switch to \"\(newWorkspace.name)\" was cancelled because deletion teardown timed out.")
        }
        if let interruption = explicitActivationCancellation(for: newWorkspace) {
            return interruption
        }
        if let concurrentResult = concurrentWorkspaceSwitchResult(requestedWorkspace: newWorkspace) {
            return concurrentResult
        }
        if newWorkspace.id == activeWorkspaceID {
            return .blocked("Already on workspace \"\(newWorkspace.name)\".")
        }
        if isRefreshing {
            return .blocked("Cannot switch workspaces while refresh is in progress.")
        }
        guard let activationLease = workspaceActivityCoordinator.beginActivation(workspaceID: newWorkspace.id) else {
            return .blocked("Workspace \"\(newWorkspace.name)\" is being deleted and cannot be activated.")
        }
        defer { workspaceActivityCoordinator.endActivation(activationLease) }
        #if DEBUG
            await workspaceActivationLeaseDidAcquireHandlerForTesting?(newWorkspace.id)
        #endif
        if let interruption = explicitActivationCancellation(for: newWorkspace) {
            return interruption
        }
        guard let operationID = beginWorkspaceSwitchOperation(
            to: newWorkspace,
            reason: reason,
            deletionToken: deletionToken
        ) else {
            return concurrentWorkspaceSwitchResult(requestedWorkspace: newWorkspace)
                ?? .blocked("Workspace switch already in progress.")
        }
        let operationResult = await performWorkspaceSwitch(
            to: newWorkspace,
            saveState: saveState,
            reason: reason,
            operationID: operationID,
            deletionToken: deletionToken
        )
        return await completeWorkspaceSwitchOperation(
            operationID,
            originalResult: operationResult
        )
    }

    func performWorkspaceSwitch(
        to newWorkspace: WorkspaceModel,
        saveState: Bool,
        reason: String,
        operationID: UUID,
        deletionToken: WorkspaceDeletionCancellationToken? = nil,
        requiresEligibleAgentDestination: Bool = false, agentFolder: DomainWorkspaceAuthorityClient.AgentFolder? = nil
    ) async -> WorkspaceSwitchResult {
        guard !newWorkspace.isSystemWorkspace else {
            return .blocked("Legacy system workspace \"\(newWorkspace.name)\" cannot be opened.")
        }
        guard ownsWorkspaceSwitchOperation(operationID) else {
            return .cancelled("Workspace switch to \"\(newWorkspace.name)\" was superseded before preparation.")
        }
        guard deletionToken?.isActive ?? true else {
            return .cancelled("Workspace switch to \"\(newWorkspace.name)\" was cancelled because deletion teardown timed out.")
        }
        guard !isRefreshing else {
            return .blocked("Cannot switch workspaces while refresh is in progress.")
        }
        guard !isChatBusy else {
            return .blocked("Cannot switch workspaces while chat is busy.")
        }

        // The switch operation already owns lifecycle admission. Retire and join the
        // old root flight before any hydration, root teardown, or active-ID change.
        let reconciliationJoinSpan = StartupPhaseLog.begin(.rootReconciliationJoin, window: promptViewModel.windowID)
        cancelRootReconciliationForLifecycleTransition()
        await awaitRootReconciliationShutdown()
        reconciliationJoinSpan.end()
        if let cancellation = cancellationResult(operationID: operationID, targetWorkspace: newWorkspace, boundary: "joining root reconciliation") {
            return cancellation
        }

        let totalStart = switchTimingPolicy.now()
        var shouldSchedulePostSwitchGitDataLoad = false
        var rootsUnloadedBeforeFolderLoad = false
        let previousActiveWorkspace = activeWorkspace
        let effectiveSaveState = saveState && previousActiveWorkspace != nil
        #if DEBUG
            let restorePerfStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let previousWorkspaceID = activeWorkspaceID
            let previousWorkspaceName = previousActiveWorkspace?.name ?? "nil"
            if let restorePerfStartMS {
                debugStartWorkspaceOpenTrace(
                    targetWorkspace: newWorkspace,
                    previousWorkspace: previousActiveWorkspace,
                    operationID: operationID,
                    switchStartMS: restorePerfStartMS
                )
            }
        #endif
        logWorkspaceSwitch("BEGIN switch to \"\(newWorkspace.name)\" saveState=\(saveState) effectiveSaveState=\(effectiveSaveState)")
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.begin",
                fields: debugWorkspaceOpenTraceFields().merging([
                    "reason": reason,
                    "restored": "\(reason == "restore")",
                    "saveState": "\(saveState)",
                    "effectiveSaveState": "\(effectiveSaveState)",
                    "targetName": newWorkspace.name,
                    "previousWorkspaceID": restorePerfRecorder.shortID(previousWorkspaceID),
                    "previousName": previousWorkspaceName,
                    "targetRoots": "\(Self.loadableRepoPaths(for: newWorkspace).count)",
                    "loadedRoots": "\(fileManager.rootFolders.count)"
                ], uniquingKeysWith: { current, _ in current })
            )
        #endif

        let signpost = WorkspaceManagerExitPerf.begin("switchWorkspace")
        defer { WorkspaceManagerExitPerf.end("switchWorkspace", signpost) }

        postSwitchGitDataLoadTasks.values.forEach { $0.cancel() }
        stopPollTimer()
        if shouldShowWorkspaceSwitchOverlay(for: newWorkspace) {
            showWorkspaceSwitchOverlay(for: newWorkspace)
        }
        defer {
            if ownsWorkspaceSwitchOperation(operationID) {
                let shouldReturnToEmpty = returnToEmptyAfterSwitchCancellationOperationID == operationID
                hideWorkspaceSwitchOverlay(reason: "switch defer cleanup")
                if !isPreparingForWindowClose {
                    promptViewModel.startTokenCountUpdateTimer()
                    startPollTimer()
                }
                let totalDuration = switchTimingPolicy.now().timeIntervalSince(totalStart)
                logWorkspaceSwitch("END switch to \"\(newWorkspace.name)\" total=\(String(format: "%.3f", totalDuration))s shouldReturnToEmpty=\(shouldReturnToEmpty)")
                #if DEBUG
                    if let restorePerfStartMS {
                        let counts = fileManager.restorePerfLoadedTreeCounts()
                        restorePerfRecorder.event(
                            "workspaceSwitch.end",
                            fields: debugWorkspaceOpenTraceFields().merging([
                                "reason": reason,
                                "restored": "\(reason == "restore")",
                                "saveState": "\(saveState)",
                                "effectiveSaveState": "\(effectiveSaveState)",
                                "activeWorkspaceID": restorePerfRecorder.shortID(activeWorkspaceID),
                                "loadedRoots": "\(counts.rootCount)",
                                "loadedFolders": "\(counts.folderCount)",
                                "loadedFiles": "\(counts.fileCount)",
                                "shouldReturnToEmpty": "\(shouldReturnToEmpty)",
                                "total": restorePerfRecorder.formatElapsedMS(since: restorePerfStartMS)
                            ], uniquingKeysWith: { current, _ in current })
                        )
                    }
                    debugFinishWorkspaceOpenTrace()
                #endif
                if shouldSchedulePostSwitchGitDataLoad,
                   !isPreparingForWindowClose,
                   let switchedWorkspace = activeWorkspace,
                   switchedWorkspace.id == newWorkspace.id,
                   !shouldReturnToEmpty
                {
                    schedulePostSwitchGitDataLoad(for: switchedWorkspace, reason: "postSwitch")
                }
            }
        }
        let hydrationGeneration = beginWorkspaceHydration(for: newWorkspace)
        #if DEBUG
            if let workspaceSwitchReadinessDidInvalidateHandlerForTesting {
                await workspaceSwitchReadinessDidInvalidateHandlerForTesting()
            }
        #endif
        let schedulerStopSpan = StartupPhaseLog.begin(.tokenSchedulerStop, window: promptViewModel.windowID)
        await promptViewModel.stopTokenCountUpdateTimer()
        schedulerStopSpan.end()
        if fileManager.runtimeViewportID == nil { await workspaceSearchService.reset() }
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "preparation"
        ) {
            return cancellation
        }

        if effectiveSaveState, let oldActive = activeWorkspace {
            advanceWorkspaceSwitchOperation(operationID, to: .savingCurrentWorkspace)
            let saveUnloadStart = Date()
            logWorkspaceSwitch("save/unload BEGIN from \"\(oldActive.name)\"")
            #if DEBUG
                debugSelectionOwnerTraceEvent("switch.saveState.before", workspace: oldActive)
            #endif
            let saveSignpost = WorkspaceManagerExitPerf.begin("switchWorkspace.saveAndUnload")
            defer { WorkspaceManagerExitPerf.end("switchWorkspace.saveAndUnload", saveSignpost) }
            if let index = workspaces.firstIndex(where: { $0.id == oldActive.id }) {
                // Use snapshot to avoid Set→Array conversion on hot path
                let savedPromptIDs = promptViewModel.getSelectedPromptIDsSnapshot()
                workspaces[index].selectedMetaPromptIDs = savedPromptIDs
            }
            _ = await pollAndSaveStateWithOutcomeAsync(
                source: .workspaceSwitchSaveState
            )
            if let cancellation = cancellationResult(
                operationID: operationID,
                targetWorkspace: newWorkspace,
                boundary: "saving current workspace"
            ) {
                return cancellation
            }
            advanceWorkspaceSwitchOperation(operationID, to: .unloadingRoots)
            #if DEBUG
                let preloadUnloadStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            await fileManager.detachAllRootFolderPresentations()
            rootsUnloadedBeforeFolderLoad = true
            markWorkspaceSwitchRootsUnloaded(operationID)
            if let cancellation = cancellationResult(
                operationID: operationID,
                targetWorkspace: newWorkspace,
                boundary: "unloading roots"
            ) {
                return cancellation
            }
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.preloadUnloadRootFolders",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(oldActive.id),
                        "workspaceName": oldActive.name,
                        "outcome": "completed",
                        "duration": preloadUnloadStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            let saveUnloadDuration = Date().timeIntervalSince(saveUnloadStart)
            logWorkspaceSwitch("save/unload END from \"\(oldActive.name)\" duration=\(String(format: "%.3f", saveUnloadDuration))s")
        }

        func publishActiveWorkspace(_ workspace: WorkspaceModel) async -> WorkspaceSwitchResult? {
            if awaitWorkspaceFileResources != nil, activeWorkspaceID != workspace.id, !rootsUnloadedBeforeFolderLoad {
                await fileManager.detachAllRootFolderPresentations()
                rootsUnloadedBeforeFolderLoad = true
                markWorkspaceSwitchRootsUnloaded(operationID)
            }
            if let cancellation = cancellationResult(operationID: operationID, targetWorkspace: workspace, boundary: "detaching previous file resources") {
                return cancellation
            }
            if requiresEligibleAgentDestination || agentFolder != nil {
                if let refusal = await publishAgentOpenDestination(workspace, matching: newWorkspace, agentFolder: agentFolder, operationID: operationID, publish: {
                    self.setActiveWorkspaceID(workspace.id)
                }) { return refusal }
            } else {
                setActiveWorkspaceID(workspace.id)
            }
            guard let awaitWorkspaceFileResources else { return nil }
            guard await awaitWorkspaceFileResources(workspace.id) else { return .cancelled("Workspace activation was superseded.") }
            return cancellationResult(operationID: operationID, targetWorkspace: workspace, boundary: "attaching workspace runtime")
        }

        advanceWorkspaceSwitchOperation(operationID, to: .loadingTargetWorkspace)
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "loading target workspace"
        ) {
            return cancellation
        }
        let diskLoadStart = Date()
        logWorkspaceSwitch("workspace disk load BEGIN target=\"\(newWorkspace.name)\"")
        if let wsIndex = workspaces.firstIndex(where: { $0.id == newWorkspace.id }) {
            let targetBeforeLoad = workspaces[wsIndex]
            let diskURL = workspaceFileURL(for: newWorkspace)
            if domainWorkspaceAuthorityClient != nil {
                await refreshCanonicalRootState(workspaceID: newWorkspace.id)
                if let cancellation = cancellationResult(operationID: operationID, targetWorkspace: newWorkspace, boundary: "refreshing canonical roots") {
                    return cancellation
                }
            } else if FileManager.default.fileExists(atPath: diskURL.path) {
                do {
                    let upgraded = try await Self.loadWorkspaceFromFileAsync(at: diskURL, scheduleNormalizationWriteback: false)
                    if let cancellation = cancellationResult(
                        operationID: operationID,
                        targetWorkspace: newWorkspace,
                        boundary: "loading target workspace"
                    ) {
                        return cancellation
                    }
                    guard let publishIndex = workspaceIndex(for: targetBeforeLoad.id),
                          workspaces[publishIndex] == targetBeforeLoad
                    else {
                        return .blocked("Workspace \"\(newWorkspace.name)\" changed while it was being loaded.")
                    }
                    workspaces[publishIndex] = upgraded
                    recordRepoPathBaseline(for: upgraded)
                } catch {
                    print("Error reloading workspace from disk: \(error)")
                }
            }
            guard let loadedWorkspace = workspace(withID: newWorkspace.id) else {
                return .blocked("Workspace \"\(newWorkspace.name)\" changed while it was being loaded.")
            }
            guard loadedWorkspace.consolidatedIntoWorkspaceID == nil,
                  !pendingConsolidatedRestoreIDs.contains(loadedWorkspace.id)
            else {
                return .blocked("Workspace \"\(loadedWorkspace.name)\" is a consolidated recovery copy. Restore it before opening it.")
            }
            guard await canActivateWorkspaceAfterAuthorityCheck(
                workspaceID: loadedWorkspace.id
            ) else {
                return .blocked("Workspace \"\(loadedWorkspace.name)\" could not be verified for activation. Refresh or restore it first.")
            }
            #if DEBUG
                await workspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting?(loadedWorkspace.id)
            #endif
            if let cancellation = cancellationResult(
                operationID: operationID,
                targetWorkspace: newWorkspace,
                boundary: "publishing active workspace"
            ) {
                return cancellation
            }
            if let result = await publishActiveWorkspace(loadedWorkspace) { return result }
        } else {
            let diskURL = workspaceFileURL(for: newWorkspace)
            guard FileManager.default.fileExists(atPath: diskURL.path) else {
                let message = "Workspace switch could not load \"\(newWorkspace.name)\" because its workspace file is missing at \(diskURL.path)."
                print("‼️ switchWorkspace: \(message)")
                return .blocked(message)
            }

            do {
                let upgraded = try await Self.loadWorkspaceFromFileAsync(at: diskURL, scheduleNormalizationWriteback: false)
                if let cancellation = cancellationResult(
                    operationID: operationID,
                    targetWorkspace: newWorkspace,
                    boundary: "loading target workspace"
                ) {
                    return cancellation
                }
                guard workspaceIndex(for: upgraded.id) == nil else {
                    return .blocked("Workspace \"\(newWorkspace.name)\" changed while it was being loaded.")
                }
                workspaces.append(upgraded)
                recordRepoPathBaseline(for: upgraded)
                guard upgraded.consolidatedIntoWorkspaceID == nil,
                      !pendingConsolidatedRestoreIDs.contains(upgraded.id)
                else {
                    return .blocked("Workspace \"\(upgraded.name)\" is a consolidated recovery copy. Restore it before opening it.")
                }
                guard await canActivateWorkspaceAfterAuthorityCheck(
                    workspaceID: upgraded.id
                ) else {
                    return .blocked("Workspace \"\(upgraded.name)\" could not be verified for activation. Refresh or restore it first.")
                }
                #if DEBUG
                    await workspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting?(upgraded.id)
                #endif
                if let cancellation = cancellationResult(
                    operationID: operationID,
                    targetWorkspace: newWorkspace,
                    boundary: "publishing active workspace"
                ) {
                    return cancellation
                }
                if let result = await publishActiveWorkspace(upgraded) { return result }
            } catch {
                let message = "Workspace switch could not load \"\(newWorkspace.name)\" from disk: \(error.localizedDescription)"
                print("‼️ switchWorkspace: \(message)")
                return .blocked(message)
            }
        }
        let diskLoadDuration = Date().timeIntervalSince(diskLoadStart)
        logWorkspaceSwitch("workspace disk load END target=\"\(newWorkspace.name)\" duration=\(String(format: "%.3f", diskLoadDuration))s")
        #if DEBUG
            debugSelectionOwnerTraceEvent("switch.diskLoad.after", workspace: activeWorkspace)
            restorePerfRecorder.log(
                "workspaceSwitch.diskLoad managerID=\(instanceID.uuidString.prefix(8)) reason=\(reason) restored=\(reason == "restore") workspaceID=\(restorePerfRecorder.shortID(newWorkspace.id)) duration=\(restorePerfRecorder.formatMS(diskLoadDuration * 1000))"
            )
        #endif

        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "loading target workspace"
        ) {
            return cancellation
        }

        guard let activeWS = activeWorkspace else {
            return .blocked("Workspace switch to \"\(newWorkspace.name)\" did not produce an active workspace.")
        }
        let loadSignpost = WorkspaceManagerExitPerf.begin("switchWorkspace.loadWorkspace")
        defer { WorkspaceManagerExitPerf.end("switchWorkspace.loadWorkspace", loadSignpost) }
        let restoredHeavyFileState = activeComposeTabHeavyFileStateSnapshot(in: activeWS)
        if let restoredTabID = restoredHeavyFileState?.tabID {
            activationSnapshotSuspendedTabIDs.insert(restoredTabID)
        }
        defer {
            if let restoredTabID = restoredHeavyFileState?.tabID {
                activationSnapshotSuspendedTabIDs.remove(restoredTabID)
            }
        }
        runGitDataMaintenanceOnWorkspaceOpen(activeWS)

        let overlayVisibilityGate = WorkspaceSwitchOverlayVisibilityGate { [weak self] in
            guard let self else { return }
            guard !Task.isCancelled else { return }
            guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: activeWS.id) else { return }
            hideWorkspaceSwitchOverlay(reason: "primary roots visible workspace=\"\(activeWS.name)\"")
        }
        func loadTargetWorkspaceFolders() async {
            await loadWorkspaceFolders(
                for: activeWS,
                hydrationGeneration: hydrationGeneration,
                gitDataRootLoadMode: .deferredAfterSwitch,
                initialUnloadMode: rootsUnloadedBeforeFolderLoad ? .skipPreviouslyCompleted : .perform,
                onInitialRootUnloadCompleted: { [weak self] in
                    self?.markWorkspaceSwitchRootsUnloaded(operationID)
                },
                onAllPrimaryRootsVisible: {
                    overlayVisibilityGate.markPrimaryRootsVisible()
                }
            )
        }

        // Same-ID replacement reloads use loadWorkspaceFolders as the destructive unload
        // boundary. Keep that path serial so cancellation/recovery observes the existing
        // roots-unloaded marker in the same task that owns the switch operation.
        let shouldOverlapRootHydration = activeWS.id != previousActiveWorkspace?.id
        var folderLoadStart: Date?
        let folderLoadTask: Task<Void, Never>?
        if shouldOverlapRootHydration {
            folderLoadStart = Date()
            logWorkspaceSwitch("catalog hydration BEGIN workspace=\"\(activeWS.name)\" roots=\(activeWS.repoPaths.count)")
            #if DEBUG
                await workspaceRootHydrationWillSpawnHandlerForTesting?(activeWS.id)
            #endif
            if isPreparingForWindowClose,
               let cancellation = cancellationResult(
                   operationID: operationID,
                   targetWorkspace: newWorkspace,
                   boundary: "spawning root hydration"
               )
            {
                return cancellation
            }
            folderLoadTask = Task { @MainActor in
                await loadTargetWorkspaceFolders()
            }
        } else {
            folderLoadTask = nil
        }
        var folderLoadCompleted = !shouldOverlapRootHydration
        defer {
            if !folderLoadCompleted {
                folderLoadTask?.cancel()
            }
        }

        // Restore path-based state while catalog/search hydration is already in flight when
        // the switch target differs from the outgoing workspace. This activation phase must
        // not require root descendant UI projection; final checkbox reconciliation still
        // happens after target hydration and selection replay below.
        advanceWorkspaceSwitchOperation(operationID, to: .restoringState)
        await Task.yield()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "restoring state"
        ) {
            return cancellation
        }
        let restoreStart = Date()
        logWorkspaceSwitch("restore state BEGIN workspace=\"\(activeWS.name)\"")
        // If roots were already unloaded during save/unload, this restore-time refresh is
        // a harmless no-op. Otherwise, defer it until after target root hydration so we
        // do not walk outgoing roots that `loadWorkspaceFolders` will immediately unload.
        let restoreStateSpan = StartupPhaseLog.begin(.switchRestoreState, window: promptViewModel.windowID)
        await restoreWorkspaceState(
            activeWS,
            refreshExistingRootFolderState: rootsUnloadedBeforeFolderLoad
        )
        restoreStateSpan.end()
        let restoreDuration = Date().timeIntervalSince(restoreStart)
        logWorkspaceSwitch("restore state END workspace=\"\(activeWS.name)\" duration=\(String(format: "%.3f", restoreDuration))s")
        #if DEBUG
            restorePerfRecorder.log(
                "workspaceSwitch.restoreState managerID=\(instanceID.uuidString.prefix(8)) reason=\(reason) restored=\(reason == "restore") workspaceID=\(restorePerfRecorder.shortID(activeWS.id)) duration=\(restorePerfRecorder.formatMS(restoreDuration * 1000))"
            )
        #endif
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "restoring state"
        ) {
            return cancellation
        }
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: activeWS.id) else {
            return .cancelled("Workspace switch to \"\(newWorkspace.name)\" was superseded during state restoration.")
        }
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.activationReady",
                fields: [
                    "managerID": String(instanceID.uuidString.prefix(8)),
                    "reason": reason,
                    "restored": "\(reason == "restore")",
                    "workspaceID": restorePerfRecorder.shortID(activeWS.id),
                    "generation": "\(hydrationGeneration)",
                    "durationSinceSwitchBegin": restorePerfStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured",
                    "restoreStateDuration": restorePerfRecorder.formatMS(restoreDuration * 1000),
                    "uiRootShells": "\(fileManager.rootFolders.count)",
                    "uiVisibleRootShells": "\(fileManager.visibleRootFolders.count)"
                ]
            )
        #endif

        // Finish primary root catalog/search hydration. Root shells attach as catalogs complete;
        // watchers, slices and codemap scans are post-catalog work.
        overlayVisibilityGate.markRestoreStateReady()
        advanceWorkspaceSwitchOperation(operationID, to: .hydratingRoots)
        let hydrationJoinSpan = StartupPhaseLog.begin(.switchHydrationJoin, window: promptViewModel.windowID)
        if let folderLoadTask {
            await folderLoadTask.value
            folderLoadCompleted = true
        } else {
            folderLoadStart = Date()
            logWorkspaceSwitch("catalog hydration BEGIN workspace=\"\(activeWS.name)\" roots=\(activeWS.repoPaths.count)")
            await loadTargetWorkspaceFolders()
        }
        hydrationJoinSpan.end()
        let folderLoadDuration = folderLoadStart.map { Date().timeIntervalSince($0) } ?? 0
        logWorkspaceSwitch("catalog hydration END workspace=\"\(activeWS.name)\" duration=\(String(format: "%.3f", folderLoadDuration))s")
        #if DEBUG
            let folderCounts = fileManager.restorePerfLoadedTreeCounts()
            restorePerfRecorder.log(
                "workspaceSwitch.folderLoad managerID=\(instanceID.uuidString.prefix(8)) reason=\(reason) restored=\(reason == "restore") workspaceID=\(restorePerfRecorder.shortID(activeWS.id)) rootCount=\(activeWS.repoPaths.count) loadedRoots=\(folderCounts.rootCount) loadedFolders=\(folderCounts.folderCount) loadedFiles=\(folderCounts.fileCount) duration=\(restorePerfRecorder.formatMS(folderLoadDuration * 1000))"
            )
        #endif
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "hydrating roots"
        ) {
            return cancellation
        }
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: activeWS.id) else {
            return .cancelled("Workspace switch to \"\(newWorkspace.name)\" was superseded during root hydration.")
        }

        let selectionReplaySpan = StartupPhaseLog.begin(.switchSelectionReplay, window: promptViewModel.windowID)
        await replayActiveComposeTabHeavyFileStateAfterHydration(restoredHeavyFileState, workspaceID: activeWS.id)
        selectionReplaySpan.end()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "replaying hydrated selection"
        ) {
            return cancellation
        }
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: activeWS.id) else {
            return .cancelled("Workspace switch to \"\(newWorkspace.name)\" was superseded while replaying hydrated selection.")
        }

        #if DEBUG
            let postHydrationRefreshStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        fileManager.refreshRootFolderState()
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.postHydration.refreshRootFolderState",
                fields: debugWorkspaceOpenTraceFields().merging([
                    "workspaceID": restorePerfRecorder.shortID(activeWS.id),
                    "generation": "\(hydrationGeneration)",
                    "rootCount": "\(fileManager.rootFolders.count)",
                    "selectedFiles": "\(fileManager.selectedFiles.count)",
                    "duration": postHydrationRefreshStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ], uniquingKeysWith: { _, new in new })
            )
        #endif

        // Another yield after state restoration
        advanceWorkspaceSwitchOperation(operationID, to: .notifyingListeners)
        await Task.yield()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "notifying listeners"
        ) {
            return cancellation
        }

        // Publishing the activated workspace to listeners is the switch commit boundary.
        // Cancellation observed after this point cannot turn a committed activation into
        // a cancelled result.
        if requiresEligibleAgentDestination || agentFolder != nil {
            if let refusal = await publishAgentOpenDestination(activeWS, matching: newWorkspace, agentFolder: agentFolder, operationID: operationID, publish: {
                self.commitWorkspaceSwitchAndNotifyListeners(operationID, workspace: activeWS, reason: reason)
            }) { return refusal }
        } else {
            commitWorkspaceSwitchAndNotifyListeners(operationID, workspace: activeWS, reason: reason)
        }

        // Give post-switch listeners one turn to enqueue their own restore work
        // before exposing the main UI again.
        await Task.yield()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "notifying listeners"
        ) {
            return cancellation
        }
        hideWorkspaceSwitchOverlay(reason: "restore seeded workspace=\"\(activeWS.name)\"")

        // Final yield before marking complete
        advanceWorkspaceSwitchOperation(operationID, to: .finalizing)
        await Task.yield()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "finalizing"
        ) {
            return cancellation
        }

        // Mark as initialized at the end
        completeInitialization()
        shouldSchedulePostSwitchGitDataLoad = true
        logWorkspaceSwitch("completeInitialization called workspace=\"\(activeWS.name)\"")
        return .switched
    }

    func performExitToEmptyWorkspace(
        saveState: Bool,
        reason: String,
        operationID: UUID,
        deletionToken: WorkspaceDeletionCancellationToken? = nil
    ) async -> WorkspaceSwitchResult {
        guard ownsWorkspaceSwitchOperation(operationID) else {
            return .cancelled("Workspace exit was superseded before preparation.")
        }
        guard deletionToken?.isActive ?? true else {
            return .cancelled("Workspace exit was cancelled because deletion teardown timed out.")
        }
        guard !isRefreshing else {
            return .blocked("Cannot exit workspace while refresh is in progress.")
        }
        guard !isChatBusy else {
            return .blocked("Cannot exit workspace while chat is busy.")
        }

        let reconciliationJoinSpan = StartupPhaseLog.begin(.rootReconciliationJoin, window: promptViewModel.windowID)
        cancelRootReconciliationForLifecycleTransition()
        await awaitRootReconciliationShutdown()
        reconciliationJoinSpan.end()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspaceName: Self.emptyWorkspaceDisplayName,
            boundary: "joining root reconciliation"
        ) {
            return cancellation
        }

        let totalStart = switchTimingPolicy.now()
        let effectiveSaveState = saveState && activeWorkspace != nil
        logWorkspaceSwitch("BEGIN exit to empty workspace saveState=\(saveState) effectiveSaveState=\(effectiveSaveState) reason=\(reason)")

        let signpost = WorkspaceManagerExitPerf.begin("exitToEmptyWorkspace")
        defer { WorkspaceManagerExitPerf.end("exitToEmptyWorkspace", signpost) }

        postSwitchGitDataLoadTasks.values.forEach { $0.cancel() }
        stopPollTimer()
        defer {
            if ownsWorkspaceSwitchOperation(operationID) {
                hideWorkspaceSwitchOverlay(reason: "exit defer cleanup")
                if !isPreparingForWindowClose {
                    promptViewModel.startTokenCountUpdateTimer()
                    startPollTimer()
                }
                let totalDuration = switchTimingPolicy.now().timeIntervalSince(totalStart)
                logWorkspaceSwitch("END exit to empty workspace total=\(String(format: "%.3f", totalDuration))s")
            }
        }

        invalidateWorkspaceSearchReadiness()
        #if DEBUG
            if let workspaceSwitchReadinessDidInvalidateHandlerForTesting {
                await workspaceSwitchReadinessDidInvalidateHandlerForTesting()
            }
        #endif
        let schedulerStopSpan = StartupPhaseLog.begin(.tokenSchedulerStop, window: promptViewModel.windowID)
        await promptViewModel.stopTokenCountUpdateTimer()
        schedulerStopSpan.end()
        if fileManager.runtimeViewportID == nil { await workspaceSearchService.reset() }
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspaceName: Self.emptyWorkspaceDisplayName,
            boundary: "preparation"
        ) {
            return cancellation
        }

        if effectiveSaveState, let oldActive = activeWorkspace {
            advanceWorkspaceSwitchOperation(operationID, to: .savingCurrentWorkspace)
            if let index = workspaces.firstIndex(where: { $0.id == oldActive.id }) {
                let savedPromptIDs = promptViewModel.getSelectedPromptIDsSnapshot()
                workspaces[index].selectedMetaPromptIDs = savedPromptIDs
            }
            _ = await pollAndSaveStateWithOutcomeAsync(source: .workspaceSwitchSaveState)
            if let cancellation = cancellationResult(
                operationID: operationID,
                targetWorkspaceName: Self.emptyWorkspaceDisplayName,
                boundary: "saving current workspace"
            ) {
                return cancellation
            }
        }

        advanceWorkspaceSwitchOperation(operationID, to: .unloadingRoots)
        await fileManager.detachAllRootFolderPresentations()
        markWorkspaceSwitchRootsUnloaded(operationID)
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspaceName: Self.emptyWorkspaceDisplayName,
            boundary: "unloading roots"
        ) {
            return cancellation
        }

        promptViewModel.clearComposeTabsForEmptyWorkspace()
        activePresetIsDirty = false
        setActiveWorkspaceID(nil)

        advanceWorkspaceSwitchOperation(operationID, to: .notifyingListeners)
        await Task.yield()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspaceName: Self.emptyWorkspaceDisplayName,
            boundary: "notifying listeners"
        ) {
            return cancellation
        }

        markWorkspaceSwitchCommitted(operationID)
        let listenerNotifySpan = StartupPhaseLog.begin(.switchListenerNotify, window: promptViewModel.windowID)
        notifyWorkspaceDidSwitch(nil)
        listenerNotifySpan.end()
        logWorkspaceSwitch("notifyWorkspaceDidSwitch fired workspace=nil")

        await Task.yield()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspaceName: Self.emptyWorkspaceDisplayName,
            boundary: "notifying listeners"
        ) {
            return cancellation
        }
        hideWorkspaceSwitchOverlay(reason: "exited to empty workspace")

        advanceWorkspaceSwitchOperation(operationID, to: .finalizing)
        await Task.yield()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspaceName: Self.emptyWorkspaceDisplayName,
            boundary: "finalizing"
        ) {
            return cancellation
        }

        completeInitialization()
        return .switched
    }

    @MainActor
    func cancelCurrentWorkspaceSwitchAndReturnToEmpty() async {
        if isSwitchingWorkspace {
            hideWorkspaceSwitchOverlay(reason: "user cancel requested")
            let operationID = activeWorkspaceSwitch?.operationID
            if committedWorkspaceSwitchOperationID == operationID
                || recoveringWorkspaceSwitchOperationID == operationID
            {
                return
            }
            returnToEmptyAfterSwitchCancellationOperationID = operationID
            if let operationID,
               let pending = pendingSwitchConfirmationRequest,
               pending.operationID == operationID
            {
                cancelPendingSwitchConfirmation(
                    operationID: operationID,
                    confirmationID: pending.confirmationID
                )
            }
            invalidateWorkspaceSearchReadiness()
            if fileManager.runtimeViewportID == nil { await workspaceSearchService.reset() }
            fileManager.cancelAllLoadingTasks()
            return
        }
        await exitToEmptyWorkspaceAfterCancellation()
    }

    @MainActor
    private func exitToEmptyWorkspaceAfterCancellation() async {
        #if DEBUG
            if let workspaceSwitchRecoveryWillBeginHandlerForTesting {
                await workspaceSwitchRecoveryWillBeginHandlerForTesting()
            }
        #endif
        guard activeWorkspaceID != nil else { return }
        _ = await exitToEmptyWorkspace(saveState: false, reason: "exitAfterCancellation")
    }

    /// Called only after the user confirms deletion, while the coordinator owns its lease.
    func closeForConfirmedWorkspaceDeletion(
        workspaceID: UUID,
        deletionToken: WorkspaceDeletionCancellationToken? = nil
    ) async -> String? {
        guard deletionToken?.isActive ?? true else { return nil }
        guard activeWorkspaceID == workspaceID else { return nil }
        guard !isSwitchingWorkspace else {
            return "Workspace switch is in progress. Wait for it to finish and try deleting this workspace again."
        }
        await cancelActiveSessions(for: deletionToken)
        guard deletionToken?.isActive ?? true else { return nil }
        guard !isSwitchingWorkspace else {
            return "Workspace switch is in progress. Wait for it to finish and try deleting this workspace again."
        }
        fileManager.cancelAllLoadingTasks()
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while isSwitchingWorkspace || isRefreshing || isChatBusy,
              deletionToken?.isActive ?? true,
              ContinuousClock.now < deadline
        {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard deletionToken?.isActive ?? true else { return nil }
        guard activeWorkspaceID == workspaceID else { return nil }
        let result = await exitToEmptyWorkspace(
            saveState: false,
            reason: "confirmedWorkspaceDeletion",
            deletionToken: deletionToken
        )
        guard deletionToken?.isActive ?? true else { return nil }
        guard result.didSwitch else {
            return "Could not close the workspace after stopping its running work: \(result)"
        }
        guard activeWorkspaceID != workspaceID else {
            return "Could not close the workspace because it remained active after switch recovery. Try deleting it again."
        }
        return nil
    }

    /// Runs git data maintenance when a workspace is opened.
    /// This handles version upgrades, legacy purge, and retention enforcement (max 25 snapshots, 7 day expiry).
    private func runGitDataMaintenanceOnWorkspaceOpen(_ workspace: WorkspaceModel) {
        let workspaceDir = workspaceDirectory(for: workspace)
        let workspaceName = workspace.name
        Task.detached(priority: .utility) {
            let result = await GitDiffDataMaintenance.shared.runOnWorkspaceOpen(workspaceDirectory: workspaceDir)
            if result.versionUpgraded || result.legacyPurgePerformed {
                print("[GitDataMaintenance] Upgraded git data for workspace: \(workspaceName)")
            }
            if result.expiredSnapshotsDeleted > 0 || result.excessSnapshotsDeleted > 0 {
                print("[GitDataMaintenance] Cleanup for \(workspaceName): expired=\(result.expiredSnapshotsDeleted), excess=\(result.excessSnapshotsDeleted)")
            }
        }
    }

    #if DEBUG
        /// Test support: joins active loads and cancelled predecessors that still own cleanup.
        func waitUntilPostSwitchGitDataLoadComplete() async {
            await awaitPostSwitchGitDataLoadShutdown()
        }
    #endif

    /// Closing prevents new admission before this snapshot, so every owned load is joined.
    func awaitPostSwitchGitDataLoadShutdown() async {
        let tasks = Array(postSwitchGitDataLoadTasks.values)
        #if DEBUG
            postSwitchGitDataLoadShutdownWillJoinForTesting?(tasks.count)
        #endif
        for task in tasks {
            await task.value
        }
    }

    private func schedulePostSwitchGitDataLoad(for workspace: WorkspaceModel, reason: String) {
        guard !isPreparingForWindowClose else { return }
        let token = UUID()
        let workspaceID = workspace.id
        postSwitchGitDataLoadTasks[token] = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            defer {
                self.postSwitchGitDataLoadTasks.removeValue(forKey: token)
            }
            await ensureGitDataRootLoadedForActiveWorkspace(
                reason: reason,
                expectedWorkspaceID: workspaceID
            )
        }
    }

    func ensureGitDataRootLoadedForActiveWorkspace(reason: String) async {
        await ensureGitDataRootLoadedForActiveWorkspace(reason: reason, expectedWorkspaceID: nil)
    }

    private func ensureGitDataRootLoadedForActiveWorkspace(reason: String, expectedWorkspaceID: UUID?) async {
        let start = Date()
        #if DEBUG
            let startMS = restorePerfRecorder.timestampMSIfEnabled()
            let expectedIDString = expectedWorkspaceID.map { restorePerfRecorder.shortID($0) } ?? "nil"
            let initialWorkspace = activeWorkspace
            var activeWorkspaceIDString = initialWorkspace.map { restorePerfRecorder.shortID($0.id) } ?? "nil"
            var activeWorkspaceName = initialWorkspace?.name ?? "nil"
        #endif
        var outcome = "success"
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.gitDataLoad.postSwitch.begin",
                fields: [
                    "workspaceID": activeWorkspaceIDString,
                    "workspaceName": activeWorkspaceName,
                    "expectedWorkspaceID": expectedIDString,
                    "reason": reason
                ]
            )
        #endif
        defer {
            let duration = Date().timeIntervalSince(start)
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.gitDataLoad.postSwitch.end",
                    fields: [
                        "workspaceID": activeWorkspaceIDString,
                        "workspaceName": activeWorkspaceName,
                        "expectedWorkspaceID": expectedIDString,
                        "reason": reason,
                        "outcome": outcome,
                        "duration": startMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? restorePerfRecorder.formatMS(duration * 1000)
                    ]
                )
            #endif
        }

        guard !isPreparingForWindowClose, !Task.isCancelled else {
            outcome = "cancelled"
            return
        }
        guard let workspace = activeWorkspace else {
            outcome = "noActiveWorkspace"
            return
        }
        #if DEBUG
            activeWorkspaceIDString = restorePerfRecorder.shortID(workspace.id)
            activeWorkspaceName = workspace.name
        #endif
        if let expectedWorkspaceID, workspace.id != expectedWorkspaceID {
            outcome = "staleWorkspace"
            return
        }
        guard !isSwitchingWorkspace else {
            outcome = "switchingWorkspace"
            return
        }

        logWorkspaceSwitch("post-switch ensureGitDataRootLoaded BEGIN workspace=\"\(workspace.name)\" reason=\(reason)")
        do {
            _ = try await fileManager.ensureGitDataRootLoaded(
                workspace: workspace,
                workspaceManager: self,
                refreshRootFolderStateAfterLoad: false
            )
            if Task.isCancelled {
                outcome = "cancelled"
            }
        } catch {
            outcome = error is CancellationError ? "cancelled" : "error"
            logWorkspaceSwitch(
                "post-switch ensureGitDataRootLoaded FAILED workspace=\"\(workspace.name)\" " +
                    "reason=\(reason) error=\(error.localizedDescription)"
            )
        }
        logWorkspaceSwitch("post-switch ensureGitDataRootLoaded END workspace=\"\(workspace.name)\" reason=\(reason) duration=\(String(format: "%.3f", Date().timeIntervalSince(start)))s outcome=\(outcome)")
    }
}
