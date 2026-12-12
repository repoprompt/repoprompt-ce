import Combine
import Foundation
import RepoPromptDomainRuntime
import RepoPromptWorkspaceCore

/// Library membership is a persisted choice, never inferred from a display name.
protocol WorkspaceMenuItem {
    var id: UUID { get }
    var name: String { get }
    var repoPaths: [String] { get }
    var lastUsed: Date { get }
    var isSystemWorkspace: Bool { get }
    var isHiddenInMenus: Bool { get }
    var isTemporaryWorkspace: Bool { get }
}

extension WorkspaceModel: WorkspaceMenuItem {}
extension DomainWorkspaceMetadata: WorkspaceMenuItem {
    var id: UUID {
        workspaceID
    }

    var isTemporaryWorkspace: Bool {
        WorkspaceLibraryClassification.isTemporary(isEphemeral: isEphemeral, isSavedWorkspace: isSavedWorkspace, repoPaths: repoPaths)
    }
}

extension DomainWorkspaceCatalogEntry: WorkspaceMenuItem {
    var workspaceColor: WorkspaceColor? {
        color.flatMap(WorkspaceColor.init(rawValue:))
    }

    var isTemporaryWorkspace: Bool {
        WorkspaceLibraryClassification.isTemporary(isEphemeral: isEphemeral, isSavedWorkspace: isSavedWorkspace, repoPaths: repoPaths)
    }
}

enum WorkspaceLibraryClassification {
    static func isTemporary(isEphemeral: Bool, isSavedWorkspace: Bool?, repoPaths: [String]) -> Bool {
        if isEphemeral { return true }
        if let isSavedWorkspace { return !isSavedWorkspace }
        return !repoPaths.isEmpty && repoPaths.allSatisfy { rawPath in
            let path = URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath).standardizedFileURL.path
            let components = URL(fileURLWithPath: path).pathComponents
            return path.hasPrefix("/tmp/") || path.hasPrefix("/private/tmp/")
                || path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path + "/")
                || components.contains(".repoprompt-worktrees")
                || zip(components, components.dropFirst()).contains { $0 == ".codex" && $1 == "worktrees" }
        }
    }
}

/// Shared by existing menu callers and the authority-backed chooser; ranking is unchanged.
enum WorkspaceMenuPolicy {
    static func items<Item: WorkspaceMenuItem>(in workspaces: [Item], query: WorkspaceMenuQuery = .init()) -> [Item] {
        var items = workspaces
        if !query.includeSystem { items = items.filter { !$0.isSystemWorkspace } }
        if !query.includeHidden { items = items.filter { !$0.isHiddenInMenus } }
        if !query.includeTemporary { items = items.filter { !$0.isTemporaryWorkspace } }
        if query.sortMostRecentFirst { items = WorkspaceRecentOrdering.sorted(items) }
        return items
    }
}

enum WorkspaceChooserQuery: Equatable {
    enum Collection: Equatable {
        case saved, temporary
    }

    case compact(maxRecent: Int)
    case expanded(collection: Collection, searchText: String)

    var collection: Collection? {
        if case let .expanded(collection, _) = self { return collection }
        return nil
    }

    var rawSearchText: String {
        if case let .expanded(_, text) = self { return text }
        return ""
    }

    var trimmedSearchText: String {
        rawSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func candidates<Item: WorkspaceMenuItem>(in items: [Item]) -> [Item] {
        switch self {
        case .compact:
            return WorkspaceMenuPolicy.items(in: items)
        case let .expanded(collection, _):
            let search = trimmedSearchText
            return WorkspaceMenuPolicy.items(in: items, query: .init(includeTemporary: true)).filter {
                $0.isTemporaryWorkspace == (collection == .temporary)
                    && (
                        search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)
                            || $0.repoPaths.contains { $0.localizedCaseInsensitiveContains(search) }
                    )
            }
        }
    }

