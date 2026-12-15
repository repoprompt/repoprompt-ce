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

    package init() {}

    package init(persisted: [Record], index: [Record], live: [Record]) {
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
            guard let parentID = record.parentSessionID else { continue }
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

    private static func summaries(_ records: [Record]) -> [Child] {
        records.filter { !$0.isStashed || $0.isLiveInFlight }.sorted {
            if $0.isLiveInFlight != $1.isLiveInFlight { return !$0.isLiveInFlight }
            if $0.lastActivityAt != $1.lastActivityAt { return $0.lastActivityAt < $1.lastActivityAt }
            return $0.sessionID.uuidString < $1.sessionID.uuidString
        }.prefix(Child.limit).map { record in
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
