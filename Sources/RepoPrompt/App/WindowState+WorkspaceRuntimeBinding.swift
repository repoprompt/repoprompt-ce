import Foundation
import RepoPromptDomainRuntime
import RepoPromptWorkspaceContext

@MainActor
extension WindowState {
    // MARK: - Process-Owned WorkspaceRuntime Viewport Binding

    @discardableResult
    func installFileResources(runtime: WorkspaceRuntime?) -> [Task<Void, Never>] {
        let store = runtime?.fileContextStore ?? chooserResources.files
        let viewportID: DomainWorkspaceViewportID? = runtime == nil ? nil : .window(windowID)
        guard store !== workspaceFileContextStore else {
            _ = workspaceFilesViewModel.bindFileStore(store, viewportID: viewportID)
            return []
        }
        let search = runtime?.searchService ?? chooserSearchService
        let previous = workspaceFilesViewModel.bindFileStore(store, viewportID: viewportID)
        selectionCoordinator.bindFileStore(store)
        workspaceManager.workspaceSearchService = search
        workspaceManager.checkoutRefreshService = WorkspaceCheckoutRefreshService(store: store, searchService: search)
        return previous
    }

    func syncWorkspaceRuntimeAttachment(workspaceID: UUID?) {
        guard let registry = workspaceRuntimeRegistry else { return }
        if let workspaceID, activeWorkspaceRuntime?.workspaceID == workspaceID { return }
        workspaceRuntimeSyncGeneration &+= 1
        let generation = workspaceRuntimeSyncGeneration
        let viewportID = DomainWorkspaceViewportID.window(windowID)
        let priorTask = workspaceRuntimeSyncTask
        let outgoingStore = workspaceFileContextStore
        let outgoingViewport = workspaceFilesViewModel.runtimeViewportID
        let bindsFileResources = workspaceManager.awaitWorkspaceFileResources != nil
        let oldSubscriptions = bindsFileResources ? installFileResources(runtime: nil) : []
        activeWorkspaceRuntimeLease = nil
        setActiveWorkspaceRuntime(nil)

        let target = workspaceID.flatMap { workspaceManager.workspace(withID: $0) }
        let targetContext = target?.activeComposeTabID
        let roots = target?.repoPaths ?? []
        workspaceRuntimeSyncTask = Task { [weak self] in
            await priorTask?.value
            for task in oldSubscriptions {
                await task.value
            }
            if let outgoingViewport { await outgoingStore.detachAllRootPresentations(viewportID: outgoingViewport) }
            guard let self, workspaceRuntimeSyncGeneration == generation else { return }
            guard !isClosing, let workspaceID else {
                _ = await registry.release(viewportID: viewportID)
                return
            }
            let lease = await registry.acquire(
                workspaceID: workspaceID,
                viewportID: viewportID,
                contextID: targetContext,
                rootPaths: roots
            )
            guard !isClosing, workspaceRuntimeSyncGeneration == generation else { return }
            if bindsFileResources {
                // Until install, subscribers still target the chooser. Catch up after either suspension.
                let settings = workspaceFilesViewModel.settingsStore
                while true {
                    let snapshot = settings.codeMapSettingsSnapshot()
                    await lease.runtime.fileContextStore.applyCodeMapSettings(snapshot)
                    guard !isClosing, workspaceRuntimeSyncGeneration == generation else { return }
                    if settings.codeMapSettingsSnapshot() == snapshot { break }
                }
                installFileResources(runtime: lease.runtime)
            }
            activeWorkspaceRuntimeLease = lease
            setActiveWorkspaceRuntime(lease.runtime)
        }
    }

    func syncWorkspaceRuntimeContext(tabID: UUID?) {
        guard let registry = workspaceRuntimeRegistry, !isClosing,
              workspaceManager.activeWorkspaceID != nil
        else { return }
        let viewportID = DomainWorkspaceViewportID.window(windowID)
        let priorTask = workspaceRuntimeSyncTask
        workspaceRuntimeSyncTask = Task {
            await priorTask?.value
            _ = await registry.updateContext(viewportID: viewportID, contextID: tabID)
        }
    }

    func syncWorkspaceRuntimeRoots(workspaceID: UUID, rootPaths: [String]) {
        guard let registry = workspaceRuntimeRegistry, !isClosing else { return }
        let priorTask = workspaceRuntimeSyncTask
        workspaceRuntimeSyncTask = Task {
            await priorTask?.value
            _ = await registry.updateRoots(workspaceID: workspaceID, rootPaths: rootPaths)
        }
    }

    func detachWorkspaceRuntimeForWindowClose() async {
        workspaceRuntimeSyncGeneration &+= 1
        let priorTask = workspaceRuntimeSyncTask
        workspaceRuntimeSyncTask = nil
        activeWorkspaceRuntimeLease = nil
        setActiveWorkspaceRuntime(nil)
        await priorTask?.value
        if let viewportID = workspaceFilesViewModel.runtimeViewportID {
            await workspaceFileContextStore.detachAllRootPresentations(viewportID: viewportID)
        }
        if let registry = workspaceRuntimeRegistry {
            _ = await registry.release(viewportID: .window(windowID))
        }
    }

    #if DEBUG
        func awaitWorkspaceRuntimeSyncForTesting() async {
            await workspaceRuntimeSyncTask?.value
        }
    #endif
}
