import Combine
import Foundation
import RepoPromptFoundation
import RepoPromptWorkspaceContext

/// Combine event bridge for non-view consumers of `WorkspaceFilesViewModel`.
@MainActor
final class WorkspaceFilesEventBus {
    private let rootFoldersSubject = CurrentValueSubject<[FolderViewModel], Never>([])
    private let selectedFilesSubject = CurrentValueSubject<[FileViewModel], Never>([])
    private let autoCodemapFilesSubject = CurrentValueSubject<[FileViewModel], Never>([])
    private let manualCodemapFilesSubject = CurrentValueSubject<[FileViewModel], Never>([])
    private let codemapAutoEnabledSubject = CurrentValueSubject<Bool, Never>(true)
    private let isLoadingSubject = CurrentValueSubject<Bool, Never>(false)
    private let selectionSlicesByFileIDSubject = CurrentValueSubject<[UUID: [LineRange]], Never>([:])

    var rootFoldersChanges: AnyPublisher<[FolderViewModel], Never> {
        rootFoldersSubject.eraseToAnyPublisher()
    }

    var selectedFilesChanges: AnyPublisher<[FileViewModel], Never> {
        selectedFilesSubject.eraseToAnyPublisher()
    }

    var autoCodemapFilesChanges: AnyPublisher<[FileViewModel], Never> {
        autoCodemapFilesSubject.eraseToAnyPublisher()
    }

    var manualCodemapFilesChanges: AnyPublisher<[FileViewModel], Never> {
        manualCodemapFilesSubject.eraseToAnyPublisher()
    }

    var codemapAutoEnabledChanges: AnyPublisher<Bool, Never> {
        codemapAutoEnabledSubject.eraseToAnyPublisher()
    }

    var isLoadingChanges: AnyPublisher<Bool, Never> {
        isLoadingSubject.eraseToAnyPublisher()
    }

    var selectionSlicesByFileIDChanges: AnyPublisher<[UUID: [LineRange]], Never> {
        selectionSlicesByFileIDSubject.eraseToAnyPublisher()
    }

    func sendRootFolders(_ folders: [FolderViewModel]) {
        rootFoldersSubject.send(folders)
    }

    func sendSelectedFiles(_ files: [FileViewModel]) {
        selectedFilesSubject.send(files)
    }

    func sendAutoCodemapFiles(_ files: [FileViewModel]) {
        autoCodemapFilesSubject.send(files)
    }

    func sendManualCodemapFiles(_ files: [FileViewModel]) {
        manualCodemapFilesSubject.send(files)
    }

    func sendCodemapAutoEnabled(_ enabled: Bool) {
        codemapAutoEnabledSubject.send(enabled)
    }

    func sendIsLoading(_ isLoading: Bool) {
        isLoadingSubject.send(isLoading)
    }

    func sendSelectionSlicesByFileID(_ slices: [UUID: [LineRange]]) {
        selectionSlicesByFileIDSubject.send(slices)
    }
}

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
