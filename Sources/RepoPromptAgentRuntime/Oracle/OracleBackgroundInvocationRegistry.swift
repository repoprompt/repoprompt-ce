import Combine
import Foundation
import os
import RepoPromptDomainRuntime

/// A request can abort only an uncommitted handoff. Session Stop can cancel either side.
/// Continuations and worker cancellation always run outside the lock.
package final class OracleBackgroundHandoff: Sendable {
    private enum Decision: Equatable { case pending, committed, aborted }
    private struct State {
        var decision = Decision.pending
        var cancelled = false
        var waiter: CheckedContinuation<Void, Error>?
        var worker: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    package var isCommitted: Bool {
        state.withLock { $0.decision == .committed }
    }

    package var isCancelled: Bool {
        state.withLock { $0.cancelled }
    }

    package func install(_ worker: Task<Void, Never>) {
        let cancelled = state.withLock { state in
            state.worker = worker
            return state.cancelled
        }
        if cancelled { worker.cancel() }
    }

    package func releaseWorker() {
        state.withLock { $0.worker = nil }
    }

    @discardableResult
    package func commit() -> Bool {
        let result = state.withLock { state -> (Bool, CheckedContinuation<Void, Error>?) in
            guard state.decision == .pending, !state.cancelled else { return (false, nil) }
            state.decision = .committed
            let waiter = state.waiter
            state.waiter = nil
            return (true, waiter)
        }
        result.1?.resume()
        return result.0
    }

    package func abortPending() {
        cancel(pendingOnly: true)
    }

    package func cancel() {
        cancel(pendingOnly: false)
    }

    private func cancel(pendingOnly: Bool) {
        let actions = state.withLock { state -> (Task<Void, Never>?, CheckedContinuation<Void, Error>?) in
            guard !state.cancelled, !pendingOnly || state.decision == .pending else { return (nil, nil) }
            state.cancelled = true
            if state.decision == .pending { state.decision = .aborted }
            let waiter = state.waiter
            state.waiter = nil
            return (state.worker, waiter)
        }
        actions.0?.cancel()
        actions.1?.resume(throwing: CancellationError())
    }

    package func waitForCommit() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                let result: Result<Void, Error>? = state.withLock { state in
                    if state.cancelled { return .failure(CancellationError()) }
                    if state.decision == .committed { return .success(()) }
                    precondition(state.waiter == nil)
                    state.waiter = waiter
                    return nil
                }
                if let result { waiter.resume(with: result) }
            }
        } onCancel: {
            self.cancel()
        }
    }

    package init() {}
}

