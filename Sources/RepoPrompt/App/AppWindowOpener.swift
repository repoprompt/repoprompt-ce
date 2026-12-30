//
//  AppWindowOpener.swift
//  RepoPrompt
//
//  Created by Claude on 2025-01-15.
//
//  Singleton to store the SwiftUI openWindow action, enabling programmatic
//  window creation from non-SwiftUI contexts like WindowStatesManager.
//

import Observation
import RepoPromptDesignSystem
import SwiftUI

/// A restored host must not become key while AppKit inserts or orders it.
/// Keep normal keyboard and native tab behavior for all later user actions.
final class RestoredWorkspaceWindow: NSWindow {
    private var placingInBackground = false
    override var canBecomeKey: Bool {
        !placingInBackground && super.canBecomeKey
    }

    override var canBecomeMain: Bool {
        !placingInBackground && super.canBecomeMain
    }

    /// The only place a restored host window is built. SwiftUI scene windows run their content under
    /// the toolbar; without the same style mask a restored window's sidebar starts below it.
    static func hosting(_ controller: NSViewController) -> RestoredWorkspaceWindow {
        let window = RestoredWorkspaceWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.styleMask.insert(.fullSizeContentView)
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 1080, height: 720))
        return window
    }

    static func placeInBackground(_ window: NSWindow, asTab: Bool, perform: () -> Void) {
        guard let restored = window as? RestoredWorkspaceWindow else {
            perform()
            return
        }
        let mode = restored.tabbingMode
        let wasPlacing = restored.placingInBackground
        restored.placingInBackground = true
        // System Settings may prefer tabs even for a saved standalone window.
        if !asTab { restored.tabbingMode = .disallowed }
        defer {
            if !asTab { restored.tabbingMode = mode }
            restored.placingInBackground = wasPlacing
        }
        perform()
    }
}

/// Enables programmatic opening of new windows from non-SwiftUI contexts.
///
/// Each programmatic open passes a unique value to the new window. A window claims
/// only the intent for its own value, even when windows arrive out of order or after cancellation.
///
/// Usage:
/// 1. A SwiftUI view calls `install(openMainWindow:)` to register the action
/// 2. Non-SwiftUI code calls `openMainWindow(intent:)` to trigger window creation
@MainActor
@Observable
final class AppWindowOpener {
    static let shared = AppWindowOpener()
    let commandCenter: CommandCenterWindowOpener

    /// Unclaimed intents older than this are discarded so a failed open cannot tag a later window.
    nonisolated static let pendingIntentLifetime: Duration = .seconds(20)

    private struct PendingIntent {
        let intent: MainWindowOpenIntent
        let expiresAt: ContinuousClock.Instant
    }

    @ObservationIgnored private var openMainWindowImpl: ((UUID) -> Void)?
    @ObservationIgnored private var restoreContent: (@MainActor (WindowState) -> MainWindowRoot)?
    @ObservationIgnored private var restoredWindows: [Int: NSWindow] = [:]

    var canRestoreWindows: Bool {
        restoreContent != nil
    }

    /// Commands can provide the only scene action when every workspace is restored
    /// by AppKit. Install both destinations without waiting for a SwiftUI window.
    func installSceneActions(_ openWindow: OpenWindowAction, versionManager: VersionManager, sparkleManager: SparkleUpdaterManager) {
        restoreContent = { state in
            MainWindowRoot(
                content: WindowContentView(restoredState: state),
                versionManager: versionManager,
                sparkleManager: sparkleManager,
                fontScale: .shared
            )
        }
        installSceneActions(
            openMainWindow: { openWindow(id: "main", value: $0) },
            openCommandCenter: { openWindow(id: "command-center") }
        )
    }

    func installSceneActions(openMainWindow: @escaping (UUID) -> Void, openCommandCenter: @escaping () -> Void) {
        install(openMainWindow: openMainWindow)
        commandCenter.install(openCommandCenter)
    }

    /// SwiftUI's scene opener has no background ordering option. Attach and place the
    /// window before its first order, including for tabs that never appear at launch.
    private func openRestoredWindow(requestID: UUID, content: (WindowState) -> MainWindowRoot) {
        let state = WindowState(domainRuntime: AppDomainRuntimeComposition.shared.runtime, openRequestID: requestID)
        let controller = NSHostingController(rootView: content(state))
        controller.sceneBridgingOptions = .all
        let window = RestoredWorkspaceWindow.hosting(controller)
        window.center()
        restoredWindows[state.windowID] = window
        state.attachWindow(window)
        WindowStatesManager.shared.registerWindowState(state)
    }

    func windowWillClose(_ state: WindowState) {
        guard let window = restoredWindows.removeValue(forKey: state.windowID) else { return }
        // Keep the host alive through AppKit's close notification.
        Task { @MainActor [window] in
            WindowContentView.close(state)
            window.contentViewController = nil
        }
    }

    private(set) var pendingDockWindowRequestCount = 0
    @ObservationIgnored private var queuedURLWindowInFlight = false
    private(set) var pendingURLWindowRequest = false
    @ObservationIgnored private var pendingIntents: [UUID: PendingIntent] = [:]
    @ObservationIgnored private let clock = ContinuousClock()

