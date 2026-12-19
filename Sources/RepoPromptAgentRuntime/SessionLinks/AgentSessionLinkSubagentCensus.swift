import Foundation
import RepoPromptDomainRuntime

/// Current child counts for passive lane-board observation. Source precedence matches
/// `agent_manage.list_sessions`: live session > active-workspace index > persisted metadata.
/// Each source is walked once; target snapshots only perform a parent-ID lookup.
package struct AgentSessionLinkSubagentCensus: Equatable {
    package struct Record {
        package let sessionID: UUID
        package let parentSessionID: UUID?
        /// Only a live child with in-flight run state contributes to `running`.
        package var isLiveInFlight: Bool
        package let isStashed: Bool
        package var name: String?
        package var lastActivityAt: Date

        package init(
            sessionID: UUID,
            parentSessionID: UUID?,
            isLiveInFlight: Bool,
            isStashed: Bool = false,
            name: String? = nil,
            lastActivityAt: Date = .distantPast
        ) {
            self.sessionID = sessionID
            self.parentSessionID = parentSessionID
            self.isLiveInFlight = isLiveInFlight
            self.isStashed = isStashed
            self.name = name
            self.lastActivityAt = lastActivityAt
        }
    }

    package struct Counts: Equatable {
        package var running = 0
        package var finished = 0

        package init(running: Int = 0, finished: Int = 0) {
            self.running = running
            self.finished = finished
        }
    }

    package private(set) var countsByParent: [UUID: Counts] = [:]

    package typealias Child = DomainAgentSessionLaneBoard.Child
    package private(set) var childrenByParent: [UUID: [Child]] = [:]

    private var recordsByParent: [UUID: [Record]] = [:]
    private var liveSlots: [UUID: (parent: UUID, offset: Int)] = [:]

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.countsByParent == rhs.countsByParent && lhs.childrenByParent == rhs.childrenByParent
    }

    /// A transition touches only this child's siblings, including during a multi-workspace poll.
    package mutating func updateRunning(_ running: Bool, for id: UUID, activity: Date) -> UUID? {
        guard let (parent, offset) = liveSlots[id],
              recordsByParent[parent]?[offset].isLiveInFlight != running else { return nil }
        recordsByParent[parent]?[offset].isLiveInFlight = running
        recordsByParent[parent]?[offset].lastActivityAt = activity
        countsByParent[parent]?.running += running ? 1 : -1
        if recordsByParent[parent]?[offset].isStashed == false {
            countsByParent[parent]?.finished += running ? -1 : 1
        }
        childrenByParent[parent] = Self.summaries(recordsByParent[parent] ?? [])
        return parent
    }

    package struct LiveInput {
        package let sessionID: UUID
        let tabID: UUID
        let writer: AgentSessionRuntimeStore.WriterIdentity?
        let parent: UUID?
        let loaded: Bool
        let running: Bool
        let activity: Date
    }

    private struct LiveSource: Equatable {
        let writer: AgentSessionRuntimeStore.WriterIdentity?
        let parent: UUID?
        let loaded: Bool

        init(_ input: LiveInput) {
            writer = input.writer
            parent = input.parent
            loaded = input.loaded
        }
    }

    private var sources: [UUID: LiveSource] = [:]

    /// Check the whole batch before changing a count. A binding change, reparenting,
    /// or completed restoration requires joining the live and saved sources again.
    package mutating func updateWriters(
        _ ids: Set<UUID>, current: (UUID) -> LiveInput?
    ) -> Set<UUID>? {
        var changed = Set<UUID>()
        var updates: [LiveInput] = []
        for id in ids {
            let input = current(id)
            guard sources[id] == input.map(LiveSource.init) else { return nil }
            if let input {
                guard input.sessionID == id else { return nil }
                updates.append(input)
            }
        }
        for input in updates {
            if let parent = updateRunning(input.running, for: input.sessionID, activity: input.activity) {
                changed.insert(parent)
            }
        }
        return changed
    }

    package init() {}

    package init(persisted: [Record], index: [Record], live: [Record], inputs: [LiveInput] = []) {
        for input in inputs {
            sources[input.sessionID] = LiveSource(input)
        }
        var childrenByID: [UUID: Record] = [:]
        childrenByID.reserveCapacity(persisted.count + index.count + live.count)
        for record in persisted {
            childrenByID[record.sessionID] = record
        }
        for record in index {
            childrenByID[record.sessionID] = record
        }
        for record in live {
            var current = record
            if current.name == nil { current.name = childrenByID[record.sessionID]?.name }
            childrenByID[record.sessionID] = current
        }

        let liveIDs = Set(live.map(\.sessionID))
        for record in childrenByID.values {
            guard let parentID = record.parentSessionID, parentID != record.sessionID else { continue }
            // Keep stashed live slots so a detached writer can enter and leave the active set.
            if liveIDs.contains(record.sessionID) {
                liveSlots[record.sessionID] = (parentID, recordsByParent[parentID]?.count ?? 0)
            } else if record.isStashed {
                continue
            }
            recordsByParent[parentID, default: []].append(record)
            var counts = countsByParent[parentID, default: Counts()]
            if record.isLiveInFlight {
                counts.running += 1
            } else if !record.isStashed {
                counts.finished += 1
            }
            countsByParent[parentID] = counts
        }
        childrenByParent = recordsByParent.mapValues(Self.summaries)
    }

    private static func precedes(_ lhs: Record, _ rhs: Record) -> Bool {
        if lhs.isLiveInFlight != rhs.isLiveInFlight { return !lhs.isLiveInFlight }
        if lhs.lastActivityAt != rhs.lastActivityAt { return lhs.lastActivityAt < rhs.lastActivityAt }
        return lhs.sessionID < rhs.sessionID
    }

    /// Keep at most the visible prefix. Equal timestamps are common for archived sessions.
    private static func summaries(_ records: [Record]) -> [Child] {
        var visible: [Int] = []
        visible.reserveCapacity(min(records.count, Child.limit))
        for (index, record) in records.enumerated() where !record.isStashed || record.isLiveInFlight {
            if visible.count == Child.limit, let last = visible.last {
                guard precedes(record, records[last]) else { continue }
                visible.removeLast()
            }
            var lower = 0
            var upper = visible.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if precedes(record, records[visible[middle]]) {
                    upper = middle
                } else {
                    lower = middle + 1
                }
            }
            visible.insert(index, at: lower)
        }
        return visible.map { index in
            let record = records[index]
            let name = record.name.flatMap { title -> String? in
                guard !title.contains("/"), !title.contains("\\") else { return nil }
                return AgentSessionLinkTextRedactor.redact(title)
            }
            return Child(sessionID: record.sessionID, name: name, running: record.isLiveInFlight, lastActivityAt: record.lastActivityAt)
        }
    }

    package func counts(for parentSessionID: UUID) -> Counts {
        countsByParent[parentSessionID] ?? Counts()
    }

    package func changedParents(comparedTo prior: Self) -> Set<UUID> {
        Set(countsByParent.keys).union(prior.countsByParent.keys).filter {
            counts(for: $0) != prior.counts(for: $0)
        }
    }
}
