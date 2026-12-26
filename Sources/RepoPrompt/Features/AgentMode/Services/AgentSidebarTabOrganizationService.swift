import Foundation
import RepoPromptDomainRuntime

/// Owns atomic workspace presentation mutations for sidebar drag-and-drop, manual reordering,
/// custom group management, and custom-order resets so neither `PromptViewModel` nor
/// `AgentModeViewModel` accrues UI-specific organization logic.
@MainActor
enum AgentSidebarTabOrganizationService {
    @discardableResult
    static func reorderPinnedSession(
        tabID: UUID,
        orderedPinnedTabIDs: [UUID],
        workspaceID: UUID,
        agentModeVM: AgentModeViewModel,
        promptManager: PromptViewModel
    ) -> Bool {
        guard agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID),
              setComposeTabPinnedAndOrder(
                  tabID: tabID,
                  orderedPinnedTabIDs: orderedPinnedTabIDs,
                  workspaceID: workspaceID,
                  promptManager: promptManager
              )
        else { return false }
        agentModeVM.ui.sessionSidebar.setSortMode(.custom)
        agentModeVM.ui.sessionSidebar.setSectionCollapsed(false, for: .pinned)
        return true
    }

    @discardableResult
    static func moveSessionToGroup(
        tabID: UUID,
        groupName: String?,
        insertIndex: Int?,
        orderedGroupTabIDs: [UUID]?,
        unpinIfUngrouped: Bool,
        workspaceID: UUID,
        agentModeVM: AgentModeViewModel,
        promptManager: PromptViewModel
    ) -> Bool {
        guard agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID) else { return false }
        var nextOrder: [UUID]?
        if groupName != nil, let insertIndex {
            var ids = (orderedGroupTabIDs ?? []).filter { $0 != tabID }
            let clamped = max(0, min(insertIndex, ids.count))
            ids.insert(tabID, at: clamped)
            nextOrder = ids
        }
        guard setComposeTabSidebarGroup(
            groupName,
            for: tabID,
            orderedGroupTabIDs: nextOrder,
            unpinIfUngrouped: unpinIfUngrouped,
            workspaceID: workspaceID,
            promptManager: promptManager
        ) else { return false }
        if let groupName, let normalized = DomainAgentSessionSidebarGroup.normalizedName(groupName) {
            agentModeVM.ui.sessionSidebar.setSectionCollapsed(false, for: .group(normalized))
            if nextOrder != nil {
                agentModeVM.ui.sessionSidebar.setSortMode(.custom)
            }
        }
        return true
    }

    @discardableResult
    static func reorderSession(
        tabID: UUID,
        direction: AgentSidebarReorderDirection,
        in section: AgentSidebarSectionID,
        displayedSectionTabIDs: [UUID],
        workspaceID: UUID,
        agentModeVM: AgentModeViewModel,
        promptManager: PromptViewModel
    ) -> Bool {
        guard let currentIndex = displayedSectionTabIDs.firstIndex(of: tabID) else { return false }
        var reordered = displayedSectionTabIDs
        let targetIndex: Int = switch direction {
        case .top:
            0
        case .up:
            max(0, currentIndex - 1)
        case .down:
            min(reordered.count - 1, currentIndex + 1)
        }
        guard targetIndex != currentIndex else { return false }
        let moved = reordered.remove(at: currentIndex)
        reordered.insert(moved, at: targetIndex)

        switch section {
        case .pinned:
            return reorderPinnedSession(
                tabID: tabID,
                orderedPinnedTabIDs: reordered,
                workspaceID: workspaceID,
                agentModeVM: agentModeVM,
                promptManager: promptManager
            )
        case let .group(groupName):
            guard agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID),
                  setComposeTabSidebarGroup(
                      groupName,
                      for: tabID,
                      orderedGroupTabIDs: reordered,
                      unpinIfUngrouped: false,
                      workspaceID: workspaceID,
                      promptManager: promptManager
                  )
            else { return false }
            agentModeVM.ui.sessionSidebar.setSortMode(.custom)
            return true
        case .dateBucket, .allSessions, .overseers, .overseenElsewhere, .archived:
            return false
        }
    }

    @discardableResult
    static func reorderGroups(
        _ orderedGroupNames: [String],
        workspaceID: UUID,
        agentModeVM: AgentModeViewModel,
        promptManager: PromptViewModel
    ) -> Bool {
        guard agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID),
              reorderComposeTabSidebarGroups(
                  orderedGroupNames,
                  workspaceID: workspaceID,
                  promptManager: promptManager
              )
        else { return false }
        if agentModeVM.ui.sessionSidebar.snapshot.sortConfig.mode == .name {
            agentModeVM.ui.sessionSidebar.setSortMode(.custom)
        }
        return true
    }

    @discardableResult
    static func renameGroup(
        from oldName: String,
        to newName: String,
        workspaceID: UUID,
        agentModeVM: AgentModeViewModel,
        promptManager: PromptViewModel
    ) -> Bool {
        guard agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID) else { return false }
        let wasCollapsed = agentModeVM.ui.sessionSidebar.snapshot.collapsedSections.contains(.group(oldName))
        guard renameComposeTabSidebarGroup(
            from: oldName,
            to: newName,
            workspaceID: workspaceID,
            promptManager: promptManager
        ) else { return false }
        if let normalized = DomainAgentSessionSidebarGroup.normalizedName(newName), wasCollapsed {
            agentModeVM.ui.sessionSidebar.setSectionCollapsed(false, for: .group(oldName))
            agentModeVM.ui.sessionSidebar.setSectionCollapsed(true, for: .group(normalized))
        }
        return true
    }

    @discardableResult
    static func ungroupGroup(
        _ groupName: String,
        workspaceID: UUID,
        agentModeVM: AgentModeViewModel,
        promptManager: PromptViewModel
    ) -> Bool {
        guard agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID),
              ungroupAllComposeTabs(
                  in: groupName,
                  workspaceID: workspaceID,
                  promptManager: promptManager
              )
        else { return false }
        agentModeVM.ui.sessionSidebar.setSectionCollapsed(false, for: .group(groupName))
        return true
    }

    @discardableResult
    static func resetCustomOrder(
        workspaceID: UUID,
        agentModeVM: AgentModeViewModel,
        promptManager: PromptViewModel
    ) -> Bool {
        guard agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID) else { return false }
        return resetCustomSidebarOrder(workspaceID: workspaceID, promptManager: promptManager)
    }

    // MARK: - Workspace Presentation Mutations

    @discardableResult
    static func setComposeTabPinnedAndOrder(
        tabID: UUID,
        orderedPinnedTabIDs: [UUID],
        workspaceID: UUID,
        promptManager: PromptViewModel
    ) -> Bool {
        guard let manager = promptManager.workspaceManager,
              let workspace = manager.activeWorkspace,
              workspace.id == workspaceID,
              let index = manager.workspaces.firstIndex(where: { $0.id == workspaceID }),
              orderedPinnedTabIDs.contains(tabID),
              Set(orderedPinnedTabIDs).count == orderedPinnedTabIDs.count,
              orderedPinnedTabIDs.allSatisfy({ manager.canPresentComposeTab(workspaceID: workspaceID, tabID: $0) })
        else { return false }

        let rankByTabID = Dictionary(uniqueKeysWithValues: orderedPinnedTabIDs.enumerated().map { ($0.element, $0.offset) })
        let changed = manager.updateComposeTabPresentation(workspaceID: workspaceID, tabIDs: Set(orderedPinnedTabIDs)) { id, tab in
            if id == tabID {
                tab.isPinned = true
                tab.sidebarGroup = nil
                tab.sidebarGroupOrder = nil
                tab.sidebarGroupItemOrder = nil
            }
            if tab.isPinned, tab.sidebarGroup == nil {
                tab.pinnedOrder = rankByTabID[id]
            }
        }
        guard !changed.isEmpty else { return true }
        promptManager.refreshComposeTabsFromWorkspace(manager.workspaces[index])
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
        return true
    }

    @discardableResult
    static func setComposeTabSidebarGroup(
        _ rawGroupName: String?,
        for tabID: UUID,
        orderedGroupTabIDs: [UUID]? = nil,
        unpinIfUngrouped: Bool = false,
        workspaceID: UUID,
        promptManager: PromptViewModel
    ) -> Bool {
        guard let manager = promptManager.workspaceManager,
              let workspace = manager.activeWorkspace,
              workspace.id == workspaceID,
              let index = manager.workspaces.firstIndex(where: { $0.id == workspaceID }),
              manager.canPresentComposeTab(workspaceID: workspaceID, tabID: tabID)
        else { return false }

        let normalizedGroup: String?
        if let rawGroupName {
            guard let valid = DomainAgentSessionSidebarGroup.normalizedName(rawGroupName) else { return false }
            normalizedGroup = valid
        } else {
            normalizedGroup = nil
        }

        let targetGroupOrder: Int?
        if let normalizedGroup {
            let existingEntries: [(group: String, order: Int?)] = manager.workspaces[index].composeTabs.compactMap { tab in
                tab.sidebarGroup.map { ($0, tab.sidebarGroupOrder) }
            }
            targetGroupOrder = DomainAgentSessionSidebarGroup.order(for: normalizedGroup, existing: existingEntries)
        } else {
            targetGroupOrder = nil
        }

        var affectedTabIDs: Set<UUID> = [tabID]
        var rankByTabID: [UUID: Int] = [:]
        if normalizedGroup != nil, let orderedGroupTabIDs, Set(orderedGroupTabIDs).count == orderedGroupTabIDs.count {
            let validOrdered = orderedGroupTabIDs.filter { manager.canPresentComposeTab(workspaceID: workspaceID, tabID: $0) }
            affectedTabIDs.formUnion(validOrdered)
            rankByTabID = Dictionary(uniqueKeysWithValues: validOrdered.enumerated().map { ($0.element, $0.offset) })
        }

        let changed = manager.updateComposeTabPresentation(workspaceID: workspaceID, tabIDs: affectedTabIDs) { id, tab in
            if id == tabID {
                tab.sidebarGroup = normalizedGroup
                tab.sidebarGroupOrder = targetGroupOrder
                if normalizedGroup == nil {
                    tab.sidebarGroupItemOrder = nil
                    if unpinIfUngrouped {
                        tab.isPinned = false
                        tab.pinnedOrder = nil
                    }
                } else if let rank = rankByTabID[id] {
                    tab.sidebarGroupItemOrder = rank
                } else {
                    tab.sidebarGroupItemOrder = nil
                }
            } else if let normalizedGroup, tab.sidebarGroup == normalizedGroup, let rank = rankByTabID[id] {
                tab.sidebarGroupOrder = targetGroupOrder
                tab.sidebarGroupItemOrder = rank
            }
        }
        guard !changed.isEmpty else { return true }
        promptManager.refreshComposeTabsFromWorkspace(manager.workspaces[index])
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
        return true
    }

    @discardableResult
    static func reorderComposeTabSidebarGroups(
        _ orderedGroupNames: [String],
        workspaceID: UUID,
        promptManager: PromptViewModel
    ) -> Bool {
        guard let manager = promptManager.workspaceManager,
              let workspace = manager.activeWorkspace,
              workspace.id == workspaceID,
              let index = manager.workspaces.firstIndex(where: { $0.id == workspaceID }),
              !orderedGroupNames.isEmpty
        else { return false }

        let rankByGroup = Dictionary(uniqueKeysWithValues: orderedGroupNames.enumerated().map { ($0.element, $0.offset) })
        let affectedTabIDs = Set(manager.workspaces[index].composeTabs.compactMap { tab -> UUID? in
            guard let group = tab.sidebarGroup, rankByGroup[group] != nil else { return nil }
            return tab.id
        })
        guard !affectedTabIDs.isEmpty else { return true }

        let changed = manager.updateComposeTabPresentation(workspaceID: workspaceID, tabIDs: affectedTabIDs) { _, tab in
            guard let group = tab.sidebarGroup, let rank = rankByGroup[group] else { return }
            tab.sidebarGroupOrder = rank
        }
        guard !changed.isEmpty else { return true }
        promptManager.refreshComposeTabsFromWorkspace(manager.workspaces[index])
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
        return true
    }

    @discardableResult
    static func renameComposeTabSidebarGroup(
        from oldName: String,
        to rawNewName: String,
        workspaceID: UUID,
        promptManager: PromptViewModel
    ) -> Bool {
        guard let newName = DomainAgentSessionSidebarGroup.normalizedName(rawNewName),
              newName != oldName,
              let manager = promptManager.workspaceManager,
              let workspace = manager.activeWorkspace,
              workspace.id == workspaceID,
              let index = manager.workspaces.firstIndex(where: { $0.id == workspaceID })
        else { return false }

        let tabs = manager.workspaces[index].composeTabs
        let affectedTabIDs = Set(tabs.compactMap { $0.sidebarGroup == oldName ? $0.id : nil })
        guard !affectedTabIDs.isEmpty else { return false }

        let existingTargetOrder = tabs.first(where: { $0.sidebarGroup == newName })?.sidebarGroupOrder
        let changed = manager.updateComposeTabPresentation(workspaceID: workspaceID, tabIDs: affectedTabIDs) { _, tab in
            tab.sidebarGroup = newName
            if let existingTargetOrder {
                tab.sidebarGroupOrder = existingTargetOrder
            }
        }
        guard !changed.isEmpty else { return true }
        promptManager.refreshComposeTabsFromWorkspace(manager.workspaces[index])
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
        return true
    }

    @discardableResult
    static func ungroupAllComposeTabs(
        in groupName: String,
        workspaceID: UUID,
        promptManager: PromptViewModel
    ) -> Bool {
        guard let manager = promptManager.workspaceManager,
              let workspace = manager.activeWorkspace,
              workspace.id == workspaceID,
              let index = manager.workspaces.firstIndex(where: { $0.id == workspaceID })
        else { return false }

        let affectedTabIDs = Set(manager.workspaces[index].composeTabs.compactMap {
            $0.sidebarGroup == groupName ? $0.id : nil
        })
        guard !affectedTabIDs.isEmpty else { return true }

        let changed = manager.updateComposeTabPresentation(workspaceID: workspaceID, tabIDs: affectedTabIDs) { _, tab in
            tab.sidebarGroup = nil
            tab.sidebarGroupOrder = nil
            tab.sidebarGroupItemOrder = nil
        }
        guard !changed.isEmpty else { return true }
        promptManager.refreshComposeTabsFromWorkspace(manager.workspaces[index])
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
        return true
    }

    @discardableResult
    static func resetCustomSidebarOrder(
        workspaceID: UUID,
        promptManager: PromptViewModel
    ) -> Bool {
        guard let manager = promptManager.workspaceManager,
              let workspace = manager.activeWorkspace,
              workspace.id == workspaceID,
              let index = manager.workspaces.firstIndex(where: { $0.id == workspaceID })
        else { return false }

        let affectedTabIDs = Set(manager.workspaces[index].composeTabs.compactMap { tab -> UUID? in
            (tab.pinnedOrder != nil || tab.sidebarGroupItemOrder != nil) ? tab.id : nil
        })
        guard !affectedTabIDs.isEmpty else { return true }

        let changed = manager.updateComposeTabPresentation(workspaceID: workspaceID, tabIDs: affectedTabIDs) { _, tab in
            tab.pinnedOrder = nil
            tab.sidebarGroupItemOrder = nil
        }
        guard !changed.isEmpty else { return true }
        promptManager.refreshComposeTabsFromWorkspace(manager.workspaces[index])
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
        return true
    }
}
