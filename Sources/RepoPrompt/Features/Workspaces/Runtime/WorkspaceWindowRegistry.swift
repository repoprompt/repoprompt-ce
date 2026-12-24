import Combine
import Foundation
import Observation
import SwiftUI

/// User-configurable policy controlling what windows RepoPrompt opens on app launch.
///
/// Kept backward-compatible with `autoRestoreWorkspacesEnabled_v2`: `.workspaceChooser` maps to
/// `false`, while `.allSavedWindows` and `.lastActiveWindow` map to `true`.
enum WindowStartupRestorePolicy: String, CaseIterable, Codable, Equatable {
    /// Reopen every eligible saved window and focus the durably last-active one.
    case allSavedWindows
    /// Reopen only the durably last-active saved window into the initial launch window.
    case lastActiveWindow
    /// Start on the workspace chooser without auto-restoring saved windows.
    case workspaceChooser

    var restoresSavedWindows: Bool {
        self != .workspaceChooser
    }

    var displayTitle: String {
        switch self {
        case .allSavedWindows:
            "Restore all windows"
        case .lastActiveWindow:
            "Restore last active window"
        case .workspaceChooser:
            "Open workspace chooser"
        }
    }
}

/// Narrow window-host surface consumed by `Features/Workspaces` without depending on `App/WindowState`.
@MainActor
protocol WorkspaceWindowHost: AnyObject {
    var windowID: Int { get }
    var isClosing: Bool { get }
    var isCurrentlyFocused: Bool { get }
    var workspaceManager: WorkspaceManagerViewModel { get }
    func drainTrackedAutosaves(for workspaceID: UUID) async
}

/// Narrow multi-window registry surface consumed by `Features/Workspaces` without depending on `App/WindowStateManager`.
@MainActor
protocol WorkspaceWindowRegistry: AnyObject {
    var workspaceActivityCoordinator: WorkspaceActivityCoordinator { get }
    var workspaceWindowHosts: [any WorkspaceWindowHost] { get }
    var startupRestorePolicy: WindowStartupRestorePolicy { get set }
    var autoRestoreWorkspacesEnabled: Bool { get set }
    var registryWillChange: AnyPublisher<Void, Never> { get }
    func countWindowsShowing(workspaceId: UUID) -> Int
}

@MainActor
enum WorkspaceWindowRegistryAccess {
    /// Installed by app composition (`WindowStatesManager`) so workspace services and views
    /// can resolve the process window registry without depending on `App/`.
    static var currentProvider: (@MainActor () -> any WorkspaceWindowRegistry)?

    static var current: (any WorkspaceWindowRegistry)? {
        currentProvider?()
    }
}

/// Reactive SwiftUI observer over `WorkspaceWindowRegistry` so Workspaces views observe
/// `startupRestorePolicy`, `autoRestoreWorkspacesEnabled`, and open-window active workspace IDs
/// without importing `WindowStatesManager`.
@MainActor
@Observable
final class WorkspaceWindowRegistryState {
    private var revision: UInt64 = 0
    @ObservationIgnored private var cancellable: AnyCancellable?
    @ObservationIgnored private weak var observedRegistry: (any WorkspaceWindowRegistry)?

    init(registry: (any WorkspaceWindowRegistry)? = nil) {
        if let registry {
            bind(registry)
        }
    }

    var registry: (any WorkspaceWindowRegistry)? {
        if let observedRegistry {
            return observedRegistry
        }
        let current = WorkspaceWindowRegistryAccess.current
        bind(current)
        return current
    }

    var startupRestorePolicy: WindowStartupRestorePolicy {
        get {
            _ = revision
            return registry?.startupRestorePolicy ?? .workspaceChooser
        }
        set {
            registry?.startupRestorePolicy = newValue
            revision &+= 1
        }
    }

    var autoRestoreWorkspacesEnabled: Bool {
        get {
            _ = revision
            return registry?.autoRestoreWorkspacesEnabled ?? false
        }
        set {
            registry?.autoRestoreWorkspacesEnabled = newValue
            revision &+= 1
        }
    }

    var activeWorkspaceIDs: Set<UUID> {
        _ = revision
        return Set((registry?.workspaceWindowHosts ?? []).compactMap { $0.workspaceManager.activeWorkspace?.id })
    }

    private func bind(_ candidate: (any WorkspaceWindowRegistry)?) {
        guard let candidate else { return }
        if let observedRegistry, observedRegistry === candidate {
            return
        }
        observedRegistry = candidate
        cancellable = candidate.registryWillChange.sink { [weak self] _ in
            self?.revision &+= 1
        }
    }
}
