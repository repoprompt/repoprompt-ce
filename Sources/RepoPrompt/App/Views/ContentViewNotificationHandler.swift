import Foundation
import os
import SwiftUI

@MainActor
private func notificationTargetsWindow(_ note: Notification, windowState: WindowState) -> Bool {
    if let sender = note.object as? WindowState {
        return sender === windowState
    }
    if let id = note.userInfo?["windowID"] as? Int {
        return id == windowState.windowID
    }
    let target = WindowStatesManager.shared.allWindows.first(where: { $0.isCurrentlyFocused })
        ?? WindowStatesManager.shared.latestWindowState
    return target === windowState
}

// MARK: - Content View Notification Handler

/// Routes window-scoped `NotificationCenter` events through a single flat observer registry
/// instead of stacking dozens of `.onReceive` view modifiers around the root `ContentView`.
///
/// Keeping the observer table out of SwiftUI's generic `ModifiedContent` chain avoids deep
/// recursive `AttributeGraph` layout-descriptor walks during cold launch and makes adding
/// future settings deep links O(1) without stressing the Swift type-checker.
///
/// SEARCH-HELPER: ContentViewNotificationHandler, SettingsNotificationHandler,
/// AgentModeDeepLinkNotificationHandler, Agent Mode deep link,
/// Models settings tab handler, Permissions settings tab handler
struct ContentViewNotificationHandler: ViewModifier {
    let windowState: WindowState
    let onShowWizard: () -> Void
    let onShowMCPPopover: () -> Void
    let onShowCreatePresetSheet: () -> Void
    let onShowMCPStatusSheet: () -> Void
    let onShowRecommendationWizard: () -> Void
    let onAppWillRestartForUpdate: () -> Void

    @StateObject private var router = WindowNotificationRouter()

    func body(content: Content) -> some View {
        content
            .onAppear {
                router.install(
                    windowState: windowState,
                    onShowWizard: onShowWizard,
                    onShowMCPPopover: onShowMCPPopover,
                    onShowCreatePresetSheet: onShowCreatePresetSheet,
                    onShowMCPStatusSheet: onShowMCPStatusSheet,
                    onShowRecommendationWizard: onShowRecommendationWizard,
                    onAppWillRestartForUpdate: onAppWillRestartForUpdate
                )
            }
            .onDisappear {
                router.uninstall()
            }
    }
}

