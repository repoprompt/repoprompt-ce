import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodeMapCore
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceContext
import SwiftUI

extension PromptViewModel {
    func attachWorkspaceManager(_ manager: WorkspaceManagerViewModel) {
        workspaceManager = manager
    }

    func attachSelectionCoordinator(_ coordinator: WorkspaceSelectionCoordinator) {
        selectionCoordinator = coordinator
    }

    // MARK: - Tab Close Listener Management

    /// Registers a listener to be called before compose tabs are closed.
    /// Use this to cancel running tasks (agent runs, chat streams, etc.) for the closing tabs.
    /// - Returns: A token UUID that can be used to remove the listener later.
    @MainActor
    func addComposeTabsWillCloseListener(_ listener: @escaping ComposeTabsWillCloseListener) -> UUID {
        let token = UUID()
        composeTabsWillCloseListeners[token] = listener
        return token
    }

    @MainActor
    func addComposeTabsWillCloseListener(
        _ listener: @escaping @Sendable (_ tabIDs: Set<UUID>) async -> Void
    ) -> UUID {
        addComposeTabsWillCloseListener { tabIDs, _ in
            await listener(tabIDs)
        }
    }

    /// Removes a previously registered tab-close listener.
    @MainActor
    func removeComposeTabsWillCloseListener(_ token: UUID) {
        composeTabsWillCloseListeners.removeValue(forKey: token)
    }

    @MainActor
    func setComposeTabsRemovalPreflight(
        prepareExactStash: PrepareExactStashCleanup? = nil, _ hook: @escaping ComposeTabsRemovalHook
    ) -> UUID {
        let token = UUID()
        composeTabsRemovalPreflight = (token, hook, prepareExactStash)
        return token
    }

    @MainActor
    func removeComposeTabsRemovalPreflight(_ token: UUID) {
        guard composeTabsRemovalPreflight?.token == token else { return }
        composeTabsRemovalPreflight = nil
    }

    @MainActor
    func addComposeTabsDidRemoveListener(_ listener: @escaping ComposeTabsDidRemoveListener) -> UUID {
        let token = UUID()
        composeTabsDidRemoveListeners[token] = listener
        return token
    }

    @MainActor
    func removeComposeTabsDidRemoveListener(_ token: UUID) {
        composeTabsDidRemoveListeners.removeValue(forKey: token)
    }

    @MainActor
    func runComposeTabsRemovalPreflight(
        _ tabIDs: Set<UUID>,
        reason: ComposeTabRemovalReason,
        workspaceID: UUID
    ) async -> ComposeTabRemovalDecision {
        guard let hook = composeTabsRemovalPreflight?.hook else { return .proceed }
        return await hook(tabIDs, reason, workspaceID)
    }

    @MainActor
    func notifyComposeTabsDidRemove(
        _ tabIDs: Set<UUID>,
        reason: ComposeTabRemovalReason,
        workspaceID: UUID
    ) async -> [ComposeTabPostRemovalIssue] {
        var issues: [ComposeTabPostRemovalIssue] = []
        for listener in Array(composeTabsDidRemoveListeners.values) {
            await issues.append(contentsOf: listener(tabIDs, reason, workspaceID))
        }
        return issues.sorted { $0.tabID.uuidString < $1.tabID.uuidString }
    }

    @MainActor
    func logComposeTabRemovalAbort(_ failure: ComposeTabRemovalFailure) {
        print(
            "[PromptViewModel] Compose tab removal aborted at \(failure.stage.rawValue)"
                + (failure.tabID.map { " tab=\($0.uuidString)" } ?? "")
                + ": \(failure.message)"
        )
    }

    /// Notifies non-vetoing cleanup listeners after required persistence and AgentMode preparation succeed.
    @MainActor
    func notifyComposeTabsWillClose(_ tabIDs: Set<UUID>, reason: ComposeTabRemovalReason) async {
        guard !tabIDs.isEmpty, !composeTabsWillCloseListeners.isEmpty else { return }
        let listeners = Array(composeTabsWillCloseListeners.values)
        await withTaskGroup(of: Void.self) { group in
            for listener in listeners {
                group.addTask {
                    await listener(tabIDs, reason)
                }
            }
        }
    }

    @MainActor
    static func permitsPostStashCleanup(tabID: UUID) -> Bool {
        stashedTabCleanupProof?(tabID) ?? true
    }

    static var hasExactPostStashCleanup: Bool {
        stashedTabCleanupProof != nil
    }

    @MainActor
    func runPostProjectionComposeTabCleanup(
        _ tabIDs: Set<UUID>,
        reason: ComposeTabRemovalReason,
        workspaceID: UUID,
        expectedStashIDs: [UUID: UUID]? = nil
    ) async -> [ComposeTabPostRemovalIssue] {
        if reason != .stash {
            deleteGitDataForClosingTabs(tabIDs: tabIDs)
        }
        let proof: (@MainActor @Sendable (UUID) -> Bool)? = expectedStashIDs.map { expectedStashIDs in
            { @MainActor @Sendable tabID in
                guard let stashID = expectedStashIDs[tabID],
                      let workspace = self.workspaceManager?.composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace
                else { return false }
                return !workspace.composeTabs.contains { $0.id == tabID }
                    && workspace.stashedTabs.contains { $0.id == stashID && $0.tab.id == tabID }
            }
        }
        let issues = await Self.$stashedTabCleanupProof.withValue(proof) {
            await notifyComposeTabsWillClose(tabIDs.filter { Self.permitsPostStashCleanup(tabID: $0) }, reason: reason)
            await cleanupMCPStateForClosingTabs(tabIDs, includeTabWideRunCleanup: proof == nil) {
                Self.permitsPostStashCleanup(tabID: $0)
            }
            return await notifyComposeTabsDidRemove(
                tabIDs.filter { Self.permitsPostStashCleanup(tabID: $0) }, reason: reason, workspaceID: workspaceID
            )
        }
        #if DEBUG
            for tabID in tabIDs {
                perfRecorder.markSidebarDeleteFullCleanupComplete(
                    tabID: tabID,
                    source: "PromptViewModel.runPostProjectionComposeTabCleanup",
                    fields: ["reason": String(describing: reason)]
                )
            }
        #endif
        return issues
    }

    @MainActor
    func updateComposeTabSelectionPresentation(_ selection: StoredSelection, forTabID tabID: UUID) {
        guard let index = currentComposeTabs.firstIndex(where: { $0.id == tabID }),
              currentComposeTabs[index].selection != selection
        else { return }
        var updatedTabs = currentComposeTabs
        updatedTabs[index].selection = selection
        setCurrentComposeTabs(updatedTabs)
    }

    @MainActor
    var presentedComposeTabSelection: WorkspaceComposeTabSelection? {
        guard let workspaceID = sidebarWorkspaceSnapshot?.workspaceID, let activeComposeTabID else { return nil }
        return WorkspaceComposeTabSelection(workspaceID: workspaceID, tabID: activeComposeTabID)
    }

    /// Install an explicit activation, including the saved selection when entering a workspace.
    @MainActor
    func loadComposeTabsFromWorkspace(_ workspace: WorkspaceModel, syncPromptText: Bool = false) {
        let tabID = if let workspaceManager {
            workspaceManager.resolvePresentableComposeTabSelection(in: workspace)
        } else {
            WorkspaceComposeTabSelection.resolve(in: workspace)
        }
        applyComposeTabPresentation(workspace, tabID: tabID, syncPromptTextFor: syncPromptText ? tabID : nil)
    }

