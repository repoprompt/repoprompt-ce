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

    /// Active, Pinned and search can show only some members. Move those rows through
    /// their existing slots, keeping every hidden tab's manual rank intact.
    static func manualRanks(
        tabs: [ComposeTabState], moving tabID: UUID, into group: String?, desired: [UUID]
    ) -> [UUID: Int]? {
        let named = Set(desired)
        guard named.count == desired.count, named.contains(tabID) else { return nil }
        var members: [(id: UUID, rank: Int?)] = []
        var ids = Set<UUID>()
        var hiddenRanks = Set<Int>()
        for tab in tabs {
            let belongs = tab.sidebarGroup == group && (group != nil || tab.isPinned)
            guard belongs || tab.id == tabID else { continue }
            guard ids.insert(tab.id).inserted else { return nil }
            let rank = belongs ? (group == nil ? tab.pinnedOrder : tab.sidebarGroupItemOrder) : nil
            members.append((tab.id, rank))
            if !named.contains(tab.id), let rank { hiddenRanks.insert(rank) }
        }
        guard named.isSubset(of: ids) else { return nil }
        if hiddenRanks.isEmpty {
            return Dictionary(uniqueKeysWithValues: zip(desired, desired.indices))
        }
        // Tied legacy ranks cannot be reused when a hidden row owns the same slot.
        var slots = Set(members.compactMap { named.contains($0.id) ? $0.rank : nil })
        slots.subtract(hiddenRanks)
        if slots.count < desired.count {
            let last = max(slots.max() ?? -1, hiddenRanks.max() ?? -1)
            let missing = desired.count - slots.count
            guard last <= Int.max - missing else { return nil }
            for offset in 1 ... missing {
                slots.insert(last + offset)
            }
        }
        return Dictionary(uniqueKeysWithValues: zip(desired, slots.sorted()))
    }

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
              orderedPinnedTabIDs.allSatisfy({ manager.canPresentComposeTab(workspaceID: workspaceID, tabID: $0) }),
              let rankByTabID = manualRanks(
                  tabs: manager.workspaces[index].composeTabs, moving: tabID, into: nil, desired: orderedPinnedTabIDs
              )
        else { return false }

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
              manager.canPresentComposeTab(workspaceID: workspaceID, tabID: tabID),
              let current = manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID)
        else { return false }

        let normalizedGroup: String?
        if let rawGroupName {
            guard let valid = DomainAgentSessionSidebarGroup.normalizedName(rawGroupName) else { return false }
            normalizedGroup = valid
        } else {
            normalizedGroup = nil
        }

        if current.sidebarGroup == normalizedGroup, orderedGroupTabIDs == nil,
           !(normalizedGroup == nil && unpinIfUngrouped && current.isPinned)
        {
            return true
        }

        let targetGroupOrder: Int?
        if let normalizedGroup {
            let existingEntries: [(group: String, order: Int?)] = manager.workspaces[index].composeTabs.compactMap { tab in
                tab.sidebarGroup.map { ($0, tab.sidebarGroupOrder) }
            }
            let sameGroup = existingEntries.filter { $0.group == normalizedGroup }
            if sameGroup.isEmpty {
                guard existingEntries.compactMap(\.order).max() != Int.max else { return false }
                targetGroupOrder = DomainAgentSessionSidebarGroup.order(for: normalizedGroup, existing: existingEntries)
            } else {
                targetGroupOrder = sameGroup.compactMap(\.order).min()
            }
        } else {
            targetGroupOrder = nil
        }

        var affectedTabIDs: Set<UUID> = [tabID]
        var rankByTabID: [UUID: Int] = [:]
        if let normalizedGroup, let orderedGroupTabIDs {
            guard orderedGroupTabIDs.allSatisfy({ manager.canPresentComposeTab(workspaceID: workspaceID, tabID: $0) }),
                  let ranks = manualRanks(
                      tabs: manager.workspaces[index].composeTabs, moving: tabID, into: normalizedGroup, desired: orderedGroupTabIDs
                  ) else { return false }
            affectedTabIDs.formUnion(orderedGroupTabIDs)
            rankByTabID = ranks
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

    /// A name sort can reverse the visible headers and filters may omit others.
    /// Replace only the visible slots of the workspace's full order.
    static func reorderedGroups(tabs: [ComposeTabState], visibleOrder: [String]) -> [String]? {
        let names = Set(visibleOrder)
        guard !names.isEmpty, names.count == visibleOrder.count else { return nil }
        let entries: [(group: String, order: Int?)] = tabs.compactMap { tab in
            tab.sidebarGroup.map { ($0, tab.sidebarGroupOrder) }
        }
        var groups = DomainAgentSessionSidebarGroup.orderedGroups(entries)
        let slots = groups.indices.filter { names.contains(groups[$0]) }
        guard slots.count == visibleOrder.count else { return nil }
        for (slot, name) in zip(slots, visibleOrder) {
            groups[slot] = name
        }
        return groups
    }

    @discardableResult
    static func reorderComposeTabSidebarGroups(
        _ visibleOrder: [String],
        workspaceID: UUID,
        promptManager: PromptViewModel
    ) -> Bool {
        guard let manager = promptManager.workspaceManager,
              let workspace = manager.activeWorkspace,
              workspace.id == workspaceID,
              let index = manager.workspaces.firstIndex(where: { $0.id == workspaceID }),
              let orderedGroupNames = reorderedGroups(tabs: manager.workspaces[index].composeTabs, visibleOrder: visibleOrder)
        else { return false }

        let rankByGroup = Dictionary(uniqueKeysWithValues: zip(orderedGroupNames, orderedGroupNames.indices))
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

        let target = tabs.first { $0.sidebarGroup == newName }
        let changed = manager.updateComposeTabPresentation(workspaceID: workspaceID, tabIDs: affectedTabIDs) { _, tab in
            tab.sidebarGroup = newName
            if let target {
                tab.sidebarGroupOrder = target.sidebarGroupOrder
                tab.sidebarGroupItemOrder = nil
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
            (tab.pinnedOrder != nil || tab.sidebarGroupOrder != nil || tab.sidebarGroupItemOrder != nil) ? tab.id : nil
        })
        guard !affectedTabIDs.isEmpty else { return true }

        let changed = manager.updateComposeTabPresentation(workspaceID: workspaceID, tabIDs: affectedTabIDs) { _, tab in
            tab.pinnedOrder = nil
            tab.sidebarGroupOrder = nil
            tab.sidebarGroupItemOrder = nil
        }
        guard !changed.isEmpty else { return true }
        promptManager.refreshComposeTabsFromWorkspace(manager.workspaces[index])
        manager.markWorkspaceDirty()
        manager.pollAndSaveState()
        return true
    }
}