@MainActor
final class WindowNotificationRouter: ObservableObject {
    private final class TokenBox: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: [NSObjectProtocol]())

        func replace(with next: [NSObjectProtocol]) {
            let previous = lock.withLock { tokens -> [NSObjectProtocol] in
                let old = tokens
                tokens = next
                return old
            }
            for token in previous {
                NotificationCenter.default.removeObserver(token)
            }
        }

        func clear() {
            replace(with: [])
        }

        deinit {
            clear()
        }
    }

    private struct Handlers {
        var onShowWizard: () -> Void
        var onShowMCPPopover: () -> Void
        var onShowCreatePresetSheet: () -> Void
        var onShowMCPStatusSheet: () -> Void
        var onShowRecommendationWizard: () -> Void
        var onAppWillRestartForUpdate: () -> Void
    }

    private static let settingsTabRoutes: [(Notification.Name, SettingsTab?)] = [
        (.showSettingsPopover, nil),
        (.showAPISettingsTab, .apiGeneral),
        (.showManageWorkspacesTab, .manageWorkspaces),
        (.showManagePresetsTab, .managePresets),
        (.showMCPSettingsTab, .mcp),
        (.showCLIProvidersTab, .cliProviders),
        (.showAgentModeSettingsTab, .agentMode),
        (.showNotificationSettingsTab, .notifications),
        (.showAgentModelsSettingsTab, .agentModels),
        (.showAgentPermissionsSettingsTab, .agentPermissions),
        (.showWorkspaceApprovalsSettingsTab, .permissions),
        (.showModelPresetsTab, .modelPresets),
        (.showCopyPresetsTab, .copyPresets),
        (.showChatPresetsTab, .chatPresets),
        (.showContextBuilderSettingsTab, .contextBuilder),
        (.showLicenseUpdatesTab, .licenseUpdates),
        (.showKeyboardShortcutsSettingsTab, .keyboardShortcuts)
    ]

    private let tokenBox = TokenBox()
    private weak var installedWindowState: WindowState?
    private var handlers: Handlers?

    func install(
        windowState: WindowState,
        onShowWizard: @escaping () -> Void,
        onShowMCPPopover: @escaping () -> Void,
        onShowCreatePresetSheet: @escaping () -> Void,
        onShowMCPStatusSheet: @escaping () -> Void,
        onShowRecommendationWizard: @escaping () -> Void,
        onAppWillRestartForUpdate: @escaping () -> Void
    ) {
        handlers = Handlers(
            onShowWizard: onShowWizard,
            onShowMCPPopover: onShowMCPPopover,
            onShowCreatePresetSheet: onShowCreatePresetSheet,
            onShowMCPStatusSheet: onShowMCPStatusSheet,
            onShowRecommendationWizard: onShowRecommendationWizard,
            onAppWillRestartForUpdate: onAppWillRestartForUpdate
        )
        guard installedWindowState !== windowState else { return }
        installedWindowState = windowState

        let center = NotificationCenter.default
        var tokens: [NSObjectProtocol] = []
        tokens.reserveCapacity(Self.settingsTabRoutes.count + 7)

        func addObserver(_ name: Notification.Name, handler: @escaping @MainActor (Notification) -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self, weak windowState] note in
                MainActor.assumeIsolated {
                    guard let router = self, let windowState, router.installedWindowState === windowState else { return }
                    handler(note)
                }
            }
            tokens.append(token)
        }

        addObserver(.showAgentOnboardingWizard) { [weak self] _ in
            self?.handlers?.onShowWizard()
        }

        addObserver(.showMCPServerPopover) { [weak self, weak windowState] note in
            guard let windowState else { return }
            if let id = note.userInfo?["windowID"] as? Int, id != windowState.windowID {
                return
            }
            self?.handlers?.onShowMCPPopover()
        }

        addObserver(.showCreatePresetSheet) { [weak self, weak windowState] note in
            guard let windowState,
                  let id = note.userInfo?["windowID"] as? Int,
                  id == windowState.windowID
            else { return }
            self?.handlers?.onShowCreatePresetSheet()
        }

        addObserver(.showMCPStatusWindow) { [weak self, weak windowState] note in
            guard let windowState,
                  let id = note.userInfo?["windowID"] as? Int,
                  id == windowState.windowID
            else { return }
            self?.handlers?.onShowMCPStatusSheet()
        }

        addObserver(.showRecommendationWizard) { [weak self, weak windowState] note in
            guard let windowState,
                  let id = note.userInfo?["windowID"] as? Int,
                  id == windowState.windowID
            else { return }
            self?.handlers?.onShowRecommendationWizard()
        }

        addObserver(.appWillRestartForUpdate) { [weak self] _ in
            self?.handlers?.onAppWillRestartForUpdate()
        }

        addObserver(.showModelRouterSettingsTab) { [weak windowState] note in
            guard let windowState, notificationTargetsWindow(note, windowState: windowState) else { return }
            if let section = note.userInfo?["agentDecisionsSection"]
                as? SettingsWindowCoordinator.AgentDecisionsSection
            {
                SettingsWindowCoordinator.shared.openAgentDecisions(
                    windowState: windowState,
                    section: section
                )
            } else {
                SettingsWindowCoordinator.shared.open(windowState: windowState, selectedTab: .modelRouter)
            }
        }

        for (name, tab) in Self.settingsTabRoutes {
            addObserver(name) { [weak windowState] note in
                guard let windowState, notificationTargetsWindow(note, windowState: windowState) else { return }
                SettingsWindowCoordinator.shared.open(windowState: windowState, selectedTab: tab)
            }
        }

        tokenBox.replace(with: tokens)
    }

    func uninstall() {
        installedWindowState = nil
        handlers = nil
        tokenBox.clear()
    }
}
