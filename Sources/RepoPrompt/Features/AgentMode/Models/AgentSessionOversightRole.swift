import Foundation

/// A sidebar row's oversight roles, derived from the published link projection.
///
/// The monitor projection supplies inbound sessions in link creation order and
/// outbound names in display order. Both roles can be present on the same row.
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
}
