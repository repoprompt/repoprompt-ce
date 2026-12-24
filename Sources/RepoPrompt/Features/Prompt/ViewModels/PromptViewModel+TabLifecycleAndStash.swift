import Combine
import Foundation
import RepoPromptAIContracts
import RepoPromptCodeMapCore
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

extension PromptViewModel {
    @MainActor
    func removeComposeTabs(
        withIDs ids: Set<UUID>,
        preferredActiveID: UUID? = nil,
        reason: ComposeTabRemovalReason = .close,
        expandCascade: Bool = true,
        isMutationContextCurrent: (@MainActor () -> Bool)? = nil,
        postPreflightValidation: (@MainActor () -> Bool)? = nil,
        validateBeforeRequiredSave: (@MainActor () async -> Bool)? = nil,
        validateOnly: Bool = false,
        onProjectionRemovalCommitted: ComposeTabsProjectionRemovalCallback? = nil,
        detachProjectionOnly: (() -> Bool)? = nil
    ) async -> ComposeTabMutationReport {
        guard !ids.isEmpty else {
            return ComposeTabMutationReport(noOpReasons: [reason])
        }
        guard
            let manager = workspaceManager,
            let workspace = manager.activeWorkspace,
            let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
        else {
            return ComposeTabMutationReport(rejections: [ComposeTabMutationRejection(
                kind: reason,
                reason: .workspaceUnavailable,
                tabID: nil,
                message: "The active workspace is unavailable."
            )])
        }
        var report = ComposeTabMutationReport()

        func rejection(_ rejectionReason: ComposeTabMutationRejectionReason, message: String) -> ComposeTabMutationReport {
            ComposeTabMutationReport(rejections: [ComposeTabMutationRejection(
                kind: reason,
                reason: rejectionReason,
                tabID: nil,
                message: message
            )])
        }

        let mutationContextIsCurrent: @MainActor @Sendable () -> Bool = {
            manager.activeWorkspace?.id == workspace.id
                && manager.workspaces.indices.contains(index)
                && manager.workspaces[index].id == workspace.id
                && (isMutationContextCurrent?() ?? true)
        }

        guard mutationContextIsCurrent() else {
            return rejection(.mutationContextChanged, message: "The workspace or selection changed before removal.")
        }
        let initiallyPresentRequestedIDs = ids.intersection(Set(manager.workspaces[index].composeTabs.map(\.id)))
        guard initiallyPresentRequestedIDs == ids else {
            return rejection(
                .mutationContextChanged,
                message: "A requested active chat is no longer available."
            )
        }
        var resolvedIDs = ids
        var archivedTargetsToDelete: Set<ArchivedTabMutationTarget> = []
        if expandCascade, let composeTabCascadeResolver {
            let cascadePlan = await composeTabCascadeResolver(ids, reason)
            guard mutationContextIsCurrent() else {
                return rejection(.mutationContextChanged, message: "The workspace or selection changed during cascade resolution.")
            }
            resolvedIDs.formUnion(cascadePlan.composeTabIDs)
            if reason == .close {
                archivedTargetsToDelete.formUnion(cascadePlan.archivedTargets)
            }
        }
        let currentRequestedIDs = ids.intersection(Set(manager.workspaces[index].composeTabs.map(\.id)))
        guard currentRequestedIDs == initiallyPresentRequestedIDs else {
            return rejection(
                .mutationContextChanged,
                message: "The requested active tab targets changed during cascade resolution."
            )
        }
        if !archivedTargetsToDelete.isEmpty {
            let tabIDByStashedID = Dictionary(
                uniqueKeysWithValues: manager.workspaces[index].stashedTabs.map { ($0.id, $0.tab.id) }
            )
            guard archivedTargetsToDelete.allSatisfy({
                tabIDByStashedID[$0.stashedTabID] == $0.tabID
            }) else {
                return rejection(
                    .mutationContextChanged,
                    message: "An archived cascade target changed during resolution."
                )
            }
        }

        // Freeze the exact target membership before required persistence begins
        var tabs = manager.workspaces[index].composeTabs
        var tabsBeforeClose = tabs
        var originalCount = tabs.count
        let tabsBeingClosed = resolvedIDs.intersection(Set(tabs.map(\.id)))
        guard !tabsBeingClosed.isEmpty else {
            report.noOpReasons.insert(reason)
            if reason == .close, expandCascade, !archivedTargetsToDelete.isEmpty {
                await report.merge(deleteResolvedStashedTabs(
                    targets: archivedTargetsToDelete,
                    isMutationContextCurrent: mutationContextIsCurrent,
                    onProjectionRemovalCommitted: onProjectionRemovalCommitted
                ))
            }
            return report
        }

        // Validate asynchronous authority before required persistence. Its final save claim must
        // remain current through the remaining synchronous commit checks.
        if let validateBeforeRequiredSave, await !validateBeforeRequiredSave() {
            return rejection(.mutationContextChanged, message: "Authority changed before required persistence.")
        }
        // Required persistence must succeed before any runtime teardown or projection mutation.
        guard mutationContextIsCurrent(),
              tabsBeingClosed.allSatisfy({ manager.canPresentComposeTab(workspaceID: workspace.id, tabID: $0) })
        else {
            return rejection(.mutationContextChanged, message: "The workspace or selection changed before preflight.")
        }
        if detachProjectionOnly == nil {
            let preflightProof: (@MainActor @Sendable () -> Bool)? = validateBeforeRequiredSave == nil ? nil : mutationContextIsCurrent
            let preflight = await Self.$exactRemovalPreflightProof.withValue(preflightProof) {
                await runComposeTabsRemovalPreflight(tabsBeingClosed, reason: reason, workspaceID: workspace.id)
            }
            switch preflight {
            case .proceed:
                break
            case let .abort(failure):
                logComposeTabRemovalAbort(failure)
                return ComposeTabMutationReport(rejections: [ComposeTabMutationRejection(
                    kind: reason,
                    reason: .requiredSessionPreflight,
                    tabID: failure.tabID,
                    message: failure.message
                )])
            }
        }
        guard mutationContextIsCurrent() else {
            return rejection(.mutationContextChanged, message: "The workspace or selection changed during preflight.")
        }
        if expandCascade, composeTabCascadeResolver != nil {
            guard let agentSessionCascadeSnapshotResolver else {
                return rejection(.mutationContextChanged, message: "Related chat verification is unavailable.")
            }
            let freshCascadePlan = agentSessionCascadeSnapshotResolver(ids, [], reason)
            let freshResolvedIDs = ids.union(freshCascadePlan.composeTabIDs)
            let freshArchivedTargets = reason == .close ? freshCascadePlan.archivedTargets : []
            guard freshResolvedIDs == resolvedIDs,
                  freshArchivedTargets == archivedTargetsToDelete
            else {
                return rejection(
                    .mutationContextChanged,
                    message: "The related chat set changed during required persistence."
                )
            }
        }
        if let postPreflightValidation {
            guard postPreflightValidation() else {
                return rejection(
                    .mutationContextChanged,
                    message: "The related chat set changed during required persistence."
                )
            }
        }
        guard mutationContextIsCurrent() else {
            return rejection(.mutationContextChanged, message: "The workspace or selection changed after cascade verification.")
        }
        tabs = manager.workspaces[index].composeTabs
        tabsBeforeClose = tabs
        originalCount = tabs.count
        let freshTargets = resolvedIDs.intersection(Set(tabs.map(\.id)))
        guard freshTargets == tabsBeingClosed,
              freshTargets.allSatisfy({ manager.canPresentComposeTab(workspaceID: workspace.id, tabID: $0) })
        else {
            return rejection(
                .mutationContextChanged,
                message: "The active tab targets changed during preflight."
            )
        }
        // Validation-only callers stop here: the required flush and every CAS re-check ran, but no
        // tab, stashed-row, binding, or listener state has been touched.
        if validateOnly { return report }
        let fallbackActiveID: UUID? = {
            guard let previousActiveID = manager.workspaces[index].activeComposeTabID,
                  tabsBeingClosed.contains(previousActiveID) else { return nil }
            return adjacentTabID(afterClosing: previousActiveID, tabs: tabsBeforeClose, closingIDs: tabsBeingClosed)
        }()
        // Projection-only recovery already flushed and validated the exact snapshot.
        // A second notification here could change the tab after final validation.
        if reason == .stash, detachProjectionOnly == nil,
           let activeID = manager.workspaces[index].activeComposeTabID,
           tabsBeingClosed.contains(activeID)
        {
            flushAndSnapshotActiveTab(in: manager, workspaceIndex: index)
        }
        var stashedTabs = manager.workspaces[index].stashedTabs
        var newStashIDs: [UUID: UUID] = [:]
        if reason == .stash {
            let refreshedTabs = manager.workspaces[index].composeTabs
            for tabID in tabsBeingClosed {
                guard let refreshedTab = refreshedTabs.first(where: { $0.id == tabID }) else { continue }
                let stashedTab = StashedTab(tab: refreshedTab)
                newStashIDs[tabID] = stashedTab.id
                if let existingIndex = stashedTabs.firstIndex(where: { $0.tab.id == tabID }) {
                    stashedTabs[existingIndex] = stashedTab
                } else {
                    stashedTabs.append(stashedTab)
                }
            }
            tabs = refreshedTabs
        }

        tabs.removeAll { resolvedIDs.contains($0.id) }
        guard tabs.count != originalCount else {
            report.noOpReasons.insert(reason)
            if reason == .close, expandCascade, !archivedTargetsToDelete.isEmpty {
                await report.merge(deleteResolvedStashedTabs(
                    targets: archivedTargetsToDelete,
                    isMutationContextCurrent: mutationContextIsCurrent,
                    onProjectionRemovalCommitted: onProjectionRemovalCommitted
                ))
            }
            return report
        }
        let previousActiveID = manager.workspaces[index].activeComposeTabID
        let removalDocument = detachProjectionOnly == nil ? nil : manager.qualifiedUnavailableTabDocument(for: workspace)
        // Publish the active/stashed transition once through the workspace owner. The retained
        // catalog can be large; unrelated carrier positions are unchanged by this local edit.
        guard manager.replaceComposeTabCarriers(
            workspaceID: workspace.id, composeTabs: tabs, stashedTabs: stashedTabs
        ) else {
            return rejection(.mutationContextChanged, message: "The workspace changed before tab removal.")
        }
        report.removedComposeTabIDs.formUnion(tabsBeingClosed)
        if let detachProjectionOnly, !detachProjectionOnly() {
            report.cleanupIssues.append(contentsOf: tabsBeingClosed.map {
                ComposeTabPostRemovalIssue(tabID: $0, reason: reason, message: "The tab owner changed during removal.")
            })
            return report
        }
        report.stashIDsByComposeTabID = newStashIDs
        subtractDirtyTabIDs(resolvedIDs)
        // Detach the committed stash's runtime before listeners or activation can restore it.
        let settleExactStash: ExactStashSettlement? = if reason == .stash, validateBeforeRequiredSave != nil {
            composeTabsRemovalPreflight?.prepareExactStash?(
                Dictionary(uniqueKeysWithValues: stashedTabs.filter { newStashIDs[$0.tab.id] == $0.id }.map { ($0.tab.id, $0.tab.activeAgentSessionID) }),
                workspace.id
            )
        } else {
            nil
        }

        func currentRemovalOwner() -> (index: Int, workspace: WorkspaceModel)? {
            guard manager.activeWorkspaceID == workspace.id else { return nil }
            guard let owner = manager.composeTabCarrierWorkspace(workspaceID: workspace.id) else { return nil }
            if detachProjectionOnly != nil {
                let expectedStashes = stashedTabs.filter { tabsBeingClosed.contains($0.tab.id) }
                guard AgentSavedSessionTargetLoader.sameStorage(workspace, owner.workspace),
                      let removalDocument, removalDocument == manager.qualifiedUnavailableTabDocument(for: owner.workspace),
                      !owner.workspace.composeTabs.contains(where: { tabsBeingClosed.contains($0.id) }),
                      owner.workspace.stashedTabs.filter({ tabsBeingClosed.contains($0.tab.id) }) == expectedStashes
                else { return nil }
            }
            return owner
        }
        func supersededContinuation() async -> ComposeTabMutationReport {
            if let settleExactStash { await report.cleanupIssues.append(contentsOf: settleExactStash()) }
            // The removal publication already happened. Preserve that receipt while refusing
            // to apply selection or editor state through a replacement owner.
            report.cleanupIssues.append(contentsOf: tabsBeingClosed.map {
                ComposeTabPostRemovalIssue(tabID: $0, reason: reason, message: "The workspace changed after tab removal.")
            })
            return report
        }
        guard let published = currentRemovalOwner(),
              published.workspace.composeTabs == tabs, published.workspace.stashedTabs == stashedTabs,
              published.workspace.activeComposeTabID == previousActiveID
        else { return await supersededContinuation() }
        // A workspace subscriber can have edited the outgoing prompt during publication.
        // The tab is already detached, but do not replace the editor or capture a successor save.
        var activationBlockedByPrompt = false
        func preservesOutgoingPrompt() -> Bool {
            if detachProjectionOnly != nil, previousActiveID.map(tabsBeingClosed.contains) == true, !promptText.isEmpty {
                activationBlockedByPrompt = true
            }
            return !activationBlockedByPrompt
        }
        guard preservesOutgoingPrompt() else { return await supersededContinuation() }
        let presentableTabs = tabs.filter { manager.canPresentComposeTab(workspaceID: workspace.id, tabID: $0.id) }
        if presentableTabs.isEmpty,
           let blankTab = appendStoredReplacementBlankComposeTabIfNeeded(manager: manager, workspaceIndex: published.index)
        {
            await applyReplacementBlankComposeTab(blankTab, manager: manager, workspaceID: workspace.id, shouldApplyLiveContext: preservesOutgoingPrompt)
            guard !activationBlockedByPrompt, let current = currentRemovalOwner() else { return await supersededContinuation() }
            loadComposeTabsFromWorkspace(current.workspace)
            onProjectionRemovalCommitted?(tabsBeingClosed)
            #if DEBUG
                for tabID in tabsBeingClosed {
                    perfRecorder.markSidebarDeleteVisibleRemoved(
                        tabID: tabID,
                        source: "PromptViewModel.closeComposeTabs.currentComposeTabs",
                        fields: ["reason": String(describing: reason)]
                    )
                }
            #endif
            manager.markWorkspaceDirty()
            manager.pollAndSaveState()
            if detachProjectionOnly != nil {
                return report
            }
            await report.cleanupIssues.append(contentsOf: runPostProjectionComposeTabCleanup(
                tabsBeingClosed,
                reason: reason,
                workspaceID: workspace.id,
                expectedStashIDs: reason == .stash && validateBeforeRequiredSave != nil ? newStashIDs : nil
            ))
            if let settleExactStash { await report.cleanupIssues.append(contentsOf: settleExactStash()) }
            if reason == .close, expandCascade, !archivedTargetsToDelete.isEmpty {
                await report.merge(deleteResolvedStashedTabs(
                    targets: archivedTargetsToDelete,
                    isMutationContextCurrent: mutationContextIsCurrent,
                    onProjectionRemovalCommitted: onProjectionRemovalCommitted
                ))
            }
            return report
        }

        var newActiveID = previousActiveID
        if let preferred = preferredActiveID, presentableTabs.contains(where: { $0.id == preferred }) {
            newActiveID = preferred
        } else if let previousActiveID, resolvedIDs.contains(previousActiveID) {
            if let fallbackActiveID, presentableTabs.contains(where: { $0.id == fallbackActiveID }) {
                newActiveID = fallbackActiveID
            } else {
                newActiveID = presentableTabs.last?.id
            }
        } else if newActiveID == nil {
            newActiveID = presentableTabs.first?.id
        }

        if newActiveID != previousActiveID,
           let newActiveID,
           let tab = tabs.first(where: { $0.id == newActiveID })
        {
            await withComposeTabActivationSnapshotSuspended(targetTabID: newActiveID, manager: manager) {
                guard manager.updateActiveComposeTabSelection(workspaceID: workspace.id, activeComposeTabID: newActiveID),
                      preservesOutgoingPrompt(),
                      currentRemovalOwner()?.workspace.activeComposeTabID == newActiveID,
                      manager.modelRoutingTab(workspaceID: workspace.id, tabID: newActiveID) == tab
                else { return }
                setActiveComposeTabID(newActiveID)
                await withComposeTabSwitching(targetTabID: newActiveID) {
                    guard preservesOutgoingPrompt(),
                          currentRemovalOwner()?.workspace.activeComposeTabID == newActiveID,
                          manager.modelRoutingTab(workspaceID: workspace.id, tabID: newActiveID) == tab
                    else { return }
                    await manager.applyComposeTabState(tab)
                }
            }
        } else if manager.updateActiveComposeTabSelection(workspaceID: workspace.id, activeComposeTabID: newActiveID),
                  let selected = currentRemovalOwner(), selected.workspace.activeComposeTabID == newActiveID
        {
            setActiveComposeTabID(newActiveID)
        }

        guard !activationBlockedByPrompt, let current = currentRemovalOwner() else { return await supersededContinuation() }
        loadComposeTabsFromWorkspace(current.workspace)
        onProjectionRemovalCommitted?(tabsBeingClosed)
        #if DEBUG
            for tabID in tabsBeingClosed {
                perfRecorder.markSidebarDeleteVisibleRemoved(
                    tabID: tabID,
                    source: "PromptViewModel.closeComposeTabs.currentComposeTabs",
                    fields: ["reason": String(describing: reason)]
                )
            }
        #endif
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
        if detachProjectionOnly != nil {
            return report
        }
        await report.cleanupIssues.append(contentsOf: runPostProjectionComposeTabCleanup(
            tabsBeingClosed,
            reason: reason,
            workspaceID: workspace.id,
            expectedStashIDs: reason == .stash && validateBeforeRequiredSave != nil ? newStashIDs : nil
        ))
        if let settleExactStash { await report.cleanupIssues.append(contentsOf: settleExactStash()) }
        if reason == .close, expandCascade, !archivedTargetsToDelete.isEmpty {
            await report.merge(deleteResolvedStashedTabs(
                targets: archivedTargetsToDelete,
                isMutationContextCurrent: mutationContextIsCurrent,
                onProjectionRemovalCommitted: onProjectionRemovalCommitted
            ))
        }
        return report
    }

