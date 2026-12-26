import Foundation
import RepoPromptWorkspaceContext

@MainActor
extension WorkspaceManagerViewModel {
    /// Replay only explicit edits. A late projection still owns session identity,
    /// selection, prompt and every presentation field the user did not touch.
    struct DraftPresentationEdit {
        var revision = UUID()
        var sessionID: UUID?
        var name: String?
        var pinned: Bool?
        var order: Int?
        // A clear must replay as nil. An untouched colour belongs to the projection.
        var editsColor = false
        var color: String?
        var group: String?
        var editsGroup = false
        var editsGroupOrder = false
        var groupOrder: Int?
        var editsItemOrder = false
        var itemOrder: Int?

        func accepts(_ tab: ComposeTabState) -> Bool {
            if let sessionID { return sessionID == tab.activeAgentSessionID }
            return tab.isForegroundAgentDraft || tab.activeAgentSessionID != nil
        }

        func matches(_ tab: ComposeTabState) -> Bool {
            (name == nil || name == tab.name)
                && (!editsColor || color == tab.color)
                && (!editsGroup || group == tab.sidebarGroup)
                && (group != tab.sidebarGroup || !editsGroupOrder || groupOrder == tab.sidebarGroupOrder)
                && (group != tab.sidebarGroup || !editsItemOrder || itemOrder == tab.sidebarGroupItemOrder)
                && (pinned == nil || (pinned == tab.isPinned && order == tab.pinnedOrder))
        }

        func apply(to tab: inout ComposeTabState) {
            if let name { tab.name = name }
            if editsColor { tab.color = color }
            if editsGroup { tab.sidebarGroup = group }
            // A rank-only edit must never follow a tab into a different group.
            if tab.sidebarGroup == group {
                if editsGroupOrder { tab.sidebarGroupOrder = groupOrder }
                if editsItemOrder { tab.sidebarGroupItemOrder = itemOrder }
            }
            if let pinned {
                tab.isPinned = pinned
                tab.pinnedOrder = order
            }
        }
    }

