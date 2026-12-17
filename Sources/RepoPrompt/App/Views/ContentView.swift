import RepoPromptSettingsCore
import SwiftUI

// MARK: - ContentView

struct ContentView: View {
    @StateObject private var viewModel: ContentViewModel

    @State private var showWorkspaceSetup = false

    /// Sheet for naming a brand-new preset
    @State private var showCreatePresetSheet = false

    // Stable state for toolbar popovers so they survive toolbar re-evaluation
    @State private var showMCPServerPopover = false
    @State private var showMCPStatusSheet = false
    @State private var showRecommendationsPopover = false
    @State private var showWorkspaceSwitchOverlay = false

    /// Recommendation wizard view model (lazy initialized)
    @State private var recommendationWizardViewModel: RecommendationWizardViewModel?

    /// Initialize with a single WindowState,
    /// then build a ContentViewModel from it.
    init(windowState: WindowState) {
        _viewModel = StateObject(wrappedValue: ContentViewModel(state: windowState))
    }

    var body: some View {
        ContentRootShellView(
            viewModel: viewModel,
            showWorkspaceSwitchOverlay: $showWorkspaceSwitchOverlay
        )
        .toolbar {
            ContentViewToolbarContent(
                windowState: viewModel.state,
                recommendationWizardViewModel: recommendationWizardViewModel,
                showRecommendationsPopover: $showRecommendationsPopover,
                showMCPServerPopover: $showMCPServerPopover
            )
        }
        .onAppear {
            showWorkspaceSwitchOverlay = viewModel.workspaceManager.isWorkspaceSwitchOverlayVisible

            // Evaluate initial route (workspace entry vs main) and auto-onboarding
            viewModel.evaluateInitialRouteIfNeeded()

            // Defer recommendation wizard initialization past the initial frame so
            // provider status evaluation does not compete with first-window presentation.
            if recommendationWizardViewModel == nil {
                Task { @MainActor in
                    guard !viewModel.state.isClosing, recommendationWizardViewModel == nil else { return }
                    let engine = AutoRecommendationEngine(
                        settingsStore: GlobalSettingsStore.shared,
                        profileSettingsManager: GlobalSettingsStore.shared,
                        apiSettingsViewModel: viewModel.apiSettingsViewModel
                    )
                    recommendationWizardViewModel = RecommendationWizardViewModel(
                        engine: engine,
                        settingsStore: GlobalSettingsStore.shared,
                        workspaceManager: viewModel.workspaceManager,
                        windowID: viewModel.state.windowID
                    )
                }
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: .workspaceSwitchOverlayDidChange,
                object: viewModel.workspaceManager
            )
        ) { notification in
            if let isVisible = notification.userInfo?["isVisible"] as? Bool {
                showWorkspaceSwitchOverlay = isVisible
            }
        }
        .workspaceSwitchConfirmation(manager: viewModel.workspaceManager)
        .modifier(ContentViewSheetPresenter(
            viewModel: viewModel,
            showWorkspaceSetup: $showWorkspaceSetup,
            showCreatePresetSheet: $showCreatePresetSheet,
            showMCPStatusSheet: $showMCPStatusSheet,
            recommendationWizardViewModel: recommendationWizardViewModel
        ))
        .modifier(ContentViewNotificationHandler(
            windowState: viewModel.state,
            onShowWizard: { viewModel.presentSetupGuide() },
            onShowMCPPopover: { showMCPServerPopover = true },
            onShowCreatePresetSheet: { showCreatePresetSheet = true },
            onShowMCPStatusSheet: {
                if !viewModel.isMCPApprovalPresentedHere {
                    showMCPStatusSheet = true
                }
            },
            onShowRecommendationWizard: {
                recommendationWizardViewModel?.refresh(navigation: .resetToIntro)
                showRecommendationsPopover = true
            },
            onAppWillRestartForUpdate: { closeAllSheets() }
        ))
        // Close all sheets when a connection approval request comes in
        .onChange(of: viewModel.isMCPApprovalPresentedHere, initial: true) { _, isVisible in
            if isVisible {
                closeAllSheets()
            }
        }
        // Close all sheets when a workspace approval request comes in for this window.
        // Isolated into a zero-layout observer so singleton approval updates never rebuild ContentView.
        .background(
            WorkspaceApprovalSheetDismissBridge(
                windowID: viewModel.state.windowID,
                onPresented: closeAllSheets
            )
        )
        .environmentObject(viewModel.workspaceManager)
    }

    private func closeAllSheets() {
        withAnimation {
            showWorkspaceSetup = false
            showCreatePresetSheet = false
            showMCPStatusSheet = false
        }
    }
}

private struct WorkspaceApprovalSheetDismissBridge: View {
    let windowID: Int
    let onPresented: () -> Void
    @ObservedObject private var workspaceApprovalManager = WorkspaceApprovalManager.shared

    /// Mirrors the shell's presentation scope so an approval targeted at another
    /// window does not dismiss this window's sheets.
    private var isWorkspaceApprovalPresentedHere: Bool {
        workspaceApprovalManager.isApprovalOverlayVisible
            && workspaceApprovalManager.pendingRequest != nil
            && WorkspaceApprovalPresentationPolicy.shouldPresent(
                targetWindowID: workspaceApprovalManager.presentedTargetWindowID,
                inWindowID: windowID
            )
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: isWorkspaceApprovalPresentedHere) { _, isPresented in
                if isPresented {
                    onPresented()
                }
            }
    }
}