    /// Reconcile a background change with the selection of the currently presented workspace.
    @MainActor
    func refreshComposeTabsFromWorkspace(_ workspace: WorkspaceModel, syncPromptTextFor tabID: UUID? = nil) {
        guard let workspaceManager, workspaceManager.activeWorkspaceID == workspace.id,
              sidebarWorkspaceSnapshot?.workspaceID == workspace.id
        else { return }
        let selected = workspaceManager.resolvePresentableComposeTabSelection(in: workspace, preserving: presentedComposeTabSelection)
        applyComposeTabPresentation(workspace, tabID: selected, syncPromptTextFor: tabID)
    }

    @MainActor
    func applyComposeTabPresentation(_ workspace: WorkspaceModel, tabID: UUID?, syncPromptTextFor: UUID?) {
        setCurrentComposeTabs(workspace.composeTabs)
        setCurrentStashedTabs(workspace.stashedTabs)
        setSidebarWorkspaceSnapshot(SidebarWorkspaceSnapshot(
            workspaceID: workspace.id,
            composeTabs: workspace.composeTabs,
            stashedTabs: workspace.stashedTabs
        ))
        setActiveComposeTabID(tabID)
        let validIDs = Set(workspace.composeTabs.map(\.id))
        setDirtyTabIDs(dirtyTabIDs.intersection(validIDs))
        updateActiveTabDirtyState()

        if let tabID, syncPromptTextFor == tabID,
           let activeTab = workspace.composeTabs.first(where: { $0.id == tabID })
        {
            promptText = activeTab.promptText
        }
    }

    @MainActor
    func clearComposeTabsForEmptyWorkspace() {
        activeTabApplyTask?.cancel()
        activeTabApplyTask = nil
        activeTabApplyTaskTabID = nil
        activeTabApplyTaskGeneration = nil
        setCurrentComposeTabs([])
        setCurrentStashedTabs([])
        setSidebarWorkspaceSnapshot(nil)
        setActiveComposeTabID(nil)
        setDirtyTabIDs([])
        updateActiveTabDirtyState()
        promptText = ""
    }

    @MainActor
    func prepareProvisionalAgentAdmissionProjectionRemoval(
        _ identity: AgentProvisionalAdmissionIdentity
    ) -> ProvisionalAgentAdmissionProjectionRemoval? {
        guard let current = Self.provisionalAgentAdmissionTabsRemoval(
            composeTabs: currentComposeTabs,
            stashedTabs: currentStashedTabs,
            activeComposeTabID: activeComposeTabID,
            identity: identity
        ) else { return nil }

        var recoveredSidebar = sidebarWorkspaceSnapshot
        if let snapshot = sidebarWorkspaceSnapshot,
           snapshot.workspaceID == identity.workspaceID
        {
            guard let sidebar = Self.provisionalAgentAdmissionTabsRemoval(
                composeTabs: snapshot.composeTabs,
                stashedTabs: snapshot.stashedTabs,
                activeComposeTabID: nil,
                identity: identity
            ) else { return nil }
            recoveredSidebar = SidebarWorkspaceSnapshot(
                workspaceID: snapshot.workspaceID,
                composeTabs: sidebar.composeTabs,
                stashedTabs: snapshot.stashedTabs
            )
        }

        return ProvisionalAgentAdmissionProjectionRemoval(
            composeTabs: current.composeTabs,
            activeComposeTabID: current.activeComposeTabID,
            dirtyTabIDs: dirtyTabIDs.subtracting([identity.tabID]),
            sidebarWorkspaceSnapshot: recoveredSidebar
        )
    }

    @MainActor
    func applyProvisionalAgentAdmissionProjectionRemoval(
        _ removal: ProvisionalAgentAdmissionProjectionRemoval
    ) {
        setCurrentComposeTabs(removal.composeTabs)
        if let workspaceManager,
           let workspaceID = removal.sidebarWorkspaceSnapshot?.workspaceID ?? workspaceManager.activeWorkspaceID,
           !workspaceManager.canPresentComposeTab(workspaceID: workspaceID, tabID: removal.activeComposeTabID)
        {
            setActiveComposeTabID(removal.composeTabs.first {
                workspaceManager.canPresentComposeTab(workspaceID: workspaceID, tabID: $0.id)
            }?.id)
        } else {
            setActiveComposeTabID(removal.activeComposeTabID)
        }
        setDirtyTabIDs(removal.dirtyTabIDs)
        setSidebarWorkspaceSnapshot(removal.sidebarWorkspaceSnapshot)
    }

    static func provisionalAgentAdmissionTabsRemoval(
        composeTabs: [ComposeTabState],
        stashedTabs: [StashedTab],
        activeComposeTabID: UUID?,
        identity: AgentProvisionalAdmissionIdentity
    ) -> ProvisionalAgentAdmissionTabsRemoval? {
        let matchingIndices = composeTabs.indices.filter {
            composeTabs[$0].id == identity.tabID
        }
        guard matchingIndices.count <= 1,
              !stashedTabs.contains(where: {
                  $0.tab.id == identity.tabID || $0.tab.activeAgentSessionID == identity.sessionID
              })
        else { return nil }

        guard let tabIndex = matchingIndices.first else {
            guard !composeTabs.contains(where: {
                $0.activeAgentSessionID == identity.sessionID
            }) else { return nil }
            return ProvisionalAgentAdmissionTabsRemoval(
                composeTabs: composeTabs,
                activeComposeTabID: activeComposeTabID
            )
        }
        guard composeTabs[tabIndex].activeAgentSessionID == identity.sessionID,
              !composeTabs.enumerated().contains(where: { index, tab in
                  index != tabIndex && tab.activeAgentSessionID == identity.sessionID
              })
        else { return nil }

        var recoveredTabs = composeTabs
        let removedWasActive = activeComposeTabID == identity.tabID
        recoveredTabs.remove(at: tabIndex)
        let insertedReplacement = recoveredTabs.isEmpty
        if insertedReplacement {
            recoveredTabs = [ComposeTabState(id: identity.replacementTabID)]
        }
        let recoveredActiveTabID = if removedWasActive || insertedReplacement {
            recoveredTabs[min(tabIndex, recoveredTabs.count - 1)].id
        } else {
            activeComposeTabID
        }
        return ProvisionalAgentAdmissionTabsRemoval(
            composeTabs: recoveredTabs,
            activeComposeTabID: recoveredActiveTabID
        )
    }

    #if DEBUG
        @MainActor
        func setCurrentComposeTabsForAgentAdmissionRecoveryTesting(
            _ composeTabs: [ComposeTabState],
            activeComposeTabID: UUID?
        ) {
            setCurrentComposeTabs(composeTabs)
            setActiveComposeTabID(activeComposeTabID)
            setCurrentStashedTabs([])
        }
    #endif

    @MainActor
    func snapshotActiveComposeTabIfNeeded(
        in manager: WorkspaceManagerViewModel,
        workspaceIndex index: Int
    ) {
        guard
            let activeID = manager.workspaces[index].activeComposeTabID,
            let activeIdx = manager.workspaces[index].composeTabs.firstIndex(where: { $0.id == activeID })
        else { return }

        let storedTab = manager.workspaces[index].composeTabs[activeIdx]
        let snapshot = manager.collectComposeTabSnapshot(
            name: storedTab.name,
            base: storedTab
        )
        // `collectComposeTabSnapshot` always stamps a fresh `lastModified`. Leaving a tab without
        // editing it is not a modification: a timestamp-only write re-dated the outgoing session's
        // sidebar row and forced a full sidebar row rebuild on every switch (#1373).
        var timestampNeutral = snapshot
        timestampNeutral.lastModified = storedTab.lastModified
        guard timestampNeutral != storedTab else { return }
        _ = manager.updateStoredComposeTabSnapshot(snapshot, workspaceID: manager.workspaces[index].id)
    }