    func applying(to presentation: WorkspaceChooserPresentation) -> WorkspaceChooserPresentation {
        guard case let .ready(catalog, refresh) = presentation else { return presentation }
        let candidates = candidates(in: catalog.workspaces)
        var rows = candidates.filter { catalog.openingAvailability(for: $0) == .available }
        if case let .compact(maxRecent) = self { rows = Array(rows.prefix(maxRecent)) }
        if rows.isEmpty, refresh == .current,
           candidates.contains(where: { catalog.openingAvailability(for: $0) == nil })
        {
            return .loading
        }
        return .ready(.init(workspaces: rows, source: catalog.source), refresh: refresh)
    }
}

#if DEBUG
    /// Inputs consumed at the actual results branch, never reconstructed from manager getters.
    struct WorkspaceChooserConsumption: Equatable {
        enum Kind: Equatable { case loading, failed, ready }
        enum Layout: Equatable { case compact, expanded }
        enum Collection: Equatable { case recent, saved, temporary }
        let kind: Kind
        let orderedIDs: [UUID]
        let query: WorkspaceChooserQuery
        let source: WorkspaceChooserCatalog.Source?
        let failure: WorkspaceChooserFailure?

        var layout: Layout {
            if case .compact = query { return .compact }
            return .expanded
        }

        var collection: Collection {
            switch query {
            case .compact: .recent
            case .expanded(collection: .saved, searchText: _): .saved
            case .expanded(collection: .temporary, searchText: _): .temporary
            }
        }

        var rawQuery: String {
            query.rawSearchText
        }

        var trimmedQuery: String {
            query.trimmedSearchText
        }

        var failureID: UUID? {
            failure?.id
        }

        var recovery: WorkspaceChooserRecovery {
            failure?.recovery ?? .idle
        }
    }
#endif

/// Coherent workspace-chooser state owned by `WorkspaceManagerViewModel` (#1142). Loading and
/// failure carry no rows, so constructor-loaded legacy membership can never read as accepted.
enum WorkspaceChooserPresentation: Equatable {
    case loading
    case failed(WorkspaceChooserFailure)
    /// `ready` means the rows are usable; an incomplete authority stamp always carries a failed refresh.
    case ready(WorkspaceChooserCatalog, refresh: WorkspaceChooserRefresh)

    var failure: WorkspaceChooserFailure? {
        switch self {
        case .loading, .ready(_, refresh: .current): nil
        case let .failed(failure), let .ready(_, refresh: .failed(failure)): failure
        }
    }
}

/// Stores full, current clearance witnesses without invalidating the chooser for witness-only reports.
/// Healthy complete stamp-only updates still reach the subject, but do not invalidate the manager.
/// Real changes retain @Published's synchronous preassignment delivery; newer reentrant writes win.
@MainActor
@propertyWrapper
final class WorkspaceChooserPublication {
    private var value: WorkspaceChooserPresentation
    private let publications: CurrentValueSubject<WorkspaceChooserPresentation, Never>
    private var writeGeneration: UInt64 = 0

    init(wrappedValue: WorkspaceChooserPresentation) {
        value = wrappedValue
        publications = CurrentValueSubject(wrappedValue)
    }

    @available(*, unavailable, message: "Use on an ObservableObject instance")
    var wrappedValue: WorkspaceChooserPresentation {
        get { fatalError() }
        set { fatalError() }
    }

    var projectedValue: AnyPublisher<WorkspaceChooserPresentation, Never> {
        Deferred { [self] in
            var initial = true
            return publications.map { [weak self] publication in
                // The subject's last emission may predate a silent witness update.
                if initial {
                    initial = false
                    return self?.value ?? publication
                }
                return publication
            }.eraseToAnyPublisher()
        }.eraseToAnyPublisher()
    }

    static subscript<Owner: ObservableObject>(
        _enclosingInstance owner: Owner,
        wrapped wrappedKeyPath: ReferenceWritableKeyPath<Owner, WorkspaceChooserPresentation>,
        storage storageKeyPath: ReferenceWritableKeyPath<Owner, WorkspaceChooserPublication>
    ) -> WorkspaceChooserPresentation where Owner.ObjectWillChangePublisher == ObservableObjectPublisher {
        get { owner[keyPath: storageKeyPath].value }
        set {
            let storage = owner[keyPath: storageKeyPath]
            storage.writeGeneration += 1
            let generation = storage.writeGeneration
            // Compare to the announced value, which can lead the getter during synchronous delivery.
            if !storage.publications.value.hasEquivalentUI(to: newValue) {
                if !storage.publications.value.hasOnlyCompleteAuthorityStampChange(to: newValue) {
                    owner.objectWillChange.send()
                }
                guard generation == storage.writeGeneration else { return }
                storage.publications.send(newValue)
            }
            guard generation == storage.writeGeneration else { return }
            storage.value = newValue
        }
    }
}

