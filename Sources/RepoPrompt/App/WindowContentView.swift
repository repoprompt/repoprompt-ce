//
//  WindowContentView.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-03-24.
//

import Observation
import RepoPromptDesignSystem
import RepoPromptSettingsUI
import SwiftUI

/// Narrow `@Observable` presentation state owned by `WindowState`. Leaf modifiers observe only
/// the exact property they read, so focus, occlusion, and title updates never rebuild the
/// `WindowContentView` root.
@MainActor
@Observable
final class WindowChromePresentation {
    var displayedWindowTitle: String = WindowTitleFormatter.defaultTitle {
        didSet {
            guard !displayedWindowTitleObservers.isEmpty else { return }
            let title = displayedWindowTitle
            for entry in displayedWindowTitleObservers {
                entry.action(title)
            }
        }
    }

    var isPresentationVisible: Bool = true
    var isCurrentlyFocused: Bool = false

    @ObservationIgnored private var displayedWindowTitleObservers: [(id: UUID, action: (String) -> Void)] = []

    @discardableResult
    func observeDisplayedWindowTitle(_ action: @escaping (String) -> Void) -> AppActivationSubscription {
        let id = UUID()
        displayedWindowTitleObservers.append((id: id, action: action))
        action(displayedWindowTitle)
        return AppActivationSubscription { [weak self] in
            Task { @MainActor [weak self] in
                self?.displayedWindowTitleObservers.removeAll { $0.id == id }
            }
        }
    }
}

/// Non-publishing lifetime container so `WindowContentView` owns its `WindowState` across scene
/// updates without subscribing `WindowContentView.body` to `WindowState.objectWillChange`.
@MainActor
private final class WindowStateLifetimeOwner: ObservableObject {
    let windowState: WindowState

    init(windowState: WindowState) {
        self.windowState = windowState
    }
}

private struct WindowChromePresentationModifier: ViewModifier {
    let chrome: WindowChromePresentation

    func body(content: Content) -> some View {
        content
            .environment(\.windowIsPresentationVisible, chrome.isPresentationVisible)
            // Let SwiftUI own the window title. Without this, the scene re-applies the
            // default app-name title over the workspace name whenever it refreshes the
            // window chrome (visible in both window titles and native tab names).
            .navigationTitle(chrome.displayedWindowTitle)
    }
}

struct MainWindowRoot: View {
    let content: WindowContentView
    let versionManager: VersionManager
    let sparkleManager: SparkleUpdaterManager
    @ObservedObject var fontScale: FontScaleManager

    var body: some View {
        content
            .environment(\.navigateToLoadedAgentSession) { sessionID in
                await AppDeepLinkRouter.shared.routeLoadedAgentSession(sessionID: sessionID)
            }
            .environmentObject(versionManager)
            .environmentObject(sparkleManager)
            .environmentObject(WindowStatesManager.shared)
            .environmentObject(fontScale)
            .toolbarRole(.automatic)
            .frame(minWidth: 948, idealWidth: 1080, minHeight: 600)
            .environment(\.font, fontScale.preset.font)
            .environment(\.repoPromptFontScalePreset, fontScale.preset)
    }
}

/// This view holds exactly one @StateObject WindowState, meaning
/// each new Window/Scene gets its own WindowState.
struct WindowContentView: View {
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject var versionManager: VersionManager
    /// Not observed: only the lifecycle callbacks below use it, and observing it re-evaluated every
    /// window root whenever any window opened or closed.
    private var windowStatesManager: WindowStatesManager {
        WindowStatesManager.shared
    }

    /// Passed directly (not `@EnvironmentObject`) so passive Sparkle update checks on app
    /// activation never invalidate `WindowContentView` or rebuild `ContentView`.
    private let sparkleManager: SparkleUpdaterManager

    /// Non-publishing lifetime owner for the window's `WindowState`.
    @StateObject private var owner: WindowStateLifetimeOwner

    private var windowState: WindowState {
        owner.windowState
    }

    private let hostedByAppKit: Bool