    /// Flush pending editor state and snapshot the active tab before transitioning away.
    /// Call this before any operation that changes the active tab (create, switch, stash, unstash).
    @MainActor
    func flushAndSnapshotActiveTab(
        in manager: WorkspaceManagerViewModel,
        workspaceIndex index: Int
    ) {
        NotificationCenter.default.post(
            name: .willSwitchComposeTab,
            object: nil,
            userInfo: ["windowID": windowID]
        )
        snapshotActiveComposeTabIfNeeded(in: manager, workspaceIndex: index)
    }

    /// Preserve the active editor before a sidebar mutation republishes workspace carriers without
    /// selecting another tab. This is an in-memory boundary, independent of save eligibility.
    @MainActor
    func flushActiveComposeTabBeforeWorkspaceMutation(workspaceID: UUID) -> Bool {
        guard let manager = workspaceManager,
              manager.activeWorkspaceID == workspaceID,
              let index = manager.workspaces.firstIndex(where: { $0.id == workspaceID }),
              manager.workspaces[index].activeComposeTabID == activeComposeTabID
        else { return false }
        flushAndSnapshotActiveTab(in: manager, workspaceIndex: index)
        return manager.activeWorkspaceID == workspaceID
    }

    /// A visible editor's preparation boundary, not a callback installed into execution. Once
    /// this returns, the host independently captures canonical input for its original command.
    @MainActor
    func publishPendingComposeInput(workspaceID: UUID, tabID: UUID) async throws {
        try Task.checkCancellation()
        guard let manager = workspaceManager, activeComposeTabID == tabID,
              flushActiveComposeTabBeforeWorkspaceMutation(workspaceID: workspaceID)
        else { throw PromptError.composeInputContextChanged }
        _ = try await manager.publishCanonicalComposeInput(workspaceID: workspaceID, tabID: tabID)
        try Task.checkCancellation()
        guard workspaceManager === manager, manager.activeWorkspaceID == workspaceID,
              activeComposeTabID == tabID
        else { throw PromptError.composeInputContextChanged }
    }

    @MainActor
    func withComposeTabSwitching<T>(
        targetTabID: UUID? = nil,
        operation: () async throws -> T
    ) async rethrows -> T {
        setIsSwitchingComposeTab(true)
        defer {
            if let targetTabID {
                if activeComposeTabID == targetTabID {
                    setIsSwitchingComposeTab(false)
                }
            } else {
                setIsSwitchingComposeTab(false)
            }
        }
        return try await operation()
    }

    @MainActor
    func withComposeTabActivationSnapshotSuspended<T>(
        targetTabID: UUID,
        manager: WorkspaceManagerViewModel,
        operation: () async throws -> T
    ) async rethrows -> T {
        manager.beginApplyingTabContext(forTabID: targetTabID)
        defer { manager.endApplyingTabContext(forTabID: targetTabID) }
        return try await operation()
    }

    @discardableResult
    @MainActor
    func flushAndSnapshotSourceTabIfNeeded(
        for strategy: ComposeTabCreationStrategy,
        in manager: WorkspaceManagerViewModel,
        workspaceIndex index: Int
    ) -> Bool {
        switch strategy {
        case .duplicateCurrent:
            flushAndSnapshotActiveTab(in: manager, workspaceIndex: index)
            return true
        case let .forkDuplicate(sourceTabID):
            guard manager.workspaces[index].activeComposeTabID == sourceTabID else { return false }
            flushAndSnapshotActiveTab(in: manager, workspaceIndex: index)
            return true
        case .blank, .foregroundAgentDraft, .preset:
            return false
        }
    }

    @MainActor
    func createComposeTab(
        strategy: ComposeTabCreationStrategy = .duplicateCurrent,
        name: String? = nil,
        freshAgentSessionID: UUID? = nil,
        schedulesWorkspaceSave: Bool = true,
        onCreated: (@MainActor (ComposeTabState) -> Bool)? = nil
    ) async -> ForegroundComposeTabCreationResult {
        guard
            let manager = workspaceManager,
            let workspace = manager.activeWorkspace,
            let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
        else { return .failed }

        let didSnapshotSource = flushAndSnapshotSourceTabIfNeeded(for: strategy, in: manager, workspaceIndex: index)
        guard let newTab = makeComposeTab(
            for: strategy,
            explicitName: name,
            workspaceIndex: index,
            manager: manager,
            freshAgentSessionID: freshAgentSessionID
        ) else { return .failed }

        // Flush pending editor state and snapshot current tab before switching
        if !didSnapshotSource {
            flushAndSnapshotActiveTab(in: manager, workspaceIndex: index)
        }

        guard onCreated?(newTab) ?? true else { return .failed }
        manager.workspaces[index].composeTabs.append(newTab)
        if newTab.activeAgentSessionID == nil {
            manager.recordLocalUnpublishedComposeTab(newTab.id, workspaceID: workspace.id)
        }
        await withComposeTabActivationSnapshotSuspended(targetTabID: newTab.id, manager: manager) {
            manager.workspaces[index].activeComposeTabID = newTab.id
            setActiveComposeTabID(newTab.id)
            removeDirtyTabID(newTab.id)
            loadComposeTabsFromWorkspace(manager.workspaces[index])
            await withComposeTabSwitching(targetTabID: newTab.id) {
                await manager.applyComposeTabState(newTab)
            }
        }

        manager.markWorkspaceDirty()
        if schedulesWorkspaceSave { manager.pollAndSaveState() }
        guard manager.workspaces.indices.contains(index),
              manager.workspaces[index].id == workspace.id,
              manager.workspaces[index].composeTabs.contains(where: { $0.id == newTab.id })
        else { return .failed }
        return .created(newTab)
    }

    @discardableResult
    @MainActor
    func createDuplicateComposeTab(named name: String? = nil) async -> ForegroundComposeTabCreationResult {
        await createComposeTab(strategy: .duplicateCurrent, name: name)
    }

    @discardableResult
    @MainActor
    func createBlankComposeTab(
        createAgentSession: Bool = false,
        schedulesWorkspaceSave: Bool = true,
        onAgentDraftCreated: (@MainActor (ComposeTabState) -> Bool)? = nil,
        onAgentSessionCreated: (@MainActor (ComposeTabState, AgentSessionCreationClaim) -> Bool)? = nil
    ) async -> ForegroundComposeTabCreationResult {
        let creation: AgentSessionCreationClaim?
        if createAgentSession {
            guard let workspaceID = workspaceManager?.activeWorkspaceID else { return .failed }
            creation = AgentSessionCreationClaim(workspaceID: workspaceID)
        } else {
            creation = nil
        }
        return await createComposeTab(
            strategy: creation == nil && onAgentDraftCreated != nil ? .foregroundAgentDraft : .blank,
            freshAgentSessionID: creation?.sessionID, schedulesWorkspaceSave: schedulesWorkspaceSave
        ) { tab in
            if let creation { return onAgentSessionCreated?(tab, creation) ?? false }
            return onAgentDraftCreated?(tab) ?? true
        }
    }

    /// Create a fork-duplicate tab in the background (without switching to it).
    /// Copies all compose tab state (selection, prompt, expansions, overrides, etc.)
    /// but replaces agent and chat bindings so the forked tab gets fresh sessions.
    /// The fork stays unbound until its transcript writer acknowledges the first save.
    /// - Parameter sourceTabID: The specific tab to duplicate. Avoids racing with active-tab changes.
    @MainActor
    func createBackgroundForkComposeTab(
        sourceTabID: UUID, named name: String? = nil,
        schedulesWorkspaceSave: Bool = true,
        isMutationContextCurrent: (@MainActor () -> Bool)? = nil,
        onCreated: (@MainActor (ComposeTabState) -> Bool)? = nil
    ) async -> ComposeTabState? {
        await createBackgroundComposeTab(
            strategy: .forkDuplicate(sourceTabID: sourceTabID), name: name,
            schedulesWorkspaceSave: schedulesWorkspaceSave,
            isMutationContextCurrent: isMutationContextCurrent,
            onCreated: onCreated
        )
    }

