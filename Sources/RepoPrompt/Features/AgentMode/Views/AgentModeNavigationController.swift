import SwiftUI

@MainActor
final class AgentModeNavigationController: ObservableObject {
    @Published var columnVisibility: NavigationSplitViewVisibility = .all
    @Published var preferredColumn: NavigationSplitViewColumn = .sidebar

    init() {}

    func onAppear(
        isEmptyWorkspace: Bool,
        windowState: WindowState,
        agentModeVM: AgentModeViewModel
    ) {
        agentModeVM.setAgentModeActive(true)
        applyWorkspaceMode(isEmptyWorkspace: isEmptyWorkspace, windowState: windowState, agentModeVM: agentModeVM)
    }

    func onDisappear(windowState: WindowState, agentModeVM: AgentModeViewModel) {
        agentModeVM.setAgentModeActive(false)
        windowState.setAgentTitlebarAccessoryVisible(false)
    }

    func onWorkspaceModeChanged(
        isEmptyWorkspace: Bool,
        windowState: WindowState,
        agentModeVM: AgentModeViewModel
    ) {
        applyWorkspaceMode(isEmptyWorkspace: isEmptyWorkspace, windowState: windowState, agentModeVM: agentModeVM)
    }

    private func applyWorkspaceMode(
        isEmptyWorkspace: Bool,
        windowState: WindowState,
        agentModeVM: AgentModeViewModel
    ) {
        // Keep sidebar visibility stable across onboarding / no-workspace transitions.
        // Those screens are full-screen, so we avoid mutating split-view state here.
        if isEmptyWorkspace {
            windowState.setAgentTitlebarAccessoryVisible(false)
            return
        }

        windowState.setAgentTitlebarAccessoryVisible(true) { [weak self, weak agentModeVM] in
            guard let agentModeVM else { return }
            self?.requestNewSession(agentModeVM: agentModeVM)
        }
    }

    /// Shared by the compose buttons in the sidebar's titlebar cluster and the titlebar accessory.
    func requestNewSession(agentModeVM: AgentModeViewModel) {
        Task { [weak agentModeVM] in
            guard let agentModeVM else { return }
            let activeTabID = await MainActor.run { agentModeVM.currentTabID }
            if await MainActor.run(body: { agentModeVM.shouldSwallowNewSessionClick(for: activeTabID) }) {
                return
            }
            await agentModeVM.openNewAgentComposer()
        }
    }
}
