import Combine
import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptMCPServer
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

#if DEBUG
    private func tabContextLog(_ message: @autoclosure () -> String) {
        // print("[TabContext] \(message())")
    }
#else
    private func tabContextLog(_ message: @autoclosure () -> String) {}
#endif

extension MCPServerViewModel {
    struct ContextBuilderCommittedTabSnapshot {
        let identity: WorkspaceSelectionIdentity
        let nestedRunID: UUID
        let tab: ComposeTabState
        let selectionRevision: UInt64
        let usedAgentOutputAsPrompt: Bool
    }

    struct ContextBuilderTabContextCommitResult {
        let outcome: ContextBuilderTabContextCommitOutcome
        let committedTab: ContextBuilderCommittedTabSnapshot?
    }

    struct CommittedTabWrite {
        let identity: WorkspaceSelectionIdentity
        let tab: ComposeTabState
        let selectionRevision: UInt64
        let usedAgentOutputAsPrompt: Bool
    }

    enum ContextBuilderTabContextCommitOutcome: Equatable {
        case committed
        case staleOrNoLongerCurrent
        case missingFinalContext(runID: UUID, connectionID: UUID?)
        case failed(String)
    }

    typealias PendingPolicyRunIDMappingToken = MCPRunRouteBindings.PendingPolicyToken

    typealias PendingPolicyRunIDMappingRollbackResult = MCPRunRouteBindings.PendingPolicyRollbackResult

    /// Value snapshot of a compose tab plus MCP routing metadata.
    ///
    /// This is the tab-first runtime model for MCP/Agent work. It intentionally
    /// does not change persisted `WorkspaceModel` / `ComposeTabState` schemas.
    typealias TabContextSnapshot = MCPTabContextSnapshot

    typealias TabContextSnapshotSource = MCPTabContextSnapshotSource

    enum MCPTabContextSelectionMirrorPolicy {
        struct Result: Equatable {
            let selection: StoredSelection
            let preservedManualMode: Bool
        }

        static func isExplicitAutoReset(_ selection: StoredSelection) -> Bool {
            selection.codemapAutoEnabled
                && selection.selectedPaths.isEmpty
                && selection.manualCodemapPaths.isEmpty
                && selection.slices.isEmpty
        }

        static func reconcileIncomingSnapshotSelection(
            boundSelection: StoredSelection,
            incomingSnapshotSelection: StoredSelection,
            isRunScopedWorktreeContext: Bool
        ) -> Result {
            if isRunScopedWorktreeContext {
                return Result(selection: boundSelection, preservedManualMode: false)
            }

            if boundSelection.codemapAutoEnabled == false,
               incomingSnapshotSelection.codemapAutoEnabled,
               !isExplicitAutoReset(incomingSnapshotSelection)
            {
                return Result(
                    selection: StoredSelection(
                        selectedPaths: incomingSnapshotSelection.selectedPaths,
                        manualCodemapPaths: boundSelection.manualCodemapPaths,
                        slices: incomingSnapshotSelection.slices,
                        codemapAutoEnabled: false
                    ),
                    preservedManualMode: true
                )
            }

            return Result(selection: incomingSnapshotSelection, preservedManualMode: false)
        }
    }

    typealias TabContextHint = MCPTabContextHint

    typealias TabContextResolution = MCPTabContextResolution

    typealias ConnectionBindingSnapshot = MCPConnectionBindingSnapshot

    // MARK: - Auto-binding for headless clients

    /// Identify headless agent clients we want to auto-bind
    private func isHeadlessClientName(_ name: String) -> Bool {
        MCPClientIdentity.isHeadlessAgentClient(name)
    }

    @MainActor
    func recordLastContext(route routeResources: MCPHostRouteResources, clientName: String, context: MCPTabContextSnapshot) {
        var perWindow = routeResources.runRouteBindings.lastContextByClientAndWindow[clientName] ?? [:]
        perWindow[context.windowID] = context
        routeResources.runRouteBindings.lastContextByClientAndWindow[clientName] = perWindow
    }

    @MainActor
    static func popPendingContextForBinding(
        from store: inout MCPRunRouteBindings.PendingRunScopedContextStore,
        clientName: String,
        windowID: Int,
        runHint: UUID?
    ) -> (context: MCPTabContextSnapshot?, remaining: Int, usedRunHint: Bool) {
        guard let runHint else {
            return (nil, store.queueLength(clientName: clientName, windowID: windowID), false)
        }
        let result = store.pop(clientName: clientName, windowID: windowID, runID: runHint)
        let usedRunHint = result.context?.runID == runHint
        return (result.context, result.remaining, usedRunHint)
    }

    @MainActor
    func shouldKeepBinding(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        clientName: String?,
        providedWindowID: Int?,
        bound: MCPTabContextSnapshot
    ) -> Bool {
        // Always keep bindings tied to an active discovery run – they manage their own lifecycle.
        if bound.runID != nil {
            return true
        }

        // Always keep explicit bindings from bind_context / _tabID – they persist regardless of active tab.
        if bound.explicitlyBound {
            return true
        }

        guard let manager = workspaceManager else {
            return false
        }

        guard
            let workspaceID = bound.workspaceID,
            let workspaceIndex = manager.workspaces.firstIndex(where: { $0.id == workspaceID }),
            manager.workspaces[workspaceIndex].composeTabs.contains(where: { $0.id == bound.tabID })
        else {
            return false
        }

        if let hinted = providedWindowID, hinted != bound.windowID {
            return false
        }

        // For headless clients with implicit auto-binding, release binding when
        // there's no pending work and the bound tab is not the active tab.
        // This allows the client to rebind to the new active tab.
        if let clientName, isHeadlessClientName(clientName) {
            let hasPending: Bool = if let runID = routeResources.runRouteBindings.connectionIDToRunID[connectionID] {
                routeResources.runRouteBindings.pendingRunScopedTabContexts.contains(clientName: clientName, windowID: bound.windowID, runID: runID)
            } else {
                routeResources.runRouteBindings.pendingRunScopedTabContexts.queueLength(clientName: clientName, windowID: bound.windowID) > 0
            }
            let isActiveTab = (manager.workspaces[workspaceIndex].activeComposeTabID == bound.tabID)
            if !hasPending, !isActiveTab {
                return false
            }
        }

        return true
    }

    @MainActor
    private func removeRunIDMapping(route routeResources: MCPHostRouteResources, runID: UUID, connectionID: UUID) {
        if routeResources.runRouteBindings.connectionIDByRunID[runID] == connectionID {
            routeResources.runRouteBindings.connectionIDByRunID.removeValue(forKey: runID)
        }
        if routeResources.runRouteBindings.connectionIDToRunID[connectionID] == runID {
            routeResources.runRouteBindings.connectionIDToRunID.removeValue(forKey: connectionID)
        }
    }

    @MainActor
    func readFileAutoSelectionContextKey(
        connectionID: UUID,
        context: MCPTabContextSnapshot
    ) -> MCPReadFileAutoSelectionCoordinator.ContextKey {
        MCPReadFileAutoSelectionCoordinator.ContextKey(
            windowID: context.windowID,
            workspaceID: context.workspaceID,
            tabID: context.tabID,
            route: .bound(connectionID: connectionID, runID: context.runID),
            bindingGeneration: context.readFileAutoSelectionGeneration,
            routeOwnerIdentity: context.routeOwnerIdentity
        )
    }

    @MainActor
    func activateReadFileAutoSelection(route routeResources: MCPHostRouteResources, _ context: inout MCPTabContextSnapshot) {
        routeResources.runRouteBindings.nextReadFileAutoSelectionBindingGeneration &+= 1
        context.readFileAutoSelectionGeneration = routeResources.runRouteBindings.nextReadFileAutoSelectionBindingGeneration
        context.routeOwnerIdentity = routeResources.identity.kind == .independent ? ObjectIdentifier(routeResources) : nil
    }

