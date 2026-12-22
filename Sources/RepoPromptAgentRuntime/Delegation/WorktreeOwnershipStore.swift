import Foundation
import os
import RepoPromptPersistence

/// Who created a worktree under delegation, and whether it has been released for human cleanup.
///
/// Bindings only carry `source` and `boundAt`; this record is the durable answer to "which session,
/// under which scope, created this worktree, and is it stale?". It never authorizes anything and
/// never removes a worktree: removing or pruning worktrees stays human-only.
package struct WorktreeOwnershipRecord: Codable, Equatable {
    package let worktreeID: String
    package var repositoryID: String?
    package var path: String
    package var repoRootPath: String?
    package var branch: String?
    package var createdBySessionID: UUID?
    package var delegationScopeID: UUID?
    package var createdAt: Date
    /// Set by `worktree_release` (unbind + mark stale). A released worktree no longer counts toward
    /// `maxWorktrees` and is flagged `released` in `worktree_inventory`.
    package var releasedAt: Date?
    package var releasedBySessionID: UUID?

    private enum CodingKeys: String, CodingKey {
        case worktreeID = "worktree_id"
        case repositoryID = "repository_id"
        case path
        case repoRootPath = "repo_root_path"
        case branch
        case createdBySessionID = "created_by_session_id"
        case delegationScopeID = "delegation_scope_id"
        case createdAt = "created_at"
        case releasedAt = "released_at"
        case releasedBySessionID = "released_by_session_id"
    }

    package init(
        worktreeID: String,
        repositoryID: String? = nil,
        path: String,
        repoRootPath: String? = nil,
        branch: String? = nil,
        createdBySessionID: UUID? = nil,
        delegationScopeID: UUID? = nil,
        createdAt: Date,
        releasedAt: Date? = nil,
        releasedBySessionID: UUID? = nil
    ) {
        self.worktreeID = worktreeID
        self.repositoryID = repositoryID
        self.path = path
        self.repoRootPath = repoRootPath
        self.branch = branch
        self.createdBySessionID = createdBySessionID
        self.delegationScopeID = delegationScopeID
        self.createdAt = createdAt
        self.releasedAt = releasedAt
        self.releasedBySessionID = releasedBySessionID
    }
}

package struct WorktreeOwnershipDocument: Codable, Equatable {
    package static let currentVersion = 1

    package let version: Int
    package let worktrees: [WorktreeOwnershipRecord]

    package init(
        version: Int,
        worktrees: [WorktreeOwnershipRecord]
    ) {
        self.version = version
        self.worktrees = worktrees
    }
}