    /// Ensure a tab is active; if the tab does not exist, create a new one with the provided strategy.
    /// Returns the activated tab state.
    /// - Parameters:
    ///   - id: Optional tab ID to switch to. If nil or not found, creates a new tab.
    ///   - creationStrategy: Strategy for creating new tabs.
    ///   - name: Optional name for new tabs.
    @MainActor
    func ensureActiveComposeTab(
        _ id: UUID?,
        creationStrategy: ComposeTabCreationStrategy = .blank,
        name: String? = nil
    ) async -> ComposeTabState? {
        guard let manager = workspaceManager else { return nil }

        // Switch to an existing tab if the ID is known.
        if let id, let existing = manager.composeTab(with: id) {
            await switchComposeTab(id, focusIntent: .preservesLiveText)
            return manager.composeTab(with: id)
        }

        // Create a new background tab, then foreground it.
        guard let newTab = await createBackgroundComposeTab(
            strategy: creationStrategy,
            name: name
        ) else { return nil }

        await switchComposeTab(newTab.id, focusIntent: .preservesLiveText)
        return manager.composeTab(with: newTab.id) ?? newTab
    }

    @discardableResult
    @MainActor
    func createComposeTab(from preset: WorkspacePreset) async -> ForegroundComposeTabCreationResult {
        await createComposeTab(strategy: .preset(preset), name: preset.name)
    }

    /// Create a new compose tab in the background without switching to it.
    /// Used by MCP flows to create a tab silently.
    /// Returns the new tab state if successful, nil otherwise.
    @MainActor
    func createBackgroundComposeTab(
        strategy: ComposeTabCreationStrategy = .duplicateCurrent,
        name: String? = nil,
        freshAgentSessionID: UUID? = nil,
        schedulesWorkspaceSave: Bool = true,
        isMutationContextCurrent: (@MainActor () -> Bool)? = nil,
        onCreated: (@MainActor (ComposeTabState) -> Bool)? = nil
    ) async -> ComposeTabState? {
        guard
            let manager = workspaceManager,
            let workspace = manager.activeWorkspace,
            let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
        else { return nil }

        flushAndSnapshotSourceTabIfNeeded(for: strategy, in: manager, workspaceIndex: index)
        guard let newTab = makeComposeTab(
            for: strategy, explicitName: name, workspaceIndex: index, manager: manager,
            freshAgentSessionID: freshAgentSessionID
        ) else { return nil }

        // Re-prove delegated authority inside the tab owner, after any preparation and directly
        // before the first visible mutation. Ordinary human creation has no additional predicate.
        guard isMutationContextCurrent?() ?? true else { return nil }
        // Append but do NOT change activeComposeTabID
        guard onCreated?(newTab) ?? true else { return nil }
        manager.workspaces[index].composeTabs.append(newTab)
        // Background creation has its own publication and rollback owner. Only
        // foreground additions participate in the unsaved-draft overlay.
        // Keep existing active tab; just sync lists
        refreshComposeTabsFromWorkspace(manager.workspaces[index])

        manager.markWorkspaceDirty()
        if schedulesWorkspaceSave { manager.pollAndSaveState() }
        return newTab
    }

    @MainActor
    func createDurableBackgroundAgentSessionTab(
        name: String?,
        sessionID: UUID,
        expectedWorkspaceID: UUID,
        lifecycleAuthority: AgentSessionLifecycleAuthority,
        onCreated: (@MainActor (ComposeTabState) -> Bool)? = nil
    ) async throws -> DurableBackgroundComposeTabCreationResult {
        guard let manager = workspaceManager else {
            return .rejected(
                AgentAdmissionPersistenceReceipt(
                    outcome: .rejected(reason: "workspace_unavailable"),
                    commitEvidence: .none
                ),
                .workspaceChanged
            )
        }

        let timing = manager.makeAgentAdmissionTiming()
        return try await manager.withAgentSessionAdmission(
            workspaceID: expectedWorkspaceID,
            admissionID: UUID(),
            refreshCanonicalState: true,
            kind: .freshTab,
            classifyOutcome: { (result: DurableBackgroundComposeTabCreationResult) in
                if case .created = result { return .committed }
                return .rejected
            },
            timing: timing
        ) {
            if let rejection = try await manager.prepareAgentAdmissionWriteBaseline(workspaceID: expectedWorkspaceID, timing: timing) {
                return .rejected(
                    AgentAdmissionPersistenceReceipt(outcome: rejection, commitEvidence: .none),
                    .workspacePersistenceRejected
                )
            }
            guard manager.activeWorkspaceID == expectedWorkspaceID,
                  let index = manager.workspaces.firstIndex(where: { $0.id == expectedWorkspaceID })
            else {
                return .rejected(
                    AgentAdmissionPersistenceReceipt(
                        outcome: .rejected(reason: "workspace_changed"),
                        commitEvidence: .none
                    ),
                    .workspaceChanged
                )
            }
            let preparation = WorkspaceAgentFreshAdmission.prepare(workspace: manager.workspaces[index], sessionID: sessionID) {
                makeComposeTab(
                    for: .blank, explicitName: name, workspaceIndex: index, manager: manager,
                    freshAgentSessionID: sessionID
                )
            }
            let newTab: ComposeTabState
            let recoveryClaim: AgentProvisionalAdmissionClaim
            switch preparation {
            case let .rejected(result): return result
            case let .ready(tab, claim):
                newTab = tab
                recoveryClaim = claim
            }
            let provisionalIdentity = recoveryClaim.identity

            let preAdmissionForegroundStoredTab = manager.workspaces[index].activeComposeTabID.flatMap { activeTabID in
                manager.workspaces[index].composeTabs.first(where: { $0.id == activeTabID })
            }
            let preAdmissionForegroundSnapshot = preAdmissionForegroundStoredTab.map { activeTab in
                manager.collectComposeTabSnapshot(name: activeTab.name, base: activeTab)
            }
            let rollbackCheckpoint = ProvisionalAgentSessionTabRollbackCheckpoint(
                identity: provisionalIdentity,
                preAdmissionForegroundStoredTab: preAdmissionForegroundStoredTab,
                preAdmissionForegroundLiveSnapshot: preAdmissionForegroundSnapshot
            )

            flushAndSnapshotSourceTabIfNeeded(
                for: .blank,
                in: manager,
                workspaceIndex: index
            )
            guard onCreated?(newTab) ?? true else {
                return .rejected(
                    .init(outcome: .rejected(reason: "creation_preparation_changed"), commitEvidence: .none),
                    .sessionIdentityChanged
                )
            }
            manager.workspaces[index].composeTabs.append(newTab)
            refreshComposeTabsFromWorkspace(manager.workspaces[index])
            manager.markWorkspaceDirty(workspaceID: expectedWorkspaceID)

            timing.begin(.save)
            let receipt = await manager.persistAgentAdmission(provisionalIdentity, timing: timing)
            timing.end()
            await notifyAgentAdmissionPersistenceReceiptForTesting(
                provisionalIdentity,
                receipt: receipt
            )
            let isCancelled = Task.isCancelled
            let bindingStillCurrent = manager.workspaces
                .first(where: { $0.id == expectedWorkspaceID })?
                .composeTabs.contains(where: {
                    $0.id == newTab.id && $0.activeAgentSessionID == sessionID
                }) == true
            return try await WorkspaceAgentFreshAdmission.settle(
                tab: newTab, claim: recoveryClaim, receipt: receipt,
                bindingStillCurrent: bindingStillCurrent, isCancelled: isCancelled, lifecycleAuthority: lifecycleAuthority,
                rollbackProjection: {
                    await self.rollbackProvisionalAgentSessionTab(checkpoint: rollbackCheckpoint, manager: manager)
                }, recover: {
                    await self.settleProvisionalAgentAdmissionRecovery(
                        provisionalIdentity, claim: recoveryClaim, rollbackCheckpoint: rollbackCheckpoint, manager: manager
                    )
                }, didRecover: {
                    await self.notifyAgentAdmissionRecoveryCompletedForTesting(provisionalIdentity, outcome: $0)
                }
            )
        }
    }