    private init() {
        commandCenter = CommandCenterWindowOpener()
    }

    /// Installs the openWindow action from a SwiftUI view.
    /// MainWindowCommands supports zero-window startup; WindowContentView also installs on appearance.
    func install(openMainWindow: @escaping (UUID) -> Void) {
        openMainWindowImpl = openMainWindow

        let pendingRequestCount = pendingDockWindowRequestCount
        if pendingRequestCount > 0 { pendingDockWindowRequestCount = 0 }
        if pendingURLWindowRequest {
            pendingURLWindowRequest = false
            try? self.openMainWindow()
        }
        for _ in 0 ..< pendingRequestCount {
            try? self.openMainWindow()
        }
    }

    /// Requests a new, empty main window from the Dock menu or File ▸ New Workspace Window.
    /// Queues the request until SwiftUI has installed the window-opening action.
    func requestMainWindowFromDock() {
        requestEmptyMainWindow()
    }

    /// File ▸ New Workspace Window and Dock ▸ New Window. The window always opens on the workspace
    /// chooser (Default workspace) and never steals a saved window-restore entry.
    func requestEmptyMainWindow() {
        guard openMainWindowImpl != nil else {
            pendingDockWindowRequestCount += 1
            return
        }
        try? openMainWindow(intent: .empty)
    }

    func requestWindowForQueuedURLs(hasLiveWindows: Bool, hasPendingURLs: Bool) {
        guard !hasLiveWindows, hasPendingURLs, !queuedURLWindowInFlight else { return }
        queuedURLWindowInFlight = true
        if isAvailable {
            try? openMainWindow()
        } else {
            pendingURLWindowRequest = true
        }
    }

    func mainWindowRegistered() {
        queuedURLWindowInFlight = false
        if pendingURLWindowRequest { pendingURLWindowRequest = false }
    }

    /// Opens a new main window tagged with `intent`.
    /// - Throws: `WindowOpenError.openerUnavailable` if no action has been installed.
    func openMainWindow(intent: MainWindowOpenIntent = .empty) throws {
        let open: (UUID) -> Void
        switch intent {
        case .restore:
            guard let restoreContent else { throw WindowOpenError.openerUnavailable }
            open = { self.openRestoredWindow(requestID: $0, content: restoreContent) }
        case .empty, .mcp:
            guard let openMainWindowImpl else { throw WindowOpenError.openerUnavailable }
            open = openMainWindowImpl
        }
        let requestID = UUID()
        if intent != .empty {
            let now = clock.now
            pendingIntents = pendingIntents.filter { $0.value.expiresAt > now }
            pendingIntents[requestID] = PendingIntent(
                intent: intent, expiresAt: now.advanced(by: Self.pendingIntentLifetime)
            )
        }
        open(requestID)
    }

    /// Nil is SwiftUI's own launch/reopen window. A stale or cancelled scene value still
    /// represents a programmatic window and opens empty without consuming another request.
    func claimPendingIntent(for requestID: UUID?) -> MainWindowOpenIntent? {
        guard let requestID else { return nil }
        guard let pending = pendingIntents.removeValue(forKey: requestID),
              clock.now < pending.expiresAt
        else { return .empty }
        return pending.intent
    }

    /// Abandons this open without changing the meaning of any other scene value.
    func discardPendingIntent(_ intent: MainWindowOpenIntent) {
        pendingIntents = pendingIntents.filter { $0.value.intent != intent }
    }

    /// Checks if the opener is ready to create windows.
    var isAvailable: Bool {
        openMainWindowImpl != nil
    }

    #if DEBUG
        init(commandCenter: CommandCenterWindowOpener) {
            self.commandCenter = commandCenter
        }

        func resetForTesting() {
            openMainWindowImpl = nil
            restoreContent = nil
            pendingDockWindowRequestCount = 0
            queuedURLWindowInFlight = false
            pendingURLWindowRequest = false
            pendingIntents.removeAll()
        }
    #endif
}

/// Errors that can occur when opening windows programmatically.
enum WindowOpenError: Error, LocalizedError {
    case openerUnavailable
    case timedOut

    var errorDescription: String? {
        switch self {
        case .openerUnavailable:
            "Window opener not available. No SwiftUI view has installed the openWindow action."
        case .timedOut:
            "The requested window did not open in time."
        }
    }
}

struct MainWindowCommands: Commands {
    let versionManager: VersionManager
    let sparkleManager: SparkleUpdaterManager
    @Environment(\.openWindow) private var openWindow
    private let shortcutDisplay = GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(shortcutDisplay.title("New Workspace Window", for: .newWorkspaceWindow)) {
                AppWindowOpener.shared.requestMainWindowFromDock()
            }
            .onChange(of: true, initial: true) { _, _ in
                AppWindowOpener.shared.installSceneActions(
                    openWindow,
                    versionManager: versionManager,
                    sparkleManager: sparkleManager
                )
            }
        }
    }
}
