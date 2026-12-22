import RepoPromptSettingsCore
import SwiftUI

// MARK: - ContentView

/// Non-publishing lifetime container so `ContentView` constructs `ContentViewModel`
/// once per window identity while `@Observable` handles fine-grained property tracking.
@MainActor
private final class ContentViewModelLifetimeOwner: ObservableObject {
    let viewModel: ContentViewModel

    init(windowState: WindowState) {
        viewModel = ContentViewModel(state: windowState)
    }
}

struct ContentView: View {
    @StateObject private var viewModelOwner: ContentViewModelLifetimeOwner

    private var viewModel: ContentViewModel {
        viewModelOwner.viewModel
    }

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
        _viewModelOwner = StateObject(wrappedValue: ContentViewModelLifetimeOwner(windowState: windowState))
    }

    var body: some View {
        ContentRootShellView(
            viewModel: viewModel,
            showWorkspaceSwitchOverlay: $showWorkspaceSwitchOverlay,
            onWorkspaceApproval: closeAllSheets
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
        .environmentObject(viewModel.workspaceManager)
    }

    private func closeAllSheets() {
        guard showWorkspaceSetup || showCreatePresetSheet || showMCPStatusSheet else { return }
        withAnimation {
            showWorkspaceSetup = false
            showCreatePresetSheet = false
            showMCPStatusSheet = false
        }
    }
}
