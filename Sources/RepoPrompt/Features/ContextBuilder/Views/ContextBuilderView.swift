import SwiftUI

struct ContextBuilderView: View {
    var availableWidth: CGFloat
    let windowID: Int
    @ObservedObject var workspaceManager: WorkspaceManagerViewModel
    @ObservedObject var promptManager: PromptViewModel
    let oracleViewModel: OracleViewModel
    @ObservedObject var contextBuilderAgentViewModel: ContextBuilderAgentViewModel
    var onAppearContextBuilder: () -> Void = {}
    var onDisappearContextBuilder: () -> Void = {}

    var body: some View {
        ContextBuilderAgentView(
            viewModel: contextBuilderAgentViewModel,
            oracleViewModel: oracleViewModel,
            planningModelName: $promptManager.planningModelName,
            availableModels: promptManager.availableModels,
            windowID: windowID,
            availableWidth: availableWidth,
            openGeneratedAnswerChat: openGeneratedAnswerChat(route:)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            onAppearContextBuilder()
        }
        .onDisappear {
            onDisappearContextBuilder()
        }
    }

    private func openGeneratedAnswerChat(route: ContextBuilderGeneratedAnswerRoute) {
        Task { @MainActor in
            guard let workspace = workspaceManager.workspace(withID: route.workspaceID) else { return }

            if workspaceManager.activeWorkspaceID != route.workspaceID {
                let result = await workspaceManager.requestWorkspaceSwitch(to: workspace, saveState: true)
                guard result.didSwitch else { return }
            }

            guard workspaceManager.activeWorkspace?.composeTabs.contains(where: { $0.id == route.tabID }) == true else {
                return
            }
            if promptManager.activeComposeTabID != route.tabID {
                await promptManager.switchComposeTab(route.tabID)
            }
            guard workspaceManager.activeWorkspaceID == route.workspaceID,
                  promptManager.activeComposeTabID == route.tabID
            else { return }

            oracleViewModel.selectSession(byShortID: route.chatID)
        }
    }
}
