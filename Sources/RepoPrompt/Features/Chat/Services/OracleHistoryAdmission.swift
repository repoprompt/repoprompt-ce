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

    struct Turn {
        enum Origin: Equatable {
            case shared
            case physical(ObjectIdentifier)
        }

        let sessionID: UUID
        let workspaceID: UUID?
        let queryID: UUID
        let origin: Origin
        fileprivate let storage: Storage?
        fileprivate var canPublish = true
    }

    private var turns: [UUID: Turn] = [:]

    /// Tab-qualified admission covers work before a conversation UUID is resolved.
    private var tabWorkCounts: [UUID: Int] = [:]

    func beginTabWork(_ tabID: UUID) {
        tabWorkCounts[tabID, default: 0] += 1
    }

    func endTabWork(_ tabID: UUID) {
        if tabWorkCounts[tabID, default: 0] <= 1 {
            tabWorkCounts.removeValue(forKey: tabID)
        } else {
            tabWorkCounts[tabID, default: 0] -= 1
        }
    }

    func hasTabWork(_ tabID: UUID) -> Bool {
        tabWorkCounts[tabID] != nil
    }

    func activeTurn(for sessionID: UUID) -> Turn? {
        turns[sessionID]
    }

    func beginTurn(
        sessionID: UUID, workspaceID: UUID?, workspace: WorkspaceModel?, queryID: UUID = UUID(), origin: Turn.Origin
    ) throws -> Turn {
        let storage = workspace.map(Storage.init)
        let resolvedWorkspaceID = workspaceID ?? storage?.workspaceID
        let workspaceClosed = resolvedWorkspaceID.map { closed[.workspace($0)]?.includes(storage) == true } ?? false
        guard !workspaceClosed,
              closed[.session(resolvedWorkspaceID, sessionID)]?.includes(storage) != true,
              closed[.session(nil, sessionID)]?.includes(storage) != true
        else { throw CancellationError() }
        guard turns[sessionID] == nil else {
            throw ChatToolError.invalidParams("An Oracle turn is already running for this chat")
        }
        let turn = Turn(sessionID: sessionID, workspaceID: workspaceID, queryID: queryID, origin: origin, storage: storage)
        turns[sessionID] = turn
        return turn
    }

    func finishTurn(_ turn: Turn) {
        guard turns[turn.sessionID]?.queryID == turn.queryID else { return }
        turns.removeValue(forKey: turn.sessionID)
    }

    func requirePublication(_ turn: Turn) throws {
        guard let current = turns[turn.sessionID], current.queryID == turn.queryID, current.canPublish else {
            throw CancellationError()
        }
    }

    // Tickets live exactly as long as their callers. Deleted conversations leave no permanent tombstones.
    private let tickets = NSHashTable<Ticket>.weakObjects()
    private var workspaceGenerations: [UUID: UUID] = [:]
    fileprivate struct Storage: Equatable {
        let workspaceID: UUID
        let path: URL?

        init(_ workspace: WorkspaceModel) {
            workspaceID = workspace.id
            path = workspace.customStoragePath?.standardizedFileURL
        }
    }

    private struct ClosedStorage {
        let owner: Storage?

        func includes(_ target: Storage?) -> Bool {
            guard let owner, let target else { return true }
            return owner == target
        }
    }

    private var closed: [Scope: ClosedStorage] = [:]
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
        ticket.invalidTargets = Set(closed.keys.filter { $0.workspaceID == workspaceID })
        tickets.add(ticket)
        return ticket
    }

    func isOpen(workspaceID: UUID?, groupID: OracleGroupID?) -> Bool {
        workspaceID.map { closed[.workspace($0)] == nil } != false
            && groupID.map { closed[.group(workspaceID, $0.rawValue)] == nil } != false
    }

    func isCurrent(_ ticket: Ticket, sessionID: UUID? = nil, groupID: UUID? = nil) -> Bool {
        guard workspaceGenerations[ticket.workspaceID] == ticket.generation, closed[.workspace(ticket.workspaceID)] == nil else { return false }
        return sessionID.map { !ticket.invalidTargets.contains(.session(ticket.workspaceID, $0)) } != false
            && groupID.map { !ticket.invalidTargets.contains(.group(ticket.workspaceID, $0)) } != false
    }

    func require(_ ticket: Ticket, sessionID: UUID? = nil, groupID: UUID? = nil) throws {
        guard isCurrent(ticket, sessionID: sessionID, groupID: groupID) else { throw CancellationError() }
    }

    func close(_ scope: Scope, workspace: WorkspaceModel? = nil) -> Bool {
        guard closed[scope] == nil else { return false }
        let storage = ClosedStorage(owner: workspace.map(Storage.init))
        closed[scope] = storage
        // Keep existing producers reserved until their exact cleanup. A reserved send may
        // still be preparing off-actor and cannot publish after a matching deletion starts.
        for (sessionID, turn) in turns where storage.includes(turn.storage) {
            let workspaceID = turn.workspaceID ?? turn.storage?.workspaceID
            switch scope {
            case let .workspace(id) where workspaceID == id:
                turns[sessionID]?.canPublish = false
            case let .session(id, target) where sessionID == target && (id == nil || workspaceID == id):
                turns[sessionID]?.canPublish = false
            default: break
            }
        }
        if case let .workspace(workspaceID) = scope { workspaceGenerations.removeValue(forKey: workspaceID) }
        else {
            for ticket in tickets.allObjects where ticket.workspaceID == scope.workspaceID {
                ticket.invalidTargets.insert(scope)
            }
        }
        return true
    }

    func reopen(_ scope: Scope) {
        closed.removeValue(forKey: scope)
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
