import Combine
import Foundation
import Observation
import RepoPromptAgentRuntime
import RepoPromptSettingsCore

/// A secondary presentation, never a session runtime or persistence owner. Selection and drafts
/// belong to this window; the source reads only the exact canonical session the user selected.
@MainActor
@Observable
final class CommandCenterConversationModel {
    struct Snapshot: Equatable {
        let windowID: Int?
        let workspaceID: UUID
        let tabID: UUID?
        let title: String
        let provider: String
        let runState: String
        let rows: [AgentChatItem]
        let hasEarlierRows: Bool
        let hasPendingInteraction: Bool
    }

    struct Source {
        let isCurrent: @MainActor () -> Bool
        let snapshot: @MainActor (Int) -> Snapshot?
        let observeChanges: @MainActor (@escaping AgentTabSession.SessionAction) -> AgentRuntimeSubscription
    }

    enum LoadResult {
        case ready(Source)
        case saved(AgentSession, isCurrent: @MainActor () -> Bool = { true })
        case unavailable(String)
    }

    private enum Destination: Hashable {
        case session(CommandCenterSessionRow.ID)
        case newSession(UUID?)
    }

    typealias Loader = @MainActor (CommandCenterSessionRow) async -> LoadResult
    private(set) var selectedID: CommandCenterSessionRow.ID?
    private(set) var projectID: UUID?
    private(set) var snapshot: Snapshot?
    private(set) var message: String?
    private(set) var isLoading = false
    var draft = ""
    @ObservationIgnored private let load: Loader
    @ObservationIgnored private let isEnabled: @MainActor () -> Bool
    @ObservationIgnored private var destination = Destination.newSession(nil)
    @ObservationIgnored private var drafts: [Destination: String] = [:]
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var source: Source?
    @ObservationIgnored private var savedSession: AgentSession?
    @ObservationIgnored private var savedIsCurrent: (@MainActor () -> Bool)?
    @ObservationIgnored private var selectedRow: CommandCenterSessionRow?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var observation: AnyCancellable?
    @ObservationIgnored private var timer: AnyCancellable?
    private(set) var rowLimit = 500

    init(
        isEnabled: @escaping @MainActor () -> Bool = { GlobalSettingsStore.shared.experimentalCommandCenter() },
        load: @escaping Loader
    ) {
        self.isEnabled = isEnabled
        self.load = load
    }

    static func appModel() -> CommandCenterConversationModel {
        CommandCenterConversationModel(load: CommandCenterConversationHost.load)
    }

    func select(_ row: CommandCenterSessionRow) {
        guard isEnabled() else { return }
        detach()
        switchDraft(to: .session(row.id))
        selectedID = row.id
        selectedRow = row
        projectID = row.workspaceID
        rowLimit = 500
        isLoading = true
        let expected = generation
        loading = Task { [weak self] in
            guard let self, isEnabled(), !Task.isCancelled else { return }
            let result = await load(row)
            guard generation == expected, isEnabled(), !Task.isCancelled else { return }
            isLoading = false
            loading = nil
            switch result {
            case let .unavailable(reason): message = reason
            case let .ready(source):
                install(source)
            case let .saved(session, isCurrent):
                savedSession = session
                savedIsCurrent = isCurrent
                timer = Timer.publish(every: 3, tolerance: 0.75, on: .main, in: .default).autoconnect()
                    .sink { [weak self] _ in self?.refresh() }
                refresh()
            }
        }
    }

    /// Adopt only the originating Send receipt's exact owner, without another owner lookup.
    func presentCreatedSession(_ id: CommandCenterSessionRow.ID, source: Source?) {
        guard isEnabled() else { return }
        detach()
        switchDraft(to: .session(id))
        selectedID = id
        projectID = id.workspaceID
        rowLimit = 500
        guard let source, source.isCurrent() else {
            message = "Open this session in its project to inspect its state. No replacement owner was adopted."
            return
        }
        install(source)
    }

