import Combine
import Foundation
import Observation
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
    var consolidatedIntoWorkspaceID: UUID? { get }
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
        WorkspaceLifecycleKind.classify(
            isEphemeral: isEphemeral,
            isSavedWorkspace: isSavedWorkspace,
            repoPaths: repoPaths
        ) == .scratch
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
/// Healthy complete stamp-only updates still reach the subject, but do not invalidate Observation.
/// Real changes retain synchronous preassignment delivery; newer reentrant writes win.
@MainActor
final class WorkspaceChooserPublication: Observation.Observable {
    private let _$observationRegistrar = ObservationRegistrar()
    private var value: WorkspaceChooserPresentation
    private let publications: CurrentValueSubject<WorkspaceChooserPresentation, Never>
    private var writeGeneration: UInt64 = 0

    init(wrappedValue: WorkspaceChooserPresentation) {
        value = wrappedValue
        publications = CurrentValueSubject(wrappedValue)
    }

    var current: WorkspaceChooserPresentation {
        get {
            _$observationRegistrar.access(self, keyPath: \.current)
            return value
        }
        set {
            writeGeneration += 1
            let generation = writeGeneration
            // Compare to the announced value, which can lead the getter during synchronous delivery.
            if !publications.value.hasEquivalentUI(to: newValue) {
                let invalidatesObservation = !publications.value.hasOnlyCompleteAuthorityStampChange(to: newValue)
                defer {
                    if invalidatesObservation {
                        _$observationRegistrar.didSet(self, keyPath: \.current)
                    }
                }
                if invalidatesObservation {
                    _$observationRegistrar.willSet(self, keyPath: \.current)
                    guard generation == writeGeneration else { return }
                }
                publications.send(newValue)
                guard generation == writeGeneration else { return }
                value = newValue
            } else {
                guard generation == writeGeneration else { return }
                value = newValue
            }
        }
    }

    var publisher: AnyPublisher<WorkspaceChooserPresentation, Never> {
        publications.replayingCommittedValue(of: self) { $0.value }
    }
}

private extension CurrentValueSubject where Failure == Never {
    /// A silent witness change or a nested preassignment can leave the last emission
    /// out of sync with storage. Seed each subscription from the owner at delivery time.
    @MainActor
    func replayingCommittedValue<Owner: AnyObject>(
        of owner: Owner?,
        read: @escaping @MainActor (Owner) -> Output
    ) -> AnyPublisher<Output, Never> {
        Deferred { [weak owner] in
            var initial = true
            return self.map { [weak owner] publication in
                guard initial else { return publication }
                initial = false
                guard let owner else { return publication }
                return read(owner)
            }
        }.eraseToAnyPublisher()
    }
}

/// Combine event bridge for non-view consumers of `WorkspaceManagerViewModel`.
/// Preserves synchronous preassignment (`willSet`) delivery for Combine subscribers.
@MainActor
final class WorkspaceManagerEventBus {
    private weak var manager: WorkspaceManagerViewModel?
    let chooserPublication = WorkspaceChooserPublication(wrappedValue: .loading)
    private let workspacesSubject = CurrentValueSubject<[WorkspaceModel], Never>([])
    private let activeWorkspaceIDSubject = CurrentValueSubject<UUID?, Never>(nil)
    private let activeWorkspaceSwitchSubject = CurrentValueSubject<WorkspaceSwitchActivity?, Never>(nil)
    private let domainWorkspaceAuthorityIssueSubject = CurrentValueSubject<DomainWorkspaceAuthorityIssue?, Never>(nil)

    init(manager: WorkspaceManagerViewModel) {
        self.manager = manager
    }

    var workspacesChanges: AnyPublisher<[WorkspaceModel], Never> {
        workspacesSubject.replayingCommittedValue(of: manager) { $0.workspaces }
    }

    var activeWorkspaceIDChanges: AnyPublisher<UUID?, Never> {
        activeWorkspaceIDSubject.replayingCommittedValue(of: manager) { $0.activeWorkspaceID }
    }

    var activeWorkspaceSwitchChanges: AnyPublisher<WorkspaceSwitchActivity?, Never> {
        activeWorkspaceSwitchSubject.replayingCommittedValue(of: manager) { $0.activeWorkspaceSwitch }
    }

    var domainWorkspaceAuthorityIssueChanges: AnyPublisher<DomainWorkspaceAuthorityIssue?, Never> {
        domainWorkspaceAuthorityIssueSubject.replayingCommittedValue(of: manager) { $0.domainWorkspaceAuthorityIssue }
    }

    var workspaceChooserPresentationChanges: AnyPublisher<WorkspaceChooserPresentation, Never> {
        chooserPublication.publisher
    }

    var workspaceMetadataChanges: AnyPublisher<Void, Never> {
        Publishers.Merge(
            workspacesSubject.dropFirst().map { _ in () },
            activeWorkspaceIDSubject.dropFirst().map { _ in () }
        )
        .eraseToAnyPublisher()
    }

    var workspaceSelectionOrSwitchChanges: AnyPublisher<Void, Never> {
        Publishers.Merge3(
            activeWorkspaceIDSubject.dropFirst().map { _ in () },
            workspacesSubject.dropFirst().map { _ in () },
            activeWorkspaceSwitchSubject.dropFirst().map { _ in () }
        )
        .eraseToAnyPublisher()
    }

    func sendWorkspaces(_ workspaces: [WorkspaceModel]) {
        workspacesSubject.send(workspaces)
    }

    func sendActiveWorkspaceID(_ id: UUID?) {
        activeWorkspaceIDSubject.send(id)
    }

    func sendActiveWorkspaceSwitch(_ activity: WorkspaceSwitchActivity?) {
        activeWorkspaceSwitchSubject.send(activity)
    }

    func sendDomainWorkspaceAuthorityIssue(_ issue: DomainWorkspaceAuthorityIssue?) {
        domainWorkspaceAuthorityIssueSubject.send(issue)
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
