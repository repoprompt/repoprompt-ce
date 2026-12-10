//
//  AppWindowOpener.swift
//  RepoPrompt
//
//  Created by Claude on 2025-01-15.
//
//  Singleton to store the SwiftUI openWindow action, enabling programmatic
//  window creation from non-SwiftUI contexts like WindowStatesManager.
//

import SwiftUI

/// Enables programmatic opening of new windows from non-SwiftUI contexts.
///
/// Every programmatic open records a `MainWindowOpenIntent` *before* asking SwiftUI for the
/// window. The new `WindowState` claims the oldest pending intent at construction, which is how
/// restoration tells its own windows apart from user (`.empty`) and MCP (`.mcp`) windows. A window
/// with no pending intent is SwiftUI's own launch/reopen window.
///
/// Usage:
/// 1. A SwiftUI view calls `install(openMainWindow:)` to register the action
/// 2. Non-SwiftUI code calls `openMainWindow(intent:)` to trigger window creation
@MainActor
final class AppWindowOpener: ObservableObject {
    static let shared = AppWindowOpener()
    let commandCenter = CommandCenterWindowOpener()

    /// Unclaimed intents older than this are discarded so a failed open cannot tag a later window.
    nonisolated static let pendingIntentLifetime: Duration = .seconds(20)

    private struct PendingIntent {
        let intent: MainWindowOpenIntent
        let enqueuedAt: ContinuousClock.Instant
    }

    private var openMainWindowImpl: (() -> Void)?
    @Published private(set) var pendingDockWindowRequestCount = 0
    private var queuedURLWindowInFlight = false
    @Published private(set) var pendingURLWindowRequest = false
    private var pendingIntents: [PendingIntent] = []
    private let clock = ContinuousClock()

    private init() {}

    /// Installs the openWindow action from a SwiftUI view.
    /// MainWindowCommands supports zero-window startup; WindowContentView also installs on appearance.
    func install(openMainWindow: @escaping () -> Void) {
        openMainWindowImpl = openMainWindow

        let pendingRequestCount = pendingDockWindowRequestCount
        if pendingRequestCount > 0 { pendingDockWindowRequestCount = 0 }
        if pendingURLWindowRequest {
            pendingURLWindowRequest = false
            enqueue(.empty)
            openMainWindow()
        }
        for _ in 0 ..< pendingRequestCount {
            enqueue(.empty)
            openMainWindow()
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
        if let openMainWindowImpl {
            enqueue(.empty)
            openMainWindowImpl()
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
        guard let impl = openMainWindowImpl else {
            throw WindowOpenError.openerUnavailable
        }
        enqueue(intent)
        impl()
    }

    /// Claimed once by each new `WindowState`. `nil` means SwiftUI created the window itself
    /// (launch window or Dock reopen).
    func claimPendingIntent() -> MainWindowOpenIntent? {
        let now = clock.now
        pendingIntents.removeAll { $0.enqueuedAt.duration(to: now) > Self.pendingIntentLifetime }
        guard !pendingIntents.isEmpty else { return nil }
        return pendingIntents.removeFirst().intent
    }

    /// Drops an intent whose open was abandoned (for example a cancelled or timed-out waiter).
    func discardPendingIntent(_ intent: MainWindowOpenIntent) {
        guard let index = pendingIntents.firstIndex(where: { $0.intent == intent }) else { return }
        pendingIntents.remove(at: index)
    }

    /// Checks if the opener is ready to create windows.
    var isAvailable: Bool {
        openMainWindowImpl != nil
    }

    private func enqueue(_ intent: MainWindowOpenIntent) {
        pendingIntents.append(PendingIntent(intent: intent, enqueuedAt: clock.now))
    }

    #if DEBUG
        func installForTesting(openMainWindow: @escaping () -> Void) {
            openMainWindowImpl = openMainWindow
        }

        func resetForTesting() {
            openMainWindowImpl = nil
            pendingDockWindowRequestCount = 0
            queuedURLWindowInFlight = false
            pendingURLWindowRequest = false
            pendingIntents.removeAll()
        }

        var pendingIntentsForTesting: [MainWindowOpenIntent] {
            pendingIntents.map(\.intent)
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
    let title: String
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var opener = AppWindowOpener.shared

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(title) {
                opener.requestMainWindowFromDock()
            }
            .onChange(of: opener.pendingURLWindowRequest, initial: true) { _, _ in
                opener.install { openWindow(id: "main") }
            }
            .onChange(of: opener.pendingDockWindowRequestCount, initial: true) { _, _ in
                opener.install { openWindow(id: "main") }
            }
        }
    }
}
