import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

extension AgentSessionDataService {
    /// An absent history is empty. An existing but unreadable or unindexed history is unknown.
    func linkCensusMetadata(for workspace: AgentSessionWorkspaceDescriptor) async throws -> [AgentSessionMeta]? {
        guard let cached = try await fastMetadataRecordsIfAvailable(for: workspace) else {
            return try existingAgentSessionsFolder(for: workspace) == nil ? [] : nil
        }
        return cached.records.compactMap {
            guard $0.workspaceID == workspace.id else { return nil }
            return $0.agentSessionMeta(lastModifiedOverride: $0.lastActivityAt)
        }
    }
}

extension AgentSessionLinkSubagentCensus {
    /// Prefer explicit carrier bindings. Older stashes may have only the compose tab ID.
    struct TabMembership: Equatable {
        private var activeSessions = Set<UUID>()
        private var activeTabs = Set<UUID>()
        private var stashedSessions = Set<UUID>()
        private var unboundStashes = Set<UUID>()

        init(_ claims: [DomainProtectedAgentIdentity]) {
            for claim in claims {
                if claim.location == .composed {
                    activeTabs.insert(claim.tabID)
                    if let id = claim.activeAgentSessionID { activeSessions.insert(id) }
                } else if let id = claim.activeAgentSessionID {
                    stashedSessions.insert(id)
                } else {
                    unboundStashes.insert(claim.tabID)
                }
            }
        }

        func isStashed(_ id: UUID, tabID: UUID?) -> Bool {
            if activeSessions.contains(id) { return false }
            if stashedSessions.contains(id) { return true }
            guard let tabID, !activeTabs.contains(tabID) else { return false }
            return unboundStashes.contains(tabID)
        }
    }

    @MainActor
    init(
        metadata: [AgentSessionMeta],
        entries: [UUID: AgentSessionIndexEntry],
        sessions: [AgentTabSession],
        tabs: TabMembership,
        titles: [UUID: String] = [:],
        deletion: AgentSessionDeletionRegistry = .shared
    ) {
        var parents: [UUID: UUID] = [:]
        let persisted = metadata.compactMap { row -> Record? in
            guard !deletion.isPermanentlyDeleted(sessionID: row.id) else { return nil }
            parents[row.id] = row.parentSessionID
            return Record(
                sessionID: row.id,
                parentSessionID: row.parentSessionID,
                isLiveInFlight: false,
                isStashed: tabs.isStashed(row.id, tabID: row.composeTabID),
                name: row.name,
                lastActivityAt: row.lastModified
            )
        }
        let index = entries.values.compactMap { row -> Record? in
            guard !deletion.isPermanentlyDeleted(sessionID: row.id) else { return nil }
            parents[row.id] = row.parentSessionID
            return Record(
                sessionID: row.id,
                parentSessionID: row.parentSessionID,
                isLiveInFlight: false,
                isStashed: tabs.isStashed(row.id, tabID: row.tabID),
                name: row.name,
                lastActivityAt: row.savedAt
            )
        }
        let live = sessions.compactMap { session -> Record? in
            guard let id = session.activeAgentSessionID, !deletion.isPermanentlyDeleted(sessionID: id) else { return nil }
            return Record(
                sessionID: id, parentSessionID: session.parentSessionID ?? (session.hasLoadedPersistedState ? nil : parents[id]),
                isLiveInFlight: session.runState.isActive, isStashed: tabs.isStashed(id, tabID: session.tabID),
                name: titles[id], lastActivityAt: session.lastActivityAt
            )
        }
        self.init(persisted: persisted, index: index, live: live)
    }
}

/// One partition per observed workspace, retained by its independent activations. No presenter required.
@MainActor
final class AgentSessionLinkCensusStore {
    private let workspaceID: UUID
    private weak var runtime: AgentSessionRuntimeStore?
    private var descriptor: AgentSessionWorkspaceDescriptor?
    private var generation = 0
    private var tabRevision: UInt64?
    private var tabs: AgentSessionLinkSubagentCensus.TabMembership?
    private var metadata: [AgentSessionMeta]?
    private(set) var available = false
    private var bindings: Task<Void, Never>?
    private var subscriptions: [AnyCancellable] = []
    private(set) var census = AgentSessionLinkSubagentCensus()
    let changed = PassthroughSubject<Set<UUID>, Never>()

