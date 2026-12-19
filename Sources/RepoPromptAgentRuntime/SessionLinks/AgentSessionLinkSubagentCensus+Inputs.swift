import Foundation
import RepoPromptDomainRuntime

package extension AgentSessionDataService {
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

package extension AgentSessionLinkSubagentCensus {
    /// Prefer explicit carrier bindings. Older stashes may have only the compose tab ID.
    struct TabMembership: Equatable {
        private var activeSessions = Set<UUID>()
        private var activeTabs = Set<UUID>()
        private var stashedSessions = Set<UUID>()
        private var unboundStashes = Set<UUID>()

        package init(_ claims: [DomainProtectedAgentIdentity]) {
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

    init(
        metadata: [AgentSessionMeta],
        entries: [UUID: AgentSessionIndexEntry],
        sessions: [LiveInput],
        tabs: TabMembership,
        titles: [UUID: String] = [:],
        isDeleted: (UUID) -> Bool
    ) {
        var parents: [UUID: UUID] = [:]
        let persisted = metadata.compactMap { row -> Record? in
            guard !isDeleted(row.id) else { return nil }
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
            guard !isDeleted(row.id) else { return nil }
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
            let id = session.sessionID
            guard !isDeleted(id) else { return nil }
            return Record(
                sessionID: id, parentSessionID: session.parent ?? (session.loaded ? nil : parents[id]),
                isLiveInFlight: session.running, isStashed: tabs.isStashed(id, tabID: session.tabID),
                name: titles[id], lastActivityAt: session.activity
            )
        }
        self.init(persisted: persisted, index: index, live: live, inputs: sessions)
    }
}

/// Last good metadata belongs only to the exact current storage destination.
/// A transient miss from that same destination leaves the last good result in place.
package struct AgentSessionLinkCensusMetadata {
    package private(set) var workspace: AgentSessionWorkspaceDescriptor?
    package private(set) var records: [AgentSessionMeta]?

    package init() {}

    package mutating func select(_ target: AgentSessionWorkspaceDescriptor?) {
        guard workspace != target else { return }
        workspace = target
        records = nil
    }

    package mutating func forget(_ sessionID: UUID) {
        records?.removeAll { $0.id == sessionID }
    }

    package mutating func accept(_ rows: [AgentSessionMeta]?, for source: AgentSessionWorkspaceDescriptor) {
        guard let rows, workspace == source else { return }
        records = rows
    }
}
