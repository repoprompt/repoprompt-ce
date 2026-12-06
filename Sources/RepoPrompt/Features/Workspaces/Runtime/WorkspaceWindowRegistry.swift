import Combine
import Foundation
import SwiftUI

/// Narrow window-host surface consumed by `Features/Workspaces` without depending on `App/WindowState`.
@MainActor
protocol WorkspaceWindowHost: AnyObject {
    var windowID: Int { get }
    var isClosing: Bool { get }
    var isCurrentlyFocused: Bool { get }
    var workspaceManager: WorkspaceManagerViewModel { get }
    func hasActiveWorkPreventingDuplicateCleanup() -> Bool
    func drainTrackedAutosaves(for workspaceID: UUID) async
}

/// Narrow multi-window registry surface consumed by `Features/Workspaces` without depending on `App/WindowStateManager`.
@MainActor
protocol WorkspaceWindowRegistry: AnyObject {
    var workspaceActivityCoordinator: WorkspaceActivityCoordinator { get }
    var workspaceWindowHosts: [any WorkspaceWindowHost] { get }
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
/// `autoRestoreWorkspacesEnabled` and open-window active workspace IDs without importing `WindowStatesManager`.
@MainActor
final class WorkspaceWindowRegistryState: ObservableObject {
    private var cancellable: AnyCancellable?
    private weak var observedRegistry: (any WorkspaceWindowRegistry)?

    init(registry: (any WorkspaceWindowRegistry)? = nil) {
        bind(registry ?? WorkspaceWindowRegistryAccess.current)
    }

    var registry: (any WorkspaceWindowRegistry)? {
        if let observedRegistry {
            return observedRegistry
        }
        let current = WorkspaceWindowRegistryAccess.current
        bind(current)
        return current
    }

    var autoRestoreWorkspacesEnabled: Bool {
        get { registry?.autoRestoreWorkspacesEnabled ?? false }
        set {
            objectWillChange.send()
            registry?.autoRestoreWorkspacesEnabled = newValue
        }
    }

    var activeWorkspaceIDs: Set<UUID> {
        Set((registry?.workspaceWindowHosts ?? []).compactMap { $0.workspaceManager.activeWorkspace?.id })
    }

    private func bind(_ candidate: (any WorkspaceWindowRegistry)?) {
        guard let candidate else { return }
        if let observedRegistry, observedRegistry === candidate {
            return
        }
        observedRegistry = candidate
        cancellable = candidate.registryWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }
}