    @MainActor
    func notifyAgentAdmissionPersistenceReceiptForTesting(
        _ identity: AgentProvisionalAdmissionIdentity,
        receipt: AgentAdmissionPersistenceReceipt
    ) async {
        #if DEBUG
            await agentAdmissionPersistenceReceiptHandlerForTesting?(identity, receipt)
        #endif
    }

    @MainActor
    func notifyAgentAdmissionRecoveryCompletedForTesting(
        _ identity: AgentProvisionalAdmissionIdentity,
        outcome: AgentAdmissionRecoveryOutcome
    ) async {
        #if DEBUG
            await agentAdmissionRecoveryCompletedHandlerForTesting?(identity, outcome)
        #endif
    }

    @MainActor
    func settleProvisionalAgentAdmissionRecovery(
        _ identity: AgentProvisionalAdmissionIdentity,
        claim: AgentProvisionalAdmissionClaim,
        rollbackCheckpoint: ProvisionalAgentSessionTabRollbackCheckpoint,
        manager: WorkspaceManagerViewModel
    ) async -> AgentAdmissionRecoveryOutcome {
        await WorkspaceAgentAdmissionRecoveryRetention.settle(
            claim: claim,
            adapters: .init(
                attempt: { await manager.recoverProvisionalAgentAdmission(identity) },
                retryUnderLease: {
                    try await manager.withAgentSessionAdmission(
                        workspaceID: identity.workspaceID, admissionID: UUID(), kind: .recovery,
                        classifyOutcome: { result in
                            switch result {
                            case .recovered, .alreadyRecovered, .localOnly: .committed
                            default: .rejected
                            }
                        }
                    ) {
                        await manager.recoverProvisionalAgentAdmission(identity)
                    }
                },
                retain: { start, operation in
                    manager.retainProvisionalAgentAdmissionRecovery(
                        recoveryID: identity.recoveryID, workspaceID: identity.workspaceID, sessionID: identity.sessionID,
                        reservationOwnerID: identity.recoveryID, start: start, operation: operation
                    )
                },
                rollbackProjection: {
                    await self.rollbackProvisionalAgentSessionTab(checkpoint: rollbackCheckpoint, manager: manager)
                },
                recordBlocked: { manager.recordAgentAdmissionRecoveryBlocked(identity, category: $0, attempts: $1) },
                didRecover: { await self.notifyAgentAdmissionRecoveryCompletedForTesting(identity, outcome: $0) },
                waitBeforeRetry: { await self.waitForProvisionalAgentAdmissionRecoveryRetry(attempt: $0, outcome: $1) }
            )
        )
    }

    @MainActor
    func waitForProvisionalAgentAdmissionRecoveryRetry(
        attempt: Int,
        outcome: AgentAdmissionRecoveryOutcome
    ) async {
        #if DEBUG
            if let agentAdmissionRecoveryRetryHandlerForTesting {
                await agentAdmissionRecoveryRetryHandlerForTesting(attempt, outcome)
                return
            }
        #endif
        await WorkspaceAgentAdmissionRecoveryRetention.waitBeforeRetry(attempt: attempt)
    }

    @MainActor
    func rollbackProvisionalAgentSessionTab(
        checkpoint: ProvisionalAgentSessionTabRollbackCheckpoint,
        manager: WorkspaceManagerViewModel
    ) async {
        await cancelComposeTabActivationIfNeeded(
            tabID: checkpoint.identity.tabID,
            manager: manager
        )

        let rollbackApplicationTask = Task { @MainActor [weak self, weak manager] in
            guard let self, let manager,
                  let plan = makeProvisionalAgentSessionTabRollbackPlan(
                      checkpoint: checkpoint,
                      manager: manager
                  )
            else { return }

            let restorationTab = applyStoredProvisionalAgentSessionTabRollbackPlan(
                plan,
                manager: manager
            )
            await applyLiveProvisionalAgentSessionTabRollbackPlan(
                plan,
                restorationTab: restorationTab,
                manager: manager
            )
        }
        await rollbackApplicationTask.value
    }

    @MainActor
    func makeProvisionalAgentSessionTabRollbackPlan(
        checkpoint: ProvisionalAgentSessionTabRollbackCheckpoint,
        manager: WorkspaceManagerViewModel
    ) -> ProvisionalAgentSessionTabRollbackPlan? {
        guard let index = manager.workspaces.firstIndex(where: {
            $0.id == checkpoint.identity.workspaceID
        }) else { return nil }

        let workspace = manager.workspaces[index]
        let matchingTabIndices = workspace.composeTabs.indices.filter {
            workspace.composeTabs[$0].id == checkpoint.identity.tabID
        }
        guard matchingTabIndices.count == 1,
              let provisionalTabIndex = matchingTabIndices.first,
              workspace.composeTabs[provisionalTabIndex].activeAgentSessionID == checkpoint.identity.sessionID,
              !workspace.composeTabs.enumerated().contains(where: { index, tab in
                  index != provisionalTabIndex
                      && tab.activeAgentSessionID == checkpoint.identity.sessionID
              }),
              !workspace.stashedTabs.contains(where: {
                  $0.tab.id == checkpoint.identity.tabID
                      || $0.tab.activeAgentSessionID == checkpoint.identity.sessionID
              })
        else { return nil }

        let provisionalTabWasForeground = workspace.activeComposeTabID == checkpoint.identity.tabID
        let tabsBeforeRollback = workspace.composeTabs
        var remainingTabs = workspace.composeTabs.filter { $0.id != checkpoint.identity.tabID }
        let remainingStashedTabs = workspace.stashedTabs.filter {
            $0.tab.id != checkpoint.identity.tabID
        }

        guard provisionalTabWasForeground else {
            return ProvisionalAgentSessionTabRollbackPlan(
                workspaceID: checkpoint.identity.workspaceID,
                provisionalTabID: checkpoint.identity.tabID,
                replacementTabID: checkpoint.identity.replacementTabID,
                provisionalTabWasForeground: false,
                composeTabs: remainingTabs,
                stashedTabs: remainingStashedTabs,
                activeComposeTabID: workspace.activeComposeTabID,
                restorationAction: .preserveCurrentForeground
            )
        }

        if let storedBaseline = checkpoint.preAdmissionForegroundStoredTab,
           let priorForegroundIndex = remainingTabs.firstIndex(where: {
               $0.id == storedBaseline.id
           })
        {
            let currentStoredTab = remainingTabs[priorForegroundIndex]
            if currentStoredTab == storedBaseline,
               let liveFallback = checkpoint.preAdmissionForegroundLiveSnapshot,
               liveFallback.id == storedBaseline.id
            {
                remainingTabs[priorForegroundIndex] = liveFallback
            }
            return ProvisionalAgentSessionTabRollbackPlan(
                workspaceID: checkpoint.identity.workspaceID,
                provisionalTabID: checkpoint.identity.tabID,
                replacementTabID: checkpoint.identity.replacementTabID,
                provisionalTabWasForeground: true,
                composeTabs: remainingTabs,
                stashedTabs: remainingStashedTabs,
                activeComposeTabID: storedBaseline.id,
                restorationAction: .restoreOpenTab(tabID: storedBaseline.id)
            )
        }

        if !remainingTabs.isEmpty {
            let adjacentFallbackID = adjacentTabID(
                afterClosing: checkpoint.identity.tabID,
                tabs: tabsBeforeRollback,
                closingIDs: [checkpoint.identity.tabID]
            )
            let fallbackID = adjacentFallbackID.flatMap { candidate in
                remainingTabs.contains(where: { $0.id == candidate }) ? candidate : nil
            } ?? remainingTabs[0].id
            return ProvisionalAgentSessionTabRollbackPlan(
                workspaceID: checkpoint.identity.workspaceID,
                provisionalTabID: checkpoint.identity.tabID,
                replacementTabID: checkpoint.identity.replacementTabID,
                provisionalTabWasForeground: true,
                composeTabs: remainingTabs,
                stashedTabs: remainingStashedTabs,
                activeComposeTabID: fallbackID,
                restorationAction: .selectOpenFallback(tabID: fallbackID)
            )
        }

        return ProvisionalAgentSessionTabRollbackPlan(
            workspaceID: checkpoint.identity.workspaceID,
            provisionalTabID: checkpoint.identity.tabID,
            replacementTabID: checkpoint.identity.replacementTabID,
            provisionalTabWasForeground: true,
            composeTabs: [],
            stashedTabs: remainingStashedTabs,
            activeComposeTabID: nil,
            restorationAction: .createBlankReplacement
        )
    }

