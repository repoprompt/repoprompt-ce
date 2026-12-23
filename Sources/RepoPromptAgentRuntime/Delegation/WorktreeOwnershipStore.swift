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
package final class WorktreeOwnershipStore: Sendable {
    package static let filename = "delegationWorktreeOwnership.json"
    package enum LoadState: Equatable { case unloaded, ready, blocked(String) }

    private struct Pending {
        let id: UUID
        var row: WorktreeOwnershipRecord
        var mutation: OverseerContinuityMutation?
    }

    private struct State {
        var records: [String: WorktreeOwnershipRecord] = [:]
        var accountingRevision: UInt64 = 0
        var loadState: LoadState = .unloaded {
            didSet { accountingRevision &+= 1 }
        }

        var recovery: Task<Void, Never>?
        var saveState = "not_persisted"
        var persistenceDiagnostic: String?
        var repository: OverseerContinuityRepository?
        var savedRevisions: [String: Int64] = [:]
        var pending: [Pending] = []
        // A rebind can arrive before any local row exists. Only a recovered release needs a write.
        var pendingRebindings: Set<String> = []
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

    /// Changes only with live ownership or readiness, never a background save acknowledgement.
    package var accountingRevision: UInt64 {
        state.withLock(\.accountingRevision)
    }

    package var continuityStatus: (saveState: String, diagnostic: String?) {
        state.withLock { ($0.saveState, $0.persistenceDiagnostic) }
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
                if state.repository == nil, state.loadState != .ready {
                    state.pendingRebindings.removeAll()
                    state.loadState = .ready
                }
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
        let recovery = state.withLock { state -> Task<Void, Never>? in
            guard state.repository == nil else { return state.recovery }
            let repository = OverseerContinuityRepository(
                databaseURL: databaseURL ?? fileURL.deletingLastPathComponent().appendingPathComponent("Overseer/continuity.sqlite"),
                profile: profile,
                legacyURL: fileURL,
                kind: .worktree,
                mode: .enabled,
                legacyPolicy: legacyPolicy
            )
            state.repository = repository
            return startRecoveryLocked(repository, in: &state)
        }
        await recovery?.value
    }

    /// Installing a durable source invalidates any prior memory-only readiness in the same
    /// critical section. Concurrent bootstrap and flush callers join this one recovery.
    private func startRecoveryLocked(_ repository: OverseerContinuityRepository, in state: inout State) -> Task<Void, Never> {
        state.loadState = .unloaded
        let task = Task.detached { self.recover(from: repository) }
        state.recovery = task
        return task
    }

    private func recover(from repository: OverseerContinuityRepository) {
        do {
            let loaded = try repository.load()
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var invalidIDs: [String] = []
            var recovered: [String: WorktreeOwnershipRecord] = [:]
            var revisions: [String: Int64] = [:]
            for saved in loaded {
                guard let row = try? decoder.decode(WorktreeOwnershipRecord.self, from: saved.payload),
                      row.worktreeID == saved.id, row.createdBySessionID?.uuidString == saved.ownerID
                else {
                    invalidIDs.append(saved.id)
                    continue
                }
                recovered[saved.id] = row
                revisions[saved.id] = saved.revision
            }
            let recoveryWarning = invalidIDs.isEmpty
                ? nil
                : "Invalid ownership entries remain preserved for recovery: \(invalidIDs.joined(separator: ", ")). Other valid ownership rows restore normally."
            let repositoryDiagnostic = repository.diagnostic
            state.withLock { [recovered, revisions] state in
                state.recovery = nil
                state.recoveryWarning = recoveryWarning
                // Nothing drains before the first successful open. Replay each live decision
                // in order so a release and a later rebind retain distinct transitions and
                // inherit the saved creator, even if the final live row is no longer released.
                state.savedRevisions = revisions
                state.records = recovered
                // Each missing-row rebind necessarily preceded this ID's first live record.
                // Do not invent ownership for a worktree that was never tracked.
                let rebindings = state.pendingRebindings.compactMap { id -> Pending? in
                    guard var row = recovered[id], row.releasedAt != nil else { return nil }
                    row.releasedAt = nil
                    row.releasedBySessionID = nil
                    return Pending(id: UUID(), row: row)
                }
                state.pendingRebindings.removeAll()
                state.pending.insert(contentsOf: rebindings, at: 0)
                for index in state.pending.indices {
                    let live = state.pending[index].row
                    if live.createdBySessionID == nil, var prior = state.records[live.worktreeID] {
                        prior.path = live.path
                        prior.releasedAt = live.releasedAt
                        prior.releasedBySessionID = live.releasedBySessionID
                        state.pending[index].row = prior
                    }
                    state.records[live.worktreeID] = state.pending[index].row
                }
                state.loadState = .ready
                state.persistenceDiagnostic = state.recoveryWarning ?? repositoryDiagnostic
                state.saveState = state.pending.isEmpty ? "saved" : "pending"
                startPersistLocked(&state)
            }
        } catch {
            let detail = String(describing: error)
            state.withLock { state in
                state.recovery = nil
                state.loadState = .blocked("Continuity open failed: \(detail)")
                state.saveState = "failed"
                state.persistenceDiagnostic = "Worktree ownership saving is unavailable; current live provenance remains local and unsaved. Saving will retry: \(detail)"
                scheduleRetryLocked(&state)
            }
        }
    }

    package func record(worktreeID: String) -> WorktreeOwnershipRecord? {
        state.withLock { $0.records[worktreeID] }
    }

    package func records(createdBy sessionIDs: Set<UUID>) -> [WorktreeOwnershipRecord] {
        records.values
            .filter { $0.createdBySessionID.map(sessionIDs.contains) ?? false }
            .sorted { $0.createdAt < $1.createdAt }
    }

    package func ownedUnreleasedWorktreeIDs(createdBy sessionIDs: Set<UUID>) -> Set<String> {
        Set(records.values.compactMap { row in
            guard row.releasedAt == nil, let creator = row.createdBySessionID, sessionIDs.contains(creator) else { return nil }
            return row.worktreeID
        })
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
            guard var row = state.records[worktreeID] else {
                if state.loadState != .ready {
                    state.pendingRebindings.insert(worktreeID)
                }
                return
            }
            guard row.releasedAt != nil else { return }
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
        state.accountingRevision &+= 1
        state.records[row.worktreeID] = row
        state.pending.append(.init(id: UUID(), row: row))
        if state.saveState != "failed" {
            state.saveState = state.repository == nil ? "not_persisted" : "pending"
        }
        startPersistLocked(&state)
    }

    private func startPersistLocked(_ state: inout State) {
        // A failed open is not an empty database. Never commit a release with an unknown
        // creator or revision before recovery has merged the pending row with its baseline.
        guard state.persistChain == nil, state.loadState == .ready, let repository = state.repository, !state.pending.isEmpty else { return }
        state.persistChain = Task.detached { self.runPersistLoop(repository) }
    }

    private func runPersistLoop(_ repository: OverseerContinuityRepository) {
        while true {
            // Only this writer removes the head. Once ready, live edits append new operations.
            let next = state.withLock { state -> (Pending, Int64?)? in
                guard let head = state.pending.first else {
                    state.persistChain = nil
                    return nil
                }
                return (head, state.savedRevisions[head.row.worktreeID])
            }
            guard let (head, expectedRevision) = next else { return }
            let row = head.row
            do {
                let mutation: OverseerContinuityMutation
                if let captured = head.mutation {
                    mutation = captured
                } else {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys]
                    encoder.dateEncodingStrategy = .iso8601
                    mutation = try OverseerContinuityMutation.put(.init(
                        kind: .worktree,
                        id: row.worktreeID,
                        ownerID: row.createdBySessionID?.uuidString,
                        payload: encoder.encode(row),
                        terminal: row.releasedAt != nil
                    ), expectedRevision: expectedRevision)
                    state.withLock { $0.pending[0].mutation = mutation }
                }
                try beforeCommit()
                let receipt = try repository.commit(operationID: head.id, mutations: [mutation], origin: "live-worktree-owner")
                state.withLock { state in
                    state.savedRevisions[row.worktreeID] = receipt.revision
                    state.pending.removeFirst()
                    state.saveState = state.rejectedOperations.isEmpty ? (state.pending.isEmpty ? "saved" : "pending") : "failed"
                    state.persistenceDiagnostic = state.rejectedOperations.values.min() ?? state.recoveryWarning
                    state.retryDelay = 1
                }
            } catch {
                // An injected writer error can consult this store from its description.
                let failure = String(describing: error)
                let permanent = (error as? OverseerContinuityError)?.isPermanentTransitionFailure == true
                let shouldContinue = state.withLock { state -> Bool in
                    if permanent {
                        let rejected = state.pending.removeFirst()
                        let detail = "Worktree continuity operation \(rejected.id) was rejected and is not durable: \(failure). Inspect the conflicting saved identity before a fresh decision; other saves continue."
                        state.rejectedOperations[rejected.id] = detail
                        state.saveState = "failed"
                        state.persistenceDiagnostic = detail
                        return true
                    }
                    state.saveState = "failed"
                    state.persistenceDiagnostic = "Worktree ownership continuity is not saved or shared; current live provenance remains. Saving will retry: \(failure)"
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
            state.withLock { $0.retryTask = nil }
            await flushPersistence()
        }
    }

    package func flushPersistence() async {
        let recovery = state.withLock { state -> Task<Void, Never>? in
            if case .blocked = state.loadState, let repository = state.repository {
                return startRecoveryLocked(repository, in: &state)
            }
            return state.recovery
        }
        await recovery?.value
        let task = state.withLock { state -> Task<Void, Never>? in
            startPersistLocked(&state)
            return state.persistChain
        }
        await task?.value
    }
}
