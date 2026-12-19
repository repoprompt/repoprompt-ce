import Foundation
import RepoPromptDomainRuntime

/// One independent workspace's committed carriers, saved metadata and current child counts.
/// The caller supplies host snapshots and owns observation lifetimes.
package struct AgentSessionLinkCensusStore {
    package enum TabChange: Equatable {
        case unchanged
        case rebuild
        case reconnect
    }

    package struct Refresh {
        package let workspace: AgentSessionWorkspaceDescriptor
        fileprivate let generation: UInt64
    }

    package struct Index {
        fileprivate var ready = false
        fileprivate var entries: [UUID: AgentSessionIndexEntry] = [:]
        package var titles: [UUID: String] = [:]

        package init() {}

        package mutating func merge(entries incoming: [UUID: AgentSessionIndexEntry], ready: Bool) {
            self.ready = self.ready || ready
            entries.merge(incoming) { $0.savedAt > $1.savedAt ? $0 : $1 }
        }
    }

    package let workspaceID: UUID
    private var metadata = AgentSessionLinkCensusMetadata()
    private var generation: UInt64 = 0
    private var tabRevision: UInt64?
    private var tabs: AgentSessionLinkSubagentCensus.TabMembership?
    private var publishedWorkspace: AgentSessionWorkspaceDescriptor?
    private var census = AgentSessionLinkSubagentCensus()

    package init(workspaceID: UUID) {
        self.workspaceID = workspaceID
    }

    package var workspace: AgentSessionWorkspaceDescriptor? {
        metadata.workspace
    }

    package var primeGeneration: UInt64? {
        metadata.records == nil ? generation : nil
    }

    package func snapshot(for target: AgentSessionWorkspaceDescriptor?) -> AgentSessionLinkSubagentCensus? {
        guard let target, target == workspace, target == publishedWorkspace else { return nil }
        return census
    }

    package mutating func acceptTabs(
        _ claims: [DomainProtectedAgentIdentity], revision: UInt64, workspace: AgentSessionWorkspaceDescriptor?,
        titlesChanged: Bool = false, attaching: Bool = false
    ) -> TabChange {
        guard tabRevision.map({ $0 < revision }) ?? true else {
            // A new activation may share a revision but bring a different index.
            if attaching { return .reconnect }
            return titlesChanged && revision == tabRevision ? .rebuild : .unchanged
        }
        tabRevision = revision
        let target = workspace?.id == workspaceID ? workspace : nil
        let moved = target != metadata.workspace
        if moved {
            metadata.select(target)
            generation &+= 1
        }
        let next = target == nil ? nil : AgentSessionLinkSubagentCensus.TabMembership(claims)
        guard attaching || moved || titlesChanged || tabs != next else { return .unchanged }
        tabs = next
        return moved || attaching ? .reconnect : .rebuild
    }

    package mutating func beginRefresh(for target: AgentSessionWorkspaceDescriptor?) -> Refresh? {
        guard let target, target == workspace, tabs != nil else { return nil }
        generation &+= 1
        return Refresh(workspace: target, generation: generation)
    }

    /// An old read cannot populate a later lease, even if the workspace moved back.
    package mutating func finishRefresh(_ request: Refresh, rows: [AgentSessionMeta]?) -> Bool {
        guard request.generation == generation, request.workspace == workspace else { return false }
        metadata.accept(rows, for: request.workspace)
        return true
    }

    package mutating func updateWriters(
        _ ids: Set<UUID>, current: (UUID) -> AgentSessionLinkSubagentCensus.LiveInput?
    ) -> Set<UUID>? {
        guard tabs != nil else { return [] }
        return census.updateWriters(ids, current: current)
    }

    /// Nil means unchanged. An empty set invalidates every parent on an availability or storage change.
    package mutating func rebuild(
        index: Index, sessions: [AgentSessionLinkSubagentCensus.LiveInput], isDeleted: (UUID) -> Bool
    ) -> Set<UUID>? {
        let next: AgentSessionLinkSubagentCensus = if let tabs {
            AgentSessionLinkSubagentCensus(
                metadata: metadata.records ?? [], entries: index.entries, sessions: sessions, tabs: tabs,
                titles: index.titles, isDeleted: isDeleted
            )
        } else {
            .init()
        }
        let parents = next.changedParents(comparedTo: census)
        census = next
        let previous = publishedWorkspace
        publishedWorkspace = metadata.records != nil || index.ready ? workspace : nil
        if previous != publishedWorkspace { return [] }
        return parents.isEmpty ? nil : parents
    }
}