    @MainActor
    func invalidateReadFileAutoSelection(route routeResources: MCPHostRouteResources, connectionID: UUID, context: MCPTabContextSnapshot) {
        let key = readFileAutoSelectionContextKey(connectionID: connectionID, context: context)
        evictReadFileAutoSelectionCoverageCertificate(for: key)
        #if DEBUG
            readFileAutoSelectionForcedAuthoritativeProbeIDsByContext.removeValue(forKey: key)
            let serverIdentity = ObjectIdentifier(self)
            Task {
                await MCPReadFileAutoSelectionProbeRegistry.shared.cancel(
                    serverIdentity: serverIdentity,
                    contextKey: key
                )
                await MCPApplyEditsRebaseProbeRegistry.shared.cancel(
                    serverIdentity: serverIdentity,
                    contextKey: key
                )
            }
        #endif
        readFileAutoSelectionCoordinator(route: routeResources).invalidate(context: key)
    }

    @MainActor
    func releaseBinding(route routeResources: MCPHostRouteResources, connectionID: UUID, preserveConnectionRunIDMapping: Bool = false) {
        routeResources.runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID.removeValue(forKey: connectionID)
        fileToolLookupContextCacheByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
        pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))?.task.cancel()
        guard let context = routeResources.runRouteBindings.tabContextByConnectionID.removeValue(forKey: connectionID) else { return }
        routeResources.publishRelease(connectionID: connectionID)
        invalidateReadFileAutoSelection(route: routeResources, connectionID: connectionID, context: context)
        endMirroringForConnection(route: routeResources, connectionID)
        routeResources.runRouteBindings.presentationWindowByConnection.removeValue(forKey: connectionID)
        let updatedMappings = Self.runMappingsAfterBindingRelease(
            contextRunID: context.runID,
            connectionID: connectionID,
            connectionIDByRunID: routeResources.runRouteBindings.connectionIDByRunID,
            connectionIDToRunID: routeResources.runRouteBindings.connectionIDToRunID,
            preserveConnectionRunIDMapping: preserveConnectionRunIDMapping
        )
        routeResources.runRouteBindings.connectionIDByRunID = updatedMappings.connectionIDByRunID
        routeResources.runRouteBindings.connectionIDToRunID = updatedMappings.connectionIDToRunID
        tabContextLog("releaseBinding connectionID=\(connectionID) tab=\(context.tabID) window=\(context.windowID) preserveRunMapping=\(preserveConnectionRunIDMapping)")
    }

    nonisolated static func runMappingsAfterBindingRelease(
        contextRunID: UUID?,
        connectionID: UUID,
        connectionIDByRunID: [UUID: UUID],
        connectionIDToRunID: [UUID: UUID],
        preserveConnectionRunIDMapping: Bool
    ) -> (connectionIDByRunID: [UUID: UUID], connectionIDToRunID: [UUID: UUID]) {
        var byRun = connectionIDByRunID
        var toRun = connectionIDToRunID
        if let contextRunID {
            if byRun[contextRunID] == connectionID {
                byRun.removeValue(forKey: contextRunID)
            }
            if !preserveConnectionRunIDMapping, toRun[connectionID] == contextRunID {
                toRun.removeValue(forKey: connectionID)
            }
        } else if !preserveConnectionRunIDMapping {
            toRun.removeValue(forKey: connectionID)
        }
        return (byRun, toRun)
    }

    @MainActor
    func beginMirroringForConnection(route routeResources: MCPHostRouteResources, _ connectionID: UUID, context: MCPTabContextSnapshot) {
        if tabContextCancellablesByConnectionID[routeResources.connectionKey(connectionID)] != nil { return }

        guard let manager = workspaceManager else {
            tabContextLog("beginMirroring skipped - no workspace manager connectionID=\(connectionID)")
            return
        }
        tabContextLog("beginMirroring connectionID=\(connectionID) tab=\(context.tabID) runID=\(context.runID?.uuidString ?? "nil")")

        var bag = Set<AnyCancellable>()

        manager.composeTabSnapshotPublisher(for: context.tabID)
            .receive(on: RunLoop.main)
            .sink { [weak self] snapshot in
                Task { @MainActor in
                    guard let self else { return }

                    // 1) Skip stale snapshots by lastModified
                    if let live = manager.composeTab(with: context.tabID),
                       snapshot.lastModified < live.lastModified
                    {
                        tabContextLog("skip stale snapshot connectionID=\(connectionID) tab=\(context.tabID) snapshot.ts=\(snapshot.lastModified) live.ts=\(live.lastModified)")
                        return
                    }

                    // 2) Keep the existing transient-snapshot guard
                    if let storedSelection = manager.composeTab(with: context.tabID)?.selection,
                       snapshot.selection != storedSelection
                    {
                        let incomingCount = snapshot.selection.selectedPaths.count
                        let storedCount = storedSelection.selectedPaths.count
                        tabContextLog("skip transient snapshot connectionID=\(connectionID) tab=\(context.tabID) incomingSelCount=\(incomingCount) storedSelCount=\(storedCount)")
                        return
                    }

                    // 3) Merge snapshot into bound context, but preserve frozen run-scoped
                    // worktree selection. The visible compose-tab snapshot can lag or be
                    // intentionally empty for hidden worktree runs; importing it would erase
                    // the source selection used by run-scoped tools.
                    guard var bound = routeResources.runRouteBindings.tabContextByConnectionID[connectionID] else { return }
                    let mirrorResult = MCPTabContextSelectionMirrorPolicy.reconcileIncomingSnapshotSelection(
                        boundSelection: bound.selection,
                        incomingSnapshotSelection: snapshot.selection,
                        isRunScopedWorktreeContext: bound.runID != nil && !bound.worktreeBindings.isEmpty
                    )
                    let incomingSelection = mirrorResult.selection
                    if mirrorResult.preservedManualMode {
                        // DON'T call commitTabContext here - it creates an infinite loop!
                        // The bound context correction is enough; next operation will sync to UI.
                        tabContextLog("preserved manual mode on snapshot connectionID=\(connectionID) tab=\(context.tabID)")
                    }

                    // 4) Apply if changed
                    let selectionChanged = bound.selection != incomingSelection
                    let promptChanged = bound.promptText != snapshot.promptText
                    let metaChanged = bound.selectedMetaPromptIDs != snapshot.selectedMetaPromptIDs
                    let nameChanged = bound.tabName != snapshot.name
                    let incomingBindingState = snapshot.activeAgentSessionID.map {
                        self.agentWorktreeBindingStateProvider?($0, snapshot.id) ?? .unhydrated
                    } ?? .notApplicable
                    let sourceChanged = bound.runID == nil
                        && AgentWorkspaceLookupContextSource(
                            activeAgentSessionID: bound.activeAgentSessionID,
                            worktreeBindingState: bound.worktreeBindingState
                        ).identity != AgentWorkspaceLookupContextSource(
                            activeAgentSessionID: snapshot.activeAgentSessionID,
                            worktreeBindingState: incomingBindingState
                        ).identity
                    if selectionChanged || promptChanged || metaChanged || nameChanged || sourceChanged {
                        bound.selection = incomingSelection
                        if let workspaceID = bound.workspaceID {
                            bound.selectionRevision = manager.selectionRevisionForMCP(
                                workspaceID: workspaceID,
                                tabID: bound.tabID
                            )
                        }
                        bound.promptText = snapshot.promptText
                        bound.selectedMetaPromptIDs = snapshot.selectedMetaPromptIDs
                        bound.tabName = snapshot.name
                        if sourceChanged {
                            self.replaceFileToolBindingSource(
                                route: routeResources,
                                connectionID: connectionID,
                                context: &bound,
                                activeAgentSessionID: snapshot.activeAgentSessionID,
                                worktreeBindingState: incomingBindingState
                            )
                        }
                        routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = bound
                        tabContextLog("applied snapshot connectionID=\(connectionID) tab=\(context.tabID) selCount=\(incomingSelection.selectedPaths.count) promptChars=\(snapshot.promptText.count)")
                    }
                }
            }
            .store(in: &bag)

        tabContextCancellablesByConnectionID[routeResources.connectionKey(connectionID)] = bag
    }

    @MainActor
    func endMirroringForConnection(route routeResources: MCPHostRouteResources, _ connectionID: UUID) {
        tabContextLog("endMirroring connectionID=\(connectionID)")
        tabContextCancellablesByConnectionID[routeResources.connectionKey(connectionID)]?.forEach { $0.cancel() }
        tabContextCancellablesByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
    }

    @MainActor
    func pushVirtualContextToUI(_ context: MCPTabContextSnapshot) async {
        // `commitTabContext` already recounts when it applies the active tab. Avoid a
        // duplicate immediate recount after the heavy file-selector projection.
        await commitTabContext(context)
    }

    @MainActor
    func pendingContextQueueLength(route routeResources: MCPHostRouteResources, clientName: String, windowID: Int) -> Int {
        routeResources.runRouteBindings.pendingRunScopedTabContexts.queueLength(clientName: clientName, windowID: windowID)
    }

    // MARK: - Tab Binding APIs for MCP Routing

    /// Returns the currently bound tab ID for a connection, if any.
    /// Only returns a tab ID if the binding is for this window.
    @MainActor
    func boundTabID(route routeResources: MCPHostRouteResources, forConnection connectionID: UUID?) -> UUID? {
        guard let connectionID,
              let ctx = routeResources.runRouteBindings.tabContextByConnectionID[connectionID]
        else { return nil }

        // Only treat it as "bound here" if this MCPServerViewModel owns that window
        guard ctx.windowID == routeResources.identity.routeID else { return nil }
        return ctx.tabID
    }

    #if DEBUG
        @MainActor
        func debugSelectionRevisionForBoundConnection(_ connectionID: UUID) -> UInt64? {
            routeResources.runRouteBindings.tabContextByConnectionID[connectionID]?.selectionRevision
        }
    #endif

    @MainActor
    func connectionBindingSnapshot(route routeResources: MCPHostRouteResources, forConnection connectionID: UUID) -> MCPConnectionBindingSnapshot {
        if let context = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
           context.windowID == routeResources.identity.routeID
        {
            let workspace = context.workspaceID.flatMap { workspaceID in
                workspaceManager?.workspaces.first(where: { $0.id == workspaceID })
            }
            let resolvedTabName =
                workspaceManager?.composeTabName(with: context.tabID)
                    ?? promptVM.currentComposeTabs.first(where: { $0.id == context.tabID })?.name
                    ?? context.tabName
            return MCPConnectionBindingSnapshot(
                windowID: context.windowID,
                tabID: context.tabID,
                workspaceID: context.workspaceID,
                workspaceName: workspace?.name,
                tabName: resolvedTabName,
                repoPaths: workspace?.repoPaths ?? [],
                explicitlyBound: context.explicitlyBound,
                runID: context.runID
            )
        }

        if let mappedWindowID = routeResources.runRouteBindings.presentationWindowByConnection[connectionID],
           mappedWindowID == routeResources.identity.routeID
        {
            let workspace = workspaceManager?.activeWorkspace
            return MCPConnectionBindingSnapshot(
                windowID: mappedWindowID,
                tabID: nil,
                workspaceID: workspace?.id,
                workspaceName: workspace?.name,
                tabName: nil,
                repoPaths: workspace?.repoPaths ?? [],
                explicitlyBound: false,
                runID: nil
            )
        }

        return MCPConnectionBindingSnapshot(
            windowID: nil,
            tabID: nil,
            workspaceID: nil,
            workspaceName: nil,
            tabName: nil,
            repoPaths: [],
            explicitlyBound: false,
            runID: nil
        )
    }

    @MainActor
    func clearExplicitBinding(route routeResources: MCPHostRouteResources, forConnection connectionID: UUID) -> MCPConnectionBindingSnapshot? {
        guard let context = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
              context.windowID == routeResources.identity.routeID,
              context.runID == nil,
              context.explicitlyBound
        else {
            return nil
        }

        let snapshot = connectionBindingSnapshot(route: routeResources, forConnection: connectionID)
        releaseBinding(route: routeResources, connectionID: connectionID)
        return snapshot
    }

    @MainActor
    func clearNonRunScopedBinding(route routeResources: MCPHostRouteResources, forConnection connectionID: UUID) -> MCPConnectionBindingSnapshot? {
        guard let context = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
              context.windowID == routeResources.identity.routeID,
              context.runID == nil
        else {
            return nil
        }

        let snapshot = connectionBindingSnapshot(route: routeResources, forConnection: connectionID)
        releaseBinding(route: routeResources, connectionID: connectionID)
        return snapshot
    }

    /// Proactively removes all cached tab-context state for a closing tab while preserving window affinity.
    @MainActor
    func purgeClosedTabContext(route routeResources: MCPHostRouteResources, tabID: UUID) {
        gitArtifactAdvertisementRegistry.removeTab(tabID: tabID)
        let boundConnections = routeResources.runRouteBindings.tabContextByConnectionID.compactMap { connectionID, context in
            context.tabID == tabID ? connectionID : nil
        }

        for connectionID in boundConnections {
            routeResources.runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID.removeValue(forKey: connectionID)
            fileToolLookupContextCacheByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
            pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))?.task.cancel()
            guard let context = routeResources.runRouteBindings.tabContextByConnectionID.removeValue(forKey: connectionID) else { continue }
            invalidateReadFileAutoSelection(route: routeResources, connectionID: connectionID, context: context)
            endMirroringForConnection(route: routeResources, connectionID)
            if let runID = context.runID {
                cleanupRunIDMapping(route: routeResources, runID: runID, connectionID: connectionID)
            } else {
                routeResources.runRouteBindings.connectionIDToRunID.removeValue(forKey: connectionID)
            }
            tabContextLog("purgeClosedTabContext removed bound context connectionID=\(connectionID) tab=\(tabID)")
        }

        let removedPending = routeResources.runRouteBindings.pendingRunScopedTabContexts.purge(tabID: tabID)
        if !removedPending.isEmpty {
            tabContextLog("purgeClosedTabContext removed \(removedPending.count) pending contexts for tab=\(tabID)")
        }

        for (clientName, perWindow) in routeResources.runRouteBindings.lastContextByClientAndWindow {
            let filtered = perWindow.filter { $0.value.tabID != tabID }
            if filtered.isEmpty {
                routeResources.runRouteBindings.lastContextByClientAndWindow.removeValue(forKey: clientName)
            } else if filtered.count != perWindow.count {
                routeResources.runRouteBindings.lastContextByClientAndWindow[clientName] = filtered
            }
        }
    }

    enum TabBindError: Swift.Error {
        case missingWorkspace
        case workspaceNotLoaded(UUID)
        case tabNotFound(UUID)
        case runMappingRejected(UUID)
    }

    @MainActor
    func makeTabContextSnapshot(
        tabID: UUID,
        workspaceID requestedWorkspaceID: UUID?,
        windowID: Int,
        runID: UUID?,
        explicitlyBound: Bool,
        captureActiveUIState: Bool,
        flushActiveSelection: Bool
    ) throws -> MCPTabContextSnapshot {
        guard let manager = workspaceManager else {
            throw TabBindError.missingWorkspace
        }
        guard let stored = manager.collectMCPTabContextComposeSnapshot(
            tabID: tabID,
            workspaceID: requestedWorkspaceID,
            captureActiveUIState: false,
            flushPendingUISelection: false
        ) else {
            if let requestedWorkspaceID,
               !manager.workspaces.contains(where: { $0.id == requestedWorkspaceID })
            {
                throw TabBindError.workspaceNotLoaded(requestedWorkspaceID)
            }
            throw TabBindError.tabNotFound(tabID)
        }

        let storedSnapshot = stored.snapshot
        let storedWorktreeBindingState = storedSnapshot.activeAgentSessionID.map {
            agentWorktreeBindingStateProvider?($0, storedSnapshot.id) ?? .unhydrated
        } ?? .notApplicable
        let preserveStoredSelection = storedWorktreeBindingState.bindings?.isEmpty == false
        let captured = manager.collectMCPTabContextComposeSnapshot(
            tabID: tabID,
            workspaceID: stored.workspaceID,
            captureActiveUIState: captureActiveUIState,
            // Worktree-only paths intentionally are not mirrored into the logical base UI.
            // Flushing that UI would erase the canonical tab selection on the next request.
            flushPendingUISelection: flushActiveSelection && !preserveStoredSelection
        ) ?? stored
        var snapshot = captured.snapshot
        if preserveStoredSelection {
            snapshot.selection = storedSnapshot.selection
        }
        return MCPTabContextSnapshot(
            tabID: snapshot.id,
            windowID: windowID,
            workspaceID: captured.workspaceID,
            promptText: snapshot.promptText,
            selection: snapshot.selection,
            selectionRevision: manager.selectionRevisionForMCP(
                workspaceID: captured.workspaceID,
                tabID: snapshot.id
            ),
            selectedMetaPromptIDs: snapshot.selectedMetaPromptIDs,
            selectedContextBuilderPromptIDs: snapshot.contextBuilder.selectedContextBuilderPromptIDs,
            tabName: snapshot.name,
            runID: runID,
            activeAgentSessionID: snapshot.activeAgentSessionID,
            worktreeBindingState: snapshot.activeAgentSessionID.map {
                agentWorktreeBindingStateProvider?($0, snapshot.id) ?? .unhydrated
            } ?? .notApplicable,
            explicitlyBound: explicitlyBound
        )
    }

    @MainActor
    func makeTabContextSnapshot(
        from composeSnapshot: ComposeTabState,
        workspaceID requestedWorkspaceID: UUID?,
        windowID: Int,
        runID: UUID?,
        explicitlyBound: Bool,
        captureActiveUIState: Bool,
        flushActiveSelection: Bool
    ) -> MCPTabContextSnapshot {
        let resolvedWorkspaceID: UUID? = {
            if let requestedWorkspaceID { return requestedWorkspaceID }
            return workspaceManager?.workspaces.first(where: { workspace in
                workspace.composeTabs.contains(where: { $0.id == composeSnapshot.id })
            })?.id ?? workspaceManager?.activeWorkspace?.id
        }()

        if captureActiveUIState,
           let resolvedWorkspaceID,
           let captured = workspaceManager?.collectMCPTabContextComposeSnapshot(
               tabID: composeSnapshot.id,
               workspaceID: resolvedWorkspaceID,
               captureActiveUIState: true,
               flushPendingUISelection: flushActiveSelection
           )
        {
            let snapshot = captured.snapshot
            return MCPTabContextSnapshot(
                tabID: snapshot.id,
                windowID: windowID,
                workspaceID: captured.workspaceID,
                promptText: snapshot.promptText,
                selection: snapshot.selection,
                selectionRevision: workspaceManager?.selectionRevisionForMCP(
                    workspaceID: captured.workspaceID,
                    tabID: snapshot.id
                ) ?? 0,
                selectedMetaPromptIDs: snapshot.selectedMetaPromptIDs,
                selectedContextBuilderPromptIDs: snapshot.contextBuilder.selectedContextBuilderPromptIDs,
                tabName: snapshot.name,
                runID: runID,
                activeAgentSessionID: snapshot.activeAgentSessionID,
                worktreeBindingState: snapshot.activeAgentSessionID.map {
                    agentWorktreeBindingStateProvider?($0, snapshot.id) ?? .unhydrated
                } ?? .notApplicable,
                explicitlyBound: explicitlyBound
            )
        }

        return MCPTabContextSnapshot(
            tabID: composeSnapshot.id,
            windowID: windowID,
            workspaceID: resolvedWorkspaceID,
            promptText: composeSnapshot.promptText,
            selection: composeSnapshot.selection,
            selectionRevision: resolvedWorkspaceID.map {
                workspaceManager?.selectionRevisionForMCP(
                    workspaceID: $0,
                    tabID: composeSnapshot.id
                ) ?? 0
            } ?? 0,
            selectedMetaPromptIDs: composeSnapshot.selectedMetaPromptIDs,
            selectedContextBuilderPromptIDs: composeSnapshot.contextBuilder.selectedContextBuilderPromptIDs,
            tabName: composeSnapshot.name,
            runID: runID,
            activeAgentSessionID: composeSnapshot.activeAgentSessionID,
            worktreeBindingState: composeSnapshot.activeAgentSessionID.map {
                agentWorktreeBindingStateProvider?($0, composeSnapshot.id) ?? .unhydrated
            } ?? .notApplicable,
            explicitlyBound: explicitlyBound
        )
    }

    /// Binds a connection to a specific compose tab context snapshot.
    /// Used by the primary bind_context/context_id flow and the legacy hidden _tabID alias.
    @MainActor
    func bindTabForConnection(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        clientName: String?,
        tabID: UUID,
        workspaceID: UUID,
        windowID: Int,
        runID: UUID? = nil,
        frozenFileToolAuthority: MCPFrozenFileToolAuthority? = nil,
        explicitlyBound: Bool = true
    ) throws {
        guard let manager = workspaceManager else {
            throw TabBindError.missingWorkspace
        }

        guard let wsIndex = manager.workspaces.firstIndex(where: { $0.id == workspaceID }) else {
            throw TabBindError.workspaceNotLoaded(workspaceID)
        }

        let ws = manager.workspaces[wsIndex]
        guard let tab = ws.composeTabs.first(where: { $0.id == tabID }) else {
            throw TabBindError.tabNotFound(tabID)
        }

        // Build the replacement before releasing a usable binding. A stale or otherwise invalid
        // target must not turn a failed rebind into an unbound connection.
        var context = try makeTabContextSnapshot(
            tabID: tab.id,
            workspaceID: ws.id,
            windowID: windowID,
            runID: runID,
            explicitlyBound: explicitlyBound,
            captureActiveUIState: false,
            flushActiveSelection: false
        )
        context.frozenFileToolAuthority = frozenFileToolAuthority

        if routeResources.runRouteBindings.tabContextByConnectionID[connectionID] != nil {
            releaseBinding(route: routeResources, connectionID: connectionID)
        }

        activateReadFileAutoSelection(route: routeResources, &context)
        routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = context
        routeResources.publishBinding(connectionID: connectionID, context: context)
        routeResources.runRouteBindings.presentationWindowByConnection[connectionID] = windowID
        if let runID {
            let mappingSucceeded = registerRunIDMapping(route: routeResources, connectionID: connectionID, runID: runID, windowID: windowID)
            guard mappingSucceeded else {
                fileToolLookupContextCacheByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
                pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))?.task.cancel()
                routeResources.runRouteBindings.tabContextByConnectionID.removeValue(forKey: connectionID)
                routeResources.runRouteBindings.presentationWindowByConnection.removeValue(forKey: connectionID)
                throw TabBindError.runMappingRejected(runID)
            }
        }
        if let clientName {
            recordLastContext(route: routeResources, clientName: clientName, context: context)
        }
        beginMirroringForConnection(route: routeResources, connectionID, context: context)
        tabContextLog("bindTabForConnection connectionID=\(connectionID) tab=\(tabID) window=\(windowID) workspace=\(workspaceID) runID=\(runID?.uuidString ?? "nil")")
    }

    /// Rebinds connection to target tab if currently bound to a different tab.
    /// Used by oracle_send when continuing a chat that lives on a different tab.
    /// - Returns: true if rebinding occurred, false if already on correct tab or target invalid
    @MainActor
    @discardableResult
    func rebindToTabIfNeeded(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        clientName: String?,
        windowID: Int,
        targetTabID: UUID,
        targetWorkspaceID: UUID
    ) throws -> Bool {
        let currentBoundTabID = routeResources.runRouteBindings.tabContextByConnectionID[connectionID]?.tabID

        // Already bound to the target tab
        if currentBoundTabID == targetTabID {
            return false
        }

        // Verify target tab exists before rebinding
        guard workspaceManager?.composeTab(with: targetTabID) != nil else {
            tabContextLog("rebindToTabIfNeeded skipped - target tab \(targetTabID) not found")
            return false
        }

        try bindTabForConnection(
            route: routeResources,
            connectionID: connectionID,
            clientName: clientName,
            tabID: targetTabID,
            workspaceID: targetWorkspaceID,
            windowID: windowID
        )
        tabContextLog("rebindToTabIfNeeded migrated connectionID=\(connectionID) to tab=\(targetTabID)")
        return true
    }

    @MainActor
    @discardableResult
    func installTabContext(
        route routeResources: MCPHostRouteResources,
        clientID: String?,
        clientName: String?,
        windowID: Int,
        workspaceID providedWorkspaceID: UUID? = nil,
        snapshot: ComposeTabState,
        runID: UUID? = nil,
        signalRouting: Bool = true,
        deferRunIDReplacementForPendingPolicy: Bool = false,
        cleanupReceipt: MCPRunRoutingCleanupReceipt? = nil
    ) -> PendingPolicyRunIDMappingToken? {
        tabContextLog("installTabContext tab=\(snapshot.id) window=\(windowID) clientID=\(clientID ?? "nil") clientName=\(clientName ?? "nil") runID=\(runID?.uuidString ?? "nil")")
        let resolvedWorkspaceID: UUID? = {
            if let providedWorkspaceID {
                return providedWorkspaceID
            }
            return workspaceManager?.activeWorkspace?.id
        }()

        let context = makeTabContextSnapshot(
            from: snapshot,
            workspaceID: resolvedWorkspaceID,
            windowID: windowID,
            runID: runID,
            explicitlyBound: false, // discovery run binding, not explicit bind_context
            captureActiveUIState: false,
            flushActiveSelection: false
        )
        return installTabContext(
            route: routeResources,
            clientID: clientID,
            clientName: clientName,
            windowID: windowID,
            context: context,
            signalRouting: signalRouting,
            deferRunIDReplacementForPendingPolicy: deferRunIDReplacementForPendingPolicy,
            cleanupReceipt: cleanupReceipt
        )
    }

    @MainActor
    @discardableResult
    func installFrozenTabContext(
        route routeResources: MCPHostRouteResources,
        clientID: String?,
        clientName: String?,
        context: MCPTabContextSnapshot,
        signalRouting: Bool = true,
        deferRunIDReplacementForPendingPolicy: Bool = false,
        cleanupReceipt: MCPRunRoutingCleanupReceipt? = nil
    ) -> PendingPolicyRunIDMappingToken? {
        tabContextLog("installFrozenTabContext tab=\(context.tabID) window=\(context.windowID) clientID=\(clientID ?? "nil") clientName=\(clientName ?? "nil") runID=\(context.runID?.uuidString ?? "nil")")
        return installTabContext(
            route: routeResources,
            clientID: clientID,
            clientName: clientName,
            windowID: context.windowID,
            context: context,
            signalRouting: signalRouting,
            deferRunIDReplacementForPendingPolicy: deferRunIDReplacementForPendingPolicy,
            cleanupReceipt: cleanupReceipt
        )
    }

    @MainActor
    func installTabContext(
        route routeResources: MCPHostRouteResources,
        clientID: String?,
        clientName: String?,
        windowID: Int,
        context initialContext: MCPTabContextSnapshot,
        signalRouting: Bool,
        deferRunIDReplacementForPendingPolicy: Bool,
        cleanupReceipt: MCPRunRoutingCleanupReceipt? = nil
    ) -> PendingPolicyRunIDMappingToken? {
        if let cleanupReceipt {
            guard deferRunIDReplacementForPendingPolicy, !cleanupReceipt.isConsumed,
                  cleanupReceipt.routeOwner === routeResources, cleanupReceipt.routeID == windowID,
                  cleanupReceipt.runID == initialContext.runID, clientID.flatMap(UUID.init(uuidString:)) != nil
            else { return nil }
        }
        var context = initialContext
        if let clientID,
           let uuid = UUID(uuidString: clientID)
        {
            // Conflict-safe immediate binding path
            if let existing = routeResources.runRouteBindings.tabContextByConnectionID[uuid],
               let existingRun = existing.runID,
               let newRun = context.runID,
               existingRun != newRun
            {
                // Do not overwrite another run's binding; queue instead (requires clientName)
                tabContextLog("installTabContext declined overwrite connectionID=\(uuid) existingRun=\(existingRun) newRun=\(newRun); queuing by clientName")
                if let clientName, cleanupReceipt == nil {
                    enqueuePendingContext(route: routeResources, context, clientName: clientName, windowID: windowID)
                } else {
                    tabContextLog("[warning] installTabContext conflict but no clientName provided; cannot queue")
                }
                return nil
            }
            if deferRunIDReplacementForPendingPolicy, routeResources.runRouteBindings.tabContextByConnectionID[uuid] != nil {
                tabContextLog("installTabContext declined pending-policy overwrite of existing context connectionID=\(uuid)")
                return nil
            }

            // Owned installation must obtain mapping authority before publishing any context.
            // All following effects are synchronous on this owner; a refused receipt cannot leave
            // an unqualified context behind or enqueue intent for a later registration.
            var pendingPolicyToken: PendingPolicyRunIDMappingToken?
            if let cleanupReceipt {
                guard let token = routeResources.runRouteBindings.beginPendingPolicy(
                    connectionID: uuid, runID: cleanupReceipt.runID, windowID: windowID, cleanupReceipt: cleanupReceipt
                ) else { return nil }
                pendingPolicyToken = token
            }
            tabContextLog("installTabContext immediate bind connectionID=\(uuid)")
            routeResources.runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID.removeValue(forKey: uuid)
            if let previous = routeResources.runRouteBindings.tabContextByConnectionID[uuid] {
                invalidateReadFileAutoSelection(route: routeResources, connectionID: uuid, context: previous)
                endMirroringForConnection(route: routeResources, uuid)
            }
            activateReadFileAutoSelection(route: routeResources, &context)
            routeResources.runRouteBindings.tabContextByConnectionID[uuid] = context
            routeResources.publishBinding(connectionID: uuid, context: context, cleanupReceipt: cleanupReceipt)
            routeResources.runRouteBindings.presentationWindowByConnection[uuid] = context.windowID
            if let runID = context.runID {
                if let pendingPolicyToken {
                    routeResources.runRouteBindings.installReadFileAutoSelectionHandoverLineage(for: pendingPolicyToken)
                } else if deferRunIDReplacementForPendingPolicy {
                    pendingPolicyToken = registerPendingPolicyRunIDMapping(
                        route: routeResources,
                        connectionID: uuid,
                        runID: runID,
                        windowID: context.windowID
                    )
                } else {
                    _ = registerRunIDMapping(
                        route: routeResources,
                        connectionID: uuid,
                        runID: runID,
                        windowID: context.windowID,
                        signalRouting: signalRouting
                    )
                }
                // Consume any queued intent for this exact run after direct installation.
                if let clientName {
                    let popped = routeResources.runRouteBindings.pendingRunScopedTabContexts.popByRunID(clientName: clientName, runID: runID)
                    if popped.context != nil {
                        tabContextLog("installTabContext consumed queued intent for client=\(clientName) runID=\(runID) window=\(windowID) remaining=\(popped.remaining)")
                    }
                }
            }
            if let clientName {
                recordLastContext(route: routeResources, clientName: clientName, context: context)
            }
            beginMirroringForConnection(route: routeResources, uuid, context: context)
            return pendingPolicyToken
        }

        guard let clientName else {
            tabContextLog("[warning] installTabContext missing client identifier; context cannot be queued.")
            return nil
        }

        enqueuePendingContext(route: routeResources, context, clientName: clientName, windowID: windowID)
        return nil
    }

    @MainActor
    private func enqueuePendingContext(route routeResources: MCPHostRouteResources, _ context: MCPTabContextSnapshot, clientName: String, windowID: Int) {
        guard let runID = context.runID else {
            tabContextLog("enqueuePendingContext skipped runless context clientName=\(clientName) window=\(windowID) tab=\(context.tabID)")
            return
        }
        let queueBefore = routeResources.runRouteBindings.pendingRunScopedTabContexts.queueLength(clientName: clientName, windowID: windowID)
        let queueSize = routeResources.runRouteBindings.pendingRunScopedTabContexts.enqueueReplacing(context, clientName: clientName, windowID: windowID)
        recordLastContext(route: routeResources, clientName: clientName, context: context)
        tabContextLog("enqueuePendingContext clientName=\(clientName) window=\(windowID) tab=\(context.tabID) queueBefore=\(queueBefore) queueAfter=\(queueSize) runID=\(runID.uuidString)")
    }

    @MainActor
    func bindPendingContextToConnection(
        route routeResources: MCPHostRouteResources,
        clientName: String,
        windowID: Int,
        connectionID: UUID,
        registerRunMapping: Bool = true
    ) -> MCPTabContextSnapshot? {
        let queueBefore = routeResources.runRouteBindings.pendingRunScopedTabContexts.queueLength(clientName: clientName, windowID: windowID)
        let runHint = routeResources.runRouteBindings.connectionIDToRunID[connectionID]

        // Only set a hint mapping if we don't already have one; do not override
        if routeResources.runRouteBindings.presentationWindowByConnection[connectionID] == nil {
            routeResources.runRouteBindings.presentationWindowByConnection[connectionID] = windowID
        }
        if let runID = runHint,
           let previousConnection = routeResources.runRouteBindings.connectionIDByRunID[runID],
           previousConnection != connectionID,
           let existing = routeResources.runRouteBindings.tabContextByConnectionID[previousConnection]
        {
            if existing.windowID == windowID {
                routeResources.runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID.removeValue(forKey: previousConnection)
                routeResources.runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID.removeValue(forKey: connectionID)
                fileToolLookupContextCacheByConnectionID.removeValue(forKey: routeResources.connectionKey(previousConnection))
                pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(previousConnection))?.task.cancel()
                routeResources.runRouteBindings.tabContextByConnectionID.removeValue(forKey: previousConnection)
                invalidateReadFileAutoSelection(route: routeResources, connectionID: previousConnection, context: existing)
                endMirroringForConnection(route: routeResources, previousConnection)
                routeResources.runRouteBindings.connectionIDToRunID.removeValue(forKey: previousConnection)
                routeResources.runRouteBindings.presentationWindowByConnection.removeValue(forKey: previousConnection)
                var rebound = existing
                activateReadFileAutoSelection(route: routeResources, &rebound)
                routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = rebound
                routeResources.runRouteBindings.presentationWindowByConnection[connectionID] = rebound.windowID
                if registerRunMapping {
                    _ = registerRunIDMapping(route: routeResources, connectionID: connectionID, runID: runID, windowID: rebound.windowID)
                }
                recordLastContext(route: routeResources, clientName: clientName, context: rebound)
                beginMirroringForConnection(route: routeResources, connectionID, context: rebound)
                tabContextLog("bindPendingContextToConnection handover: runID=\(runID) tab=\(rebound.tabID) \(previousConnection) -> \(connectionID) queueBefore=\(queueBefore)")
                return rebound
            } else {
                tabContextLog("bindPendingContextToConnection handover skipped window mismatch runID=\(runID) prevWindow=\(existing.windowID) currentWindow=\(windowID)")
            }
        }
        let result = Self.popPendingContextForBinding(
            from: &routeResources.runRouteBindings.pendingRunScopedTabContexts,
            clientName: clientName,
            windowID: windowID,
            runHint: runHint
        )
        var usedRunHint = result.usedRunHint

        if runHint != nil, result.context == nil {
            tabContextLog("bindPendingContextToConnection no exact match for runHint connectionID=\(connectionID) clientName=\(clientName) window=\(windowID) runHint=\(runHint!.uuidString) queueBefore=\(queueBefore) remaining=\(result.remaining)")
        }

        guard var context = result.context else {
            tabContextLog("bindPendingContextToConnection no pending context clientName=\(clientName) window=\(windowID) connectionID=\(connectionID) queueBefore=\(queueBefore) remaining=\(result.remaining) runHint=\(runHint?.uuidString ?? "nil")")
            return nil
        }

        routeResources.runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID.removeValue(forKey: connectionID)
        activateReadFileAutoSelection(route: routeResources, &context)
        routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = context
        routeResources.publishBinding(connectionID: connectionID, context: context)
        routeResources.runRouteBindings.presentationWindowByConnection[connectionID] = context.windowID
        if let runID = context.runID {
            if registerRunMapping {
                let mappingSucceeded = registerRunIDMapping(route: routeResources, connectionID: connectionID, runID: runID, windowID: context.windowID)
                // If we successfully registered the mapping, or if the initial runHint matched, count it as used
                usedRunHint = usedRunHint || (runHint == runID) || mappingSucceeded
            } else {
                usedRunHint = usedRunHint || runHint == runID
            }
        }
        recordLastContext(route: routeResources, clientName: clientName, context: context)
        beginMirroringForConnection(route: routeResources, connectionID, context: context)

        tabContextLog(
            "bindPendingContextToConnection clientName=\(clientName) window=\(windowID) connectionID=\(connectionID) runID=\(context.runID?.uuidString ?? "nil") tab=\(context.tabID) queueBefore=\(queueBefore) remaining=\(result.remaining) usedRunHint=\(usedRunHint) fallback=false"
        )
        return context
    }

    @MainActor
    @discardableResult
    func promotePendingContextForRunMapping(
        route routeResources: MCPHostRouteResources,
        clientName: String,
        windowID: Int,
        connectionID: UUID
    ) -> MCPTabContextSnapshot? {
        guard routeResources.runRouteBindings.connectionIDToRunID[connectionID] != nil,
              let runID = routeResources.runRouteBindings.connectionIDToRunID[connectionID],
              routeResources.runRouteBindings.pendingRunScopedTabContexts.contains(
                  clientName: clientName,
                  windowID: windowID,
                  runID: runID
              )
        else {
            return nil
        }
        return bindPendingContextToConnection(
            route: routeResources,
            clientName: clientName,
            windowID: windowID,
            connectionID: connectionID,
            registerRunMapping: false
        )
    }

    typealias RequestMetadata = MCPRequestMetadata

    @MainActor
    func updateBoundFileToolAuthority(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        tabID: UUID,
        workspaceID: UUID,
        authority: MCPFrozenFileToolAuthority
    ) {
        guard var context = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
              context.tabID == tabID,
              context.workspaceID == workspaceID
        else { return }
        context.frozenFileToolAuthority = authority
        routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = context
        routeResources.publishBinding(connectionID: connectionID, context: context)
    }

    @MainActor
    func captureRequestMetadata() async -> MCPRequestMetadata {
        #if DEBUG
            if let requestMetadataOverrideForTesting {
                return requestMetadataOverrideForTesting
            }
        #endif
        // Project the ingress packet before any suspension; its routing evidence is immutable.
        if let invocationContext = MCPInvocationContextBridge.current {
            return invocationContext.metadata
        }
        let connectionID = await service.currentRequestConnectionID()
        let runPurpose: MCPRunPurpose? = if let connectionID {
            await ServerNetworkManager.shared.runPurpose(for: connectionID)
        } else {
            nil
        }
        return await MCPRequestMetadata(
            connectionID: connectionID,
            clientName: service.currentRequestClientName(),
            windowID: service.currentRequestWindowID(),
            runPurpose: runPurpose,
            tabContextHint: ServerNetworkManager.currentTabContextHint,
            explicitWindowRoutingHint: service.currentRequestExplicitWindowRoutingHint()
        )
    }

    @MainActor
    func resolveTabContext(
        route routeResources: MCPHostRouteResources,
        from metadata: MCPRequestMetadata,
        explicitHint: MCPTabContextHint? = nil,
        toolName: String = "unknown",
        startMirroring: Bool = true
    ) throws -> MCPTabContextResolution {
        try resolveTabContext(
            route: routeResources,
            connectionID: metadata.connectionID,
            clientName: metadata.clientName,
            providedWindowID: metadata.windowID,
            explicitHint: explicitHint ?? metadata.tabContextHint,
            toolName: toolName,
            runPurpose: metadata.runPurpose,
            startMirroring: startMirroring
        )
    }

    typealias ResolvedTabContextSnapshot = MCPResolvedTabContextSnapshot

    @MainActor
    func resolveTabContextSnapshot(
        route routeResources: MCPHostRouteResources,
        from metadata: MCPRequestMetadata,
        explicitHint: MCPTabContextHint? = nil,
        toolName: String,
        startMirroring: Bool = true
    ) throws -> MCPResolvedTabContextSnapshot {
        switch try resolveTabContext(
            route: routeResources,
            from: metadata,
            explicitHint: explicitHint,
            toolName: toolName,
            startMirroring: startMirroring
        ) {
        case let .tabContextSnapshot(snapshot, source):
            MCPResolvedTabContextSnapshot(
                snapshot: snapshot,
                source: source
            )
        }
    }

    @MainActor
    private func selectionOnlyCommitContext(from context: MCPTabContextSnapshot) -> MCPTabContextSnapshot {
        guard let latest = try? makeTabContextSnapshot(
            tabID: context.tabID,
            workspaceID: context.workspaceID,
            windowID: context.windowID,
            runID: context.runID,
            explicitlyBound: context.explicitlyBound,
            captureActiveUIState: true,
            flushActiveSelection: false
        ) else {
            return context
        }
        var merged = latest
        merged.selection = context.selection
        merged.selectedContextBuilderPromptIDs = context.selectedContextBuilderPromptIDs
        merged.activeAgentSessionID = context.activeAgentSessionID
        merged.worktreeBindingState = context.worktreeBindingState
        merged.frozenFileToolAuthority = context.frozenFileToolAuthority
        merged.frozenLookupContext = context.frozenLookupContext
        merged.contextBuilderReviewTargetResolution = context.contextBuilderReviewTargetResolution
        merged.readFileAutoSelectionGeneration = context.readFileAutoSelectionGeneration
        return merged
    }

    enum MCPSelectionCoordinatorPersistenceResult: Equatable {
        case persisted
        case unchanged
        case unavailable
    }

    struct PrimaryGitArtifactCommitResult: Equatable {
        let selection: StoredSelection
        let selectionRevision: UInt64
        let newlyAddedArtifacts: [GitDiffPublishedArtifact]
        let autoSelectedAliases: [String]
    }

    func selectionForPrimaryGitArtifactCommit(
        latestSelection: StoredSelection,
        contextSelection: StoredSelection
    ) -> StoredSelection {
        func appendUnique(
            _ paths: [String],
            to output: inout [String],
            identities: inout Set<String>
        ) {
            for path in paths {
                let identity = StoredSelectionPathNormalization.standardizedPath(path) ?? path
                guard !identity.isEmpty, identities.insert(identity).inserted else { continue }
                output.append(path)
            }
        }

        var selectedPaths: [String] = []
        var selectedIdentities = Set<String>()
        appendUnique(contextSelection.selectedPaths, to: &selectedPaths, identities: &selectedIdentities)
        appendUnique(latestSelection.selectedPaths, to: &selectedPaths, identities: &selectedIdentities)

        var manualCodemapPaths: [String] = []
        var manualCodemapIdentities = Set<String>()
        appendUnique(
            contextSelection.manualCodemapPaths,
            to: &manualCodemapPaths,
            identities: &manualCodemapIdentities
        )
        appendUnique(
            latestSelection.manualCodemapPaths,
            to: &manualCodemapPaths,
            identities: &manualCodemapIdentities
        )

        var slices = contextSelection.slices
        var sliceIdentities = Set(contextSelection.slices.keys.map {
            StoredSelectionPathNormalization.standardizedPath($0) ?? $0
        })
        for (path, ranges) in latestSelection.slices {
            let identity = StoredSelectionPathNormalization.standardizedPath(path) ?? path
            guard !identity.isEmpty, sliceIdentities.insert(identity).inserted else { continue }
            slices[path] = ranges
        }

        return StoredSelection(
            selectedPaths: selectedPaths,
            manualCodemapPaths: manualCodemapPaths,
            slices: slices,
            codemapAutoEnabled: contextSelection.codemapAutoEnabled && latestSelection.codemapAutoEnabled
        )
    }

    enum MCPManageSelectionArtifactCommitResult: Equatable {
        case committed(selection: StoredSelection, selectionRevision: UInt64)
        case conflict(reason: String)
        case unavailable(reason: String)
    }

    struct MCPSelectionPersistenceVerification: Equatable {
        let outcome: MCPSelectionCoordinatorPersistenceResult
        let expectedSelection: StoredSelection
        let canonicalSelection: StoredSelection?

        var isVerified: Bool {
            canonicalSelection == expectedSelection
        }
    }

    static func logicalizeSelectionForPersistence(
        _ selection: StoredSelection,
        lookupContext: WorkspaceLookupContext
    ) -> StoredSelection {
        lookupContext.logicalizeSelection(selection)
    }

    @MainActor
    @discardableResult
    static func persistMCPSelectionThroughCoordinator(
        _ selection: StoredSelection,
        for tabID: UUID,
        workspaceID: UUID?,
        selectionCoordinator: WorkspaceSelectionCoordinator?,
        mirrorToUIIfActive: Bool = true,
        expectedCurrentSelection: StoredSelection? = nil,
        commitAuthorization: WorkspaceSelectionCoordinator.CommitAuthorization? = nil
    ) async -> MCPSelectionCoordinatorPersistenceResult {
        guard let workspaceID, let selectionCoordinator else { return .unavailable }
        let identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID)
        guard let current = selectionCoordinator.selectionSnapshot(
            for: identity,
            flushPendingUIIfActive: false
        ) else { return .unavailable }
        let outcome: MCPSelectionCoordinatorPersistenceResult = current.selection == selection ? .unchanged : .persisted
        _ = await selectionCoordinator.persistSelection(
            selection,
            for: identity,
            source: .mcpTabContext,
            mirrorToUIIfActive: mirrorToUIIfActive,
            expectedCurrentSelection: expectedCurrentSelection,
            commitAuthorization: commitAuthorization
        )
        return outcome
    }

    @MainActor
    static func persistMCPSelectionAndVerifyThroughCoordinator(
        _ selection: StoredSelection,
        for tabID: UUID,
        workspaceID: UUID?,
        selectionCoordinator: WorkspaceSelectionCoordinator?,
        mirrorToUIIfActive: Bool = true,
        expectedCurrentSelection: StoredSelection? = nil,
        commitAuthorization: WorkspaceSelectionCoordinator.CommitAuthorization? = nil
    ) async -> MCPSelectionPersistenceVerification {
        let outcome = await persistMCPSelectionThroughCoordinator(
            selection,
            for: tabID,
            workspaceID: workspaceID,
            selectionCoordinator: selectionCoordinator,
            mirrorToUIIfActive: mirrorToUIIfActive,
            expectedCurrentSelection: expectedCurrentSelection,
            commitAuthorization: commitAuthorization
        )
        let canonicalSelection = workspaceID.flatMap { workspaceID in
            selectionCoordinator?
                .selectionSnapshot(
                    for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID),
                    flushPendingUIIfActive: false
                )?
                .selection
        }
        return MCPSelectionPersistenceVerification(
            outcome: outcome,
            expectedSelection: selection,
            canonicalSelection: canonicalSelection
        )
    }

    @MainActor
    private func canonicalPersistedSelection(
        for tabID: UUID,
        workspaceID: UUID?
    ) -> StoredSelection? {
        guard let workspaceID else { return nil }
        let identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID)
        if let selection = selectionCoordinator?
            .selectionSnapshot(for: identity, flushPendingUIIfActive: false)?
            .selection
        {
            return selection
        }
        return workspaceManager?.composeTab(for: identity)?.selection
    }

    @MainActor
    private func persistenceSafeTabContext(_ context: MCPTabContextSnapshot) async -> MCPTabContextSnapshot {
        let lookupContext = await lookupContext(for: context)
        var persisted = context
        persisted.selection = Self.logicalizeSelectionForPersistence(context.selection, lookupContext: lookupContext)
        return persisted
    }

    @MainActor
    @discardableResult
    func persistResolvedTabContextSnapshot(
        route routeResources: MCPHostRouteResources,
        _ resolved: MCPResolvedTabContextSnapshot,
        metadata: MCPRequestMetadata,
        mutated: Bool
    ) async -> MCPSelectionPersistenceVerification? {
        guard mutated else { return nil }
        let context = await persistenceSafeTabContext(resolved.snapshot)
        // The visible file-tree UI is backed by logical workspace roots. Mirroring a
        // worktree-only selection through it would drop paths that exist only in the bound root.
        var verification = await Self.persistMCPSelectionAndVerifyThroughCoordinator(
            context.selection,
            for: context.tabID,
            workspaceID: context.workspaceID,
            selectionCoordinator: selectionCoordinator,
            mirrorToUIIfActive: context.worktreeBindings.isEmpty
        )
        if verification.outcome == .unavailable {
            await commitTabContext(selectionOnlyCommitContext(from: context))
            verification = MCPSelectionPersistenceVerification(
                outcome: .unavailable,
                expectedSelection: context.selection,
                canonicalSelection: canonicalPersistedSelection(
                    for: context.tabID,
                    workspaceID: context.workspaceID
                )
            )
        }

        if let canonicalSelection = verification.canonicalSelection,
           canonicalSelection == verification.expectedSelection,
           MCPTabContextSelectionMirrorPolicy.isExplicitAutoReset(canonicalSelection)
        {
            synchronizeBoundTabContextAfterVerifiedAutoReset(
                route: routeResources,
                resolvedContext: resolved,
                persistedContext: context,
                canonicalSelection: canonicalSelection,
                metadata: metadata
            )
        } else if let canonicalSelection = verification.canonicalSelection,
                  canonicalSelection == verification.expectedSelection,
                  let connectionID = metadata.connectionID,
                  let latest = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
                  latest.tabID == context.tabID,
                  latest.windowID == context.windowID,
                  latest.workspaceID == context.workspaceID,
                  latest.runID == context.runID,
                  latest.readFileAutoSelectionGeneration == context.readFileAutoSelectionGeneration
        {
            var refreshed = selectionOnlyCommitContext(from: context)
            refreshed.selection = canonicalSelection
            if let workspaceID = context.workspaceID {
                refreshed.selectionRevision = workspaceManager?.selectionRevisionForMCP(
                    workspaceID: workspaceID,
                    tabID: context.tabID
                ) ?? latest.selectionRevision
            }
            refreshed.readFileAutoSelectionGeneration = latest.readFileAutoSelectionGeneration
            // Preserve the live binding's proof even when the request predates writer capture.
            refreshed.routeOwnerIdentity = latest.routeOwnerIdentity
            refreshed.modelWriterAtBinding = latest.modelWriterAtBinding
            routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = refreshed
        }
        return verification
    }

    @MainActor
    private func synchronizeBoundTabContextAfterVerifiedAutoReset(
        route routeResources: MCPHostRouteResources,
        resolvedContext: MCPResolvedTabContextSnapshot,
        persistedContext: MCPTabContextSnapshot,
        canonicalSelection: StoredSelection,
        metadata: MCPRequestMetadata
    ) {
        guard MCPTabContextSelectionMirrorPolicy.isExplicitAutoReset(canonicalSelection),
              resolvedContext.source != nil,
              let connectionID = metadata.connectionID,
              var latest = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
              latest.tabID == persistedContext.tabID,
              latest.windowID == persistedContext.windowID,
              latest.runID == persistedContext.runID,
              latest.readFileAutoSelectionGeneration == persistedContext.readFileAutoSelectionGeneration
        else { return }
        if let latestWorkspaceID = latest.workspaceID,
           let persistedWorkspaceID = persistedContext.workspaceID,
           latestWorkspaceID != persistedWorkspaceID
        {
            return
        }

        latest.selection = canonicalSelection
        if let workspaceID = persistedContext.workspaceID {
            latest.selectionRevision = workspaceManager?.selectionRevisionForMCP(
                workspaceID: workspaceID,
                tabID: persistedContext.tabID
            ) ?? latest.selectionRevision
        }
        routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = latest
    }

    struct ReadFileAutoSelectionAuthoritativeResult: Equatable {
        let persistedSelection: StoredSelection
        let canonicalUnchanged: Bool
        let coordinatorVerified: Bool
        let selectionRevision: UInt64
    }

    @MainActor
    func currentReadFileAutoSelectionTab(
        route routeResources: MCPHostRouteResources,
        for contextKey: MCPReadFileAutoSelectionCoordinator.ContextKey
    ) -> (manager: WorkspaceManagerViewModel, identity: WorkspaceSelectionIdentity, tab: ComposeTabState)? {
        guard isReadFileAutoSelectionContextCurrent(route: routeResources, contextKey),
              let manager = workspaceManager,
              let workspaceID = contextKey.workspaceID,
              let workspace = manager.workspaces.first(where: { $0.id == workspaceID }),
              let tab = workspace.composeTabs.first(where: { $0.id == contextKey.tabID })
        else { return nil }
        return (
            manager,
            WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: contextKey.tabID),
            tab
        )
    }
}