private extension WorkspaceChooserPresentation {
    /// This narrows only the broad manager notification, never subject delivery or authority storage.
    func hasOnlyCompleteAuthorityStampChange(to other: Self) -> Bool {
        guard case let .ready(lhs, .current) = self,
              case let .ready(rhs, .current) = other,
              case let .authority(lhsStamp) = lhs.source,
              case let .authority(rhsStamp) = rhs.source,
              lhsStamp.isComplete, rhsStamp.isComplete
        else { return false }
        return lhs.workspaces == rhs.workspaces
            && lhs.openingTargets == rhs.openingTargets
            && lhs.openingEvidence == rhs.openingEvidence
            && lhs.unavailableDocuments == rhs.unavailableDocuments
            && lhsStamp != rhsStamp
    }

    func hasEquivalentUI(to other: Self) -> Bool {
        func equivalent(_ lhs: WorkspaceChooserFailure, _ rhs: WorkspaceChooserFailure) -> Bool {
            lhs.kind == rhs.kind && lhs.recovery == rhs.recovery
        }
        switch (self, other) {
        case (.loading, .loading): return true
        case let (.failed(lhs), .failed(rhs)): return equivalent(lhs, rhs)
        case let (.ready(lhs, lhsRefresh), .ready(rhs, rhsRefresh)):
            guard lhs == rhs else { return false }
            switch (lhsRefresh, rhsRefresh) {
            case (.current, .current): return true
            case let (.failed(lhs), .failed(rhs)): return equivalent(lhs, rhs)
            default: return false
            }
        default: return false
        }
    }
}

struct WorkspaceChooserCatalog: Equatable {
    enum Source: Equatable {
        case local
        case authority(WorkspaceChooserAcceptanceStamp)
    }

    var workspaces: [WorkspaceModel]
    let source: Source

    var unavailableDocuments: Set<UUID> = []
    var openingTargets: [UUID: WorkspaceOpeningAvailability.Target] = [:]
    var openingEvidence: [WorkspaceOpeningAvailability.Target: WorkspaceOpeningAvailability] = [:]

    func openingAvailability(for workspace: WorkspaceModel) -> WorkspaceOpeningAvailability? {
        if unavailableDocuments.contains(workspace.id) { return .documentUnavailable }
        guard let target = openingTargets[workspace.id] else { return .available }
        return openingEvidence[target]
    }

    var selectableWorkspaces: [WorkspaceModel] {
        workspaces.filter { openingAvailability(for: $0) == .available }
    }

    /// Applies one admitted local mutation (`old` → `new`) to retained rows: touched IDs update or
    /// leave, locally added IDs join, and untouched rows (even if absent from both) are kept, so a
    /// local edit can never smuggle in membership from an incomplete reconciliation.
    mutating func applyLocalDelta(from old: [WorkspaceModel], to new: [WorkspaceModel]) {
        let oldByID = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let newByID = Dictionary(new.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let retainedIDs = Set(workspaces.map(\.id))
        workspaces = workspaces.compactMap { row in
            oldByID[row.id] == newByID[row.id] ? row : newByID[row.id]
        } + new.filter { oldByID[$0.id] == nil && !retainedIDs.contains($0.id) }
    }
}

enum WorkspaceChooserRefresh: Equatable {
    case current
    case failed(WorkspaceChooserFailure)
}

/// Identifies the accepted reconciliation whose rows a ready authority catalog shows.
struct WorkspaceChooserAcceptanceStamp: Equatable {
    let publicationSequence: UInt64
    let catalogRevision: UInt64
    let reconciliationGeneration: UInt64
    let isComplete: Bool
}
