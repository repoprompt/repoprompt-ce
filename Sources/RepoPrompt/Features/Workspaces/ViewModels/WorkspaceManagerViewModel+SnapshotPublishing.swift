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
    // MARK: - In-memory snapshot publishing (no disk I/O)

    /// In-memory commit of the active tab (no disk save)
    @MainActor
    private func updateComposeTabFastNoDirty(_ tab: ComposeTabState, touchModified: Bool = false) {
        guard let activeWorkspaceID,
              let workspaceIndex = workspaces.firstIndex(where: { $0.id == activeWorkspaceID }),
              let tabIndex = workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == tab.id })
        else { return }

        let oldSelection = workspaces[workspaceIndex].composeTabs[tabIndex].selection
        var updatedTab = tab
        if touchModified {
            updatedTab.lastModified = Date()
        }
        _ = updateStoredComposeTabSnapshot(updatedTab, workspaceID: activeWorkspaceID)
        recordSelectionRevisionIfChanged(
            workspaceIndex: workspaceIndex,
            tabIndex: tabIndex,
            oldSelection: oldSelection,
            newSelection: updatedTab.selection,
            reason: "updateComposeTabFastNoDirty.uiSnapshotCommit"
        )
    }

    /// Build a fresh snapshot of the active tab, optionally commit to memory, then publish.
    /// This does NOT write to disk.
    @MainActor
    func publishActiveComposeTabSnapshot(commitToMemory: Bool = true, touchModified: Bool = false) {
        let (name, base) = activeComposeTabContext()

        // NEW: Suppress snapshot emissions for non-target tabs while an MCP tab-context apply is running
        if let applyingID = applyingTabContextID, let activeBase = base, activeBase.id != applyingID {
            // Drop transient emission entirely to prevent cross-tab state contamination
            return
        }
        if selectionCoordinator?.isApplyingSelectionMirror == true {
            return
        }
        if let activeBase = base,
           activationSnapshotSuspendedTabIDs.contains(activeBase.id)
        {
            return
        }

        let snapshot = collectComposeTabSnapshot(name: name, base: base)

        // Respect per-tab suspension: avoid mutating composeTabs during UI apply,
        // so mirroring can treat these as transient snapshots.
        let shouldCommit: Bool = commitToMemory && !isSnapshotCommitSuspended(forTabID: snapshot.id)
        let didChange = Self.composeTabSnapshotHasMeaningfulChanges(snapshot, comparedTo: base, touchModified: touchModified)
        guard didChange else { return }
        if shouldCommit {
            updateComposeTabFastNoDirty(snapshot, touchModified: touchModified)
        }
        composeTabSnapshotSubject.send(snapshot)
    }

    static func composeTabSnapshotHasMeaningfulChanges(
        _ snapshot: ComposeTabState,
        comparedTo base: ComposeTabState?,
        touchModified: Bool
    ) -> Bool {
        guard let baseline = base else { return true }
        var comparableSnapshot = snapshot
        if !touchModified {
            comparableSnapshot.lastModified = baseline.lastModified
        }
        return comparableSnapshot != baseline
    }

    @MainActor
    func setSnapshotsSuspended(_ suspended: Bool, forTabID id: UUID) {
        if suspended {
            suspendedSnapshotCommitTabIDs.insert(id)
        } else {
            suspendedSnapshotCommitTabIDs.remove(id)
        }
    }

    @MainActor
    func isSnapshotCommitSuspended(forTabID id: UUID) -> Bool {
        suspendedSnapshotCommitTabIDs.contains(id)
            || activationSnapshotSuspendedTabIDs.contains(id)
            || applyingTabContextID == id
            || applyingTabContextDepthByTabID[id, default: 0] > 0
    }

    @MainActor
    func beginApplyingTabContext(forTabID id: UUID) {
        let nextDepth = applyingTabContextDepthByTabID[id, default: 0] + 1
        applyingTabContextDepthByTabID[id] = nextDepth
        applyingTabContextID = id
        if nextDepth == 1 {
            setSnapshotsSuspended(true, forTabID: id)
        }
    }

    @MainActor
    func endApplyingTabContext(forTabID id: UUID) {
        guard let depth = applyingTabContextDepthByTabID[id] else { return }
        if depth > 1 {
            applyingTabContextDepthByTabID[id] = depth - 1
            return
        }
        applyingTabContextDepthByTabID.removeValue(forKey: id)
        if applyingTabContextID == id {
            applyingTabContextID = nil
        }
        setSnapshotsSuspended(false, forTabID: id)
    }

    @MainActor
    func applyComposeTabState(_ tab: ComposeTabState) async {
        await applyComposeTabStateInternal(tabID: tab.id, markWorkspaceDirtyAfterApply: false)
    }

    @MainActor
    func applyComposeTabStateAsync(tab: ComposeTabState, windowID: Int? = nil) async {
        _ = windowID
        composeTabApplyTask?.cancel()
        composeTabApplyTaskID = UUID()
        let taskID = composeTabApplyTaskID
        let tabID = tab.id

        let applyTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.composeTabApplyTaskID == taskID {
                    self.composeTabApplyTask = nil
                    self.composeTabApplyTaskTabID = nil
                }
            }
            await applyComposeTabStateInternal(tabID: tabID, markWorkspaceDirtyAfterApply: true)
        }

        composeTabApplyTask = applyTask
        composeTabApplyTaskTabID = tabID
        await applyTask.value
    }

    @MainActor
    func cancelComposeTabStateApplication(forTabID tabID: UUID) async {
        guard composeTabApplyTaskTabID == tabID else { return }
        composeTabApplyTaskID = UUID()
        let task = composeTabApplyTask
        composeTabApplyTask = nil
        composeTabApplyTaskTabID = nil
        task?.cancel()
        await task?.value
    }

    @MainActor
    func applyComposeTabStateInternal(
        tabID: UUID,
        markWorkspaceDirtyAfterApply: Bool,
        performFinalRecount: Bool = true
    ) async {
        guard let workspaceID = activeWorkspaceID,
              canPresentComposeTab(workspaceID: workspaceID, tabID: tabID)
        else { return }
        let identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID)
        guard let initialTab = composeTab(for: identity) else { return }
        let presentationID = UUID()
        inFlightComposeTabPresentations[presentationID] = identity
        beginApplyingTabContext(forTabID: tabID)
        promptViewModel.tokenCountingViewModel.suspendAutomaticRecounts()
        defer {
            inFlightComposeTabPresentations.removeValue(forKey: presentationID)
            promptViewModel.tokenCountingViewModel.resumeAutomaticRecounts()
            endApplyingTabContext(forTabID: tabID)
        }

        await applyComposeTabFastUIState(initialTab)
        #if DEBUG
            await composeTabFastStateDidApplyHandlerForTesting?(tabID)
        #endif
        await Task.yield()
        guard !Task.isCancelled, activeWorkspaceID == workspaceID,
              let refreshedTab = composeTab(for: identity)
        else { return }
        await applyComposeTabHeavyFileState(refreshedTab)
        guard !Task.isCancelled else { return }
        if performFinalRecount {
            await promptViewModel.tokenCountingViewModel.forceImmediateRecount(windowOrdinal: promptViewModel.windowID)
        }
        guard markWorkspaceDirtyAfterApply else { return }
        if markWorkspaceDirtyIfTabStillActive(tabID: tabID) {
            pollAndSaveState()
        }
    }

    @MainActor
    private func applyComposeTabFastUIState(_ tab: ComposeTabState) async {
        promptViewModel.promptText = tab.promptText
        // NOTE: We no longer apply tab.selectedMetaPromptIDs here.
        // Prompt selection should follow the copy preset, not be overridden per-tab.
        // The preset's stored prompt selection is managed at the workspace level.

        if let explicit = tab.activeSubView {
            promptViewModel.setFilesTabSelection(.explicit(explicit), source: .workspaceApply)
        } else {
            promptViewModel.setFilesTabSelection(.followDefault, source: .workspaceApply)
        }
        await promptViewModel.applyContextBuilderOverrides(tab.contextOverrides)
        fileManager.onActiveTabChangedFast(tab)
    }

    @MainActor
    private func applyComposeTabHeavyFileState(_ tab: ComposeTabState) async {
        guard !Task.isCancelled else { return }
        guard let active = activeWorkspace, active.activeComposeTabID == tab.id else { return }
        await fileManager.restoreExpansionState(from: tab.expandedFolders)
        await fileManager.onActiveTabChangedHeavy(for: tab.id, selection: tab.selection)
        selectionCoordinator?.refreshDeferredUISelectionFence(forTabID: tab.id)
    }

    struct ComposeTabHeavyFileStateSnapshot {
        let tabID: UUID
    }

    func activeComposeTabHeavyFileStateSnapshot(
        in workspace: WorkspaceModel
    ) -> ComposeTabHeavyFileStateSnapshot? {
        guard let activeTabID = workspace.activeComposeTabID,
              workspace.composeTabs.contains(where: { $0.id == activeTabID })
        else { return nil }
        return ComposeTabHeavyFileStateSnapshot(tabID: activeTabID)
    }

    @MainActor
    func replayActiveComposeTabHeavyFileStateAfterHydration(
        _ snapshot: ComposeTabHeavyFileStateSnapshot?,
        workspaceID: UUID
    ) async {
        guard let snapshot,
              let workspace = activeWorkspace, workspace.id == workspaceID,
              workspace.activeComposeTabID == snapshot.tabID,
              let currentTab = workspace.composeTabs.first(where: { $0.id == snapshot.tabID })
        else { return }

        beginApplyingTabContext(forTabID: snapshot.tabID)
        defer { endApplyingTabContext(forTabID: snapshot.tabID) }
        await fileManager.withDeferredSelectionSliceSnapshotRebuild(reason: "workspaceRestore.postHydrationReplay") {
            await fileManager.restoreExpansionState(from: currentTab.expandedFolders)
            await fileManager.onActiveTabChangedHeavy(for: currentTab.id, selection: currentTab.selection)
            selectionCoordinator?.refreshDeferredUISelectionFence(forTabID: currentTab.id)
        }
    }

    @MainActor
    private func markWorkspaceDirtyIfTabStillActive(tabID: UUID) -> Bool {
        guard let active = activeWorkspace,
              active.activeComposeTabID == tabID,
              updateActiveComposeTabSelection(
                  workspaceID: active.id, activeComposeTabID: tabID, dateModified: Date()
              ),
              activeWorkspaceID == active.id,
              composeTabCarrierWorkspace(workspaceID: active.id)?.workspace.activeComposeTabID == tabID
        else { return false }

        markWorkspaceDirty(workspaceID: active.id)
        return true
    }

    private static func resolveComposeTabRoutingSnapshot(
        tabID: UUID,
        workspaces: [WorkspaceModel],
        activeWorkspaceID: UUID?,
        activeComposeTabID: UUID?,
        captureActiveUIState: Bool,
        liveSnapshotProvider: (ComposeTabState) -> ComposeTabState
    ) -> (workspaceID: UUID, snapshot: ComposeTabState, usesLiveUIState: Bool)? {
        for workspace in workspaces {
            guard let tab = workspace.composeTabs.first(where: { $0.id == tabID }) else { continue }
            let usesLiveUIState = captureActiveUIState
                && workspace.id == activeWorkspaceID
                && tab.id == activeComposeTabID
            let snapshot = usesLiveUIState ? liveSnapshotProvider(tab) : tab
            return (workspace.id, snapshot, usesLiveUIState)
        }
        return nil
    }

    func resolveComposeTabRoutingSnapshot(
        for tabID: UUID,
        captureActiveUIState: Bool = true
    ) -> (workspaceID: UUID, snapshot: ComposeTabState, usesLiveUIState: Bool)? {
        Self.resolveComposeTabRoutingSnapshot(
            tabID: tabID,
            workspaces: workspaces,
            activeWorkspaceID: activeWorkspaceID,
            activeComposeTabID: promptViewModel.activeComposeTabID,
            captureActiveUIState: captureActiveUIState
        ) { [weak self] base in
            guard let self else { return base }
            return collectComposeTabSnapshot(name: base.name, base: base)
        }
    }

    static func test_resolveComposeTabRoutingSnapshot(
        for tabID: UUID,
        workspaces: [WorkspaceModel],
        activeWorkspaceID: UUID?,
        activeComposeTabID: UUID?,
        captureActiveUIState: Bool = true,
        liveSnapshotProvider: (ComposeTabState) -> ComposeTabState = { $0 }
    ) -> (workspaceID: UUID, snapshot: ComposeTabState, usesLiveUIState: Bool)? {
        resolveComposeTabRoutingSnapshot(
            tabID: tabID,
            workspaces: workspaces,
            activeWorkspaceID: activeWorkspaceID,
            activeComposeTabID: activeComposeTabID,
            captureActiveUIState: captureActiveUIState,
            liveSnapshotProvider: liveSnapshotProvider
        )
    }

    struct ComposeTabBindingCandidate: Equatable {
        let tabID: UUID
        let workspaceID: UUID
        let workspaceName: String
        let isActiveInWorkspace: Bool
        let repoPaths: [String]
    }

    func composeTab(with id: UUID) -> ComposeTabState? {
        for workspace in workspaces {
            if let tab = workspace.composeTabs.first(where: { $0.id == id }) {
                return tab
            }
        }
        return nil
    }

    func composeTab(for identity: WorkspaceSelectionIdentity) -> ComposeTabState? {
        workspaces.first(where: { $0.id == identity.workspaceID })?
            .composeTabs.first(where: { $0.id == identity.tabID })
    }

    func composeTabName(with id: UUID) -> String? {
        composeTab(with: id)?.name
    }

    func bindingCandidate(forContextID id: UUID) -> ComposeTabBindingCandidate? {
        guard let workspace = activeWorkspace,
              let tab = workspace.composeTabs.first(where: { $0.id == id })
        else { return nil }
        return ComposeTabBindingCandidate(
            tabID: tab.id,
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            isActiveInWorkspace: workspace.activeComposeTabID == tab.id,
            repoPaths: workspace.repoPaths
        )
    }

    func storedBindingCandidate(forContextID id: UUID) -> ComposeTabBindingCandidate? {
        for workspace in workspaces {
            guard let tab = workspace.composeTabs.first(where: { $0.id == id }) else { continue }
            return ComposeTabBindingCandidate(
                tabID: tab.id,
                workspaceID: workspace.id,
                workspaceName: workspace.name,
                isActiveInWorkspace: workspace.activeComposeTabID == tab.id,
                repoPaths: workspace.repoPaths
            )
        }
        return nil
    }

    func bindingCandidates(matchingWorkingDirs dirs: [String], includeHidden: Bool = false) -> [ComposeTabBindingCandidate] {
        Self.bindingCandidates(
            matchingWorkingDirs: dirs,
            workspaces: workspaces,
            activeWorkspaceID: activeWorkspaceID,
            includeHidden: includeHidden
        )
    }

    func hasAnyWorkspaceMatch(matchingWorkingDirs dirs: [String]) -> Bool {
        Self.hasAnyWorkspaceMatch(matchingWorkingDirs: dirs, workspaces: workspaces)
    }

    nonisolated static func test_bindingCandidates(
        matchingWorkingDirs dirs: [String],
        workspaces: [WorkspaceModel],
        activeWorkspaceID: UUID?,
        includeHidden: Bool = false
    ) -> [ComposeTabBindingCandidate] {
        bindingCandidates(
            matchingWorkingDirs: dirs,
            workspaces: workspaces,
            activeWorkspaceID: activeWorkspaceID,
            includeHidden: includeHidden
        )
    }

    nonisolated static func test_hasAnyWorkspaceMatch(
        matchingWorkingDirs dirs: [String],
        workspaces: [WorkspaceModel]
    ) -> Bool {
        hasAnyWorkspaceMatch(matchingWorkingDirs: dirs, workspaces: workspaces)
    }

    nonisolated static func normalizedExactWorkspaceDirectorySet(_ paths: [String]) -> [String] {
        WorkspaceRootSetKey(paths: paths).normalizedPaths
    }

    private nonisolated static func sortedWorkspaceMatches(_ workspaces: [WorkspaceModel]) -> [WorkspaceModel] {
        workspaces.sorted { lhs, rhs in
            let lhsKey = lhs.name.lowercased()
            let rhsKey = rhs.name.lowercased()
            if lhsKey != rhsKey {
                return lhsKey < rhsKey
            }
            if lhs.name != rhs.name {
                return lhs.name < rhs.name
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    nonisolated static func exactWorkspaceMatches(
        forNormalizedWorkingDirs normalizedWorkingDirs: [String],
        workspaces: [WorkspaceModel],
        includeHidden: Bool = true
    ) -> [WorkspaceModel] {
        let requestedRootSetKey = WorkspaceRootSetKey(paths: normalizedWorkingDirs)
        guard !requestedRootSetKey.isEmpty else { return [] }
        return sortedWorkspaceMatches(workspaces.filter { workspace in
            !workspace.isSystemWorkspace
                && (includeHidden || !workspace.isHiddenInMenus)
                && WorkspaceRootSetKey(paths: workspace.repoPaths) == requestedRootSetKey
        })
    }

    nonisolated static func supersetWorkspaceMatches(
        forNormalizedWorkingDirs normalizedWorkingDirs: [String],
        workspaces: [WorkspaceModel],
        includeHidden: Bool = true
    ) -> [WorkspaceModel] {
        let requestedRootSetKey = WorkspaceRootSetKey(paths: normalizedWorkingDirs)
        guard !requestedRootSetKey.isEmpty else { return [] }
        let requestedDirectories = Set(requestedRootSetKey.normalizedPaths.map { $0.lowercased() })
        return sortedWorkspaceMatches(workspaces.filter { workspace in
            guard !workspace.isSystemWorkspace,
                  includeHidden || !workspace.isHiddenInMenus else { return false }
            let workspaceRootSetKey = WorkspaceRootSetKey(paths: workspace.repoPaths)
            let workspaceDirectories = Set(workspaceRootSetKey.normalizedPaths.map { $0.lowercased() })
            return workspaceDirectories.count > requestedDirectories.count
                && workspaceDirectories.isSuperset(of: requestedDirectories)
        })
    }

    nonisolated static func test_exactWorkspaceMatches(
        forWorkingDirs workingDirs: [String],
        workspaces: [WorkspaceModel],
        includeHidden: Bool = true
    ) -> [WorkspaceModel] {
        exactWorkspaceMatches(
            forNormalizedWorkingDirs: workingDirs,
            workspaces: workspaces,
            includeHidden: includeHidden
        )
    }

    nonisolated static func test_supersetWorkspaceMatches(
        forWorkingDirs workingDirs: [String],
        workspaces: [WorkspaceModel],
        includeHidden: Bool = true
    ) -> [WorkspaceModel] {
        supersetWorkspaceMatches(
            forNormalizedWorkingDirs: workingDirs,
            workspaces: workspaces,
            includeHidden: includeHidden
        )
    }

    private nonisolated static func bindingCandidates(
        matchingWorkingDirs dirs: [String],
        workspaces: [WorkspaceModel],
        activeWorkspaceID: UUID?,
        includeHidden: Bool = false
    ) -> [ComposeTabBindingCandidate] {
        let normalizedDirs = normalizedBindingDirs(dirs)
        guard !normalizedDirs.isEmpty,
              let activeWorkspaceID,
              let workspace = workspaces.first(where: { $0.id == activeWorkspaceID }),
              includeHidden || !workspace.isHiddenInMenus,
              workspaceMatchesWorkingDirs(workspace, normalizedDirs: normalizedDirs)
        else {
            return []
        }

        let tab = workspace.composeTabs.first(where: { $0.id == workspace.activeComposeTabID }) ?? workspace.composeTabs.first
        guard let tab else { return [] }
        return [
            ComposeTabBindingCandidate(
                tabID: tab.id,
                workspaceID: workspace.id,
                workspaceName: workspace.name,
                isActiveInWorkspace: workspace.activeComposeTabID == tab.id,
                repoPaths: workspace.repoPaths
            )
        ]
    }

    private nonisolated static func hasAnyWorkspaceMatch(
        matchingWorkingDirs dirs: [String],
        workspaces: [WorkspaceModel]
    ) -> Bool {
        let normalizedDirs = normalizedBindingDirs(dirs)
        guard !normalizedDirs.isEmpty else { return false }
        return workspaces.contains { workspace in
            workspaceMatchesWorkingDirs(workspace, normalizedDirs: normalizedDirs)
        }
    }

    private nonisolated static func normalizedBindingDirs(_ dirs: [String]) -> [String] {
        dirs.map(normalizeBindingPath).filter { !$0.isEmpty }
    }

    private nonisolated static func workspaceMatchesWorkingDirs(
        _ workspace: WorkspaceModel,
        normalizedDirs: [String]
    ) -> Bool {
        let normalizedRoots = workspace.repoPaths.map(Self.normalizeBindingPath).filter { !$0.isEmpty }
        guard !normalizedRoots.isEmpty else { return false }
        return normalizedDirs.allSatisfy { dir in
            normalizedRoots.contains { root in
                Self.bindingPath(dir, isWithinOrEqualTo: root)
            }
        }
    }

    private nonisolated static func normalizeBindingPath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    private nonisolated static func bindingPath(_ child: String, isWithinOrEqualTo parent: String) -> Bool {
        if child == parent {
            return true
        }
        let normalizedParent = parent.hasSuffix("/") ? parent : parent + "/"
        return child.hasPrefix(normalizedParent)
    }

    func composeTabNameLookup(forWorkspaceID workspaceID: UUID) -> [UUID: String] {
        guard let index = workspaceIndexMap[workspaceID], workspaces.indices.contains(index) else {
            return [:]
        }
        // Compose tab IDs are expected to be unique, but use a
        // duplicate-tolerant (last-wins) init so we never SIGTRAP if a bug
        // ever produces a duplicate — a stale name lookup is strictly
        // better than a crash.
        return Dictionary(
            workspaces[index].composeTabs.map { ($0.id, $0.name) },
            uniquingKeysWith: { _, last in last }
        )
    }

    @MainActor
    func setActiveChatSessionID(_ sessionID: UUID?, forTabID tabID: UUID) {
        guard var tab = composeTab(with: tabID) else { return }
        tab.activeChatSessionID = sessionID
        updateComposeTabStoredOnly(tab)
    }

    @MainActor
    func setActiveChatSessionID(_ sessionID: UUID?, for identity: WorkspaceSelectionIdentity) {
        guard var tab = composeTab(for: identity) else { return }
        tab.activeChatSessionID = sessionID
        _ = updateComposeTabStoredOnly(tab, inWorkspaceID: identity.workspaceID)
    }

    @MainActor
    func activeChatSessionID(forTabID tabID: UUID) -> UUID? {
        composeTab(with: tabID)?.activeChatSessionID
    }

    struct ActiveAgentSessionReferenceCleanupResult: Equatable {
        let composeTabIDs: Set<UUID>
        let stashedTabIDs: Set<UUID>

        var didChange: Bool {
            !composeTabIDs.isEmpty || !stashedTabIDs.isEmpty
        }
    }

    @MainActor
    func activeAgentSessionID(forTabID tabID: UUID, inWorkspaceID workspaceID: UUID? = nil) -> UUID? {
        for workspace in workspaces where workspaceID == nil || workspace.id == workspaceID {
            if let tab = workspace.composeTabs.first(where: { $0.id == tabID }) {
                return tab.activeAgentSessionID
            }
            if let stashed = workspace.stashedTabs.first(where: { $0.tab.id == tabID }) {
                return stashed.tab.activeAgentSessionID
            }
        }
        return nil
    }

    @MainActor
    @discardableResult
    func clearActiveAgentSessionIDReferences(
        matching sessionID: UUID,
        inWorkspaceID workspaceID: UUID? = nil
    ) -> ActiveAgentSessionReferenceCleanupResult {
        var composeTabIDs = Set<UUID>()
        var stashedTabIDs = Set<UUID>()
        var changedWorkspaceIDs = Set<UUID>()
        let now = Date()

        for workspaceIndex in workspaces.indices where workspaceID == nil || workspaces[workspaceIndex].id == workspaceID {
            var didChangeWorkspace = false

            for tabIndex in workspaces[workspaceIndex].composeTabs.indices
                where workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID == sessionID
            {
                let tabID = workspaces[workspaceIndex].composeTabs[tabIndex].id
                workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID = nil
                workspaces[workspaceIndex].composeTabs[tabIndex].lastModified = now
                composeTabIDs.insert(tabID)
                didChangeWorkspace = true
            }

            for stashedIndex in workspaces[workspaceIndex].stashedTabs.indices
                where workspaces[workspaceIndex].stashedTabs[stashedIndex].tab.activeAgentSessionID == sessionID
            {
                let tabID = workspaces[workspaceIndex].stashedTabs[stashedIndex].tab.id
                workspaces[workspaceIndex].stashedTabs[stashedIndex].tab.activeAgentSessionID = nil
                workspaces[workspaceIndex].stashedTabs[stashedIndex].tab.lastModified = now
                stashedTabIDs.insert(tabID)
                didChangeWorkspace = true
            }

            if didChangeWorkspace {
                workspaces[workspaceIndex].dateModified = now
                changedWorkspaceIDs.insert(workspaces[workspaceIndex].id)
            }
        }

        for id in changedWorkspaceIDs {
            bumpStateVersion(for: id)
        }
        if !changedWorkspaceIDs.isEmpty {
            let workspacesToSave = workspaces.filter { changedWorkspaceIDs.contains($0.id) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                for workspace in workspacesToSave {
                    _ = try? await saveWorkspaceToFileAsync(workspace, source: .clearActiveAgentSessionIDReferences)
                }
            }
        }

        return ActiveAgentSessionReferenceCleanupResult(
            composeTabIDs: composeTabIDs,
            stashedTabIDs: stashedTabIDs
        )
    }

    /// Bulk delete acknowledges only the current, verified workspace projection, without queuing
    /// an older workspace value that could overwrite an intervening binding.
    func settleDeletedAgentSessionReferences(
        _ sessionIDs: Set<UUID>, workspaceID: UUID, expectedTabIDs: [UUID: UUID]? = nil
    ) async -> Set<UUID> {
        guard !sessionIDs.isEmpty else { return [] }
        guard var workspace = composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace else { return sessionIDs }
        if !Self.clearDeletedAgentSessionReferences(sessionIDs, expectedTabIDs: expectedTabIDs, in: &workspace).isEmpty {
            guard replaceComposeTabCarriers(
                workspaceID: workspaceID, composeTabs: workspace.composeTabs, stashedTabs: workspace.stashedTabs,
                dateModified: workspace.dateModified
            ) else { return sessionIDs }
            bumpStateVersion(for: workspaceID)
        }
        let readback: WorkspaceModel?
        if workspace.isEphemeral {
            readback = composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace
        } else {
            let save = await pollAndSaveStateWithOutcomeAsync(workspaceID: workspaceID, allowRetainedAgentAdmissionRecoveryRetry: false)
            guard save.acceptedForLifecycleAdmission, save.workspaceID == workspaceID else { return sessionIDs }
            readback = await durableWorkspaceForMutationReadback(workspaceID: workspaceID)
        }
        guard let readback, composeTabCarrierWorkspace(workspaceID: workspaceID) != nil else { return sessionIDs }
        return Self.remainingDeletedAgentSessionReferences(sessionIDs, in: readback)
    }

    /// A committed unlink can outlive its window. Recover only the admitted bindings from the
    /// current canonical document, using the durable Agent carrier journal and its revision CAS.
    func settleDeletedAgentSessionReferencesInCanonicalWorkspace(
        _ sessionIDs: Set<UUID>, expectedTabIDs: [UUID: UUID], workspaceID: UUID,
        fileURL: URL, connectionID: UUID?
    ) async -> Set<UUID> {
        guard !sessionIDs.isEmpty else { return [] }
        guard let authority = domainWorkspaceAuthorityClient else { return sessionIDs }
        let origin = DomainCommandOrigin.appMCP(connectionID: connectionID)
        func readWorkspace() async -> (DomainWorkspaceSnapshot, WorkspaceModel)? {
            guard let snapshot = await authority.canonicalWorkspaceSnapshot(workspaceID),
                  snapshot.document.workspaceID == workspaceID, snapshot.document.fileURL == fileURL,
                  snapshot.health.acceptsMutations, !snapshot.document.metadata.isEphemeral,
                  let workspace = try? await WorkspaceFileDecodeCache.shared.documentPreparation.decode([snapshot]).models[workspaceID],
                  workspace.id == workspaceID, !workspace.composeTabsDecodeWasLossy
            else { return nil }
            return (snapshot, workspace)
        }
        for _ in 0 ..< 3 {
            guard let (snapshot, current) = await readWorkspace() else { return sessionIDs }
            var proposed = current
            let clearing = Self.clearDeletedAgentSessionReferences(sessionIDs, expectedTabIDs: expectedTabIDs, in: &proposed)
            guard !clearing.isEmpty else {
                return Self.remainingDeletedAgentSessionReferences(sessionIDs, in: current)
            }
            guard let document = try? await WorkspaceFileDecodeCache.shared.documentPreparation.document(for: proposed, fileURL: fileURL)
            else { return sessionIDs }
            let outcome = await authority.store.replaceWorkingAgentCarrier(
                document: document, workspaceRevision: snapshot.revisions.workingRevision,
                origin: origin, operationID: UUID(), validatesOrigin: {
                    await MainActor.run {
                        clearing.allSatisfy { AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: $0) }
                    }
                }
            )
            if outcome.errorCode == .stateConflict, outcome.diagnostic == "workspace_revision_mismatch" { continue }
            guard outcome.errorCode == nil, [.applied, .unchanged, .deduplicated].contains(outcome.disposition),
                  (outcome.resultingDigest ?? outcome.workspace?.document.contentDigest) == document.contentDigest,
                  let revision = outcome.after ?? outcome.workspace?.revisions
            else { return sessionIDs }
            if snapshot.revisions.dirtyRevision == nil {
                _ = try? await authority.saveFailClosed(
                    document, expectedWorkspaceRevision: revision.workingRevision,
                    expectedContentDigest: document.contentDigest, origin: origin
                )
            }
            guard let (_, readback) = await readWorkspace() else { return sessionIDs }
            let remaining = Self.remainingDeletedAgentSessionReferences(sessionIDs, in: readback)
            if remaining.isDisjoint(with: clearing) { return remaining }
        }
        return sessionIDs
    }

    private static func clearDeletedAgentSessionReferences(
        _ sessionIDs: Set<UUID>, expectedTabIDs: [UUID: UUID]?, in workspace: inout WorkspaceModel
    ) -> Set<UUID> {
        func matchingSessionID(_ tab: ComposeTabState) -> UUID? {
            guard let id = tab.activeAgentSessionID, sessionIDs.contains(id),
                  expectedTabIDs == nil || expectedTabIDs?[id] == tab.id
            else { return nil }
            return id
        }
        let now = Date()
        var changed = Set<UUID>()
        for index in workspace.composeTabs.indices {
            guard let id = matchingSessionID(workspace.composeTabs[index]) else { continue }
            workspace.composeTabs[index].activeAgentSessionID = nil
            workspace.composeTabs[index].lastModified = now
            changed.insert(id)
        }
        for index in workspace.stashedTabs.indices {
            guard let id = matchingSessionID(workspace.stashedTabs[index].tab) else { continue }
            workspace.stashedTabs[index].tab.activeAgentSessionID = nil
            workspace.stashedTabs[index].tab.lastModified = now
            changed.insert(id)
        }
        if !changed.isEmpty { workspace.dateModified = now }
        return changed
    }

    private static func remainingDeletedAgentSessionReferences(
        _ sessionIDs: Set<UUID>, in workspace: WorkspaceModel
    ) -> Set<UUID> {
        Set(workspace.composeTabs.compactMap(\.activeAgentSessionID))
            .union(workspace.stashedTabs.compactMap(\.tab.activeAgentSessionID))
            .intersection(sessionIDs)
    }

    @MainActor
    @discardableResult
    func compareAndSetActiveAgentSessionID(
        expected expectedSessionID: UUID?,
        replacement sessionID: UUID?,
        forTabID tabID: UUID,
        inWorkspaceID workspaceID: UUID? = nil
    ) -> Bool {
        for workspaceIndex in workspaces.indices where workspaceID == nil || workspaces[workspaceIndex].id == workspaceID {
            if let tabIndex = workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == tabID }) {
                guard workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID == expectedSessionID else { return false }
                workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID = sessionID
                workspaces[workspaceIndex].composeTabs[tabIndex].lastModified = Date()
                workspaces[workspaceIndex].dateModified = Date()
                markWorkspaceDirty(workspaceID: workspaces[workspaceIndex].id)
                return true
            }

            if let stashedIndex = workspaces[workspaceIndex].stashedTabs.firstIndex(where: { $0.tab.id == tabID }) {
                guard workspaces[workspaceIndex].stashedTabs[stashedIndex].tab.activeAgentSessionID == expectedSessionID else { return false }
                workspaces[workspaceIndex].stashedTabs[stashedIndex].tab.activeAgentSessionID = sessionID
                workspaces[workspaceIndex].stashedTabs[stashedIndex].tab.lastModified = Date()
                workspaces[workspaceIndex].dateModified = Date()
                markWorkspaceDirty(workspaceID: workspaces[workspaceIndex].id)
                return true
            }
        }
        return false
    }

    func updateComposeTab(_ tab: ComposeTabState, workspaceID: UUID? = nil, markDirty: Bool = true) {
        for workspaceIndex in workspaces.indices where workspaceID == nil || workspaces[workspaceIndex].id == workspaceID {
            if let tabIndex = workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == tab.id }) {
                let editedWorkspaceID = workspaces[workspaceIndex].id
                guard canPresentComposeTab(workspaceID: editedWorkspaceID, tabID: tab.id) else { return }
                let previous = workspaces[workspaceIndex].composeTabs[tabIndex]
                recordUnpublishedComposeTabEdit(tab, replacing: previous, workspaceID: editedWorkspaceID)
                workspaces[workspaceIndex].composeTabs[tabIndex] = tab
                recordSelectionRevisionIfChanged(
                    workspaceIndex: workspaceIndex,
                    tabIndex: tabIndex,
                    oldSelection: previous.selection,
                    newSelection: tab.selection,
                    reason: "updateComposeTab"
                )
                workspaces[workspaceIndex].dateModified = Date()
                if workspaces[workspaceIndex].id == activeWorkspaceID {
                    promptViewModel.refreshComposeTabsFromWorkspace(workspaces[workspaceIndex], syncPromptTextFor: tab.id)
                }
                if markDirty {
                    markWorkspaceDirty()
                }
                return
            }
        }
    }

    /// Performs one selection mirror attempt. The coordinator owns identity fencing and repair.
    @MainActor
    func performApplySelectionMirrorAttempt(
        _ selection: StoredSelection,
        forTabID tabID: UUID,
        workspaceID: UUID
    ) async {
        guard let active = activeWorkspace,
              active.id == workspaceID,
              active.activeComposeTabID == tabID
        else { return }

        beginApplyingTabContext(forTabID: tabID)
        defer { endApplyingTabContext(forTabID: tabID) }
        await fileManager.applyStoredSelection(selection)
        promptViewModel.tokenCountingViewModel.markDirty(.selection)
    }

    /// Publishes canonical selection for the exact tab; only the active tab updates the file UI.
    @MainActor
    func applyStoredSelectionMirrorForReadFileAutoSelection(
        for identity: WorkspaceSelectionIdentity
    ) async -> WorkspaceSelectionCoordinator.SelectionMirrorOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard let active = activeWorkspace,
              active.id == identity.workspaceID,
              let tab = composeTab(for: identity)
        else { return .invalidated }
        if active.activeComposeTabID != identity.tabID {
            updateComposeTabSelectionPresentation(tab.selection, for: identity)
            return .converged
        }

        let outcome: WorkspaceSelectionCoordinator.SelectionMirrorOutcome
        if let selectionCoordinator {
            outcome = await selectionCoordinator.mirrorSelectionToActiveUI(tab.selection, forTabID: identity.tabID)
        } else {
            await applySelectionMirrorAttempt(
                tab.selection,
                forTabID: identity.tabID,
                workspaceID: identity.workspaceID
            )
            outcome = composeTab(for: identity)?.selection == tab.selection ? .converged : .invalidated
        }
        guard !Task.isCancelled, outcome != .cancelled else { return .cancelled }
        guard let current = activeWorkspace,
              current.id == identity.workspaceID,
              let currentTab = composeTab(for: identity)
        else { return .invalidated }
        if current.activeComposeTabID != identity.tabID {
            updateComposeTabSelectionPresentation(currentTab.selection, for: identity)
            return .converged
        }
        return outcome
    }

    func updateComposeTabSelectionPresentation(_ selection: StoredSelection, forTabID tabID: UUID) {
        promptViewModel.updateComposeTabSelectionPresentation(selection, forTabID: tabID)
    }

    func updateComposeTabSelectionPresentation(
        _ selection: StoredSelection,
        for identity: WorkspaceSelectionIdentity
    ) {
        guard activeWorkspaceID == identity.workspaceID else { return }
        promptViewModel.updateComposeTabSelectionPresentation(selection, forTabID: identity.tabID)
    }

    /// Keeps MCP-owned compose-tab selection canonical across the exact peer hosts that were
    /// open when the source mutation registered. Host generations prevent delayed work from
    /// crossing a manager replacement/reopen boundary, and closing windows are rechecked before
    /// any canonical or UI mutation occurs.
    @MainActor
    func propagateMCPSelectionToPeerHosts(_ propagation: MCPSelectionPeerPropagation) async {
        var visitedManagers = Set<ObjectIdentifier>()
        visitedManagers.insert(ObjectIdentifier(self))
        for window in resolvedWindowRegistry?.workspaceWindowHosts ?? [] {
            guard !window.isClosing else { continue }
            let peer = window.workspaceManager
            let peerMutationFence = MCPSelectionPeerMutationFence(
                hostID: peer.mcpSelectionPropagationHostID
            )
            guard propagation.peerHostIDs.contains(peerMutationFence.hostID),
                  peer.canCommitMCPSelectionPeerMutation(peerMutationFence),
                  visitedManagers.insert(ObjectIdentifier(peer)).inserted,
                  let tab = peer.composeTab(for: propagation.identity)
            else { continue }

            if let peerCoordinator = peer.selectionCoordinator {
                _ = await peerCoordinator.persistSelection(
                    propagation.selection,
                    for: propagation.identity,
                    source: .mcpPeerContext,
                    mirrorToUIIfActive: propagation.mirrorToUIIfActive,
                    peerSourceRevision: propagation.sourceRevision,
                    peerMutationFence: peerMutationFence
                )
            } else {
                guard peer.canCommitMCPSelectionPeerMutation(peerMutationFence),
                      peer.acceptMCPPeerSelectionRevision(
                          propagation.sourceRevision,
                          for: propagation.identity
                      ) else { continue }
                if tab.selection != propagation.selection {
                    guard peer.canCommitMCPSelectionPeerMutation(peerMutationFence) else { continue }
                    var updatedTab = tab
                    updatedTab.selection = propagation.selection
                    _ = peer.updateComposeTabStoredOnly(
                        updatedTab,
                        inWorkspaceID: propagation.identity.workspaceID
                    )
                }
                guard peer.canCommitMCPSelectionPeerMutation(peerMutationFence) else { continue }
                peer.updateComposeTabSelectionPresentation(
                    propagation.selection,
                    for: propagation.identity
                )
                if propagation.mirrorToUIIfActive,
                   peer.canCommitMCPSelectionPeerMutation(peerMutationFence),
                   peer.activeWorkspace?.id == propagation.identity.workspaceID,
                   peer.activeWorkspace?.activeComposeTabID == propagation.identity.tabID
                {
                    await peer.applySelectionMirrorAttempt(
                        propagation.selection,
                        forTabID: propagation.identity.tabID,
                        workspaceID: propagation.identity.workspaceID
                    )
                }
            }
        }
    }

    /// Silent "stored-only" update: updates the compose tab in the backing store
    /// without reloading PromptViewModel's compose tabs or publishing snapshots.
    /// Used by MCP virtual context commits to avoid triggering empty live-UI snapshots.
    @MainActor
    func updateComposeTabStoredOnly(_ tab: ComposeTabState) {
        guard let workspaceID = workspaces.first(where: { workspace in
            workspace.composeTabs.contains(where: { $0.id == tab.id })
        })?.id else { return }
        _ = updateComposeTabStoredOnly(tab, inWorkspaceID: workspaceID)
    }

    /// Workspace-qualified stored update. Preserve first-match lookup for duplicate IDs;
    /// dirty the workspace that was actually mutated rather than whichever workspace is active.
    @MainActor
    @discardableResult
    func updateComposeTabStoredOnly(_ tab: ComposeTabState, inWorkspaceID workspaceID: UUID) -> Bool {
        guard canPresentComposeTab(workspaceID: workspaceID, tabID: tab.id),
              let workspaceIndex = workspaces.firstIndex(where: { $0.id == workspaceID }),
              let tabIndex = workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == tab.id })
        else { return false }

        let previous = workspaces[workspaceIndex].composeTabs[tabIndex]
        // Selection equality alone must not discard session-identity or other content edits.
        guard previous != tab else { return true }
        var updatedTab = tab
        updatedTab.lastModified = Date()
        var replacement = workspaces[workspaceIndex]
        replacement.composeTabs[tabIndex] = updatedTab
        replacement.dateModified = Date()
        // The snapshot path's indexed identity proof is an optimization, not lookup authority:
        // ambiguous/unresolvable IDs still mutate the first match through generic maintenance.
        if workspaceIndexMap[workspaceID] == workspaceIndex,
           modelRoutingTabIndexes[workspaceID]?[tab.id] == tabIndex,
           previous.activeAgentSessionID == updatedTab.activeAgentSessionID
        {
            composeTabPresentationPublication = (workspaceID, [tab.id])
        }
        recordUnpublishedComposeTabEdit(updatedTab, replacing: previous, workspaceID: workspaceID)
        workspaces[workspaceIndex] = replacement
        // Synchronous publication subscribers can reorder or remove either owner.
        // Reacquire both identities; a removed target must not revise its former neighbor.
        if let storedWorkspaceIndex = workspaces.firstIndex(where: { $0.id == workspaceID }),
           let storedTabIndex = workspaces[storedWorkspaceIndex].composeTabs.firstIndex(where: { $0.id == tab.id })
        {
            recordSelectionRevisionIfChanged(
                workspaceIndex: storedWorkspaceIndex,
                tabIndex: storedTabIndex,
                oldSelection: previous.selection,
                newSelection: updatedTab.selection,
                reason: "updateComposeTabStoredOnly"
            )
        }

        // Important: do NOT call promptViewModel.loadComposeTabsFromWorkspace(...)
        // and do NOT publish snapshots here. We only persist the stored tab data.
        bumpStateVersion(for: workspaceID)
        return true
    }

    nonisolated static func rebasedStoredSelectionSlices(
        _ selection: StoredSelection,
        for fullPath: String,
        transform: ([LineRange]) -> [LineRange]
    ) -> StoredSelection? {
        guard let standardizedFullPath = StoredSelectionPathNormalization.standardizedPath(fullPath) else {
            return nil
        }

        let normalizedSlices = StoredSelectionPathNormalization.standardizedSlices(selection.slices)
        guard let existingRanges = normalizedSlices[standardizedFullPath] else {
            return nil
        }

        let nextRanges = SliceRangeMath.normalize(transform(existingRanges))
        var nextSlices = normalizedSlices
        if nextRanges.isEmpty {
            nextSlices.removeValue(forKey: standardizedFullPath)
        } else {
            nextSlices[standardizedFullPath] = nextRanges
        }

        guard nextSlices != selection.slices else { return nil }
        return StoredSelection(
            selectedPaths: selection.selectedPaths,
            manualCodemapPaths: selection.manualCodemapPaths,
            slices: nextSlices,
            codemapAutoEnabled: selection.codemapAutoEnabled
        )
    }

    nonisolated static func normalizedPresetPath(_ rawPath: String) -> String? {
        WorkspacePresetSelectionComparison.normalizedLegacyComparisonPath(rawPath)
    }

    nonisolated static func isPresetSelectionDirty(
        presetPaths: [String],
        selectionPaths: [(absolute: String, relative: String)]
    ) -> Bool {
        WorkspacePresetSelectionComparison.isDirty(
            presetPaths: presetPaths,
            selectionPaths: selectionPaths
        )
    }

    @MainActor
    func dropSlicesForFileAcrossTabs(fullPath: String) {
        rebaseSlicesForFileAcrossTabs(fullPath: fullPath) { _ in [] }
    }

    @MainActor
    func rebaseSlicesForFileAcrossTabs(
        fullPath: String,
        transform: ([LineRange]) -> [LineRange]
    ) {
        guard let workspaceID = activeWorkspaceID,
              let wi = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }

        let tabs = workspaces[wi].composeTabs
        guard !tabs.isEmpty else { return }

        for var tab in tabs {
            #if DEBUG
                MCPApplyEditsRebaseProbeRecorder.recordTabInspection(fullPath: fullPath)
            #endif
            guard !tab.selection.slices.isEmpty,
                  let nextSelection = Self.rebasedStoredSelectionSlices(tab.selection, for: fullPath, transform: transform)
            else { continue }

            tab.selection = nextSelection
            tab.lastModified = Date()
            #if DEBUG
                MCPApplyEditsRebaseProbeRecorder.recordTabWrite(fullPath: fullPath)
            #endif
            updateComposeTabStoredOnly(tab)
        }
    }

    @MainActor
    func rebaseSlicesForFileAcrossTabs(
        fullPath: String,
        asyncTransform: @Sendable (UUID, [LineRange]) async -> [LineRange]
    ) async {
        guard let standardizedFullPath = StoredSelectionPathNormalization.standardizedPath(fullPath),
              let workspaceID = activeWorkspaceID,
              let workspace = workspaces.first(where: { $0.id == workspaceID }) else { return }
        let targets = workspace.composeTabs.map {
            (identity: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: $0.id), fullPath: standardizedFullPath)
        }
        await rebaseSlicesForFilesAcrossTabs(targets: targets) { identity, _, ranges in
            await asyncTransform(identity.tabID, ranges)
        }
    }

    @MainActor
    func rebaseSlicesForFilesAcrossTabs(
        targets: [(identity: WorkspaceSelectionIdentity, fullPath: String)],
        asyncTransform: @Sendable (WorkspaceSelectionIdentity, String, [LineRange]) async -> [LineRange]
    ) async {
        var seen = Set<String>()
        for target in targets {
            guard let standardizedFullPath = StoredSelectionPathNormalization.standardizedPath(target.fullPath) else {
                continue
            }
            let dedupeKey = "\(target.identity.workspaceID.uuidString):\(target.identity.tabID.uuidString):\(standardizedFullPath)"
            guard seen.insert(dedupeKey).inserted else { continue }
            #if DEBUG
                MCPApplyEditsRebaseProbeRecorder.recordTabInspection(fullPath: standardizedFullPath)
            #endif
            for _ in 0 ..< 3 {
                guard let currentTab = composeTab(for: target.identity),
                      !currentTab.selection.slices.isEmpty
                else { break }
                let currentSlices = StoredSelectionPathNormalization.standardizedSlices(currentTab.selection.slices)
                guard let currentRanges = currentSlices[standardizedFullPath] else { break }

                let nextRanges = await SliceRangeMath.normalize(
                    asyncTransform(target.identity, standardizedFullPath, currentRanges)
                )
                guard var latestTab = composeTab(for: target.identity) else { break }
                let latestSlices = StoredSelectionPathNormalization.standardizedSlices(latestTab.selection.slices)
                guard let latestRanges = latestSlices[standardizedFullPath] else { break }
                guard latestRanges == currentRanges else { continue }

                var nextSlices = latestSlices
                if nextRanges.isEmpty {
                    nextSlices.removeValue(forKey: standardizedFullPath)
                } else {
                    nextSlices[standardizedFullPath] = nextRanges
                }
                guard nextSlices != latestTab.selection.slices else { break }

                let expectedSelection = latestTab.selection
                let nextSelection = StoredSelection(
                    selectedPaths: expectedSelection.selectedPaths,
                    manualCodemapPaths: expectedSelection.manualCodemapPaths,
                    slices: nextSlices,
                    codemapAutoEnabled: expectedSelection.codemapAutoEnabled
                )
                let persistedSelection: StoredSelection
                if let selectionCoordinator {
                    persistedSelection = await selectionCoordinator.persistSelection(
                        nextSelection,
                        for: target.identity,
                        source: .mcpTabContext,
                        mirrorToUIIfActive: true,
                        expectedCurrentSelection: expectedSelection
                    )
                } else {
                    latestTab.selection = nextSelection
                    latestTab.lastModified = Date()
                    persistedSelection = updateComposeTabStoredOnly(
                        latestTab,
                        inWorkspaceID: target.identity.workspaceID
                    ) ? nextSelection : expectedSelection
                }
                guard persistedSelection == nextSelection else { continue }
                #if DEBUG
                    MCPApplyEditsRebaseProbeRecorder.recordTabWrite(fullPath: standardizedFullPath)
                #endif
                break
            }
        }
    }
}