    private func install(_ source: Source) {
        self.source = source
        let subject = PassthroughSubject<Void, Never>()
        let subscription = source.observeChanges { subject.send(()) }
        observation = subject
            .handleEvents(receiveCancel: { subscription.cancel() })
            .throttle(for: .milliseconds(100), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] in self?.refresh() }
        // Check the captured incarnation; never follow a replacement owner.
        timer = Timer.publish(every: 3, tolerance: 0.75, on: .main, in: .default).autoconnect()
            .sink { [weak self] _ in self?.refresh() }
        refresh()
    }

    func newSession(projectID: UUID? = nil) {
        guard isEnabled() else { return }
        detach()
        selectedID = nil
        self.projectID = projectID
        switchDraft(to: .newSession(projectID))
    }

    func chooseProject(_ id: UUID?) {
        guard selectedID == nil, isEnabled() else { return }
        projectID = id
        // Destination changes are explicit, but must not discard the text being composed.
        let text = draft
        switchDraft(to: .newSession(id))
        if !text.isEmpty { draft = text }
    }

    func showEarlier() {
        guard isEnabled(), rowLimit < 5000 else { return }
        rowLimit = min(5000, rowLimit + 500)
        if savedSession != nil { snapshot = nil }
        refresh()
    }

    func refresh() {
        guard isEnabled() else { stop()
            return
        }
        if let savedSession, let selectedID {
            guard savedIsCurrent?() == true else {
                if let selectedRow { select(selectedRow) }
                return
            }
            guard snapshot == nil else { return }
            let rows = CommandCenterConversationRows.buildSaved(savedSession, limit: rowLimit)
            snapshot = Snapshot(
                windowID: nil, workspaceID: selectedID.workspaceID,
                tabID: savedSession.composeTabID,
                title: savedSession.name, provider: savedSession.agentKind ?? "",
                runState: "saved", rows: rows.rows, hasEarlierRows: rows.hasEarlier,
                hasPendingInteraction: false
            )
            return
        }
        guard let source else { return }
        guard source.isCurrent() else {
            detach()
            message = "This session's owner changed or closed. Select it again to reload, or open its workspace."
            return
        }
        // nil during the owner's terminal commit means retain the settled prior frame, not empty.
        if let next = source.snapshot(rowLimit), next != snapshot { snapshot = next }
    }

    func stop() {
        drafts[destination] = draft
        detach()
    }

    private func switchDraft(to next: Destination) {
        drafts[destination] = draft
        destination = next
        draft = drafts[next] ?? ""
    }

    private func detach() {
        generation = UUID()
        loading?.cancel()
        loading = nil
        observation = nil
        timer = nil
        source = nil
        savedSession = nil
        savedIsCurrent = nil
        selectedRow = nil
        snapshot = nil
        message = nil
        isLoading = false
    }
}

/// The owner's active-pane projection intentionally need not refresh for inactive tabs. Build this
/// window's display from retained canonical compacted turns plus the live mutable suffix instead;
/// never ask the owner to sync its active UI. Work is bounded to the requested tail (maximum 5,000).
enum CommandCenterConversationRows {
    /// Saved values are presentation only: no runtime normalization or persistence repair.
    static func buildSaved(_ session: AgentSession, limit: Int) -> (rows: [AgentChatItem], hasEarlier: Bool) {
        if let transcript = session.transcript {
            return build(transcript: transcript, working: session.workingSourceItems(), limit: limit)
        }
        let limit = max(1, min(limit, 5000))
        return (session.items.suffix(limit).map { $0.toItem() }, session.items.count > limit)
    }

    static func build(
        transcript: AgentTranscript, working: [AgentChatItem], limit requested: Int
    ) -> (rows: [AgentChatItem], hasEarlier: Bool) {
        let limit = max(1, min(requested, 5000))
        let turns = transcript.turns.suffix(limit)
        let live = Array(working.suffix(limit))
        let liveIDs = Set(live.map(\.id))
        let retained = turns.filter { $0.retentionTier != .full }.flatMap {
            AgentTranscriptProjectionBuilder.rows(for: $0, archived: $0.retentionTier == .archived)
        }.filter { !liveIDs.contains($0.id) }
        let visible = retained + live
        return (Array(visible.suffix(limit)), transcript.turns.count > turns.count || working.count > live.count || visible.count > limit)
    }
}

/// Pure browser projection. No payload reads, owner lookup, hydration or window activation.
enum CommandCenterRecentSessions {
    struct Row: Identifiable, Equatable {
        let session: CommandCenterSessionRow
        let workspaceName: String
        let rootSummary: String
        var id: CommandCenterSessionRow.ID {
            session.id
        }
    }

    static func inventoryWorkspaceIDs(in snapshot: CommandCenterSnapshot) -> [UUID] {
        snapshot.workspaces.filter { !$0.unavailable && $0.savedCount == nil }.map(\.id)
    }

    static func rows(in snapshot: CommandCenterSnapshot, matching search: String) -> [Row] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return snapshot.workspaces.flatMap { workspace in
            workspace.sessions.map { Row(session: $0, workspaceName: workspace.name, rootSummary: workspace.roots.joined(separator: " · ")) }
        }.filter {
            query.isEmpty || [$0.session.name, $0.workspaceName, $0.rootSummary]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }.sorted {
            if $0.session.activityDate != $1.session.activityDate { return $0.session.activityDate > $1.session.activityDate }
            if $0.workspaceName != $1.workspaceName { return $0.workspaceName.localizedStandardCompare($1.workspaceName) == .orderedAscending }
            if $0.session.workspaceID != $1.session.workspaceID { return $0.session.workspaceID.uuidString < $1.session.workspaceID.uuidString }
            return $0.session.sessionID.uuidString < $1.session.sessionID.uuidString
        }
    }
}