    init(restoredState: WindowState, sparkleManager: SparkleUpdaterManager? = nil) {
        hostedByAppKit = true
        self.sparkleManager = sparkleManager ?? SparkleUpdaterManager.shared
        _owner = StateObject(wrappedValue: WindowStateLifetimeOwner(windowState: restoredState))
    }

    init(openRequestID: UUID? = nil, sparkleManager: SparkleUpdaterManager? = nil) {
        hostedByAppKit = false
        self.sparkleManager = sparkleManager ?? SparkleUpdaterManager.shared
        _owner = StateObject(wrappedValue: WindowStateLifetimeOwner(windowState: WindowState(
            domainRuntime: AppDomainRuntimeComposition.shared.runtime,
            openRequestID: openRequestID
        )))
    }

    var body: some View {
        ContentView(windowState: windowState)
            .safeAreaInset(edge: .top) { GlobalSettingsPersistenceBlockBanner(allowsSessionDismissal: true) }
            .safeAreaInset(edge: .top) { WorkspaceRecoveryBackupBlockBanner(workspaceManager: windowState.workspaceManager) }
            .debugBuildWindowEdge()
            .environmentObject(windowState) // If your subviews need it
            .modifier(WindowChromePresentationModifier(chrome: windowState.chromePresentation))
            .environment(\.agentModePerfRecorder, windowState.agentModeViewModel.perfRecorder)
            .environmentObject(sparkleManager)
            .environmentObject(versionManager) // Pass versionManager to ContentView
            .removingSystemToolbarTitle()
            .background {
                if !hostedByAppKit {
                    WindowAccessor { windowState.attachWindow($0) }
                }
            }
            // Once the view appears, register it with WindowStatesManager
            .onAppear {
                StartupPhaseLog.mark(.windowAppeared, window: windowState.windowID)
                if !hostedByAppKit {
                    windowStatesManager.registerWindowState(windowState)
                }
                MCPExternalEventsMonitor.shared.scheduleCleanupOnce()
                GlobalKeyboardShortcutsCoordinator.shared.closeMenuShortcut.reconcile()

                GlobalKeyboardShortcutsCoordinator.shared.installUpdateAction { [sparkleManager] in
                    if sparkleManager.availableUpdate != nil {
                        sparkleManager.performAvailableUpdateAction()
                    } else if sparkleManager.canInitiateUpdateCheck {
                        sparkleManager.checkForUpdates()
                    }
                }

                // An AppKit host uses the global actions above but has no scene opener of its own.
                guard !hostedByAppKit else { return }
                AppWindowOpener.shared.mainWindowRegistered()
                AppWindowOpener.shared.installSceneActions(openWindow, versionManager: versionManager, sparkleManager: sparkleManager)
            }
            // Cleanup if the window goes away
            .onDisappear {
                guard !hostedByAppKit else { return }
                Self.close(windowState)
            }
            .sheet(isPresented: $versionManager.shouldShowWelcomeView) {
                WelcomeView(isPresented: $versionManager.shouldShowWelcomeView, versionManager: versionManager)
            }
            .sheet(isPresented: $versionManager.shouldShowVersionPopup) {
                VersionPopupView(isPresented: $versionManager.shouldShowVersionPopup)
            }
    }

    static func close(_ windowState: WindowState) {
        let windowStatesManager = WindowStatesManager.shared
        SettingsWindowCoordinator.shared.closeIfTargeting(windowState)

        // Stop focus/title side-effects early to avoid SwiftUI observation crashes during teardown.
        windowState.beginClose()

        // Save the current workspace state before closing, but avoid extra teardown work
        // or publish-heavy persistence once app termination has begun.
        if !windowStatesManager.isTerminating {
            windowState.workspaceManager.pollAndSaveState()
        }

        guard !windowStatesManager.isTerminating else {
            windowState.aiQueriesService.cancelQuery()
            windowState.mcpServer.stopServiceObservation()
            return
        }

        windowStatesManager.unregisterWindowState(windowState)
        Task { await windowState.tearDown() }
    }
}

private extension View {
    @ViewBuilder
    func removingSystemToolbarTitle() -> some View {
        if #available(macOS 15.0, *) {
            toolbar(removing: .title)
        } else {
            self
        }
    }
}
