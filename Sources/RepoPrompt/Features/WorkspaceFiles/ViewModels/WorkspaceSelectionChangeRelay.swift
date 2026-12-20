import Combine
import RepoPromptWorkspaceContext

/// Bridges a window's synchronous selection notifications to SwiftUI and its files view.
@MainActor
final class WorkspaceSelectionChangeRelay {
    private typealias Event = (source: WorkspaceSelectionCoordinator, change: WorkspaceSelectionCoordinator.Change)
    private let events = PassthroughSubject<Event, Never>()
    private weak var files: WorkspaceFilesViewModel?

    init(files: WorkspaceFilesViewModel) {
        self.files = files
    }

    func receive(from coordinator: WorkspaceSelectionCoordinator, change: WorkspaceSelectionCoordinator.Change) {
        guard let files, files.workspaceManager?.selectionCoordinator === coordinator else { return }
        if change.source != .uiFlush, !change.source.isMCPSelectionSource {
            files.scheduleSelectionMirror(change, from: coordinator)
        }
        events.send((coordinator, change))
    }

    func publisher(for coordinator: WorkspaceSelectionCoordinator?) -> AnyPublisher<WorkspaceSelectionCoordinator.Change, Never> {
        events
            .compactMap { [weak coordinator] event in
                event.source === coordinator ? event.change : nil
            }
            .eraseToAnyPublisher()
    }
}
