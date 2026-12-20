import Foundation

/// A sidebar row's oversight roles, derived from the published link projection.
///
/// One role value replaces the old `isOverseer: Bool`: the row knows which sessions it oversees
/// (`overseeingNames`) and its overseers — in link-creation order — when it is overseen. This is a
/// presentation value only; it carries no closures and is rebuilt from the live projection on every
/// oversight-change notification.
struct AgentSessionOversightRole: Equatable {
    /// One session overseeing this row.
    struct Overseer: Equatable, Identifiable {
        let sessionID: UUID
        let displayName: String

        var id: UUID {
            sessionID
        }
    }

    /// Sessions overseeing this row, earliest link first.
    let overseers: [Overseer]
    /// Names of the sessions this row oversees, in projection order — the tooltip's
    /// `Overseeing:` segment.
    let overseeingNames: [String]

    var isOverseer: Bool {
        !overseeingNames.isEmpty
    }

    var isOverseen: Bool {
        !overseers.isEmpty
    }

    /// Whether the row carries any role mark at all. A row with neither role renders nothing.
    var hasMark: Bool {
        isOverseer || isOverseen
    }

    static let none = AgentSessionOversightRole(overseers: [], overseeingNames: [])

    /// Link rows reduced to what role derivation needs — keeps this file off ViewModels-layer
    /// pill props so the layering index stays clean.
    struct OverseerLink {
        var observerSessionID: UUID
        var displayName: String
        var linkID: UUID
        var linkCreatedAt: Date?
    }

    struct OverseeingLink {
        var displayName: String
    }

    /// Derives the role from one published monitor projection. Inbound rows are deduplicated by
    /// overseer session (a duplicated incarnation shares one entry) and sorted by link creation.
    static func make(
        inbound: [OverseerLink],
        outbound: [OverseeingLink]
    ) -> AgentSessionOversightRole {
        var seen: Set<UUID> = []
        let ordered = inbound
            .sorted { lhs, rhs in
                let lhsDate = lhs.linkCreatedAt ?? .distantFuture
                let rhsDate = rhs.linkCreatedAt ?? .distantFuture
                if lhsDate != rhsDate { return lhsDate < rhsDate }
                return lhs.linkID.uuidString < rhs.linkID.uuidString
            }
            .filter { seen.insert($0.observerSessionID).inserted }
        return AgentSessionOversightRole(
            overseers: ordered.map {
                Overseer(
                    sessionID: $0.observerSessionID,
                    displayName: $0.displayName
                )
            },
            overseeingNames: outbound.map(\.displayName)
        )
    }
}