/// Live delegation provenance with asynchronous per-row, revision-checked continuity saving.
/// Legacy ownership sources are read-only. Saving can fail without invalidating current provenance;
/// no whole-file replacement, clean-shutdown marker, or arbitrary release-history pruning exists.
package final class WorktreeOwnershipStore: @unchecked Sendable {
    package static let filename = "delegationWorktreeOwnership.json"
    package enum LoadState: Equatable { case unloaded, ready, blocked(String) }

    private struct Pending {
        let id: UUID
        var row: WorktreeOwnershipRecord
        var mutation: OverseerContinuityMutation?
        var needsBaseline = false
    }

    private struct State {
        var records: [String: WorktreeOwnershipRecord] = [:]
        var loadState: LoadState = .unloaded
        var saveState = "not_persisted"
        var persistenceDiagnostic: String?
        var repository: OverseerContinuityRepository?
        var savedRevisions: [String: Int64] = [:]
        var pending: [Pending] = []
        var rejectedOperations: [UUID: String] = [:]
        var recoveryWarning: String?
        var persistChain: Task<Void, Never>?
        var retryTask: Task<Void, Never>?
        var retryDelay: UInt64 = 1
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let beforeCommit: @Sendable () throws -> Void

    package var records: [String: WorktreeOwnershipRecord] {
        state.withLock(\.records)
    }

    package var loadState: LoadState {
        state.withLock(\.loadState)
    }

    package var saveState: String {
        state.withLock(\.saveState)
    }

    package var persistenceDiagnostic: String? {
        state.withLock(\.persistenceDiagnostic)
    }

    package init(beforeCommit: @escaping @Sendable () throws -> Void = {}) {
        self.beforeCommit = beforeCommit
    }

    deinit {
        let retryTask = state.withLock { state -> Task<Void, Never>? in
            let task = state.retryTask
            state.retryTask = nil
            return task
        }
        retryTask?.cancel()
    }

    package func bootstrapProduction(mode: AgentSessionOversightPersistenceMode) async {
        guard mode.performsProductionFileIO else {
            // Suppressed launches explicitly use only current-process ownership. Do not let a
            // later suppressed call turn an already-open, blocked durable source into readiness.
            state.withLock { state in
                if state.repository == nil { state.loadState = .ready }
            }
            return
        }
        let locations = OverseerContinuityRepository.production()
        await bootstrap(
            fileURL: locations.legacyDirectory.appendingPathComponent(Self.filename),
            backupsDirectoryURL: nil,
            databaseURL: locations.databaseURL,
            profile: locations.profile,
            legacyPolicy: locations.legacyFactsPolicy
        )
    }

    package func bootstrap(
        fileURL: URL,
        backupsDirectoryURL _: URL?,
        databaseURL: URL? = nil,
        profile: String = "temporary-overseer",
        legacyPolicy: OverseerLegacyPolicy = .sameProfile
    ) async {
        let didInstall = state.withLock { state -> Bool in
            guard state.repository == nil else { return false }
            state.repository = OverseerContinuityRepository(
                databaseURL: databaseURL ?? fileURL.deletingLastPathComponent().appendingPathComponent("Overseer/continuity.sqlite"),
                profile: profile,
                legacyURL: fileURL,
                kind: .worktree,
                mode: .enabled,
                legacyPolicy: legacyPolicy
            )
            return true
        }
        guard didInstall else { return }
        await recover()
    }

    private func recover() async {
        guard let repository = state.withLock({ state -> OverseerContinuityRepository? in
            guard let repository = state.repository else { return nil }
            state.loadState = .unloaded
            return repository
        }) else { return }
        do {
            let (validated, invalidIDs) = try await Task.detached { () throws -> ([(OverseerContinuityRow, WorktreeOwnershipRecord)], [String]) in
                let loaded = try repository.load()
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                var invalidIDs: [String] = []
                let validated = loaded.compactMap { saved -> (OverseerContinuityRow, WorktreeOwnershipRecord)? in
                    do {
                        let row = try decoder.decode(WorktreeOwnershipRecord.self, from: saved.payload)
                        guard row.worktreeID == saved.id, row.createdBySessionID?.uuidString == saved.ownerID else {
                            throw OverseerContinuityError.invalidRecord
                        }
                        return (saved, row)
                    } catch {
                        invalidIDs.append(saved.id)
                        return nil
                    }
                }
                return (validated, invalidIDs)
            }.value
            let recoveryWarning = invalidIDs.isEmpty
                ? nil
                : "Invalid ownership entries remain preserved for recovery: \(invalidIDs.joined(separator: ", ")). Other valid ownership rows restore normally."
            let repositoryDiagnostic = repository.diagnostic
            state.withLock { state in
                state.recoveryWarning = recoveryWarning
                for (saved, row) in validated {
                    state.savedRevisions[row.worktreeID] = max(state.savedRevisions[row.worktreeID] ?? 0, saved.revision)
                    // Existing current-process creation/release decisions always win over continuity.
                    if state.records[row.worktreeID] == nil {
                        state.records[row.worktreeID] = row
                    } else if let live = state.records[row.worktreeID], live.createdBySessionID == nil, live.releasedAt != nil {
                        // A pre-load release knew the binding, not its creator. Preserve saved creator
                        // provenance while keeping the newer live release decision and current path.
                        var merged = row
                        merged.path = live.path
                        merged.releasedAt = live.releasedAt
                        merged.releasedBySessionID = live.releasedBySessionID
                        state.records[row.worktreeID] = merged
                        for index in state.pending.indices where state.pending[index].row.worktreeID == row.worktreeID && state.pending[index].row.createdBySessionID == nil {
                            state.pending[index].row = merged
                        }
                    }
                }
                state.loadState = .ready
                state.persistenceDiagnostic = state.rejectedOperations.values.sorted().first ?? state.recoveryWarning ?? repositoryDiagnostic
                if state.pending.isEmpty {
                    state.saveState = state.rejectedOperations.isEmpty ? "saved" : "failed"
                }
                startPersistLocked(&state)
            }
        } catch {
            state.withLock { state in
                state.loadState = .blocked("Continuity open failed: \(error)")
                state.saveState = "failed"
                state.persistenceDiagnostic = "Worktree ownership saving is unavailable; current live provenance remains local and unsaved. Saving will retry: \(error)"
                scheduleRetryLocked(&state)
            }
        }
    }

    package func record(worktreeID: String) -> WorktreeOwnershipRecord? {
        state.withLock { $0.records[worktreeID] }
    }

    package func records(createdBy sessionIDs: Set<UUID>) -> [WorktreeOwnershipRecord] {
        state.withLock { state in
            state.records.values
                .filter { $0.createdBySessionID.map(sessionIDs.contains) ?? false }
                .sorted { $0.createdAt < $1.createdAt }
        }
    }

    package func ownedUnreleasedWorktreeIDs(createdBy sessionIDs: Set<UUID>) -> Set<String> {
        state.withLock { state in
            Set(
                state.records.values
                    .filter { ($0.createdBySessionID.map(sessionIDs.contains) ?? false) && $0.releasedAt == nil }
                    .map(\.worktreeID)
            )
        }
    }

    package func markReleased(_ worktrees: [AgentSessionWorktreeBindingSummary], bySessionID releasedBy: UUID, at date: Date) {
        state.withLock { state in
            for summary in worktrees {
                var row = state.records[summary.worktreeID] ?? WorktreeOwnershipRecord(
                    worktreeID: summary.worktreeID,
                    repositoryID: summary.repositoryID,
                    path: summary.worktreeRootPath,
                    repoRootPath: summary.logicalRootPath,
                    branch: summary.branch,
                    createdAt: summary.boundAt
                )
                row.releasedAt = row.releasedAt ?? date
                row.releasedBySessionID = row.releasedBySessionID ?? releasedBy
                recordLocked(row, in: &state)
            }
        }
    }

    package func clearReleased(worktreeID: String) {
        state.withLock { state in
            guard var row = state.records[worktreeID], row.releasedAt != nil else { return }
            row.releasedAt = nil
            row.releasedBySessionID = nil
            recordLocked(row, in: &state) // Keep history/identity; never arbitrarily prune terminal ownership records.
        }
    }

    package func record(_ row: WorktreeOwnershipRecord) {
        state.withLock { state in
            recordLocked(row, in: &state)
        }
    }

    private func recordLocked(_ row: WorktreeOwnershipRecord, in state: inout State) {
        state.records[row.worktreeID] = row
        state.pending.append(.init(id: UUID(), row: row))
        state.saveState = state.repository == nil ? "not_persisted" : "pending"
        startPersistLocked(&state)
    }

    private func startPersistLocked(_ state: inout State) {
        guard state.persistChain == nil, state.loadState != .unloaded, state.repository != nil, !state.pending.isEmpty else { return }
        state.persistChain = Task.detached { [weak self] in
            await self?.runPersistLoop()
        }
    }

    private func runPersistLoop() async {
        while true {
            enum NextAction {
                case done
                case checkBaseline(operation: UUID, database: OverseerContinuityStore)
                case commit(operation: UUID, worktreeID: String, row: WorktreeOwnershipRecord, mutation: OverseerContinuityMutation?, expectedRevision: Int64?, isReady: Bool, repository: OverseerContinuityRepository)
            }

            let action: NextAction = state.withLock { state in
                guard let head = state.pending.first, let repository = state.repository else {
                    state.persistChain = nil
                    return .done
                }
                if head.needsBaseline, state.loadState == .ready {
                    return .checkBaseline(operation: head.id, database: repository.database)
                }
                return .commit(
                    operation: head.id,
                    worktreeID: head.row.worktreeID,
                    row: head.row,
                    mutation: head.mutation,
                    expectedRevision: state.savedRevisions[head.row.worktreeID],
                    isReady: state.loadState == .ready,
                    repository: repository
                )
            }

            do {
                switch action {
                case .done:
                    return
                case let .checkBaseline(operation, database):
                    let prior = try database.receipt(operationID: operation)
                    state.withLock { state in
                        guard state.pending.first?.id == operation else { return }
                        if prior == nil { state.pending[0].mutation = nil }
                        state.pending[0].needsBaseline = false
                    }
                case let .commit(operation, worktreeID, row, capturedMutation, expectedRevision, isReady, repository):
                    let mutation: OverseerContinuityMutation
                    if let capturedMutation {
                        mutation = capturedMutation
                    } else {
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.sortedKeys]
                        encoder.dateEncodingStrategy = .iso8601
                        let encoded = try OverseerContinuityMutation.put(.init(
                            kind: .worktree,
                            id: row.worktreeID,
                            ownerID: row.createdBySessionID?.uuidString,
                            payload: encoder.encode(row),
                            terminal: row.releasedAt != nil
                        ), expectedRevision: expectedRevision)
                        let accepted = state.withLock { state -> Bool in
                            guard state.pending.first?.id == operation, state.pending[0].row == row else { return false }
                            state.pending[0].mutation = encoded
                            state.pending[0].needsBaseline = !isReady
                            return true
                        }
                        guard accepted else { continue }
                        mutation = encoded
                    }
                    try beforeCommit()
                    let receipt = try repository.commit(operationID: operation, mutations: [mutation], origin: "live-worktree-owner")
                    state.withLock { state in
                        state.savedRevisions[worktreeID] = receipt.revision
                        if state.pending.first?.id == operation {
                            state.pending.removeFirst()
                        }
                        state.saveState = state.rejectedOperations.isEmpty ? (state.pending.isEmpty ? "saved" : "pending") : "failed"
                        state.persistenceDiagnostic = state.rejectedOperations.values.sorted().first ?? state.recoveryWarning
                        state.retryDelay = 1
                    }
                }
            } catch {
                let shouldContinue = state.withLock { state -> Bool in
                    if (error as? OverseerContinuityError)?.isPermanentTransitionFailure == true {
                        guard !state.pending.isEmpty else { return true }
                        let rejected = state.pending.removeFirst()
                        let detail = "Worktree continuity operation \(rejected.id) was rejected and is not durable: \(error). Inspect the conflicting saved identity before a fresh decision; other saves continue."
                        state.rejectedOperations[rejected.id] = detail
                        state.saveState = "failed"
                        state.persistenceDiagnostic = detail
                        return true
                    }
                    state.saveState = "failed"
                    state.persistenceDiagnostic = "Worktree ownership continuity is not saved or shared; current live provenance remains. Saving will retry: \(error)"
                    scheduleRetryLocked(&state)
                    state.persistChain = nil
                    return false
                }
                if !shouldContinue { return }
            }
        }
    }

    private func scheduleRetryLocked(_ lockedState: inout State) {
        guard lockedState.retryTask == nil else { return }
        let delay = lockedState.retryDelay
        lockedState.retryDelay = min(30, delay * 2)
        lockedState.retryTask = Task.detached { [weak self] in
            do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) } catch { return }
            guard let self else { return }
            let shouldRecover = state.withLock { state -> Bool in
                state.retryTask = nil
                if case .blocked = state.loadState { return true }
                return false
            }
            if shouldRecover { await recover() }
            state.withLock { state in
                startPersistLocked(&state)
            }
        }
    }

    package func flushPersistence() async {
        let task = state.withLock { state -> Task<Void, Never>? in
            startPersistLocked(&state)
            return state.persistChain
        }
        await task?.value
    }
}