    @MainActor
    func applyStoredProvisionalAgentSessionTabRollbackPlan(
        _ plan: ProvisionalAgentSessionTabRollbackPlan,
        manager: WorkspaceManagerViewModel
    ) -> ComposeTabState? {
        guard let index = manager.workspaces.firstIndex(where: {
            $0.id == plan.workspaceID
        }) else { return nil }

        manager.workspaces[index].composeTabs = plan.composeTabs
        manager.workspaces[index].stashedTabs = plan.stashedTabs
        if manager.canPresentComposeTab(workspaceID: plan.workspaceID, tabID: plan.activeComposeTabID) {
            manager.workspaces[index].activeComposeTabID = plan.activeComposeTabID
        } else {
            manager.workspaces[index].activeComposeTabID = manager.resolvePresentableComposeTabSelection(in: manager.workspaces[index])
        }

        let restorationTab: ComposeTabState?
        switch plan.restorationAction {
        case .preserveCurrentForeground:
            restorationTab = nil
        case .restoreOpenTab, .selectOpenFallback:
            let selected = manager.workspaces[index].activeComposeTabID
            restorationTab = plan.composeTabs.first(where: { $0.id == selected })
        case .createBlankReplacement:
            let replacement = ComposeTabState(id: plan.replacementTabID)
            manager.workspaces[index].composeTabs = [replacement]
            manager.workspaces[index].activeComposeTabID = replacement.id
            restorationTab = replacement
        }

        removeDirtyTabID(plan.provisionalTabID)
        manager.markWorkspaceDirty(workspaceID: plan.workspaceID)
        return restorationTab
    }

    @MainActor
    func applyLiveProvisionalAgentSessionTabRollbackPlan(
        _ plan: ProvisionalAgentSessionTabRollbackPlan,
        restorationTab: ComposeTabState?,
        manager: WorkspaceManagerViewModel
    ) async {
        guard manager.activeWorkspaceID == plan.workspaceID,
              let index = manager.workspaces.firstIndex(where: {
                  $0.id == plan.workspaceID
              })
        else { return }

        loadComposeTabsFromWorkspace(manager.workspaces[index])
        switch plan.restorationAction {
        case .preserveCurrentForeground:
            return
        case .restoreOpenTab, .selectOpenFallback, .createBlankReplacement:
            guard let restorationTab,
                  manager.workspaces[index].activeComposeTabID == restorationTab.id
            else { return }
            await withComposeTabSwitching(targetTabID: restorationTab.id) {
                await withComposeTabActivationSnapshotSuspended(
                    targetTabID: restorationTab.id,
                    manager: manager
                ) {
                    await manager.applyComposeTabState(restorationTab)
                }
            }
        }
    }

    @MainActor
    func cancelComposeTabActivationIfNeeded(
        tabID: UUID,
        manager: WorkspaceManagerViewModel
    ) async {
        var promptApplyTask: Task<Void, Never>?
        if activeTabApplyTaskTabID == tabID {
            activeTabApplyTaskGeneration = nil
            activeTabApplyTaskTabID = nil
            promptApplyTask = activeTabApplyTask
            activeTabApplyTask = nil
        }
        promptApplyTask?.cancel()
        await manager.cancelComposeTabStateApplication(forTabID: tabID)
        await promptApplyTask?.value
    }

    /// Asks this window's composer to take focus because the user activated `tabID`. Unlike a
    /// tab change alone, this also covers re-selecting the tab that is already active.
    @MainActor
    func requestUserComposerActivation(tabID: UUID) {
        NotificationCenter.default.post(
            name: .composerActivationRequested,
            object: nil,
            userInfo: ["tabID": tabID, "windowID": windowID]
        )
    }

