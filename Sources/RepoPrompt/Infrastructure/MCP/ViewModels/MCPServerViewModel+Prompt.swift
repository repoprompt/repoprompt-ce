import Foundation
import MCP
import RepoPromptWorkspaceContext

extension MCPServerViewModel {
    @MainActor
    @discardableResult
    func updateCurrentTabPrompt(
        route routeResources: MCPHostRouteResources,
        toolName: String,
        mutation: (inout String) -> Void
    ) async throws -> String {
        var (connectionID, context) = try await contextForCurrentRequest(route: routeResources, toolName: toolName)
        try Task.checkCancellation()
        if context.runID == nil {
            // A binding caches presentation, not write authority. Background-tab commits do not
            // publish snapshots to other connections, and an active editor can be newer than its
            // stored tab. Read the exact owner now, then transform and store without suspension.
            guard let workspaceID = context.workspaceID,
                  let current = workspaceManager?.collectMCPTabContextComposeSnapshot(
                      tabID: context.tabID,
                      workspaceID: workspaceID,
                      captureActiveUIState: true,
                      flushPendingUISelection: false
                  )
            else {
                throw MCPError.invalidParams("The bound tab is no longer available for \(toolName)")
            }
            context.promptText = current.snapshot.promptText
        }
        let previousPrompt = context.promptText
        mutation(&context.promptText)
        if context.promptText != previousPrompt, let title = ComposeTabState.taskTitle(from: context.promptText) {
            renameComposeTabIfDefault(tabID: context.tabID, newName: title)
        }
        if context.runID == nil {
            guard let workspaceID = context.workspaceID,
                  let manager = workspaceManager,
                  var tab = manager.composeTab(for: WorkspaceSelectionIdentity(
                      workspaceID: workspaceID,
                      tabID: context.tabID
                  ))
            else {
                throw MCPError.invalidParams("The bound tab is no longer available for \(toolName)")
            }
            // Prompt commands own only the text. Preserve canonical meta prompts, selection,
            // overrides, and any task-name update performed above.
            tab.promptText = context.promptText
            guard manager.updateComposeTabStoredOnly(tab, inWorkspaceID: workspaceID) else {
                throw MCPError.invalidParams("The bound tab is no longer available for \(toolName)")
            }
            context.selectedMetaPromptIDs = tab.selectedMetaPromptIDs
            routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = context
            if manager.activeWorkspace?.id == workspaceID,
               manager.activeWorkspace?.activeComposeTabID == tab.id,
               promptVM.activeComposeTabID == tab.id
            {
                promptVM.promptText = tab.promptText
            }
        } else {
            // Run-scoped Context Builder edits keep their existing snapshot-based commit behavior.
            // Ordinary prompt reads also retain their current snapshot policy.
            routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = context
            await pushVirtualContextToUI(context)
        }
        return context.promptText
    }

    @MainActor
    private func renameComposeTabIfDefault(tabID: UUID, newName: String) {
        guard let tab = workspaceManager?.composeTab(with: tabID),
              tab.hasDefaultName,
              tab.name != newName else { return }
        promptVM.renameComposeTab(tabID, to: newName)
    }
}