    init(workspaceID: UUID, runtime: AgentSessionRuntimeStore) {
        self.workspaceID = workspaceID
        self.runtime = runtime
        let changes = runtime.observeWriterBindings()
        bindings = Task { [weak self] in
            for await _ in changes {
                guard let self, !Task.isCancelled else { return }
                rebuild(reconcile: true)
            }
        }
        rebuild(reconcile: true)
    }

    deinit {
        bindings?.cancel()
    }

    func acceptTabs(_ claims: [DomainProtectedAgentIdentity], revision: UInt64) {
        guard tabRevision.map({ $0 < revision }) ?? true else { return }
        tabRevision = revision
        let next = AgentSessionLinkSubagentCensus.TabMembership(claims)
        guard next != tabs else { return }
        tabs = next
        rebuild()
    }

    func prime(from activation: AgentSessionHostWorkspaceActivation) {
        Task { [weak self, weak activation] in
            guard let self, let activation, activation.isCurrent, generation == 0 else { return }
            await refresh(from: activation)
        }
    }

    func refresh(from activation: AgentSessionHostWorkspaceActivation) async {
        generation &+= 1
        let request = generation
        if let document = activation.workspaceLease?.snapshot.document, document.workspaceID == workspaceID {
            if descriptor?.registeredDocumentURL != document.fileURL || descriptor == nil {
                descriptor = (try? WorkspaceModel.sessionWorkspace(from: document)).map { AgentSessionWorkspaceDescriptor($0) }
            }
        }
        if let descriptor, let cached = try? await AgentSessionDataService.shared.linkCensusMetadata(for: descriptor) {
            guard generation == request, activation.isCurrent, !Task.isCancelled else { return }
            metadata = cached
        }
        guard generation == request, activation.isCurrent, !Task.isCancelled else { return }
        rebuild()
    }

    func rebuild(reconcile: Bool = false) {
        guard let runtime else { return }
        let sessions = runtime.censusSessions(workspaceID: workspaceID)
        var ready = metadata != nil
        var entries: [UUID: AgentSessionIndexEntry] = [:]
        var titles: [UUID: String] = [:]
        if reconcile { subscriptions.removeAll() }
        for host in runtime.retainedExecutionHosts {
            guard let activation = host.workspaceActivation, activation.key.owner.workspaceID == workspaceID, activation.isCurrent else { continue }
            let index = activation.activations
            if index.sessionListCacheReadyOwner?.workspaceID == workspaceID, index.ownerValidatedSessionListCacheReady {
                ready = true
            }
            if index.sessionIndexOwner?.workspaceID == workspaceID {
                entries.merge(index.ownerValidatedSessionIndex) { $0.savedAt > $1.savedAt ? $0 : $1 }
            }
            for session in host.scope.sessions.values {
                guard let id = session.activeAgentSessionID else { continue }
                titles[id] = activation.oversightTitle(tabID: session.tabID, sessionID: id)
            }
            if reconcile {
                observe(index.$sessionIndex)
                observe(index.$sessionListCacheReady.removeDuplicates())
            }
        }
        if reconcile {
            for session in sessions {
                observe(session.$parentSessionID.removeDuplicates())
                session.$runState.map(\.isActive).removeDuplicates().dropFirst()
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self, weak session] _ in
                        MainActor.assumeIsolated {
                            guard let self, let session, let id = session.activeAgentSessionID,
                                  let parent = self.census.updateRunning(session.runState.isActive, for: id, activity: session.lastActivityAt) else { return }
                            self.changed.send([parent])
                        }
                    }.store(in: &subscriptions)
            }
        }
        guard let tabs else { return }
        let next = AgentSessionLinkSubagentCensus(metadata: metadata ?? [], entries: entries, sessions: sessions, tabs: tabs, titles: titles)
        // Poll reads the replacement even when a swap leaves aggregate counts unchanged.
        let parents = next.changedParents(comparedTo: census)
        census = next
        let availabilityChanged = ready != available
        available = ready
        // An empty set refreshes every observed parent on an availability transition.
        if availabilityChanged { changed.send([]) }
        else if !parents.isEmpty { changed.send(parents) }
    }

    private func observe<P: Publisher>(_ publisher: P) where P.Failure == Never {
        publisher.dropFirst().map { _ in () }.receive(on: DispatchQueue.main).sink { [weak self] in
            MainActor.assumeIsolated { self?.rebuild() }
        }.store(in: &subscriptions)
    }
}