    func recordDraftPresentation(_ tab: ComposeTabState, replacing previous: ComposeTabState, workspaceID: UUID) {
        let key = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tab.id)
        guard previous.isForegroundAgentDraft || pendingDraftPresentations[key] != nil else { return }
        let pinChanged = previous.isPinned != tab.isPinned || previous.pinnedOrder != tab.pinnedOrder
        let colorChanged = previous.color != tab.color
        let groupChanged = previous.sidebarGroup != tab.sidebarGroup
        let groupOrderChanged = groupChanged || previous.sidebarGroupOrder != tab.sidebarGroupOrder
        let itemOrderChanged = groupChanged || previous.sidebarGroupItemOrder != tab.sidebarGroupItemOrder
        guard pinChanged || colorChanged || groupOrderChanged || itemOrderChanged || previous.name != tab.name else { return }
        var edit = pendingDraftPresentations[key] ?? DraftPresentationEdit()
        edit.revision = UUID()
        if previous.name != tab.name { edit.name = tab.name }
        if colorChanged {
            edit.editsColor = true
            edit.color = tab.color
        }
        if groupOrderChanged || itemOrderChanged {
            edit.group = tab.sidebarGroup
            edit.editsGroup = edit.editsGroup || groupChanged
            edit.editsGroupOrder = edit.editsGroupOrder || groupOrderChanged
            edit.editsItemOrder = edit.editsItemOrder || itemOrderChanged
            edit.groupOrder = tab.sidebarGroupOrder
            edit.itemOrder = tab.sidebarGroupItemOrder
        }
        if pinChanged {
            edit.pinned = tab.isPinned
            edit.order = tab.pinnedOrder
        }
        pendingDraftPresentations[key] = edit
    }

    func draftPresentationsIncluded(in workspace: WorkspaceModel) -> [UUID: UUID] {
        guard !pendingDraftPresentations.isEmpty else { return [:] }
        var included: [UUID: UUID] = [:]
        for tab in workspace.composeTabs {
            let key = WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: tab.id)
            if let edit = pendingDraftPresentations[key], edit.accepts(tab), edit.matches(tab) {
                included[tab.id] = edit.revision
            }
        }
        return included
    }

    func reconcilingDraftsAfterAdmission(
        in canonical: WorkspaceModel, from current: WorkspaceModel, excluding tabID: UUID
    ) -> WorkspaceModel {
        var reconciled = preservingLocalUnpublishedComposeTabs(in: canonical, from: current, excludingTabIDs: [tabID])
        if reconciled.id == activeWorkspaceID {
            reconciled.activeComposeTabID = projectedComposeTabSelection(in: reconciled)
        }
        return reconciled
    }

    func recordLocalUnpublishedComposeTab(_ tabID: UUID, workspaceID: UUID) {
        localUnpublishedComposeTabIDs[workspaceID, default: []].insert(tabID)
    }

    func pruneLocalUnpublishedComposeTabs() {
        for (identity, var edit) in pendingDraftPresentations {
            guard let owner = composeTabCarrierWorkspace(workspaceID: identity.workspaceID),
                  let index = modelRoutingTabIndexes[identity.workspaceID]?[identity.tabID],
                  owner.workspace.composeTabs.indices.contains(index)
            else {
                pendingDraftPresentations.removeValue(forKey: identity)
                continue
            }
            let tab = owner.workspace.composeTabs[index]
            guard tab.id == identity.tabID, edit.accepts(tab), edit.matches(tab)
            else {
                pendingDraftPresentations.removeValue(forKey: identity)
                continue
            }
            if edit.sessionID == nil, let sessionID = tab.activeAgentSessionID {
                edit.sessionID = sessionID
                pendingDraftPresentations[identity] = edit
            }
        }
        guard !localUnpublishedComposeTabIDs.isEmpty else { return }
        var next: [UUID: Set<UUID>] = [:]
        for (workspaceID, tabIDs) in localUnpublishedComposeTabIDs {
            guard let workspaceIndex = workspaceIndexMap[workspaceID],
                  workspaces.indices.contains(workspaceIndex)
            else { continue }
            let remaining = tabIDs.filter { tabID in
                guard let tabIndex = modelRoutingTabIndexes[workspaceID]?[tabID],
                      workspaces[workspaceIndex].composeTabs.indices.contains(tabIndex)
                else { return false }
                return workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID == nil
            }
            if !remaining.isEmpty {
                next[workspaceID] = remaining
            }
        }
        localUnpublishedComposeTabIDs = next
    }

    /// Preserves locally created unpublished unbound compose tabs and active unsent foreground
    /// Agent drafts in this window's active workspace when a canonical projection (for example,
    /// from another running session's MCP context update) does not include them yet.
    func preserveLocalUnpublishedComposeTabs(
        in projectedWorkspaces: inout [WorkspaceModel]
    ) {
        guard let activeWorkspaceID,
              let projectedIndex = projectedWorkspaces.firstIndex(where: { $0.id == activeWorkspaceID }),
              !projectedWorkspaces.dropFirst(projectedIndex + 1).contains(where: { $0.id == activeWorkspaceID }),
              let current = composeTabCarrierWorkspace(workspaceID: activeWorkspaceID)?.workspace
        else { return }
        projectedWorkspaces[projectedIndex] = preservingLocalUnpublishedComposeTabs(
            in: projectedWorkspaces[projectedIndex],
            from: current
        )
    }

    func preservingLocalUnpublishedComposeTabs(
        in projected: WorkspaceModel,
        from current: WorkspaceModel,
        excludingTabIDs: Set<UUID> = []
    ) -> WorkspaceModel {
        guard projected.id == activeWorkspaceID, current.id == projected.id else { return projected }
        let unpublishedIDs = localUnpublishedComposeTabIDs[projected.id] ?? []
        var next = projected
        var projectedComposeTabIDs = Set(next.composeTabs.map(\.id))
        let projectedStashedTabIDs = Set(next.stashedTabs.map(\.tab.id))
        if !pendingDraftPresentations.isEmpty, projectedComposeTabIDs.count == next.composeTabs.count {
            for index in next.composeTabs.indices {
                let key = WorkspaceSelectionIdentity(workspaceID: projected.id, tabID: next.composeTabs[index].id)
                guard let edit = pendingDraftPresentations[key],
                      !projectedStashedTabIDs.contains(key.tabID), !excludingTabIDs.contains(key.tabID),
                      canPresentComposeTab(workspaceID: key.workspaceID, tabID: key.tabID),
                      edit.accepts(next.composeTabs[index])
                else { continue }
                edit.apply(to: &next.composeTabs[index])
            }
        }
        if !unpublishedIDs.isEmpty {
            let stashedUnpublished = unpublishedIDs.intersection(projectedStashedTabIDs)
            if !stashedUnpublished.isEmpty {
                var remaining = unpublishedIDs
                remaining.subtract(stashedUnpublished)
                if remaining.isEmpty {
                    localUnpublishedComposeTabIDs.removeValue(forKey: projected.id)
                } else {
                    localUnpublishedComposeTabIDs[projected.id] = remaining
                }
            }
        }
        for (localIndex, localTab) in current.composeTabs.enumerated() {
            guard localTab.activeAgentSessionID == nil,
                  !excludingTabIDs.contains(localTab.id),
                  !projectedComposeTabIDs.contains(localTab.id),
                  !projectedStashedTabIDs.contains(localTab.id),
                  canPresentComposeTab(workspaceID: projected.id, tabID: localTab.id),
                  unpublishedIDs.contains(localTab.id)
                  || isLocalForegroundDraftComposeTab?(projected.id, localTab.id) == true
            else { continue }
            next.composeTabs.insert(localTab, at: min(localIndex, next.composeTabs.count))
            projectedComposeTabIDs.insert(localTab.id)
        }
        return next
    }
}
