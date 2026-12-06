import Foundation

/// Current child counts for passive lane-board observation. Source precedence matches
/// `agent_manage.list_sessions`: live session > active-workspace index > persisted metadata.
/// Each source is walked once; target snapshots only perform a parent-ID lookup.
package struct AgentSessionLinkSubagentCensus: Equatable {
    package struct Record {
        package let sessionID: UUID
        package let parentSessionID: UUID?
        /// Only a live child with in-flight run state contributes to `running`.
        package let isLiveInFlight: Bool

        package init(
            sessionID: UUID,
            parentSessionID: UUID?,
            isLiveInFlight: Bool
        ) {
            self.sessionID = sessionID
            self.parentSessionID = parentSessionID
            self.isLiveInFlight = isLiveInFlight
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
            childrenByID[record.sessionID] = record
        }

        for record in childrenByID.values {
            guard let parentID = record.parentSessionID else { continue }
            var counts = countsByParent[parentID, default: Counts()]
            if record.isLiveInFlight {
                counts.running += 1
            } else {
                counts.finished += 1
            }
            countsByParent[parentID] = counts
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