    @MainActor
    func cleanupMCPStateForClosingTabs(
        _ tabIDs: Set<UUID>, includeTabWideRunCleanup: Bool, isCurrent: (UUID) -> Bool
    ) async {
        guard !tabIDs.isEmpty, let purgeMCPContext = resolveClosedTabMCPContextPurge?() else { return }

        for tabID in tabIDs where isCurrent(tabID) {
            purgeMCPContext(tabID)
            // Identity-checked stash cleanup leaves run routing to the Agent removal listener, which
            // has the original run ID. A later network-actor tab sweep could catch a restored route.
            if includeTabWideRunCleanup {
                await ServerNetworkManager.shared.cleanupRunRoutingState(forTabID: tabID, windowID: windowID)
            }
        }
    }

    func adjacentTabID(afterClosing activeID: UUID, tabs: [ComposeTabState], closingIDs: Set<UUID>) -> UUID? {
        guard let activeIndex = tabs.firstIndex(where: { $0.id == activeID }) else { return nil }
        if activeIndex + 1 < tabs.count {
            for index in (activeIndex + 1) ..< tabs.count {
                let candidate = tabs[index].id
                if !closingIDs.contains(candidate) {
                    return candidate
                }
            }
        }
        if activeIndex > 0 {
            for index in stride(from: activeIndex - 1, through: 0, by: -1) {
                let candidate = tabs[index].id
                if !closingIDs.contains(candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    @discardableResult
    @MainActor
    func appendStoredReplacementBlankComposeTabIfNeeded(
        manager: WorkspaceManagerViewModel,
        workspaceIndex: Int
    ) -> ComposeTabState? {
        let workspace = manager.workspaces[workspaceIndex]
        guard !workspace.composeTabs.contains(where: { manager.canPresentComposeTab(workspaceID: workspace.id, tabID: $0.id) })
        else { return nil }
        guard let blankTab = makeComposeTab(
            for: .blank,
            explicitName: nil,
            workspaceIndex: workspaceIndex,
            manager: manager
        ) else { return nil }
        guard manager.replaceComposeTabCarriers(
            workspaceID: workspace.id, composeTabs: workspace.composeTabs + [blankTab], stashedTabs: workspace.stashedTabs
        ), manager.activeWorkspaceID == workspace.id,
        manager.modelRoutingTab(workspaceID: workspace.id, tabID: blankTab.id) == blankTab,
        manager.updateActiveComposeTabSelection(workspaceID: workspace.id, activeComposeTabID: blankTab.id),
        manager.composeTabCarrierWorkspace(workspaceID: workspace.id)?.workspace.activeComposeTabID == blankTab.id,
        manager.modelRoutingTab(workspaceID: workspace.id, tabID: blankTab.id) == blankTab
        else { return nil }
        removeDirtyTabID(blankTab.id)
        return blankTab
    }

    @MainActor
    func applyReplacementBlankComposeTab(
        _ blankTab: ComposeTabState,
        manager: WorkspaceManagerViewModel,
        workspaceID: UUID,
        shouldApplyLiveContext: () -> Bool = { true }
    ) async {
        await withComposeTabActivationSnapshotSuspended(targetTabID: blankTab.id, manager: manager) {
            guard shouldApplyLiveContext(), manager.activeWorkspaceID == workspaceID,
                  manager.composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace.activeComposeTabID == blankTab.id,
                  manager.modelRoutingTab(workspaceID: workspaceID, tabID: blankTab.id) == blankTab
            else { return }
            setActiveComposeTabID(blankTab.id)
            await withComposeTabSwitching(targetTabID: blankTab.id) {
                guard shouldApplyLiveContext(), manager.activeWorkspaceID == workspaceID,
                      manager.composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace.activeComposeTabID == blankTab.id,
                      manager.modelRoutingTab(workspaceID: workspaceID, tabID: blankTab.id) == blankTab
                else { return }
                await manager.applyComposeTabState(blankTab)
            }
        }
    }

    /// Deletes git diff snapshots associated with closing tabs (fire-and-forget to avoid UI blocking).
    /// Uses a single batch scan instead of per-tab scans for efficiency.
    @MainActor
    func deleteGitDataForClosingTabs(tabIDs: Set<UUID>) {
        guard !tabIDs.isEmpty,
              let manager = workspaceManager,
              let workspace = manager.activeWorkspace else { return }

        let workspaceDir = manager.workspaceDirectory(for: workspace)

        // Run cleanup in background with a single batch scan
        Task(priority: .utility) {
            await GitDiffDataMaintenance.shared.deleteSnapshotsForTabs(
                workspaceDirectory: workspaceDir,
                tabIDs: tabIDs
            )
        }
    }

    @MainActor
    func moveComposeTab(from sourceIndex: Int, to destinationIndex: Int) async {
        guard
            let manager = workspaceManager,
            let workspace = manager.activeWorkspace,
            let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
        else { return }
        var tabs = manager.workspaces[index].composeTabs
        guard tabs.indices.contains(sourceIndex) else { return }
        let clamped = max(0, min(destinationIndex, tabs.count - 1))
        let item = tabs.remove(at: sourceIndex)
        tabs.insert(item, at: clamped)
        manager.workspaces[index].composeTabs = tabs
        refreshComposeTabsFromWorkspace(manager.workspaces[index])
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
    }

    @MainActor
    func closeActiveComposeTabIfPossible() async {
        guard let activeID = activeComposeTabID else { return }
        await closeComposeTab(activeID)
    }

    @MainActor
    func closeAllComposeTabs() async {
        guard
            let manager = workspaceManager,
            let workspace = manager.activeWorkspace,
            let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
        else { return }
        let ids = Set(manager.workspaces[index].composeTabs.map(\.id))
        guard !ids.isEmpty else { return }
        await removeComposeTabs(withIDs: ids)
    }

    @MainActor
    func stashAllComposeTabs() async {
        guard
            let manager = workspaceManager,
            let workspace = manager.activeWorkspace,
            let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
        else { return }

        let ids = Set(manager.workspaces[index].composeTabs.map(\.id))
        guard !ids.isEmpty else { return }

        await removeComposeTabs(withIDs: ids, reason: .stash)
    }

    // MARK: - Stashed Tabs

    @discardableResult
    @MainActor
    func stashTab(
        _ id: UUID,
        isMutationContextCurrent: (@MainActor () -> Bool)? = nil
    ) async -> ComposeTabMutationReport {
        await stashComposeTabs(
            withIDs: [id],
            isMutationContextCurrent: isMutationContextCurrent
        )
    }

    @MainActor
    func restoreStashedComposeTab(containingTabID tabID: UUID) async -> ComposeTabState? {
        guard let manager = workspaceManager else { return nil }
        if manager.composeTab(with: tabID) != nil {
            await switchComposeTab(tabID)
            return manager.composeTab(with: tabID)
        }
        guard let stashedTab = manager.activeWorkspace?.stashedTabs.first(where: { $0.tab.id == tabID }) else {
            return nil
        }
        await unstashTab(stashedTab.id)
        return manager.composeTab(with: tabID)
    }

    @MainActor
    func unstashTab(_ stashedTabID: UUID) async {
        guard
            let manager = workspaceManager,
            let workspace = manager.activeWorkspace,
            let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
        else { return }

        // Find the stashed tab
        guard let stashIndex = manager.workspaces[index].stashedTabs.firstIndex(where: { $0.id == stashedTabID }) else { return }

        // Flush and snapshot current state before switching
        flushAndSnapshotActiveTab(in: manager, workspaceIndex: index)

        let stashedTab = manager.workspaces[index].stashedTabs[stashIndex]
        var restoredTab = stashedTab.tab
        guard !manager.workspaces[index].composeTabs.contains(where: { $0.id == restoredTab.id }) else {
            return
        }
        restoredTab.lastModified = Date()

        // Remove from stashed tabs
        manager.workspaces[index].stashedTabs.remove(at: stashIndex)

        // Add to compose tabs
        manager.workspaces[index].composeTabs.append(restoredTab)
        manager.workspaces[index].dateModified = Date()
        setCurrentStashedTabs(manager.workspaces[index].stashedTabs)

        // Switch to the restored tab
        await switchComposeTab(restoredTab.id)

        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
    }

    @discardableResult
    @MainActor
    func deleteStashedTab(_ stashedTabID: UUID) async -> ComposeTabMutationReport {
        await deleteStashedTabs(withIDs: [stashedTabID])
    }

    @discardableResult
    @MainActor
    func deleteStashedTabs(
        withIDs stashedTabIDs: Set<UUID>,
        isMutationContextCurrent: (@MainActor () -> Bool)? = nil
    ) async -> ComposeTabMutationReport {
        guard !stashedTabIDs.isEmpty else {
            return ComposeTabMutationReport(noOpReasons: [.deleteStashed])
        }
        guard let stashedTabs = workspaceManager?.activeWorkspace?.stashedTabs else {
            return ComposeTabMutationReport(rejections: [ComposeTabMutationRejection(
                kind: .deleteStashed,
                reason: .workspaceUnavailable,
                tabID: nil,
                message: "The active workspace is unavailable."
            )])
        }
        let targets = Set(stashedTabs.compactMap { stashedTab -> ArchivedTabMutationTarget? in
            guard stashedTabIDs.contains(stashedTab.id) else { return nil }
            return ArchivedTabMutationTarget(stashedTabID: stashedTab.id, tabID: stashedTab.tab.id)
        })
        let resolvedStashedTabIDs = Set(targets.map(\.stashedTabID))
        guard resolvedStashedTabIDs == stashedTabIDs else {
            return ComposeTabMutationReport(rejections: [ComposeTabMutationRejection(
                kind: .deleteStashed,
                reason: .mutationContextChanged,
                tabID: nil,
                message: "A requested archived chat is no longer available."
            )])
        }
        return await deleteComposeAndStashedTabs(
            composeTabIDs: [],
            archivedTargets: targets,
            isMutationContextCurrent: isMutationContextCurrent
        )
    }

    @MainActor
    func deleteResolvedStashedTabs(
        targets: Set<ArchivedTabMutationTarget>,
        isMutationContextCurrent: (@MainActor () -> Bool)?,
        onProjectionRemovalCommitted: ComposeTabsProjectionRemovalCallback? = nil
    ) async -> ComposeTabMutationReport {
        guard !targets.isEmpty else {
            return ComposeTabMutationReport(noOpReasons: [.deleteStashed])
        }
        let stashedTabIDs = Set(targets.map(\.stashedTabID))
        let expectedTabIDByStashedID = Dictionary(uniqueKeysWithValues: targets.map { ($0.stashedTabID, $0.tabID) })
        guard
            let manager = workspaceManager,
            let workspace = manager.activeWorkspace,
            let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
        else {
            return ComposeTabMutationReport(rejections: [ComposeTabMutationRejection(
                kind: .deleteStashed,
                reason: .workspaceUnavailable,
                tabID: nil,
                message: "The active workspace is unavailable."
            )])
        }
        func mutationOwnerIsCurrent() -> Bool {
            manager.activeWorkspace?.id == workspace.id
                && manager.workspaces.indices.contains(index)
                && manager.workspaces[index].id == workspace.id
        }

        func mutationContextIsCurrent() -> Bool {
            mutationOwnerIsCurrent() && (isMutationContextCurrent?() ?? true)
        }

        func contextRejection(_ message: String) -> ComposeTabMutationReport {
            ComposeTabMutationReport(rejections: [ComposeTabMutationRejection(
                kind: .deleteStashed,
                reason: .mutationContextChanged,
                tabID: nil,
                message: message
            )])
        }

        guard mutationContextIsCurrent() else {
            return contextRejection("The workspace or selection changed before archived deletion.")
        }
        var report = ComposeTabMutationReport()
        let currentStashedTabs = manager.workspaces[index].stashedTabs
        let currentTabIDByStashedID = Dictionary(uniqueKeysWithValues: currentStashedTabs.map { ($0.id, $0.tab.id) })
        guard expectedTabIDByStashedID.allSatisfy({ currentTabIDByStashedID[$0.key] == $0.value }) else {
            return contextRejection("A targeted archived chat changed before preflight.")
        }
        let stashedTabsToDelete = currentStashedTabs.filter { stashedTabIDs.contains($0.id) }
        let tabIDs = Set(stashedTabsToDelete.map(\.tab.id))
        switch await runComposeTabsRemovalPreflight(
            tabIDs,
            reason: .deleteStashed,
            workspaceID: workspace.id
        ) {
        case .proceed:
            break
        case let .abort(failure):
            logComposeTabRemovalAbort(failure)
            report.rejections.append(ComposeTabMutationRejection(
                kind: .deleteStashed,
                reason: .requiredSessionPreflight,
                tabID: failure.tabID,
                message: failure.message
            ))
            return report
        }
        guard mutationContextIsCurrent() else {
            report.merge(contextRejection("The workspace or selection changed during archived preflight."))
            return report
        }
        let freshStashedTabs = manager.workspaces[index].stashedTabs
        let freshTabIDByStashedID = Dictionary(uniqueKeysWithValues: freshStashedTabs.map { ($0.id, $0.tab.id) })
        guard expectedTabIDByStashedID.allSatisfy({ freshTabIDByStashedID[$0.key] == $0.value }) else {
            report.merge(contextRejection("A targeted archived chat changed during preflight."))
            return report
        }
        if stashedTabCascadeResolver != nil {
            guard let agentSessionCascadeSnapshotResolver else {
                report.merge(contextRejection("Related chat verification is unavailable."))
                return report
            }
            let freshCascadePlan = agentSessionCascadeSnapshotResolver([], targets, .deleteStashed)
            guard freshCascadePlan.composeTabIDs.isEmpty,
                  targets.union(freshCascadePlan.archivedTargets) == targets
            else {
                report.merge(contextRejection("The related chat set changed during required persistence."))
                return report
            }
        }
        manager.workspaces[index].stashedTabs = freshStashedTabs.filter { !stashedTabIDs.contains($0.id) }
        refreshComposeTabsFromWorkspace(manager.workspaces[index])
        onProjectionRemovalCommitted?(tabIDs)
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
        report.removedStashedTabIDs.formUnion(stashedTabsToDelete.map(\.id))
        await report.cleanupIssues.append(contentsOf: runPostProjectionComposeTabCleanup(
            tabIDs,
            reason: .deleteStashed,
            workspaceID: workspace.id
        ))
        return report
    }

    @MainActor
    func clearStashedTabs() async {
        await deleteStashedTabs(withIDs: Set(currentStashedTabs.map(\.id)))
    }

    func loadStashedTabsFromWorkspace(_ workspace: WorkspaceModel) {
        setCurrentStashedTabs(workspace.stashedTabs)
        guard sidebarWorkspaceSnapshot?.workspaceID == workspace.id else {
            setSidebarWorkspaceSnapshot(nil)
            return
        }
        setSidebarWorkspaceSnapshot(SidebarWorkspaceSnapshot(
            workspaceID: workspace.id,
            composeTabs: currentComposeTabs,
            stashedTabs: workspace.stashedTabs
        ))
    }

    @MainActor
    func sortedStashedTabs(searchText: String? = nil) -> [StashedTab] {
        let trimmedSearch = searchText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return currentStashedTabs
            .filter { stashed in
                guard !trimmedSearch.isEmpty else { return true }
                return stashed.tab.name.localizedCaseInsensitiveContains(trimmedSearch)
            }
            .sorted { lhs, rhs in
                if lhs.tab.isPinned != rhs.tab.isPinned {
                    return lhs.tab.isPinned && !rhs.tab.isPinned
                }
                if lhs.stashedAt != rhs.stashedAt {
                    return lhs.stashedAt > rhs.stashedAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
    }

    @discardableResult
    @MainActor
    func setComposeTabsPinned(
        _ pinned: Bool,
        for tabIDs: Set<UUID>,
        isMutationContextCurrent: (@MainActor () -> Bool)? = nil
    ) -> ComposeTabPinMutationReport {
        guard let manager = workspaceManager, let workspace = manager.activeWorkspace,
              isMutationContextCurrent?() ?? true,
              tabIDs.allSatisfy({ manager.modelRoutingTab(workspaceID: workspace.id, tabID: $0) != nil })
        else { return ComposeTabPinMutationReport(updatedTabIDs: [], contextRejected: true) }
        let updatedTabIDs = manager.updateComposeTabPresentation(workspaceID: workspace.id, tabIDs: tabIDs) { _, tab in
            guard tab.isPinned != pinned else { return }
            tab.isPinned = pinned
            if !pinned { tab.pinnedOrder = nil }
        }
        guard !updatedTabIDs.isEmpty else {
            return ComposeTabPinMutationReport(updatedTabIDs: [], contextRejected: false)
        }
        if let current = manager.activeWorkspace { refreshComposeTabsFromWorkspace(current) }
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
        return ComposeTabPinMutationReport(updatedTabIDs: updatedTabIDs, contextRejected: false)
    }

    /// Assigns an explicit order to the supplied pinned tabs in one workspace mutation.
    /// The caller validates the complete Agent-session pin set before invoking this method.
    @discardableResult
    @MainActor
    func setPinnedComposeTabOrder(
        _ orderedTabIDs: [UUID],
        workspaceID: UUID
    ) -> Bool {
        guard let manager = workspaceManager,
              let workspace = manager.activeWorkspace,
              workspace.id == workspaceID,
              let index = manager.workspaces.firstIndex(where: { $0.id == workspaceID }),
              Set(orderedTabIDs).count == orderedTabIDs.count,
              orderedTabIDs.allSatisfy({ manager.canPresentComposeTab(workspaceID: workspaceID, tabID: $0) })
        else { return false }

        let rankByTabID = Dictionary(uniqueKeysWithValues: orderedTabIDs.enumerated().map { ($0.element, $0.offset) })
        let pinnedIDs = Set(manager.workspaces[index].composeTabs.filter(\.isPinned).map(\.id))
        guard Set(orderedTabIDs).isSubset(of: pinnedIDs) else { return false }

        let changed = manager.updateComposeTabPresentation(workspaceID: workspaceID, tabIDs: Set(orderedTabIDs)) { id, tab in
            tab.pinnedOrder = rankByTabID[id]
        }
        guard !changed.isEmpty else { return true }
        refreshComposeTabsFromWorkspace(manager.workspaces[index])
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
        return true
    }

    @MainActor
    func setComposeTabPinned(_ pinned: Bool, for tabID: UUID) {
        setComposeTabsPinned(pinned, for: [tabID])
    }

    @MainActor
    func toggleComposeTabPinned(_ tabID: UUID) {
        guard let tab = currentComposeTabs.first(where: { $0.id == tabID }) else { return }
        setComposeTabPinned(!tab.isPinned, for: tabID)
    }

    /// Sets (or clears, with nil) the sidebar colour of one active-workspace tab. Presentation-only:
    /// it does not touch `lastModified`, so colouring a chat never reorders the sidebar.
    @discardableResult
    @MainActor
    func setComposeTabColor(_ color: WorkspaceColor?, for tabID: UUID) -> Bool {
        guard let manager = workspaceManager, let workspace = manager.activeWorkspace,
              manager.canPresentComposeTab(workspaceID: workspace.id, tabID: tabID),
              let current = manager.modelRoutingTab(workspaceID: workspace.id, tabID: tabID)
        else { return false }
        guard current.color != color?.rawValue else { return true }
        let changed = manager.updateComposeTabPresentation(workspaceID: workspace.id, tabIDs: [tabID]) { _, tab in
            tab.color = color?.rawValue
        }
        guard changed.contains(tabID) else { return false }
        if let current = manager.activeWorkspace { refreshComposeTabsFromWorkspace(current) }
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
        return true
    }

    @MainActor
    func focusAdjacentComposeTab(forward: Bool) async {
        guard
            let manager = workspaceManager,
            let workspace = manager.activeWorkspace,
            let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
        else { return }
        let tabs = manager.workspaces[index].composeTabs
        guard tabs.count > 1 else { return }
        guard let activeID = manager.workspaces[index].activeComposeTabID,
              let currentIndex = tabs.firstIndex(where: { $0.id == activeID }) else { return }
        let offset = forward ? 1 : -1
        let nextIndex = (currentIndex + offset + tabs.count) % tabs.count
        await switchComposeTab(tabs[nextIndex].id)
    }

    func isTabDirty(_ tab: ComposeTabState) -> Bool {
        dirtyTabIDs.contains(tab.id)
    }

    func currentContextBuilderOverridesSnapshot() -> ContextBuilderOverrides {
        guard let manager = workspaceManager,
              let workspace = manager.activeWorkspace,
              let tabID = workspace.activeComposeTabID ?? workspace.composeTabs.first?.id,
              let tab = workspace.composeTabs.first(where: { $0.id == tabID })
        else {
            return ContextBuilderOverrides()
        }
        return tab.contextOverrides
    }

    @MainActor
    func applyContextBuilderOverrides(_ overrides: ContextBuilderOverrides) async {
        guard let manager = workspaceManager,
              let workspace = manager.activeWorkspace,
              let workspaceIndex = manager.workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }
        let activeTabID = manager.workspaces[workspaceIndex].activeComposeTabID ?? manager.workspaces[workspaceIndex].composeTabs.first?.id
        guard
            let tabID = activeTabID,
            manager.canPresentComposeTab(workspaceID: workspace.id, tabID: tabID),
            let tabIndex = manager.workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == tabID })
        else { return }

        var tab = manager.workspaces[workspaceIndex].composeTabs[tabIndex]
        guard tab.contextOverrides != overrides else { return }
        tab.contextOverrides = overrides
        guard manager.updateStoredComposeTabSnapshot(tab, workspaceID: workspace.id),
              let current = manager.composeTabCarrierWorkspace(workspaceID: workspace.id)
        else { return }
        manager.workspaces[current.index].dateModified = Date()
        manager.markWorkspaceDirty()
    }

    @MainActor
    func applySelectedPrompts(_ ids: [UUID]) async {
        let newSet = Set(ids)
        if selectedPromptIDs != newSet {
            selectedPromptIDs = newSet
        }
        workspaceManager?.markWorkspaceDirty()
        updateActiveTabDirtyState()
    }

    @MainActor
    func saveCurrentTabAsPreset(_ id: UUID? = nil) async {
        guard
            let manager = workspaceManager,
            let workspace = manager.activeWorkspace,
            let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
        else { return }
        let targetID = id ?? manager.workspaces[index].activeComposeTabID
        guard
            let resolvedID = targetID,
            let tab = manager.workspaces[index].composeTabs.first(where: { $0.id == resolvedID })
        else { return }

        await manager.createPreset(for: workspace, name: tab.name)

        guard let presetIndex = manager.workspaces[index].presets.firstIndex(where: { $0.id == manager.workspaces[index].activePresetID }) else { return }
        manager.workspaces[index].presets[presetIndex].capturesFileSelection = true
        manager.workspaces[index].presets[presetIndex].capturesFileTreeExpansion = true
        manager.workspaces[index].presets[presetIndex].capturesSelectedPrompts = true
        manager.workspaces[index].presets[presetIndex].selectedFilePaths = tab.selection.selectedPaths
        manager.workspaces[index].presets[presetIndex].expandedFolders = tab.expandedFolders
        manager.workspaces[index].presets[presetIndex].selectedPromptIDs = tab.selectedMetaPromptIDs
        manager.workspaces[index].presets[presetIndex].lastUpdated = Date()
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
    }

    var availablePresetsForComposeTabs: [WorkspacePreset] {
        workspaceManager?.activeWorkspace?.presets ?? []
    }

    var composeTabCount: Int {
        currentComposeTabs.count
    }

    var canCloseActiveComposeTab: Bool {
        composeTabCount > 1
    }

    func autoNameForNewTab(_ existing: [ComposeTabState]) -> String {
        ComposeTabState.nextDefaultName(in: existing)
    }

    func updateActiveTabDirtyState() {
        if isDirtyStateUpdateScheduled {
            return
        }
        isDirtyStateUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            isDirtyStateUpdateScheduled = false
            performActiveTabDirtyStateUpdate()
        }
    }

    func performActiveTabDirtyStateUpdate() {
        guard
            let manager = workspaceManager,
            let workspace = manager.activeWorkspace,
            let activeID = workspace.activeComposeTabID,
            let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id }),
            let tabIndex = manager.workspaces[index].composeTabs.firstIndex(where: { $0.id == activeID })
        else { return }

        let storedTab = manager.workspaces[index].composeTabs[tabIndex]

        // Build a fresh snapshot of the *current* UI state using the stored tab
        // as a base, but keep the stored lastModified so time alone does not
        // affect dirty calculation.
        var snapshot = manager.collectComposeTabSnapshot(name: storedTab.name, base: storedTab)
        snapshot.lastModified = storedTab.lastModified

        // Only push changes into currentComposeTabs when the header-facing
        // properties actually differ. This keeps file-count badges and names in
        // sync without re-writing the active tab on every promptText edit.
        if let currentIndex = currentComposeTabs.firstIndex(where: { $0.id == snapshot.id }) {
            let currentHeader = currentComposeTabs[currentIndex]
            if composeTabHeaderStateDiffers(lhs: currentHeader, rhs: snapshot) {
                updateCurrentComposeTab(at: currentIndex, to: snapshot)
            }
        }

        // Dirty state is still computed using full tab equality (ignoring only
        // lastModified above), so any difference between the live snapshot and
        // the stored tab (prompt text, selection, overrides, etc.) marks the
        // tab as dirty until the workspace is saved/polled.
        let isDirty = snapshot != storedTab
        let wasDirty = dirtyTabIDs.contains(activeID)

        if isDirty, !wasDirty {
            insertDirtyTabID(activeID)
            manager.markWorkspaceDirty()
        } else if !isDirty, wasDirty {
            // Clearing a presentation-only dirty badge changes no workspace bytes.
            // Bumping the save version here can exhaust an unrelated in-flight save.
            removeDirtyTabID(activeID)
        }
    }