/// Process-local execution/discovery references only. Answers and terminal outcomes stay canonical.
@MainActor
package final class OracleBackgroundInvocationRegistry {
    package struct DeletionFence {
        package let isDeletionInProgress: @MainActor (UUID) -> Bool
        package let isPermanentlyDeleted: @MainActor (UUID) -> Bool

        package init(
            isDeletionInProgress: @escaping @MainActor (UUID) -> Bool = { _ in false },
            isPermanentlyDeleted: @escaping @MainActor (UUID) -> Bool = { _ in false }
        ) {
            self.isDeletionInProgress = isDeletionInProgress
            self.isPermanentlyDeleted = isPermanentlyDeleted
        }
    }

    package static var defaultDeletionFence = DeletionFence()
    package static let shared = OracleBackgroundInvocationRegistry()

    /// UI availability changes only at lifecycle boundaries, never on token progress.
    package let availabilityChanges = PassthroughSubject<Owner, Never>()

    package static let activeLimit = 4
    package static let inactiveSessionLimit = 64
    package static let inactiveProcessLimit = 256

    fileprivate struct SessionKey: Hashable {
        let workspaceID: UUID
        let tabID: UUID
        let sessionID: UUID
    }

    package struct Owner: Hashable {
        package let workspaceID: UUID
        /// A refused route attempt advances its transient transition counter without rebinding.
        /// Execution authority follows this persisted binding incarnation until a real rebind drains it.
        package let binding: AgentPersistentSessionBindingIdentity

        fileprivate var sessionKey: SessionKey {
            SessionKey(workspaceID: workspaceID, tabID: binding.tabID, sessionID: binding.sessionID)
        }

        package init(
            workspaceID: UUID,
            binding: AgentPersistentSessionBindingIdentity
        ) {
            self.workspaceID = workspaceID
            self.binding = binding
        }
    }

    package enum RegistryError: Error, Equatable { case busy, limit, staleOwner, notFound, invalidExecution }
    package enum Phase: Equatable {
        case preparing, awaitingHandoff, running, cancelling, settled, orphaned
        package var isLive: Bool {
            switch self {
            case .preparing, .awaitingHandoff, .running, .cancelling: true
            case .settled, .orphaned: false
            }
        }
    }

    package struct SingleHandle: Hashable {
        package let chatID: UUID
        package let turnID: UUID

        package init(chatID: UUID, turnID: UUID) {
            self.chatID = chatID
            self.turnID = turnID
        }
    }

    package struct Reference: Equatable {
        package enum Target: Equatable {
            case grouped(OracleGroupID, OracleTurnID, [OracleGroupMember])
            case single(SingleHandle, mode: String)
        }

        package let target: Target
        package let provenance: OracleBackgroundExecution

        package init(groupID: OracleGroupID, turnID: OracleTurnID, members: [OracleGroupMember], provenance: OracleBackgroundExecution) {
            target = .grouped(groupID, turnID, members)
            self.provenance = provenance
        }

        package init(single: SingleHandle, mode: String, provenance: OracleBackgroundExecution) {
            target = .single(single, mode: mode)
            self.provenance = provenance
        }

        package var groupID: OracleGroupID? {
            if case let .grouped(id, _, _) = target { return id }
            return nil
        }

        package var turnID: OracleTurnID {
            switch target {
            case let .grouped(_, id, _): id
            case let .single(handle, _): OracleTurnID(rawValue: handle.turnID)
            }
        }

        package var members: [OracleGroupMember] {
            if case let .grouped(_, _, members) = target { return members }
            return []
        }
    }

    package enum SingleOutcome {
        case completed(String, saved: Bool)
        case cancelled
        case failed
    }

    enum QuerySlot: Hashable {
        case single
        case lane(Int)
    }

    package struct QueryIdentity: Equatable {
        package let sessionID: UUID
        package let queryID: UUID

        package init(
            sessionID: UUID,
            queryID: UUID
        ) {
            self.sessionID = sessionID
            self.queryID = queryID
        }
    }

    package struct Snapshot {
        package let reference: Reference
        package let phase: Phase
        package let createdAt: Date
        package let laneOutcomes: [Int: OracleLaneResultStatus]
        package let queries: [Int: QueryIdentity]
        package let groupStatus: OracleGroupStatus?
        package let singleOutcome: SingleOutcome?

        package init(
            reference: Reference,
            phase: Phase,
            createdAt: Date,
            laneOutcomes: [Int: OracleLaneResultStatus],
            queries: [Int: QueryIdentity],
            groupStatus: OracleGroupStatus?,
            singleOutcome: SingleOutcome?
        ) {
            self.reference = reference
            self.phase = phase
            self.createdAt = createdAt
            self.laneOutcomes = laneOutcomes
            self.queries = queries
            self.groupStatus = groupStatus
            self.singleOutcome = singleOutcome
        }
    }

    package struct OwnerSnapshot {
        package let epoch: UUID?
        package let generation: UInt64
        package let historyTruncated: Bool
        package let invocations: [Snapshot]

        package init(
            epoch: UUID?,
            generation: UInt64,
            historyTruncated: Bool,
            invocations: [Snapshot]
        ) {
            self.epoch = epoch
            self.generation = generation
            self.historyTruncated = historyTruncated
            self.invocations = invocations
        }
    }

    @MainActor
    package final class Job {
        package let owner: Owner
        package let provenance: OracleBackgroundExecution
        fileprivate let epoch: UUID
        fileprivate let handoff = OracleBackgroundHandoff()
        private weak var registry: OracleBackgroundInvocationRegistry?

        fileprivate init(registry: OracleBackgroundInvocationRegistry, owner: Owner, epoch: UUID, runID: UUID, invocationID: UUID) {
            self.registry = registry
            self.owner = owner
            self.epoch = epoch
            provenance = OracleBackgroundExecution(agentSessionID: owner.binding.sessionID, agentRunID: runID, invocationID: invocationID)
        }

        package var isCancellationRequested: Bool {
            handoff.isCancelled
        }

        /// Compose after the app's projection callback, before the runtime may construct lanes.
        package func prepared(_ document: OracleGroupDocument) async throws {
            guard let registry else { throw RegistryError.invalidExecution }
            try registry.prepared(self, document: document)
            try await handoff.waitForCommit()
        }

        package func reserveSingle(_ handle: SingleHandle, mode: String, drainSaves: @escaping @MainActor () async -> Void = {}) throws {
            guard let registry, let entry = registry.entry(for: self) else { throw RegistryError.invalidExecution }
            try registry.reserveSingle(self, handle: handle, mode: mode)
            entry.drainSaves = drainSaves
        }

        package func preparedSingle() async throws {
            guard let registry, let entry = registry.entry(for: self), let reference = entry.reference,
                  case .single = reference.target else { throw RegistryError.invalidExecution }
            registry.offerReceipt(entry, reference: reference)
            try await handoff.waitForCommit()
        }

        package func recordSingleOutcome(_ outcome: SingleOutcome) {
            guard let registry, let entry = registry.entry(for: self),
                  let reference = entry.reference, case .single = reference.target else { return }
            if case .completed? = entry.singleOutcome { return }
            entry.singleOutcome = outcome
        }

        /// Called from the existing onQueryCreated hook. The capability must target this exact
        /// session/query, including revalidation inside any suspension-prone provider cleanup.
        package func registerQuery(
            laneIndex: Int,
            identity: QueryIdentity,
            isCurrent: @escaping @MainActor (QueryIdentity) -> Bool,
            cancel: @escaping @MainActor (QueryIdentity) async -> Void
        ) throws {
            guard let registry else { throw RegistryError.invalidExecution }
            try registry.registerQuery(self, slot: .lane(laneIndex), identity: identity, isCurrent: isCurrent, cancel: cancel)
        }

        package func registerSingleQuery(
            identity: QueryIdentity,
            isCurrent: @escaping @MainActor (QueryIdentity) -> Bool,
            cancel: @escaping @MainActor (QueryIdentity) async -> Void
        ) throws {
            guard let registry else { throw RegistryError.invalidExecution }
            try registry.registerQuery(self, slot: .single, identity: identity, isCurrent: isCurrent, cancel: cancel)
        }

        package func retainQueryWork(laneIndex: Int?, task: Task<Void, Never>, cancelOnStop: Bool = false) {
            let slot = laneIndex.map(QuerySlot.lane) ?? .single
            guard let query = registry?.entry(for: self)?.queries[slot] else { return }
            query.work.append(task)
            if cancelOnStop {
                query.producer = task
                if isCancellationRequested { task.cancel() }
            }
        }

        package func cancelExecution() {
            guard let registry, let entry = registry.entry(for: self) else { return }
            registry.cancel(entry)
        }

        package func cancelQuery(laneIndex: Int) {
            guard let registry, let query = registry.entry(for: self)?.queries[.lane(laneIndex)] else { return }
            registry.scheduleCleanup(query)
        }

        package func joinQueryCleanup(laneIndex: Int) async {
            await joinQueryCleanup(slot: .lane(laneIndex))
        }

        fileprivate func joinQueryCleanup(slot: QuerySlot) async {
            guard let query = registry?.entry(for: self)?.queries[slot] else { return }
            await query.cleanup?.value
            var index = 0
            while index < query.work.count {
                await query.work[index].value
                index += 1
            }
            await query.cleanup?.value
        }

        /// After runtime.execute returns (including claim release), accept only metadata from
        /// its exact canonical publication, not a groupSettled event.
        package func recordPublishedTurn(_ document: OracleGroupDocument) throws {
            guard let registry, let entry = registry.entry(for: self), !entry.finishing,
                  let reference = entry.reference, document.group.id == reference.groupID,
                  document.members == reference.members,
                  try document.owner == (OracleConversationOwner.appTab(workspaceID: owner.workspaceID, tabID: owner.binding.tabID)),
                  let turn = document.turns.last, turn.id == reference.turnID, turn.state == .terminal,
                  turn.backgroundExecution == provenance, turn.status != nil, turn.finishedAt != nil,
                  turn.results.count == reference.members.count
            else { throw RegistryError.invalidExecution }
            let outcomes = Dictionary(uniqueKeysWithValues: turn.results.map { ($0.laneIndex, $0.status) })
            if entry.published {
                guard entry.outcomes == outcomes else { throw RegistryError.invalidExecution }
                return
            }
            entry.published = true
            entry.groupStatus = turn.status
            entry.outcomes = outcomes
            registry.changed(owner)
        }

        package func recordLaneOutcome(_ outcome: OracleLaneResultStatus, laneIndex: Int, sequence: UInt64) {
            guard let registry, let entry = registry.entry(for: self), !entry.finishing,
                  entry.reference?.members.indices.contains(laneIndex) == true,
                  entry.outcomes[laneIndex] == nil, sequence > entry.sequences[laneIndex, default: 0],
                  outcome != .completed || entry.queries[.lane(laneIndex)] != nil
            else { return }
            entry.sequences[laneIndex] = sequence
            entry.outcomes[laneIndex] = outcome
            registry.changed(owner)
        }
    }

    @MainActor
    private final class Query {
        let identity: QueryIdentity
        let isCurrent: @MainActor (QueryIdentity) -> Bool
        let cancel: @MainActor (QueryIdentity) async -> Void
        var cleanup: Task<Void, Never>?
        var work: [Task<Void, Never>] = []
        var producer: Task<Void, Never>?
        init(identity: QueryIdentity, isCurrent: @escaping @MainActor (QueryIdentity) -> Bool, cancel: @escaping @MainActor (QueryIdentity) async -> Void) {
            self.identity = identity
            self.isCurrent = isCurrent
            self.cancel = cancel
        }
    }

    @MainActor
    private final class Entry {
        let job: Job
        let createdAt: Date
        var phase = Phase.preparing
        var reference: Reference?
        var task: Task<Void, Never>?
        var ready: CheckedContinuation<Reference, Error>?
        var queries: [QuerySlot: Query] = [:]
        var sequences: [Int: UInt64] = [:]
        var outcomes: [Int: OracleLaneResultStatus] = [:]
        var finishing = false
        var published = false
        var groupStatus: OracleGroupStatus?
        var singleOutcome: SingleOutcome?
        var drainSaves: (@MainActor () async -> Void)?
        init(job: Job, createdAt: Date) {
            self.job = job
            self.createdAt = createdAt
        }
    }

    @MainActor
    private final class OwnerState {
        var epoch = UUID()
        var closed = false
        var drained = false
        var drain: Task<Void, Never>?
        var generation: UInt64 = 0
        /// Lookup index only; entries remain the authority through the full cleanup drain.
        var liveInvocationIDs: Set<UUID> = []
    }

    private struct SessionDiscovery {
        var invocationIDs: Set<UUID> = []
        var truncated = false
    }

    package private(set) var isShuttingDown = false
    private var shutdownDrain: Task<Void, Never>?
    private var entries: [UUID: Entry] = [:]
    private var owners: [Owner: OwnerState] = [:]
    private var discovery: [SessionKey: SessionDiscovery] = [:]
    private var activeSingles: [UUID: UUID] = [:]
    private var singleInvocations: [SingleHandle: UUID] = [:]
    private var singleHandlesByChat: [UUID: Set<SingleHandle>] = [:]
    private let now: () -> Date

    private let deletionFence: DeletionFence?

    package init(
        now: @escaping () -> Date = Date.init,
        deletionFence: DeletionFence? = nil
    ) {
        self.now = now
        self.deletionFence = deletionFence
    }

    private var activeDeletionFence: DeletionFence {
        deletionFence ?? Self.defaultDeletionFence
    }

    package func hasLiveOwner(_ owner: Owner) -> Bool {
        entries.values.contains { $0.job.owner == owner && $0.phase.isLive }
    }

    package func singleReservation(chatID: UUID) -> Owner? {
        activeSingles[chatID].flatMap { entries[$0]?.job.owner }
    }

    package func hasSingleReservation(_ handle: SingleHandle) -> Bool {
        guard let id = activeSingles[handle.chatID] else { return false }
        return singleInvocations[handle] == id
    }

    package func singleSnapshot(_ handle: SingleHandle, owner: Owner) -> Snapshot? {
        guard let id = singleInvocations[handle], let entry = entries[id], entry.job.handoff.isCommitted,
              entry.job.owner.sessionKey == owner.sessionKey,
              !entry.phase.isLive || entry.job.owner == owner else { return nil }
        return invocationSnapshots([entry]).first
    }

    package func liveSingle(chatID: UUID, owner: Owner) -> Reference? {
        guard let id = activeSingles[chatID], let entry = entries[id], entry.job.owner == owner,
              entry.job.handoff.isCommitted else { return nil }
        return entry.reference
    }

    package func removeSettledSingles(chatID: UUID) {
        guard activeSingles[chatID] == nil else { return }
        for handle in singleHandlesByChat[chatID] ?? [] {
            if let id = singleInvocations[handle], let entry = entries[id] {
                discard(entry)
                changed(entry.job.owner)
            }
        }
    }

    /// UI Stop selects and cancels one reservation in the same actor turn as the click.
    package func cancelSingle(chatID: UUID) -> Bool {
        guard let id = activeSingles[chatID], let entry = entries[id] else { return false }
        cancel(entry)
        return true
    }

    package func drainSingle(chatID: UUID) async {
        guard let id = activeSingles[chatID], let entry = entries[id] else { return }
        cancel(entry)
        await entry.task?.value
    }

    package func hasLiveGroup(_ groupID: OracleGroupID) -> Bool {
        entries.values.contains { $0.reference?.groupID == groupID && $0.phase.isLive }
    }

    package func removeSettledGroup(_ groupID: OracleGroupID) {
        guard !hasLiveGroup(groupID) else { return }
        for entry in entries.values.filter({ $0.reference?.groupID == groupID }) {
            discard(entry)
            changed(entry.job.owner)
        }
    }

    package func removeSettledWorkspace(_ workspaceID: UUID) {
        let selected = owners.keys.filter { $0.workspaceID == workspaceID }
        for owner in selected {
            try? remove(owner)
        }
    }

    package func removeSettledSession(_ sessionID: UUID) {
        let selected = owners.keys.filter { $0.binding.sessionID == sessionID }
        for owner in selected {
            try? remove(owner)
        }
    }

    /// Admission and logical receipt commit both revalidate the initiating run. After commit,
    /// execution and cleanup use only the captured session binding/epoch, never a later run.
    package func start(
        owner: Owner,
        runID: UUID,
        invocationID: UUID,
        admissionIsCurrent: @escaping @MainActor @Sendable () -> Bool,
        settled: @escaping @MainActor @Sendable () -> Void = {},
        publicationHandoff: OracleBackgroundPublicationHandoff? = nil,
        operation: @escaping @MainActor @Sendable (Job) async throws -> Void
    ) async throws -> Reference {
        let mayStart: @MainActor @Sendable () -> Bool = { [self] in
            let deletion = activeDeletionFence
            return !isShuttingDown && admissionIsCurrent()
                && !deletion.isDeletionInProgress(owner.binding.sessionID)
                && !deletion.isPermanentlyDeleted(owner.binding.sessionID)
        }
        guard mayStart() else { throw RegistryError.staleOwner }
        guard owners[owner]?.closed != true, entries[invocationID] == nil else { throw RegistryError.busy }
        let live = entries.values.filter(\.phase.isLive)
        guard !live.contains(where: {
            $0.job.owner != owner && $0.job.owner.workspaceID == owner.workspaceID && $0.job.owner.binding.tabID == owner.binding.tabID
        }) else { throw RegistryError.busy }
        guard live.count(where: { $0.job.owner.sessionKey == owner.sessionKey }) < Self.activeLimit else { throw RegistryError.limit }
        let state = ownerState(owner)
        let job = Job(registry: self, owner: owner, epoch: state.epoch, runID: runID, invocationID: invocationID)
        let entry = Entry(job: job, createdAt: now())
        entries[invocationID] = entry
        discovery[owner.sessionKey, default: SessionDiscovery()].invocationIDs.insert(invocationID)
        state.liveInvocationIDs.insert(invocationID)
        // No inherited MCP task-local authority or request cancellation lifetime.
        let worker = Task.detached {
            await self.runWorker(job: job, settled: settled, operation: operation)
        }
        entry.task = worker
        job.handoff.install(worker)
        availabilityChanges.send(owner)
        let handoff = job.handoff
        return try await withTaskCancellationHandler {
            do {
                let reference = try await withCheckedThrowingContinuation { entry.ready = $0 }
                let commit: @MainActor @Sendable () throws -> Void = {
                    guard !Task.isCancelled, mayStart(), self.owners[owner] === state, !state.closed,
                          job.handoff.commit() else { throw CancellationError() }
                    entry.phase = .running
                    self.changed(owner)
                }
                if case .single = reference.target, let publicationHandoff {
                    try publicationHandoff.install(commit: { try await commit() }, abort: { handoff.abortPending() })
                } else {
                    try commit()
                }
                return reference
            } catch {
                job.handoff.abortPending()
                await worker.value
                throw error
            }
        } onCancel: {
            handoff.abortPending()
        }
    }

    /// Synchronous Stop fence, including idle sessions and starts still preparing. The returned
    /// coalesced ticket joins full worker exit, not merely a lane/group progress event.
    package func close(_ owner: Owner) -> Task<Void, Never> {
        let state = ownerState(owner)
        if let drain = state.drain { return drain }
        state.closed = true
        state.epoch = UUID()
        changed(owner)
        availabilityChanges.send(owner)
        let owned = entries.values.filter { $0.job.owner == owner && $0.phase.isLive }
        for entry in owned {
            cancel(entry)
        }
        let tasks = owned.compactMap(\.task)
        // Synchronous binders can replace an already-settled owner on this actor turn.
        // Live workers remain fenced until their retained drain actually exits.
        state.drained = tasks.isEmpty
        let drain = Task.detached {
            for task in tasks {
                await task.value
            }
            await MainActor.run {
                state.drained = true
            }
        }
        state.drain = drain
        return drain
    }

    package func isDrained(_ owner: Owner) -> Bool {
        owners[owner]?.drained == true
    }

    package func isIdleForDeletion(_ sessionID: UUID) -> Bool {
        !entries.values.contains { $0.job.owner.binding.sessionID == sessionID && $0.phase.isLive }
            && !owners.contains { $0.key.binding.sessionID == sessionID && $0.value.drain != nil && !$0.value.drained }
    }

    /// The deletion fence has already barred new starts, so an idle owner needs no drain task.
    package func removeIdleDeletedSession(_ sessionID: UUID) {
        guard activeDeletionFence.isPermanentlyDeleted(sessionID),
              isIdleForDeletion(sessionID) else { return }
        for entry in entries.values.filter({ $0.job.owner.binding.sessionID == sessionID }) {
            discard(entry)
        }
        owners = owners.filter { $0.key.binding.sessionID != sessionID }
        discovery = discovery.filter { $0.key.sessionID != sessionID }
    }

    package func closeAll(workspaceID: UUID? = nil, tabID: UUID? = nil, sessionID: UUID? = nil) -> Task<Void, Never> {
        let selected = owners.keys.filter {
            (workspaceID == nil || $0.workspaceID == workspaceID) && (tabID == nil || $0.binding.tabID == tabID)
                && (sessionID == nil || $0.binding.sessionID == sessionID)
        }
        let drains = selected.map { close($0) }
        return Task.detached {
            for drain in drains {
                await drain.value
            }
        }
    }

    package func drainGroup(_ groupID: OracleGroupID) -> Task<Void, Never> {
        let selected = entries.values.filter { $0.reference?.groupID == groupID && $0.phase.isLive }
        selected.forEach { cancel($0) }
        let tasks = selected.compactMap(\.task)
        return Task.detached {
            for task in tasks {
                await task.value
            }
        }
    }

    package func beginShutdown() -> Task<Void, Never> {
        if let shutdownDrain { return shutdownDrain }
        isShuttingDown = true
        let drain = closeAll()
        shutdownDrain = drain
        return drain
    }

    /// Uses the existing bounded-stop completion signal. Timeout abandons only the waiter;
    /// registry ownership of the worker, exact-query cleanup and composition remains intact.
    package nonisolated static func awaitDrain(_ drain: Task<Void, Never>, timeout: TimeInterval) async -> Bool {
        let signal = AgentSessionLinkStopSignal<Bool>()
        let timer = Task {
            do { try await Task.sleep(for: .seconds(max(0, timeout))) } catch { return }
            signal.finish(false)
        }
        Task {
            await drain.value
            signal.finish(true)
        }
        let result = await signal.value()
        timer.cancel()
        return result
    }

    /// Only an explicit new start may reopen a stopped epoch, after its drain completed.
    package func reopen(_ owner: Owner, admissionIsCurrent: @MainActor () -> Bool) throws {
        guard !isShuttingDown, admissionIsCurrent() else { throw RegistryError.staleOwner }
        guard let prior = owners[owner], prior.closed, prior.drained else { throw RegistryError.busy }
        let next = OwnerState()
        next.generation = prior.generation &+ 1
        owners[owner] = next
    }

    @discardableResult
    package func cancel(owner: Owner, reference: Reference) throws -> Bool {
        let candidate: Entry? = if case let .single(handle, _) = reference.target {
            singleInvocations[handle].flatMap { entries[$0] }
        } else {
            entries.values.first { $0.reference == reference && $0.job.owner.sessionKey == owner.sessionKey }
        }
        guard let entry = candidate, entry.reference == reference, entry.job.owner.sessionKey == owner.sessionKey else {
            throw RegistryError.notFound
        }
        guard entry.phase.isLive else { return false }
        guard entry.job.owner == owner else { throw RegistryError.notFound }
        cancel(entry)
        return true
    }

    /// Constant-time version check for a future cached next-input supplement; no list or I/O.
    package func awarenessVersion(for owner: Owner) -> (epoch: UUID?, generation: UInt64) {
        (owners[owner]?.epoch, owners[owner]?.generation ?? 0)
    }

    package func admissionIsClosed(for owner: Owner) -> Bool {
        owners[owner]?.closed == true
    }

    /// Internal teardown join; public collect and cancel never await this method.
    package func join(owner: Owner, reference: Reference) async throws {
        guard let entry = entries.values.first(where: { $0.reference == reference && $0.job.owner == owner }) else { throw RegistryError.notFound }
        await entry.task?.value
    }

    /// Provider-input awareness needs only this exact owner's bounded live set, not process-wide
    /// retained history or its truncation metadata. Preparing/uncommitted entries stay invisible.
    package func liveInvocations(for owner: Owner) -> [Snapshot] {
        let live = (owners[owner]?.liveInvocationIDs ?? []).compactMap { entries[$0] }
            .filter { $0.phase.isLive && $0.job.owner == owner && $0.job.handoff.isCommitted }
        return invocationSnapshots(live)
    }

    private func invocationSnapshots(_ entries: [Entry]) -> [Snapshot] {
        entries.sorted { lhs, rhs in
            lhs.createdAt == rhs.createdAt ? older(lhs, rhs) : lhs.createdAt > rhs.createdAt
        }.compactMap { entry in
            entry.reference.map {
                Snapshot(reference: $0, phase: entry.phase, createdAt: entry.createdAt, laneOutcomes: entry.outcomes, queries: Dictionary(uniqueKeysWithValues: entry.queries.compactMap { slot, query in
                    guard case let .lane(index) = slot else { return nil }
                    return (index, query.identity)
                }), groupStatus: entry.groupStatus, singleOutcome: entry.singleOutcome)
            }
        }
    }

    /// Settled discovery follows persisted session identity, like canonical provenance. Live
    /// resources remain fenced to the exact binding incarnation until its drain completes.
    package func snapshot(for owner: Owner, includeFinished: Bool = true) -> OwnerSnapshot {
        let history = discovery[owner.sessionKey]
        let selected = (history?.invocationIDs ?? []).compactMap { entries[$0] }.filter {
            (!$0.phase.isLive || $0.job.owner == owner) && $0.job.handoff.isCommitted && (includeFinished || $0.phase.isLive)
        }
        return OwnerSnapshot(
            epoch: owners[owner]?.epoch, generation: owners[owner]?.generation ?? 0,
            historyTruncated: history?.truncated == true,
            invocations: invocationSnapshots(selected)
        )
    }

    /// Destructive lifecycle callers close and join before dropping references or history.
    package func remove(_ owner: Owner) throws {
        guard owners[owner]?.drained == true,
              !entries.values.contains(where: { $0.job.owner.sessionKey == owner.sessionKey && $0.phase.isLive })
        else { throw RegistryError.busy }
        for entry in entries.values.filter({ $0.job.owner.sessionKey == owner.sessionKey }) {
            discard(entry)
        }
        owners = owners.filter { $0.key.sessionKey != owner.sessionKey }
        discovery.removeValue(forKey: owner.sessionKey)
    }

    private func ownerState(_ owner: Owner) -> OwnerState {
        if let state = owners[owner] { return state }
        let state = OwnerState()
        owners[owner] = state
        return state
    }

    private func changed(_ owner: Owner) {
        owners[owner]?.generation &+= 1
    }

    private func entry(for job: Job) -> Entry? {
        guard let entry = entries[job.provenance.invocationID], entry.job === job else { return nil }
        return entry
    }

    private func prepared(_ job: Job, document: OracleGroupDocument) throws {
        guard let entry = entry(for: job), !entry.finishing, entry.reference == nil, document.group.size >= 2,
              let turn = document.turns.last, turn.state == .prepared,
              turn.backgroundExecution == job.provenance,
              try document.owner == (OracleConversationOwner.appTab(workspaceID: job.owner.workspaceID, tabID: job.owner.binding.tabID))
        else { throw RegistryError.invalidExecution }
        let reference = Reference(groupID: document.group.id, turnID: turn.id, members: document.members, provenance: job.provenance)
        offerReceipt(entry, reference: reference)
    }

    private func reserveSingle(_ job: Job, handle: SingleHandle, mode: String) throws {
        guard let entry = entry(for: job), entry.phase == .preparing, entry.reference == nil,
              !job.isCancellationRequested else { throw RegistryError.staleOwner }
        guard activeSingles[handle.chatID] == nil, singleInvocations[handle] == nil else { throw RegistryError.busy }
        let invocation = job.provenance.invocationID
        activeSingles[handle.chatID] = invocation
        singleInvocations[handle] = invocation
        singleHandlesByChat[handle.chatID, default: []].insert(handle)
        entry.reference = Reference(single: handle, mode: mode, provenance: job.provenance)
    }

    private func offerReceipt(_ entry: Entry, reference: Reference) {
        entry.reference = reference
        entry.phase = entry.job.isCancellationRequested ? .cancelling : .awaitingHandoff
        entry.ready?.resume(returning: reference)
        entry.ready = nil
    }

    private func registerQuery(_ job: Job, slot: QuerySlot, identity: QueryIdentity, isCurrent: @escaping @MainActor (QueryIdentity) -> Bool, cancel: @escaping @MainActor (QueryIdentity) async -> Void) throws {
        guard let entry = entry(for: job), !entry.finishing, job.handoff.isCommitted,
              let reference = entry.reference else { throw RegistryError.invalidExecution }
        switch (reference.target, slot) {
        case let (.grouped(_, _, members), .lane(index)) where members.indices.contains(index) && members[index].memberID.rawValue == identity.sessionID:
            break
        case let (.single(handle, _), .single) where handle.chatID == identity.sessionID && handle.turnID == identity.queryID:
            break
        default: throw RegistryError.invalidExecution
        }
        if let query = entry.queries[slot] {
            guard query.identity == identity else { throw RegistryError.invalidExecution }
            return
        }
        let query = Query(identity: identity, isCurrent: isCurrent, cancel: cancel)
        entry.queries[slot] = query
        if job.isCancellationRequested { scheduleCleanup(query) }
    }

    private func runWorker(
        job: Job,
        settled: @MainActor @Sendable () -> Void,
        operation: @MainActor @Sendable (Job) async throws -> Void
    ) async {
        defer { settled() }
        do {
            try await operation(job)
            await finish(job, error: nil)
        } catch {
            await finish(job, error: error)
        }
    }

    private func runQueryCleanup(_ query: Query) async {
        if query.isCurrent(query.identity) {
            await query.cancel(query.identity)
        }
    }

    private func scheduleCleanup(_ query: Query) {
        guard query.cleanup == nil else { return }
        query.producer?.cancel()
        query.cleanup = Task.detached {
            await self.runQueryCleanup(query)
        }
    }

    private func cancel(_ entry: Entry) {
        let changedPhase = entry.phase != .cancelling
        entry.job.handoff.cancel()
        entry.phase = .cancelling
        for query in entry.queries.values {
            scheduleCleanup(query)
        }
        if changedPhase { changed(entry.job.owner) }
    }

    private func finish(_ job: Job, error: Error?) async {
        guard let entry = entry(for: job) else { return }
        entry.finishing = true
        job.handoff.abortPending()
        if error != nil || job.isCancellationRequested {
            for query in entry.queries.values {
                scheduleCleanup(query)
            }
        }
        for slot in entry.queries.keys {
            await job.joinQueryCleanup(slot: slot)
        }
        if job.handoff.isCommitted { await entry.drainSaves?() }
        entry.drainSaves = nil
        // Stop may have arrived while joining another lane or draining saves. It installs
        // every cleanup in one actor turn. Keep the reservation until those tasks finish.
        if job.isCancellationRequested {
            for query in entry.queries.values {
                await query.cleanup?.value
            }
        }
        entry.queries.removeAll()
        entry.task = nil
        job.handoff.releaseWorker()
        entry.ready?.resume(throwing: error ?? RegistryError.invalidExecution)
        entry.ready = nil
        owners[job.owner]?.liveInvocationIDs.remove(job.provenance.invocationID)
        if let reference = entry.reference, case let .single(handle, _) = reference.target {
            activeSingles.removeValue(forKey: handle.chatID)
        }
        if job.handoff.isCommitted {
            entry.phase = entry.published || entry.singleOutcome != nil ? .settled : .orphaned
            changed(job.owner)
        } else {
            discard(entry)
        }
        prune()
        availabilityChanges.send(job.owner)
    }

    private func discard(_ entry: Entry) {
        if let reference = entry.reference, case let .single(handle, _) = reference.target {
            singleInvocations.removeValue(forKey: handle)
            singleHandlesByChat[handle.chatID]?.remove(handle)
            if singleHandlesByChat[handle.chatID]?.isEmpty == true { singleHandlesByChat.removeValue(forKey: handle.chatID) }
        }
        let key = entry.job.owner.sessionKey
        let id = entry.job.provenance.invocationID
        entries.removeValue(forKey: id)
        discovery[key]?.invocationIDs.remove(id)
        if let history = discovery[key], history.invocationIDs.isEmpty, !history.truncated { discovery.removeValue(forKey: key) }
    }

    private func older(_ lhs: Entry, _ rhs: Entry) -> Bool {
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        let left = lhs.reference.map { ($0.groupID?.rawValue.uuidString ?? "") + $0.turnID.rawValue.uuidString } ?? lhs.job.provenance.invocationID.uuidString
        let right = rhs.reference.map { ($0.groupID?.rawValue.uuidString ?? "") + $0.turnID.rawValue.uuidString } ?? rhs.job.provenance.invocationID.uuidString
        return left < right
    }

    private func prune() {
        var retained: [SessionKey: Int] = [:]
        var total = 0
        for entry in entries.values.filter({ !$0.phase.isLive }).sorted(by: older).reversed() {
            let key = entry.job.owner.sessionKey
            if retained[key, default: 0] >= Self.inactiveSessionLimit || total >= Self.inactiveProcessLimit {
                discovery[entry.job.owner.sessionKey, default: SessionDiscovery()].truncated = true
                discard(entry)
                changed(entry.job.owner)
            } else {
                retained[key, default: 0] += 1
                total += 1
            }
        }
    }
}
