import Foundation
import RepoPromptDomainRuntime

/// Main-actor ordering makes generation checks atomic with transcript publication.
@MainActor
final class OracleHistoryAdmission {
    static let shared = OracleHistoryAdmission()

    @MainActor
    final class Ticket {
        let workspaceID: UUID
        fileprivate let generation: UUID
        fileprivate var invalidTargets: Set<Scope> = []
        fileprivate init(workspaceID: UUID, generation: UUID) {
            self.workspaceID = workspaceID
            self.generation = generation
        }
    }

    enum Scope: Hashable {
        case workspace(UUID)
        case session(UUID?, UUID)
        case group(UUID?, UUID)

        var workspaceID: UUID? {
            switch self {
            case let .workspace(id), let .session(id?, _), let .group(id?, _): id
            default: nil
            }
        }
    }

    // Tickets live exactly as long as their callers. Deleted conversations leave no permanent tombstones.
    private let tickets = NSHashTable<Ticket>.weakObjects()
    private var workspaceGenerations: [UUID: UUID] = [:]
    private var closed: Set<Scope> = []
    private struct GroupWork {
        let workspaceID: UUID
        let groupID: UUID
        let task: Task<OracleGroupRuntime.Completion, Error>
    }

    private var groups: [UUID: GroupWork] = [:]

    func capture(workspaceID: UUID) throws -> Ticket {
        let generation = workspaceGenerations[workspaceID] ?? UUID()
        workspaceGenerations[workspaceID] = generation
        let ticket = Ticket(workspaceID: workspaceID, generation: generation)
        try require(ticket)
        // A caller admitted during targeted deletion must not race a later reopen while resolving an alias.
        ticket.invalidTargets = Set(closed.filter { $0.workspaceID == workspaceID })
        tickets.add(ticket)
        return ticket
    }

    func isOpen(workspaceID: UUID?, groupID: OracleGroupID?) -> Bool {
        workspaceID.map { !closed.contains(.workspace($0)) } != false
            && groupID.map { !closed.contains(.group(workspaceID, $0.rawValue)) } != false
    }

    func isCurrent(_ ticket: Ticket, sessionID: UUID? = nil, groupID: UUID? = nil) -> Bool {
        guard workspaceGenerations[ticket.workspaceID] == ticket.generation, !closed.contains(.workspace(ticket.workspaceID)) else { return false }
        return sessionID.map { !ticket.invalidTargets.contains(.session(ticket.workspaceID, $0)) } != false
            && groupID.map { !ticket.invalidTargets.contains(.group(ticket.workspaceID, $0)) } != false
    }

    func require(_ ticket: Ticket, sessionID: UUID? = nil, groupID: UUID? = nil) throws {
        guard isCurrent(ticket, sessionID: sessionID, groupID: groupID) else { throw CancellationError() }
    }

    func close(_ scope: Scope) -> Bool {
        guard closed.insert(scope).inserted else { return false }
        if case let .workspace(workspaceID) = scope { workspaceGenerations.removeValue(forKey: workspaceID) }
        else {
            for ticket in tickets.allObjects where ticket.workspaceID == scope.workspaceID {
                ticket.invalidTargets.insert(scope)
            }
        }
        return true
    }

    func reopen(_ scope: Scope) {
        closed.remove(scope)
    }

    /// A group may already be acquiring its durable claim when a deletion starts.
    /// Join that task through terminal publication before removing its canonical document.
    func executeGroup(ticket: Ticket, groupID: UUID, operation: @escaping @MainActor @Sendable () async throws -> OracleGroupRuntime.Completion) async throws -> OracleGroupRuntime.Completion {
        try require(ticket, groupID: groupID)
        try Task.checkCancellation()
        let id = UUID()
        let task = Task { try await operation() }
        groups[id] = GroupWork(workspaceID: ticket.workspaceID, groupID: groupID, task: task)
        defer { groups.removeValue(forKey: id) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func drainGroups(workspaceID: UUID?, groupID: UUID? = nil) async {
        let affected = groups.values.filter { $0.workspaceID == workspaceID && (groupID == nil || $0.groupID == groupID) }
        for work in affected {
            work.task.cancel()
        }
        for work in affected {
            _ = await work.task.result
        }
    }
}
