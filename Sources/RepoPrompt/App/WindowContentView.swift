//
//  WindowContentView.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-03-24.
//

import RepoPromptDesignSystem
import RepoPromptSettingsUI
import SwiftUI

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

    @EnvironmentObject var sparkleManager: SparkleUpdaterManager

    /// The WindowState itself (your big manager of fileManager, promptManager, etc.)
    @StateObject private var windowState: WindowState

    init(openRequestID: UUID? = nil) {
        _windowState = StateObject(wrappedValue: WindowState(
            domainRuntime: AppDomainRuntimeComposition.shared.runtime,
            openRequestID: openRequestID
        ))
    }

    var body: some View {
        ContentView(windowState: windowState)
            .safeAreaInset(edge: .top) { GlobalSettingsPersistenceBlockBanner(allowsSessionDismissal: true) }
            .safeAreaInset(edge: .top) { WorkspaceRecoveryBackupBlockBanner(workspaceManager: windowState.workspaceManager) }
            .debugBuildWindowEdge()
            .environmentObject(windowState) // If your subviews need it
            .environment(\.windowIsPresentationVisible, windowState.isPresentationVisible)
            .environment(\.agentModePerfRecorder, windowState.agentModeViewModel.perfRecorder)
            .environmentObject(sparkleManager)
            .environmentObject(versionManager) // Pass versionManager to ContentView
            // Let SwiftUI own the window title. Without this, the scene re-applies the
            // default app-name title over the workspace name whenever it refreshes the
            // window chrome (visible in both window titles and native tab names).
            .navigationTitle(windowState.displayedWindowTitle)
            .removingSystemToolbarTitle()
            .background(
                WindowAccessor { newWindow in
                    // IMPORTANT: do not mutate SwiftUI @State here.
                    // Attach is internally guarded and safe even if called multiple times.
                    windowState.attachWindow(newWindow)
                }
            )
            // Once the view appears, register it with WindowStatesManager
            .onAppear {
                StartupPhaseLog.mark(.windowAppeared, window: windowState.windowID)
                windowStatesManager.registerWindowState(windowState)
                MCPExternalEventsMonitor.shared.scheduleCleanupOnce()
                GlobalKeyboardShortcutsCoordinator.shared.closeMenuShortcut.reconcile()

                GlobalKeyboardShortcutsCoordinator.shared.installUpdateAction { [sparkleManager] in
                    if sparkleManager.availableUpdate != nil {
                        sparkleManager.performAvailableUpdateAction()
                    } else if sparkleManager.canInitiateUpdateCheck {
                        sparkleManager.checkForUpdates()
                    }
                }

                AppWindowOpener.shared.mainWindowRegistered()
                AppWindowOpener.shared.install {
                    openWindow(id: "main", value: $0)
                }
                AppWindowOpener.shared.commandCenter.install { openWindow(id: "command-center") }
            }
            // Cleanup if the window goes away
            .onDisappear {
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
            // Example sheets or popups
            .sheet(isPresented: $versionManager.shouldShowWelcomeView) {
                WelcomeView(isPresented: $versionManager.shouldShowWelcomeView, versionManager: versionManager)
            }
            .sheet(isPresented: $versionManager.shouldShowVersionPopup) {
                VersionPopupView(isPresented: $versionManager.shouldShowVersionPopup)
            }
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