    /// Compare only the compose-tab fields that are actually reflected in the
    /// tab header UI (name and selected file counts). This lets us ignore
    /// prompt text and other heavy fields when deciding whether to rebuild the
    /// tab strip layout.
    func composeTabHeaderStateDiffers(lhs: ComposeTabState, rhs: ComposeTabState) -> Bool {
        // We assume the IDs match for the active tab; if they don't, treat it
        // as a material change.
        if lhs.id != rhs.id {
            return true
        }

        // Tab label (T1, "Refactor", etc.).
        if lhs.name != rhs.name {
            return true
        }

        if lhs.isPinned != rhs.isPinned {
            return true
        }

        // The visible badge shows the number of selected files. We keep this
        // in sync by watching the underlying selected/auto-codemap paths.
        if lhs.selection.selectedPaths != rhs.selection.selectedPaths {
            return true
        }

        // Other fields (promptText, slices, overrides, discover config, etc.)
        // do not currently affect the tab header and can change without
        // forcing the tab strip to re-layout.
        return false
    }

    func makeComposeTab(
        for strategy: ComposeTabCreationStrategy,
        explicitName: String?,
        workspaceIndex: Int,
        manager: WorkspaceManagerViewModel,
        freshAgentSessionID: UUID? = nil
    ) -> ComposeTabState? {
        let existing = manager.workspaces[workspaceIndex].composeTabs
        let baseName: String = switch strategy {
        case let .preset(preset):
            explicitName ?? preset.name
        default:
            explicitName ?? autoNameForNewTab(existing)
        }

        switch strategy {
        case .duplicateCurrent:
            guard let activeID = manager.workspaces[workspaceIndex].activeComposeTabID,
                  let activeIdx = manager.workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == activeID })
            else {
                return makeComposeTab(for: .blank, explicitName: explicitName, workspaceIndex: workspaceIndex, manager: manager, freshAgentSessionID: freshAgentSessionID)
            }
            var snapshot = manager.collectComposeTabSnapshot(name: baseName, base: manager.workspaces[workspaceIndex].composeTabs[activeIdx])
            snapshot.id = UUID()
            snapshot.isForegroundAgentDraft = false
            snapshot.name = baseName
            snapshot.lastModified = Date()
            snapshot.isPinned = false
            return snapshot
        case let .forkDuplicate(sourceTabID):
            // Fork uses an explicit source tab ID to avoid racing with active-tab changes.
            guard let sourceIdx = manager.workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == sourceTabID }) else {
                return makeComposeTab(for: .blank, explicitName: explicitName, workspaceIndex: workspaceIndex, manager: manager, freshAgentSessionID: freshAgentSessionID)
            }
            var snapshot = manager.collectComposeTabSnapshot(name: baseName, base: manager.workspaces[workspaceIndex].composeTabs[sourceIdx])
            snapshot.id = UUID()
            snapshot.isForegroundAgentDraft = false
            snapshot.name = baseName
            snapshot.lastModified = Date()
            snapshot.isPinned = false
            snapshot.activeAgentSessionID = freshAgentSessionID
            snapshot.activeChatSessionID = nil
            return snapshot
        case .blank, .foregroundAgentDraft:
            var blank = ComposeTabState(name: baseName, activeAgentSessionID: freshAgentSessionID)
            if case .foregroundAgentDraft = strategy, freshAgentSessionID == nil {
                blank.isForegroundAgentDraft = true
            }
            blank.id = UUID()
            blank.lastModified = Date()
            blank.selection = StoredSelection()
            // Inherit current expansion state so we don't collapse the tree
            blank.expandedFolders = manager.expandedFoldersSnapshotForNewTab(workspaceIndex: workspaceIndex)
            blank.promptText = ""
            blank.selectedMetaPromptIDs = []
            blank.activeSubView = nil
            blank.contextOverrides = ContextBuilderOverrides()
            // Seed with pinned Context Builder prompts
            blank.contextBuilder.selectedContextBuilderPromptIDs = ContextBuilderPromptStorage.shared.pinnedPromptIDs
            return blank
        case let .preset(preset):
            let selection = StoredSelection(
                selectedPaths: preset.selectedFilePaths,
                slices: [:],
                codemapAutoEnabled: true
            )
            // If preset doesn't capture expansion, inherit current state instead of collapsing
            let expanded = preset.capturesFileTreeExpansion
                ? preset.expandedFolders
                : manager.expandedFoldersSnapshotForNewTab(workspaceIndex: workspaceIndex)
            let promptIDs = preset.capturesSelectedPrompts ? preset.selectedPromptIDs : []

            var tab = ComposeTabState(
                name: baseName.isEmpty ? autoNameForNewTab(existing) : baseName,
                selection: selection,
                expandedFolders: expanded,
                promptText: "",
                selectedMetaPromptIDs: promptIDs,
                activeSubView: nil,
                contextOverrides: ContextBuilderOverrides()
            )
            tab.id = UUID()
            tab.lastModified = Date()
            // Seed with pinned Context Builder prompts
            tab.contextBuilder.selectedContextBuilderPromptIDs = ContextBuilderPromptStorage.shared.pinnedPromptIDs
            return tab
        }
    }

    func autoStashPriority(for tab: ComposeTabState, dirtyTabIDs: Set<UUID>) -> Int {
        let isDirty = dirtyTabIDs.contains(tab.id)
        switch (tab.isPinned, isDirty) {
        case (false, false): return 0
        case (false, true): return 1
        case (true, false): return 2
        case (true, true): return 3
        }
    }

    func setupAPISettingsObserver() {
        apiSettingsObserver?.cancel()
        apiSettingsCancellables.removeAll()
        guard let apiSettingsViewModel else { return }

        apiSettingsObserver = apiSettingsViewModel.$availableModels
            .sink { [weak self] models in
                self?.setAvailableModels(models)
            }

        // Level-triggered: `agentAvailability` replays the current provider
        // availability on subscription, so a PromptViewModel wired after startup key
        // load still initializes correctly. The remaining publishers cover Context
        // Builder verification/model-option state that is intentionally outside that
        // availability value.
        Publishers.MergeMany([
            apiSettingsViewModel.$agentAvailability.map { _ in () }.eraseToAnyPublisher(),
            apiSettingsViewModel.$isContextBuilderProviderValidationComplete.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            apiSettingsViewModel.$contextBuilderVerifiedCLIProviders.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            apiSettingsViewModel.$availableOpenCodeModelOptions.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            apiSettingsViewModel.$availableCursorModelOptions.dropFirst().map { _ in () }.eraseToAnyPublisher()
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.handleAgentProviderAvailabilityChanged(reason: "agentAvailabilityChanged")
        }
        .store(in: &apiSettingsCancellables)
    }

    func setAPISettingsViewModel(_ viewModel: APISettingsViewModel) {
        setAPISettingsViewModelRef(viewModel)
        setupAPISettingsObserver()
    }

    func MarkDirty() {
        isDirty = true
        // Generic mark dirty for backwards compatibility - marks all heavy flags
        tokenCountingViewModel.markDirty()
    }

    func markSettingsDirty() {
        isDirty = true
        // Settings change affects baseline - heavy recalculation
        tokenCountingViewModel.markDirty(.settings)
    }

    func handlePromptPackagingSettingChanged() {
        guard !suppressPromptPackagingSettingInvalidation else { return }
        bumpPromptPackagingSettingsRevision()
        isDirty = true
        // Prompt packaging settings affect assembled prompt text and token baselines.
        tokenCountingViewModel.markDirty(.settings)
        workspaceManager?.markWorkspaceDirty()
        updateActiveTabDirtyState()
    }

    // MARK: - File Management Methods

    func onRootChanged() {
        updateFileTree()
    }

    func updateFileTree() {
        isDirty = true
        // File tree structure changed - heavy recalculation
        tokenCountingViewModel.markDirty(.fileTree)
    }

    /// Build a structure of [ (folderPath, files) ] that is safe when
    /// several roots contain folders / files with identical names.
    func buildFolderStructure(from files: [FileViewModel]? = nil) -> [(folderPath: String, files: [FileViewModel])] {
        let multipleRoots = fileManager.visibleRootFolders.count > 1
        var groups: [String: [FileViewModel]] = [:]
        var folderTokenSums: [String: Int] = [:]
        // Cache aggregated token counts per folder to avoid repeated reduce work
        let tokenInfoByID = fileTokenInfo

        let filesToUse = files ?? fileManager.selectedFiles
        for file in filesToUse {
            // existing helper keeps the "inside-folder" part (can be "")
            let localFolder = extractFolderPath(from: file.relativePath)

            // Prefix with the root name when more than one root is open
            let key: String = if multipleRoots {
                localFolder.isEmpty
                    ? file.rootFolderName // root-level file
                    : "\(file.rootFolderName)/\(localFolder)" // nested folder
            } else {
                localFolder // legacy behaviour
            }
            groups[key, default: []].append(file)
            let tokenCount = tokenInfoByID[file.id]?.count ?? 0
            folderTokenSums[key, default: 0] += tokenCount
        }

        // Convert to an array while producing sorted file lists.
        var result: [(folderPath: String, files: [FileViewModel])] = []
        result.reserveCapacity(groups.count)
        for (key, value) in groups {
            let sortedFiles = sortFiles(value, by: selectedFilesSortMethod, tokenInfo: tokenInfoByID)
            result.append((folderPath: key, files: sortedFiles))
        }

        @inline(__always)
        func isCaseInsensitiveAscending(_ lhs: String, _ rhs: String) -> Bool {
            let lhsKey = lhs.lowercased()
            let rhsKey = rhs.lowercased()
            if lhsKey != rhsKey {
                return lhsKey < rhsKey
            }
            return lhs < rhs
        }

        @inline(__always)
        func isCaseInsensitiveDescending(_ lhs: String, _ rhs: String) -> Bool {
            let lhsKey = lhs.lowercased()
            let rhsKey = rhs.lowercased()
            if lhsKey != rhsKey {
                return lhsKey > rhsKey
            }
            return lhs > rhs
        }

        switch selectedFilesSortMethod {
        case .tokenAscending, .tokenDescending:
            result.sort { lhs, rhs in
                let lhsSum = folderTokenSums[lhs.folderPath] ?? 0
                let rhsSum = folderTokenSums[rhs.folderPath] ?? 0
                if lhsSum != rhsSum {
                    return (selectedFilesSortMethod == .tokenAscending) ? lhsSum < rhsSum : lhsSum > rhsSum
                }
                return isCaseInsensitiveAscending(lhs.folderPath, rhs.folderPath)
            }
        case .nameAscending:
            result.sort { isCaseInsensitiveAscending($0.folderPath, $1.folderPath) }
        case .nameDescending:
            result.sort { isCaseInsensitiveDescending($0.folderPath, $1.folderPath) }
        default:
            result.sort { isCaseInsensitiveAscending($0.folderPath, $1.folderPath) }
        }

        return result
    }

    /// Sort a list of files by selectedFilesSortMethod (including token-based).
    func sortFiles(_ files: [FileViewModel], by method: SortMethod, tokenInfo: [UUID: TokenInfo]) -> [FileViewModel] {
        @inline(__always)
        func isNameAscending(_ lhs: FileViewModel, _ rhs: FileViewModel) -> Bool {
            let lhsKey = lhs.nameSortKey
            let rhsKey = rhs.nameSortKey
            if lhsKey != rhsKey {
                return lhsKey < rhsKey
            }
            if lhs.name != rhs.name {
                return lhs.name < rhs.name
            }
            let lhsPathKey = lhs.uniqueRelativePathSortKey
            let rhsPathKey = rhs.uniqueRelativePathSortKey
            if lhsPathKey != rhsPathKey {
                return lhsPathKey < rhsPathKey
            }
            return lhs.uniqueRelativePath < rhs.uniqueRelativePath
        }

        @inline(__always)
        func isNameDescending(_ lhs: FileViewModel, _ rhs: FileViewModel) -> Bool {
            let lhsKey = lhs.nameSortKey
            let rhsKey = rhs.nameSortKey
            if lhsKey != rhsKey {
                return lhsKey > rhsKey
            }
            if lhs.name != rhs.name {
                return lhs.name > rhs.name
            }
            let lhsPathKey = lhs.uniqueRelativePathSortKey
            let rhsPathKey = rhs.uniqueRelativePathSortKey
            if lhsPathKey != rhsPathKey {
                return lhsPathKey > rhsPathKey
            }
            return lhs.uniqueRelativePath > rhs.uniqueRelativePath
        }

        return files.sorted { lhs, rhs in
            switch method {
            case .nameAscending:
                return isNameAscending(lhs, rhs)
            case .nameDescending:
                return isNameDescending(lhs, rhs)
            case .tokenAscending:
                let lhsTokens = tokenInfo[lhs.id]?.count ?? 0
                let rhsTokens = tokenInfo[rhs.id]?.count ?? 0
                if lhsTokens != rhsTokens {
                    return lhsTokens < rhsTokens
                }
                return isNameAscending(lhs, rhs)
            case .tokenDescending:
                let lhsTokens = tokenInfo[lhs.id]?.count ?? 0
                let rhsTokens = tokenInfo[rhs.id]?.count ?? 0
                if lhsTokens != rhsTokens {
                    return lhsTokens > rhsTokens
                }
                return isNameAscending(lhs, rhs)
            default:
                // Fall back to name ascending for any other sort methods.
                return isNameAscending(lhs, rhs)
            }
        }
    }

    func extractFolderPath(from relativePath: String) -> String {
        let comps = relativePath.split(separator: "/")
        guard comps.count > 1 else { return "" }
        return comps.dropLast().joined(separator: "/")
    }

    func getFolderPath(from relativePath: String) -> String {
        let components = relativePath.split(separator: "/")
        if components.count > 1 {
            return components.dropLast().joined(separator: "/")
        }
        return ""
    }

    func selectFileForPreview(_ file: FileViewModel?) {
        selectedFileForPreview = file
    }
}
