import Foundation

/// The window's selection is scoped to one workspace. The saved tab is a restore hint
/// and the fallback when a refreshed document no longer contains the selected tab.
struct WorkspaceComposeTabSelection {
    let workspaceID: UUID
    let tabID: UUID

    static func resolve(in workspace: WorkspaceModel, preserving visible: Self? = nil, excluding tabIDs: Set<UUID> = []) -> UUID? {
        if let visible, visible.workspaceID == workspace.id,
           !tabIDs.contains(visible.tabID),
           workspace.composeTabs.contains(where: { $0.id == visible.tabID })
        {
            return visible.tabID
        }
        if let saved = workspace.activeComposeTabID,
           !tabIDs.contains(saved),
           workspace.composeTabs.contains(where: { $0.id == saved })
        {
            return saved
        }
        return workspace.composeTabs.first(where: { !tabIDs.contains($0.id) })?.id
    }
}