    /// Switch to a compose tab and wait for the tab state to fully apply.
    @MainActor
    func switchComposeTab(_ id: UUID, focusIntent: ComposeTabFocusIntent = .userInitiated) async {
        guard
            let manager = workspaceManager,
            let workspace = manager.activeWorkspace,
            manager.canPresentComposeTab(workspaceID: workspace.id, tabID: id),
            let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id }),
            manager.workspaces[index].composeTabs.contains(where: { $0.id == id })
        else { return }

        // Flush pending editor state and snapshot current tab before switching
        flushAndSnapshotActiveTab(in: manager, workspaceIndex: index)

        let switchingWasInProgress = isSwitchingComposeTab
        var startedApply = false
        defer {
            // Restore only after the wrapper's cleanup, including a refused reselect of the
            // older apply's same tab. The refusal path has not started another asynchronous apply.
            if !startedApply { setIsSwitchingComposeTab(switchingWasInProgress) }
        }
        await withComposeTabSwitching(targetTabID: id) {
            await withComposeTabActivationSnapshotSuspended(targetTabID: id, manager: manager) {
                guard manager.activeWorkspaceID == workspace.id,
                      manager.composeTabCarrierWorkspace(workspaceID: workspace.id)?.workspace.composeTabs.contains(where: { $0.id == id }) == true,
                      manager.updateActiveComposeTabSelection(workspaceID: workspace.id, activeComposeTabID: id),
                      manager.activeWorkspaceID == workspace.id,
                      manager.composeTabCarrierWorkspace(workspaceID: workspace.id)?.workspace.activeComposeTabID == id
                else { return }
                setActiveComposeTabID(id)
                guard manager.activeWorkspaceID == workspace.id,
                      let selected = manager.composeTabCarrierWorkspace(workspaceID: workspace.id),
                      selected.workspace.activeComposeTabID == id
                else { return }
                if focusIntent == .userInitiated { requestUserComposerActivation(tabID: id) }
                loadComposeTabsFromWorkspace(selected.workspace)
                guard manager.activeWorkspaceID == workspace.id, activeComposeTabID == id,
                      let current = manager.composeTabCarrierWorkspace(workspaceID: workspace.id),
                      current.workspace.activeComposeTabID == id,
                      let target = current.workspace.composeTabs.first(where: { $0.id == id })
                else { return }

                activeTabApplyTask?.cancel()
                let applyGeneration = UUID()

                let task = Task { [weak self, weak manager] in
                    guard let self, let manager else { return }
                    await manager.applyComposeTabStateAsync(tab: target, windowID: windowID)
                }

                activeTabApplyTask = task
                activeTabApplyTaskTabID = id
                activeTabApplyTaskGeneration = applyGeneration
                startedApply = true
                await task.value
                if activeTabApplyTaskGeneration == applyGeneration {
                    activeTabApplyTask = nil
                    activeTabApplyTaskTabID = nil
                    activeTabApplyTaskGeneration = nil
                }
            }
        }
    }

    @MainActor
    @discardableResult
    func renameComposeTab(_ id: UUID, to newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let manager = workspaceManager,
              let workspace = manager.activeWorkspace else { return false }
        let changed = manager.updateComposeTabPresentation(workspaceID: workspace.id, tabIDs: [id]) { _, tab in
            tab.name = trimmed
            tab.lastModified = Date()
        }
        guard changed.contains(id) else { return false }
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
        if let current = manager.activeWorkspace { refreshComposeTabsFromWorkspace(current) }
        notifyComposeTabRenamed(id, to: trimmed)
        return true
    }

    @MainActor
    func notifyComposeTabRenamed(_ id: UUID, to name: String) {
        NotificationCenter.default.post(
            name: .composeTabNameChanged,
            object: nil,
            userInfo: ["tabID": id, "windowID": windowID, "name": name]
        )
    }

    @MainActor
    func closeComposeTabs(
        withIDs ids: Set<UUID>,
        isMutationContextCurrent: (@MainActor () -> Bool)? = nil
    ) async -> ComposeTabMutationReport {
        await removeComposeTabs(withIDs: ids, isMutationContextCurrent: isMutationContextCurrent)
    }

    @MainActor
    func deleteComposeAndStashedTabs(
        composeTabIDs: Set<UUID>,
        archivedTargets: Set<ArchivedTabMutationTarget>,
        protectedComposeTabIDs: Set<UUID> = [],
        isMutationContextCurrent: (@MainActor () -> Bool)? = nil,
        onProjectionRemovalCommitted: ComposeTabsProjectionRemovalCallback? = nil
    ) async -> ComposeTabMutationReport {
        guard !composeTabIDs.isEmpty || !archivedTargets.isEmpty else {
            return ComposeTabMutationReport(noOpReasons: [.close, .deleteStashed])
        }
        guard let manager = workspaceManager, let workspaceID = manager.activeWorkspace?.id else {
            let requestedKinds: [ComposeTabRemovalReason?] = [
                composeTabIDs.isEmpty ? nil : .close,
                archivedTargets.isEmpty ? nil : .deleteStashed
            ]
            let kinds = requestedKinds.compactMap(\.self)
            return ComposeTabMutationReport(rejections: kinds.map { kind in
                ComposeTabMutationRejection(
                    kind: kind,
                    reason: .workspaceUnavailable,
                    tabID: nil,
                    message: "The active workspace is unavailable."
                )
            })
        }

        func mutationContextIsCurrent() -> Bool {
            manager.activeWorkspace?.id == workspaceID && (isMutationContextCurrent?() ?? true)
        }

        func archivedTargetsAreCurrent(_ targets: Set<ArchivedTabMutationTarget>) -> Bool {
            guard mutationContextIsCurrent() else { return false }
            let tabIDByStashedID = Dictionary(
                uniqueKeysWithValues: manager.activeWorkspace?.stashedTabs.map { ($0.id, $0.tab.id) } ?? []
            )
            return targets.allSatisfy { tabIDByStashedID[$0.stashedTabID] == $0.tabID }
        }

        let optionalRequestedKinds: [ComposeTabRemovalReason?] = [
            composeTabIDs.isEmpty ? nil : .close,
            archivedTargets.isEmpty ? nil : .deleteStashed
        ]
        let requestedKinds = optionalRequestedKinds.compactMap(\.self)
        guard mutationContextIsCurrent() else {
            return ComposeTabMutationReport(rejections: requestedKinds.map { kind in
                ComposeTabMutationRejection(
                    kind: kind,
                    reason: .mutationContextChanged,
                    tabID: nil,
                    message: "The workspace or selection changed before cascade resolution."
                )
            })
        }
        guard archivedTargets.isEmpty || archivedTargetsAreCurrent(archivedTargets) else {
            return ComposeTabMutationReport(rejections: [ComposeTabMutationRejection(
                kind: .deleteStashed,
                reason: .mutationContextChanged,
                tabID: nil,
                message: "A selected archived chat changed before cascade resolution."
            )])
        }
        let initiallyPresentComposeTabIDs = composeTabIDs.intersection(
            Set(manager.activeWorkspace?.composeTabs.map(\.id) ?? [])
        )
        guard initiallyPresentComposeTabIDs == composeTabIDs else {
            return ComposeTabMutationReport(rejections: [ComposeTabMutationRejection(
                kind: .close,
                reason: .mutationContextChanged,
                tabID: nil,
                message: "A requested active chat is no longer available."
            )])
        }
        var resolvedComposeTabIDs = composeTabIDs
        var allArchivedTargets = archivedTargets
        if !composeTabIDs.isEmpty, let composeTabCascadeResolver {
            let cascadePlan = await composeTabCascadeResolver(composeTabIDs, .close)
            resolvedComposeTabIDs.formUnion(cascadePlan.composeTabIDs)
            allArchivedTargets.formUnion(cascadePlan.archivedTargets)
            guard archivedTargetsAreCurrent(allArchivedTargets) else {
                return ComposeTabMutationReport(rejections: [ComposeTabMutationRejection(
                    kind: .close,
                    reason: .mutationContextChanged,
                    tabID: nil,
                    message: "The workspace or cascade targets changed during cascade resolution."
                )])
            }
        }
        if !archivedTargets.isEmpty, let stashedTabCascadeResolver {
            let cascadePlan = await stashedTabCascadeResolver(Set(archivedTargets.map(\.stashedTabID)))
            resolvedComposeTabIDs.formUnion(cascadePlan.composeTabIDs)
            allArchivedTargets.formUnion(cascadePlan.archivedTargets)
            guard archivedTargetsAreCurrent(allArchivedTargets) else {
                return ComposeTabMutationReport(rejections: [ComposeTabMutationRejection(
                    kind: .deleteStashed,
                    reason: .mutationContextChanged,
                    tabID: nil,
                    message: "The workspace or cascade targets changed during cascade resolution."
                )])
            }
        }

        let currentRequestedComposeTabIDs = composeTabIDs.intersection(
            Set(manager.activeWorkspace?.composeTabs.map(\.id) ?? [])
        )
        guard currentRequestedComposeTabIDs == initiallyPresentComposeTabIDs else {
            return ComposeTabMutationReport(rejections: [ComposeTabMutationRejection(
                kind: .close,
                reason: .mutationContextChanged,
                tabID: nil,
                message: "The requested active tab targets changed during cascade resolution."
            )])
        }

        // A sidebar target rejected by projection-only admission must not enter destructive
        // removal indirectly via a healthy target's cascade.
        guard resolvedComposeTabIDs.isDisjoint(with: protectedComposeTabIDs),
              allArchivedTargets.allSatisfy({ !protectedComposeTabIDs.contains($0.tabID) })
        else {
            return ComposeTabMutationReport(rejections: [.init(
                kind: .close, reason: .requiredSessionPreflight, tabID: nil,
                message: "A related unavailable chat could not be safely removed."
            )])
        }
        let expectedComposeTabIDs = resolvedComposeTabIDs
        let expectedArchivedTargets = allArchivedTargets
        let cascadeIsCurrentAfterPreflight: @MainActor () -> Bool = {
            guard mutationContextIsCurrent(),
                  let agentSessionCascadeSnapshotResolver = self.agentSessionCascadeSnapshotResolver
            else { return false }
            let freshCascadePlan = agentSessionCascadeSnapshotResolver(composeTabIDs, archivedTargets, .close)
            return composeTabIDs.union(freshCascadePlan.composeTabIDs) == expectedComposeTabIDs
                && archivedTargets.union(freshCascadePlan.archivedTargets) == expectedArchivedTargets
        }

        var report = ComposeTabMutationReport()
        if !resolvedComposeTabIDs.isEmpty {
            await report.merge(removeComposeTabs(
                withIDs: resolvedComposeTabIDs,
                expandCascade: false,
                isMutationContextCurrent: mutationContextIsCurrent,
                postPreflightValidation: cascadeIsCurrentAfterPreflight,
                onProjectionRemovalCommitted: onProjectionRemovalCommitted
            ))
        }
        if !allArchivedTargets.isEmpty, report.rejections.isEmpty {
            if mutationContextIsCurrent() {
                await report.merge(deleteResolvedStashedTabs(
                    targets: allArchivedTargets,
                    isMutationContextCurrent: mutationContextIsCurrent,
                    onProjectionRemovalCommitted: onProjectionRemovalCommitted
                ))
            } else {
                report.rejections.append(ComposeTabMutationRejection(
                    kind: .deleteStashed,
                    reason: .mutationContextChanged,
                    tabID: nil,
                    message: "The workspace or selection changed before archived deletion."
                ))
            }
        }
        return report
    }

    @MainActor
    func stashComposeTabs(
        withIDs ids: Set<UUID>,
        isMutationContextCurrent: (@MainActor () -> Bool)? = nil,
        postPreflightValidation: (@MainActor () -> Bool)? = nil,
        validateBeforeRequiredSave: (@MainActor () async -> Bool)? = nil,
        expandCascade: Bool = true,
        validateOnly: Bool = false,
        onProjectionRemovalCommitted: ComposeTabsProjectionRemovalCallback? = nil
    ) async -> ComposeTabMutationReport {
        await removeComposeTabs(
            withIDs: ids,
            reason: .stash,
            expandCascade: expandCascade,
            isMutationContextCurrent: isMutationContextCurrent,
            postPreflightValidation: postPreflightValidation,
            validateBeforeRequiredSave: validateBeforeRequiredSave,
            validateOnly: validateOnly,
            onProjectionRemovalCommitted: onProjectionRemovalCommitted
        )
    }

    @discardableResult
    @MainActor
    func closeComposeTab(
        _ id: UUID, deletionOrigin: AgentSessionDeletionOrigin = .current,
        postPreflightValidation: (@MainActor () -> Bool)? = nil,
        isMutationContextCurrent: (@MainActor () -> Bool)? = nil
    ) async -> ComposeTabMutationReport {
        await AgentSessionDeletionOrigin.currentTaskLocal.withValue(deletionOrigin) {
            await removeComposeTabs(
                withIDs: [id], isMutationContextCurrent: isMutationContextCurrent,
                postPreflightValidation: postPreflightValidation
            )
        }
    }

    @MainActor
    func closeTabsToLeft(of id: UUID) async {
        guard
            let manager = workspaceManager,
            let workspace = manager.activeWorkspace,
            let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
        else { return }

        let tabs = manager.workspaces[index].composeTabs
        guard let targetIndex = tabs.firstIndex(where: { $0.id == id }), targetIndex > 0 else { return }

        let idsToClose = Set(tabs[..<targetIndex].map(\.id))
        await removeComposeTabs(withIDs: idsToClose, preferredActiveID: id)
    }

    enum UnavailableTabRemovalOutcome: Equatable {
        case refused
        case removed
        case workspaceSaveUnconfirmed
    }

    /// Remove a carrier, not its sessions. This path must never call removal preflight or listeners:
    /// those can save, cascade, or delete conversations (including history owned by this tab ID).
    @MainActor
    func removeUnavailableComposeTab(
        _ carrier: ComposeTabState,
        workspaceID: UUID,
        archiving: Bool = false,
        isMutationContextCurrent: @escaping @MainActor () -> Bool = { true },
        onProjectionRemovalCommitted: ComposeTabsProjectionRemovalCallback? = nil,
        validate: @escaping () -> Bool,
        detach: @escaping () -> Bool
    ) async -> UnavailableTabRemovalOutcome {
        guard let manager = workspaceManager, manager.activeWorkspaceID == workspaceID,
              isMutationContextCurrent(), !isSwitchingComposeTab,
              !manager.isSwitchingWorkspace, !manager.isPreparingForWindowClose,
              !dirtyTabIDs.contains(carrier.id),
              activeComposeTabID != carrier.id || promptText.isEmpty,
              carrier.promptText.isEmpty,
              carrier.contextBuilder.instructions.isEmpty, carrier.contextOverrides.overridePromptText.isEmpty,
              let owner = manager.composeTabCarrierWorkspace(workspaceID: workspaceID),
              owner.workspace.activeComposeTabID == activeComposeTabID,
              owner.workspace.composeTabs.filter({ $0.id == carrier.id }) == [carrier],
              !owner.workspace.stashedTabs.contains(where: { $0.tab.id == carrier.id })
        else { return .refused }

        let workspace = owner.workspace
        // Context Builder keeps an editor buffer before it writes back to the carrier. Flush
        // that buffer while this tab still owns it, then refuse rather than discard the edit.
        let activeID = activeComposeTabID
        if activeID == carrier.id {
            NotificationCenter.default.post(
                name: .willSwitchComposeTab, object: nil, userInfo: ["windowID": windowID]
            )
        }
        guard activeComposeTabID == activeID,
              manager.activeWorkspaceID == workspaceID,
              manager.composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace == workspace
        else { return .refused }
        let report = await removeComposeTabs(
            withIDs: [carrier.id],
            reason: archiving ? .stash : .close,
            expandCascade: false,
            isMutationContextCurrent: {
                isMutationContextCurrent() && self.activeComposeTabID == activeID && !self.isSwitchingComposeTab
                    && !manager.isSwitchingWorkspace && !manager.isPreparingForWindowClose
            },
            postPreflightValidation: {
                guard !Task.isCancelled, validate(), manager.activeWorkspaceID == workspaceID,
                      self.hasActiveContextBuilderWorkForTab?(carrier.id) != true,
                      self.activeComposeTabID == activeID, !self.dirtyTabIDs.contains(carrier.id),
                      manager.composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace == workspace
                else { return false }
                guard activeID == carrier.id else { return true }
                var live = manager.collectComposeTabSnapshot(name: carrier.name, base: carrier)
                live.lastModified = carrier.lastModified
                return live == carrier
            },
            onProjectionRemovalCommitted: onProjectionRemovalCommitted,
            detachProjectionOnly: detach
        )
        guard report.didMutateProjection else { return .refused }
        return report.cleanupIssues.isEmpty ? .removed : .workspaceSaveUnconfirmed
    }

    @MainActor
    func closeTabsToRight(of id: UUID) async {
        guard
            let manager = workspaceManager,
            let workspace = manager.activeWorkspace,
            let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
        else { return }

        let tabs = manager.workspaces[index].composeTabs
        guard let targetIndex = tabs.firstIndex(where: { $0.id == id }), targetIndex < tabs.count - 1 else { return }

        let idsToClose = Set(tabs[(targetIndex + 1)...].map(\.id))
        await removeComposeTabs(withIDs: idsToClose, preferredActiveID: id)
    }
}
