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

/// One-shot race-free latch delivering the initial receipt (or failure) from a detached worker
/// back to the awaiting `start(...)` caller. Continuations always resume outside the lock.
private final class OracleBackgroundReadyLatch<Value: Sendable>: Sendable {
    private struct State {
        var result: Result<Value, Error>?
        var waiter: CheckedContinuation<Value, Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func resolve(_ result: Result<Value, Error>) {
        let waiter = state.withLock { state -> CheckedContinuation<Value, Error>? in
            guard state.result == nil else { return nil }
            state.result = result
            let existing = state.waiter
            state.waiter = nil
            return existing
        }
        waiter?.resume(with: result)
    }

    func wait() async throws -> Value {
        try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Value, Error>) in
            let immediate = state.withLock { state -> Result<Value, Error>? in
                if let result = state.result { return result }
                precondition(state.waiter == nil)
                state.waiter = waiter
                return nil
            }
            if let immediate {
                waiter.resume(with: immediate)
            }
        }
    }
}

/// Process-local execution/discovery references only. Answers and terminal outcomes stay canonical.
package final class OracleBackgroundInvocationRegistry: Sendable {
    package struct DeletionFence {
        package let isDeletionInProgress: @Sendable (UUID) -> Bool
        package let isPermanentlyDeleted: @Sendable (UUID) -> Bool

        package init(
            isDeletionInProgress: @escaping @Sendable (UUID) -> Bool = { _ in false },
            isPermanentlyDeleted: @escaping @Sendable (UUID) -> Bool = { _ in false }
        ) {
            self.isDeletionInProgress = isDeletionInProgress
            self.isPermanentlyDeleted = isPermanentlyDeleted
        }
    }

    private static let defaultDeletionFenceLock = OSAllocatedUnfairLock(initialState: DeletionFence())

    package static var defaultDeletionFence: DeletionFence {
        get { defaultDeletionFenceLock.withLock { $0 } }
        set { defaultDeletionFenceLock.withLock { $0 = newValue } }
    }

    package static let shared = OracleBackgroundInvocationRegistry()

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

    package final class Job: Sendable {
        private struct WeakRegistry {
            weak var value: OracleBackgroundInvocationRegistry?
        }

        package let owner: Owner
        package let provenance: OracleBackgroundExecution
        fileprivate let epoch: UUID
        fileprivate let handoff = OracleBackgroundHandoff()
        fileprivate let readyLatch = OracleBackgroundReadyLatch<Reference>()
        private let registryBox: OSAllocatedUnfairLock<WeakRegistry>

        private var registry: OracleBackgroundInvocationRegistry? {
            registryBox.withLock(\.value)
        }

        fileprivate init(registry: OracleBackgroundInvocationRegistry, owner: Owner, epoch: UUID, runID: UUID, invocationID: UUID) {
            registryBox = OSAllocatedUnfairLock(uncheckedState: WeakRegistry(value: registry))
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

        package func reserveSingle(
            _ handle: SingleHandle,
            mode: String,
            drainSaves: @escaping @Sendable () async -> Void = {}
        ) throws {
            guard let registry else { throw RegistryError.invalidExecution }
            try registry.reserveSingle(self, handle: handle, mode: mode, drainSaves: drainSaves)
        }

        package func preparedSingle() async throws {
            guard let registry else { throw RegistryError.invalidExecution }
            try registry.preparedSingle(self)
            try await handoff.waitForCommit()
        }

        package func recordSingleOutcome(_ outcome: SingleOutcome) {
            registry?.recordSingleOutcome(self, outcome: outcome)
        }

        /// Called from the existing onQueryCreated hook. The capability must target this exact
        /// session/query, including revalidation inside any suspension-prone provider cleanup.
        package func registerQuery(
            laneIndex: Int,
            identity: QueryIdentity,
            isCurrent: @escaping @Sendable (QueryIdentity) async -> Bool,
            cancel: @escaping @Sendable (QueryIdentity) async -> Void
        ) throws {
            guard let registry else { throw RegistryError.invalidExecution }
            try registry.registerQuery(self, slot: .lane(laneIndex), identity: identity, isCurrent: isCurrent, cancel: cancel)
        }

        package func registerSingleQuery(
            identity: QueryIdentity,
            isCurrent: @escaping @Sendable (QueryIdentity) async -> Bool,
            cancel: @escaping @Sendable (QueryIdentity) async -> Void
        ) throws {
            guard let registry else { throw RegistryError.invalidExecution }
            try registry.registerQuery(self, slot: .single, identity: identity, isCurrent: isCurrent, cancel: cancel)
        }

        package func retainQueryWork(laneIndex: Int?, task: Task<Void, Never>, cancelOnStop: Bool = false) {
            let slot = laneIndex.map(QuerySlot.lane) ?? .single
            registry?.retainQueryWork(self, slot: slot, task: task, cancelOnStop: cancelOnStop)
        }

        package func cancelExecution() {
            registry?.cancelExecution(for: self)
        }

        package func cancelQuery(laneIndex: Int) {
            registry?.cancelQuery(for: self, slot: .lane(laneIndex))
        }

        package func joinQueryCleanup(laneIndex: Int) async {
            await joinQueryCleanup(slot: .lane(laneIndex))
        }

        fileprivate func joinQueryCleanup(slot: QuerySlot) async {
            var index = 0
            while true {
                guard let step = registry?.queryCleanupStep(for: self, slot: slot, nextWorkIndex: index) else {
                    return
                }
                if let cleanup = step.cleanup {
                    await cleanup.value
                }
                if let workTask = step.workTask {
                    await workTask.value
                    index += 1
                    continue
                }
                if let trailingCleanup = registry?.queryCleanupTask(for: self, slot: slot) {
                    await trailingCleanup.value
                }
                return
            }
        }

        /// After runtime.execute returns (including claim release), accept only metadata from
        /// its exact canonical publication, not a groupSettled event.
        package func recordPublishedTurn(_ document: OracleGroupDocument) throws {
            guard let registry else { throw RegistryError.invalidExecution }
            try registry.recordPublishedTurn(self, document: document)
        }

        package func recordLaneOutcome(_ outcome: OracleLaneResultStatus, laneIndex: Int, sequence: UInt64) {
            registry?.recordLaneOutcome(self, outcome: outcome, laneIndex: laneIndex, sequence: sequence)
        }
    }

    private struct Query {
        let identity: QueryIdentity
        let isCurrent: @Sendable (QueryIdentity) async -> Bool
        let cancel: @Sendable (QueryIdentity) async -> Void
        var cleanup: Task<Void, Never>?
        var work: [Task<Void, Never>] = []
        var producer: Task<Void, Never>?
    }

    private struct Entry {
        let job: Job
        let createdAt: Date
        var phase = Phase.preparing
        var reference: Reference?
        var task: Task<Void, Never>?
        var queries: [QuerySlot: Query] = [:]
        var sequences: [Int: UInt64] = [:]
        var outcomes: [Int: OracleLaneResultStatus] = [:]
        var finishing = false
        var published = false
        var groupStatus: OracleGroupStatus?
        var singleOutcome: SingleOutcome?
        var drainSaves: (@Sendable () async -> Void)?
    }

    private struct OwnerState {
        let identity = UUID()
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

    private struct State {
        var isShuttingDown = false
        var shutdownDrain: Task<Void, Never>?
        var entries: [UUID: Entry] = [:]
        var owners: [Owner: OwnerState] = [:]
        var discovery: [SessionKey: SessionDiscovery] = [:]
        var activeSingles: [UUID: UUID] = [:]
        var singleInvocations: [SingleHandle: UUID] = [:]
        var singleHandlesByChat: [UUID: Set<SingleHandle>] = [:]
        var availabilityObservers: [UUID: @Sendable (Owner) -> Void] = [:]
    }

    private struct CancelActions {
        var handoffs: [OracleBackgroundHandoff] = []
        var producers: [Task<Void, Never>] = []

        func execute() {
            for handoff in handoffs {
                handoff.cancel()
            }
            for producer in producers {
                producer.cancel()
            }
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let now: @Sendable () -> Date
    private let deletionFence: DeletionFence?

    package var isShuttingDown: Bool {
        state.withLock(\.isShuttingDown)
    }

    package init(
        now: @escaping @Sendable () -> Date = Date.init,
        deletionFence: DeletionFence? = nil
    ) {
        self.now = now
        self.deletionFence = deletionFence
    }

    private var activeDeletionFence: DeletionFence {
        deletionFence ?? Self.defaultDeletionFence
    }

    /// UI availability changes only at lifecycle boundaries, never on token progress.
    @discardableResult
    package func addAvailabilityObserver(_ observer: @escaping @Sendable (Owner) -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0.availabilityObservers[id] = observer }
        return id
    }

    package func removeAvailabilityObserver(_ id: UUID) {
        state.withLock { _ = $0.availabilityObservers.removeValue(forKey: id) }
    }

    private func notifyAvailabilityChanged(_ owner: Owner) {
        let observers = state.withLock { Array($0.availabilityObservers.values) }
        for observer in observers {
            observer(owner)
        }
    }

    package func hasLiveOwner(_ owner: Owner) -> Bool {
        state.withLock { state in
            state.entries.values.contains { $0.job.owner == owner && $0.phase.isLive }
        }
    }

    package func singleReservation(chatID: UUID) -> Owner? {
        state.withLock { state in
            state.activeSingles[chatID].flatMap { state.entries[$0]?.job.owner }
        }
    }

    package func hasSingleReservation(_ handle: SingleHandle) -> Bool {
        state.withLock { state in
            guard let id = state.activeSingles[handle.chatID] else { return false }
            return state.singleInvocations[handle] == id
        }
    }

    package func singleSnapshot(_ handle: SingleHandle, owner: Owner) -> Snapshot? {
        state.withLock { state in
            guard let id = state.singleInvocations[handle], let entry = state.entries[id], entry.job.handoff.isCommitted,
                  entry.job.owner.sessionKey == owner.sessionKey,
                  !entry.phase.isLive || entry.job.owner == owner else { return nil }
            return invocationSnapshots([entry]).first
        }
    }

    package func liveSingle(chatID: UUID, owner: Owner) -> Reference? {
        state.withLock { state in
            guard let id = state.activeSingles[chatID], let entry = state.entries[id], entry.job.owner == owner,
                  entry.job.handoff.isCommitted else { return nil }
            return entry.reference
        }
    }

    package func removeSettledSingles(chatID: UUID) {
        state.withLock { state in
            guard state.activeSingles[chatID] == nil else { return }
            for handle in state.singleHandlesByChat[chatID] ?? [] {
                if let id = state.singleInvocations[handle], let entry = state.entries[id] {
                    discardLocked(&state, invocationID: id)
                    changedLocked(&state, owner: entry.job.owner)
                }
            }
        }
    }

    /// UI Stop selects and cancels one reservation in the same synchronous call as the click.
    package func cancelSingle(chatID: UUID) -> Bool {
        let (cancelled, actions) = state.withLock { state -> (Bool, CancelActions) in
            guard let id = state.activeSingles[chatID], state.entries[id] != nil else { return (false, CancelActions()) }
            var actions = CancelActions()
            cancelLocked(&state, invocationID: id, actions: &actions)
            return (true, actions)
        }
        actions.execute()
        return cancelled
    }

    package func drainSingle(chatID: UUID) async {
        let (task, actions) = state.withLock { state -> (Task<Void, Never>?, CancelActions) in
            guard let id = state.activeSingles[chatID], let entry = state.entries[id] else { return (nil, CancelActions()) }
            var actions = CancelActions()
            cancelLocked(&state, invocationID: id, actions: &actions)
            return (entry.task, actions)
        }
        actions.execute()
        await task?.value
    }

    package func hasLiveGroup(_ groupID: OracleGroupID) -> Bool {
        state.withLock { state in
            hasLiveGroupLocked(state, groupID: groupID)
        }
    }

    private func hasLiveGroupLocked(_ state: State, groupID: OracleGroupID) -> Bool {
        state.entries.values.contains { $0.reference?.groupID == groupID && $0.phase.isLive }
    }

    package func removeSettledGroup(_ groupID: OracleGroupID) {
        state.withLock { state in
            guard !hasLiveGroupLocked(state, groupID: groupID) else { return }
            let matching = state.entries.values.filter { $0.reference?.groupID == groupID }
            for entry in matching {
                discardLocked(&state, invocationID: entry.job.provenance.invocationID)
                changedLocked(&state, owner: entry.job.owner)
            }
        }
    }

    package func removeSettledWorkspace(_ workspaceID: UUID) {
        state.withLock { state in
            let selected = state.owners.keys.filter { $0.workspaceID == workspaceID }
            for owner in selected {
                try? removeLocked(&state, owner: owner)
            }
        }
    }

    package func removeSettledSession(_ sessionID: UUID) {
        state.withLock { state in
            let selected = state.owners.keys.filter { $0.binding.sessionID == sessionID }
            for owner in selected {
                try? removeLocked(&state, owner: owner)
            }
        }
    }

    /// Admission and logical receipt commit both revalidate the initiating run. After commit,
    /// execution and cleanup use only the captured session binding/epoch, never a later run.
    package func start(
        owner: Owner,
        runID: UUID,
        invocationID: UUID,
        admissionIsCurrent: @escaping @Sendable () async -> Bool,
        settled: @escaping @Sendable () async -> Void = {},
        publicationHandoff: OracleBackgroundPublicationHandoff? = nil,
        operation: @escaping @Sendable (Job) async throws -> Void
    ) async throws -> Reference {
        let mayStart: @Sendable () async -> Bool = { [self] in
            guard !isShuttingDown else { return false }
            guard await admissionIsCurrent() else { return false }
            let deletion = activeDeletionFence
            return !deletion.isDeletionInProgress(owner.binding.sessionID)
                && !deletion.isPermanentlyDeleted(owner.binding.sessionID)
        }
        guard await mayStart() else { throw RegistryError.staleOwner }
        let (job, worker, ownerIdentity) = try state.withLock { state -> (Job, Task<Void, Never>, UUID) in
            guard !state.isShuttingDown else { throw RegistryError.staleOwner }
            guard state.owners[owner]?.closed != true, state.entries[invocationID] == nil else { throw RegistryError.busy }
            let live = state.entries.values.filter(\.phase.isLive)
            guard !live.contains(where: {
                $0.job.owner != owner && $0.job.owner.workspaceID == owner.workspaceID && $0.job.owner.binding.tabID == owner.binding.tabID
            }) else { throw RegistryError.busy }
            guard live.count(where: { $0.job.owner.sessionKey == owner.sessionKey }) < Self.activeLimit else { throw RegistryError.limit }
            let ownerState = ensureOwnerStateLocked(&state, owner: owner)
            let job = Job(registry: self, owner: owner, epoch: ownerState.epoch, runID: runID, invocationID: invocationID)
            var entry = Entry(job: job, createdAt: now())
            // No inherited MCP task-local authority or request cancellation lifetime.
            let worker = Task.detached {
                await self.runWorker(job: job, settled: settled, operation: operation)
            }
            entry.task = worker
            state.entries[invocationID] = entry
            state.discovery[owner.sessionKey, default: SessionDiscovery()].invocationIDs.insert(invocationID)
            state.owners[owner]?.liveInvocationIDs.insert(invocationID)
            return (job, worker, ownerState.identity)
        }
        job.handoff.install(worker)
        notifyAvailabilityChanged(owner)
        let handoff = job.handoff
        return try await withTaskCancellationHandler {
            do {
                let reference = try await job.readyLatch.wait()
                let commit: @Sendable () async throws -> Void = {
                    guard !Task.isCancelled, await mayStart() else { throw CancellationError() }
                    let committed = self.state.withLock { state -> Bool in
                        guard !state.isShuttingDown,
                              state.owners[owner]?.identity == ownerIdentity,
                              state.owners[owner]?.closed == false,
                              state.entries[invocationID] != nil,
                              job.handoff.commit()
                        else { return false }
                        state.entries[invocationID]?.phase = .running
                        self.changedLocked(&state, owner: owner)
                        return true
                    }
                    guard committed else { throw CancellationError() }
                }
                if case .single = reference.target, let publicationHandoff {
                    try publicationHandoff.install(commit: { try await commit() }, abort: { handoff.abortPending() })
                } else {
                    try await commit()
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
        let (drain, didClose, actions) = state.withLock { state -> (Task<Void, Never>, Bool, CancelActions) in
            let ownerState = ensureOwnerStateLocked(&state, owner: owner)
            if let existing = ownerState.drain { return (existing, false, CancelActions()) }
            let ownerIdentity = ownerState.identity
            state.owners[owner]?.closed = true
            state.owners[owner]?.epoch = UUID()
            changedLocked(&state, owner: owner)
            let ownedIDs = state.entries.values
                .filter { $0.job.owner == owner && $0.phase.isLive }
                .map(\.job.provenance.invocationID)
            var actions = CancelActions()
            for id in ownedIDs {
                cancelLocked(&state, invocationID: id, actions: &actions)
            }
            let tasks = ownedIDs.compactMap { state.entries[$0]?.task }
            // Synchronous binders can replace an already-settled owner on this turn.
            // Live workers remain fenced until their retained drain actually exits.
            state.owners[owner]?.drained = tasks.isEmpty
            let drain = Task.detached {
                for task in tasks {
                    await task.value
                }
                self.markDrained(owner: owner, ownerIdentity: ownerIdentity)
            }
            state.owners[owner]?.drain = drain
            return (drain, true, actions)
        }
        actions.execute()
        if didClose {
            notifyAvailabilityChanged(owner)
        }
        return drain
    }

    private func markDrained(owner: Owner, ownerIdentity: UUID) {
        state.withLock { state in
            guard state.owners[owner]?.identity == ownerIdentity else { return }
            state.owners[owner]?.drained = true
        }
    }

    package func isDrained(_ owner: Owner) -> Bool {
        state.withLock { $0.owners[owner]?.drained == true }
    }

    package func isIdleForDeletion(_ sessionID: UUID) -> Bool {
        state.withLock { state in
            isIdleForDeletionLocked(state, sessionID: sessionID)
        }
    }

    private func isIdleForDeletionLocked(_ state: State, sessionID: UUID) -> Bool {
        !state.entries.values.contains { $0.job.owner.binding.sessionID == sessionID && $0.phase.isLive }
            && !state.owners.contains { $0.key.binding.sessionID == sessionID && $0.value.drain != nil && !$0.value.drained }
    }

    /// The deletion fence has already barred new starts, so an idle owner needs no drain task.
    package func removeIdleDeletedSession(_ sessionID: UUID) {
        guard activeDeletionFence.isPermanentlyDeleted(sessionID) else { return }
        state.withLock { state in
            guard isIdleForDeletionLocked(state, sessionID: sessionID) else { return }
            let matchingIDs = state.entries.values
                .filter { $0.job.owner.binding.sessionID == sessionID }
                .map(\.job.provenance.invocationID)
            for id in matchingIDs {
                discardLocked(&state, invocationID: id)
            }
            state.owners = state.owners.filter { $0.key.binding.sessionID != sessionID }
            state.discovery = state.discovery.filter { $0.key.sessionID != sessionID }
        }
    }

    package func closeAll(workspaceID: UUID? = nil, tabID: UUID? = nil, sessionID: UUID? = nil) -> Task<Void, Never> {
        let selected = state.withLock { state in
            state.owners.keys.filter {
                (workspaceID == nil || $0.workspaceID == workspaceID)
                    && (tabID == nil || $0.binding.tabID == tabID)
                    && (sessionID == nil || $0.binding.sessionID == sessionID)
            }
        }
        let drains = selected.map { close($0) }
        return Task.detached {
            for drain in drains {
                await drain.value
            }
        }
    }

    package func drainGroup(_ groupID: OracleGroupID) -> Task<Void, Never> {
        let (tasks, actions) = state.withLock { state -> ([Task<Void, Never>], CancelActions) in
            let selectedIDs = state.entries.values
                .filter { $0.reference?.groupID == groupID && $0.phase.isLive }
                .map(\.job.provenance.invocationID)
            var actions = CancelActions()
            for id in selectedIDs {
                cancelLocked(&state, invocationID: id, actions: &actions)
            }
            let tasks = selectedIDs.compactMap { state.entries[$0]?.task }
            return (tasks, actions)
        }
        actions.execute()
        return Task.detached {
            for task in tasks {
                await task.value
            }
        }
    }

    package func beginShutdown() -> Task<Void, Never> {
        let step = state.withLock { state -> (existing: Task<Void, Never>?, owners: [Owner]) in
            if let shutdownDrain = state.shutdownDrain {
                return (shutdownDrain, [])
            }
            state.isShuttingDown = true
            return (nil, Array(state.owners.keys))
        }
        if let existing = step.existing {
            return existing
        }
        let drains = step.owners.map { close($0) }
        let drain = Task.detached {
            for drain in drains {
                await drain.value
            }
        }
        return state.withLock { state in
            if let existing = state.shutdownDrain { return existing }
            state.shutdownDrain = drain
            return drain
        }
    }

    /// Uses the existing bounded-stop completion signal. Timeout abandons only the waiter;
    /// registry ownership of the worker, exact-query cleanup and composition remains intact.
    package static func awaitDrain(_ drain: Task<Void, Never>, timeout: TimeInterval) async -> Bool {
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
    package func reopen(_ owner: Owner, admissionIsCurrent: () -> Bool) throws {
        guard !isShuttingDown, admissionIsCurrent() else { throw RegistryError.staleOwner }
        try state.withLock { state in
            guard !state.isShuttingDown else { throw RegistryError.staleOwner }
            guard let prior = state.owners[owner], prior.closed, prior.drained else { throw RegistryError.busy }
            var next = OwnerState()
            next.generation = prior.generation &+ 1
            state.owners[owner] = next
        }
    }

    @discardableResult
    package func cancel(owner: Owner, reference: Reference) throws -> Bool {
        let (cancelled, actions) = try state.withLock { state -> (Bool, CancelActions) in
            let candidateID: UUID? = if case let .single(handle, _) = reference.target {
                state.singleInvocations[handle]
            } else {
                state.entries.values.first { $0.reference == reference && $0.job.owner.sessionKey == owner.sessionKey }?.job.provenance.invocationID
            }
            guard let id = candidateID, let entry = state.entries[id],
                  entry.reference == reference, entry.job.owner.sessionKey == owner.sessionKey
            else {
                throw RegistryError.notFound
            }
            guard entry.phase.isLive else { return (false, CancelActions()) }
            guard entry.job.owner == owner else { throw RegistryError.notFound }
            var actions = CancelActions()
            cancelLocked(&state, invocationID: id, actions: &actions)
            return (true, actions)
        }
        actions.execute()
        return cancelled
    }

    /// Constant-time version check for a future cached next-input supplement; no list or I/O.
    package func awarenessVersion(for owner: Owner) -> (epoch: UUID?, generation: UInt64) {
        state.withLock { state in
            (state.owners[owner]?.epoch, state.owners[owner]?.generation ?? 0)
        }
    }

    package func admissionIsClosed(for owner: Owner) -> Bool {
        state.withLock { $0.owners[owner]?.closed == true }
    }

    /// Internal teardown join; public collect and cancel never await this method.
    package func join(owner: Owner, reference: Reference) async throws {
        let task = try state.withLock { state -> Task<Void, Never>? in
            guard let entry = state.entries.values.first(where: { $0.reference == reference && $0.job.owner == owner }) else {
                throw RegistryError.notFound
            }
            return entry.task
        }
        await task?.value
    }

    /// Provider-input awareness needs only this exact owner's bounded live set, not process-wide
    /// retained history or its truncation metadata. Preparing/uncommitted entries stay invisible.
    package func liveInvocations(for owner: Owner) -> [Snapshot] {
        state.withLock { state in
            let live = (state.owners[owner]?.liveInvocationIDs ?? []).compactMap { state.entries[$0] }
                .filter { $0.phase.isLive && $0.job.owner == owner && $0.job.handoff.isCommitted }
            return invocationSnapshots(live)
        }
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
        state.withLock { state in
            let history = state.discovery[owner.sessionKey]
            let selected = (history?.invocationIDs ?? []).compactMap { state.entries[$0] }.filter {
                (!$0.phase.isLive || $0.job.owner == owner) && $0.job.handoff.isCommitted && (includeFinished || $0.phase.isLive)
            }
            return OwnerSnapshot(
                epoch: state.owners[owner]?.epoch, generation: state.owners[owner]?.generation ?? 0,
                historyTruncated: history?.truncated == true,
                invocations: invocationSnapshots(selected)
            )
        }
    }

    /// Destructive lifecycle callers close and join before dropping references or history.
    package func remove(_ owner: Owner) throws {
        try state.withLock { state in
            try removeLocked(&state, owner: owner)
        }
    }

    private func removeLocked(_ state: inout State, owner: Owner) throws {
        guard state.owners[owner]?.drained == true,
              !state.entries.values.contains(where: { $0.job.owner.sessionKey == owner.sessionKey && $0.phase.isLive })
        else { throw RegistryError.busy }
        let matchingIDs = state.entries.values
            .filter { $0.job.owner.sessionKey == owner.sessionKey }
            .map(\.job.provenance.invocationID)
        for id in matchingIDs {
            discardLocked(&state, invocationID: id)
        }
        state.owners = state.owners.filter { $0.key.sessionKey != owner.sessionKey }
        state.discovery.removeValue(forKey: owner.sessionKey)
    }

    @discardableResult
    private func ensureOwnerStateLocked(_ state: inout State, owner: Owner) -> OwnerState {
        if let existing = state.owners[owner] { return existing }
        let created = OwnerState()
        state.owners[owner] = created
        return created
    }

    private func changedLocked(_ state: inout State, owner: Owner) {
        state.owners[owner]?.generation &+= 1
    }

    private func matchingEntryIDLocked(_ state: State, for job: Job) -> UUID? {
        let id = job.provenance.invocationID
        guard let entry = state.entries[id], entry.job === job else { return nil }
        return id
    }

    private func prepared(_ job: Job, document: OracleGroupDocument) throws {
        let reference = try state.withLock { state -> Reference in
            guard let id = matchingEntryIDLocked(state, for: job),
                  let entry = state.entries[id], !entry.finishing, entry.reference == nil, document.group.size >= 2,
                  let turn = document.turns.last, turn.state == .prepared,
                  turn.backgroundExecution == job.provenance,
                  try document.owner == (OracleConversationOwner.appTab(workspaceID: job.owner.workspaceID, tabID: job.owner.binding.tabID))
            else { throw RegistryError.invalidExecution }
            let reference = Reference(groupID: document.group.id, turnID: turn.id, members: document.members, provenance: job.provenance)
            state.entries[id]?.reference = reference
            state.entries[id]?.phase = job.isCancellationRequested ? .cancelling : .awaitingHandoff
            return reference
        }
        job.readyLatch.resolve(.success(reference))
    }

    private func reserveSingle(
        _ job: Job,
        handle: SingleHandle,
        mode: String,
        drainSaves: @escaping @Sendable () async -> Void
    ) throws {
        try state.withLock { state in
            guard let id = matchingEntryIDLocked(state, for: job),
                  let entry = state.entries[id], entry.phase == .preparing, entry.reference == nil,
                  !job.isCancellationRequested else { throw RegistryError.staleOwner }
            guard state.activeSingles[handle.chatID] == nil, state.singleInvocations[handle] == nil else {
                throw RegistryError.busy
            }
            state.activeSingles[handle.chatID] = id
            state.singleInvocations[handle] = id
            state.singleHandlesByChat[handle.chatID, default: []].insert(handle)
            state.entries[id]?.reference = Reference(single: handle, mode: mode, provenance: job.provenance)
            state.entries[id]?.drainSaves = drainSaves
        }
    }

    private func preparedSingle(_ job: Job) throws {
        let reference = try state.withLock { state -> Reference in
            guard let id = matchingEntryIDLocked(state, for: job),
                  let entry = state.entries[id], let reference = entry.reference,
                  case .single = reference.target else { throw RegistryError.invalidExecution }
            state.entries[id]?.reference = reference
            state.entries[id]?.phase = job.isCancellationRequested ? .cancelling : .awaitingHandoff
            return reference
        }
        job.readyLatch.resolve(.success(reference))
    }

    private func recordSingleOutcome(_ job: Job, outcome: SingleOutcome) {
        state.withLock { state in
            guard let id = matchingEntryIDLocked(state, for: job),
                  let entry = state.entries[id], let reference = entry.reference,
                  case .single = reference.target else { return }
            if case .completed? = entry.singleOutcome { return }
            state.entries[id]?.singleOutcome = outcome
        }
    }

    private func registerQuery(
        _ job: Job,
        slot: QuerySlot,
        identity: QueryIdentity,
        isCurrent: @escaping @Sendable (QueryIdentity) async -> Bool,
        cancel: @escaping @Sendable (QueryIdentity) async -> Void
    ) throws {
        let actions = try state.withLock { state -> CancelActions in
            guard let id = matchingEntryIDLocked(state, for: job),
                  let entry = state.entries[id], !entry.finishing, job.handoff.isCommitted,
                  let reference = entry.reference else { throw RegistryError.invalidExecution }
            switch (reference.target, slot) {
            case let (.grouped(_, _, members), .lane(index)) where members.indices.contains(index) && members[index].memberID.rawValue == identity.sessionID:
                break
            case let (.single(handle, _), .single) where handle.chatID == identity.sessionID && handle.turnID == identity.queryID:
                break
            default: throw RegistryError.invalidExecution
            }
            if let existing = entry.queries[slot] {
                guard existing.identity == identity else { throw RegistryError.invalidExecution }
                return CancelActions()
            }
            var query = Query(identity: identity, isCurrent: isCurrent, cancel: cancel)
            var actions = CancelActions()
            if job.isCancellationRequested {
                scheduleCleanupLocked(&query, actions: &actions)
            }
            state.entries[id]?.queries[slot] = query
            return actions
        }
        actions.execute()
    }

    private func retainQueryWork(_ job: Job, slot: QuerySlot, task: Task<Void, Never>, cancelOnStop: Bool) {
        let shouldCancel = state.withLock { state -> Bool in
            guard let id = matchingEntryIDLocked(state, for: job),
                  state.entries[id]?.queries[slot] != nil else { return false }
            state.entries[id]?.queries[slot]?.work.append(task)
            if cancelOnStop {
                state.entries[id]?.queries[slot]?.producer = task
                return job.isCancellationRequested
            }
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    private func cancelExecution(for job: Job) {
        let actions = state.withLock { state -> CancelActions in
            guard let id = matchingEntryIDLocked(state, for: job) else { return CancelActions() }
            var actions = CancelActions()
            cancelLocked(&state, invocationID: id, actions: &actions)
            return actions
        }
        actions.execute()
    }

    private func cancelQuery(for job: Job, slot: QuerySlot) {
        let actions = state.withLock { state -> CancelActions in
            guard let id = matchingEntryIDLocked(state, for: job),
                  var query = state.entries[id]?.queries[slot] else { return CancelActions() }
            var actions = CancelActions()
            scheduleCleanupLocked(&query, actions: &actions)
            state.entries[id]?.queries[slot] = query
            return actions
        }
        actions.execute()
    }

    private func queryCleanupStep(
        for job: Job,
        slot: QuerySlot,
        nextWorkIndex: Int
    ) -> (cleanup: Task<Void, Never>?, workTask: Task<Void, Never>?)? {
        state.withLock { state in
            guard let id = matchingEntryIDLocked(state, for: job),
                  let query = state.entries[id]?.queries[slot] else { return nil }
            let workTask = nextWorkIndex < query.work.count ? query.work[nextWorkIndex] : nil
            return (nextWorkIndex == 0 ? query.cleanup : nil, workTask)
        }
    }

    private func queryCleanupTask(for job: Job, slot: QuerySlot) -> Task<Void, Never>? {
        state.withLock { state in
            guard let id = matchingEntryIDLocked(state, for: job) else { return nil }
            return state.entries[id]?.queries[slot]?.cleanup
        }
    }

    private func recordPublishedTurn(_ job: Job, document: OracleGroupDocument) throws {
        try state.withLock { state in
            guard let id = matchingEntryIDLocked(state, for: job),
                  let entry = state.entries[id], !entry.finishing,
                  let reference = entry.reference, document.group.id == reference.groupID,
                  document.members == reference.members,
                  try document.owner == (OracleConversationOwner.appTab(workspaceID: job.owner.workspaceID, tabID: job.owner.binding.tabID)),
                  let turn = document.turns.last, turn.id == reference.turnID, turn.state == .terminal,
                  turn.backgroundExecution == job.provenance, turn.status != nil, turn.finishedAt != nil,
                  turn.results.count == reference.members.count
            else { throw RegistryError.invalidExecution }
            let outcomes = Dictionary(uniqueKeysWithValues: turn.results.map { ($0.laneIndex, $0.status) })
            if entry.published {
                guard entry.outcomes == outcomes else { throw RegistryError.invalidExecution }
                return
            }
            state.entries[id]?.published = true
            state.entries[id]?.groupStatus = turn.status
            state.entries[id]?.outcomes = outcomes
            changedLocked(&state, owner: job.owner)
        }
    }

    private func recordLaneOutcome(_ job: Job, outcome: OracleLaneResultStatus, laneIndex: Int, sequence: UInt64) {
        state.withLock { state in
            guard let id = matchingEntryIDLocked(state, for: job),
                  let entry = state.entries[id], !entry.finishing,
                  entry.reference?.members.indices.contains(laneIndex) == true,
                  entry.outcomes[laneIndex] == nil, sequence > entry.sequences[laneIndex, default: 0],
                  outcome != .completed || entry.queries[.lane(laneIndex)] != nil
            else { return }
            state.entries[id]?.sequences[laneIndex] = sequence
            state.entries[id]?.outcomes[laneIndex] = outcome
            changedLocked(&state, owner: job.owner)
        }
    }

    private func runWorker(
        job: Job,
        settled: @Sendable () async -> Void,
        operation: @Sendable (Job) async throws -> Void
    ) async {
        do {
            try await operation(job)
            await finish(job, error: nil)
        } catch {
            await finish(job, error: error)
        }
        await settled()
    }

    private func runQueryCleanup(
        identity: QueryIdentity,
        isCurrent: @Sendable (QueryIdentity) async -> Bool,
        cancel: @Sendable (QueryIdentity) async -> Void
    ) async {
        if await isCurrent(identity) {
            await cancel(identity)
        }
    }

    private func scheduleCleanupLocked(_ query: inout Query, actions: inout CancelActions) {
        guard query.cleanup == nil else { return }
        if let producer = query.producer {
            actions.producers.append(producer)
        }
        let identity = query.identity
        let isCurrent = query.isCurrent
        let cancel = query.cancel
        query.cleanup = Task.detached {
            await self.runQueryCleanup(identity: identity, isCurrent: isCurrent, cancel: cancel)
        }
    }

    private func cancelLocked(_ state: inout State, invocationID: UUID, actions: inout CancelActions) {
        guard var entry = state.entries[invocationID] else { return }
        let changedPhase = entry.phase != .cancelling
        actions.handoffs.append(entry.job.handoff)
        entry.phase = .cancelling
        for slot in Array(entry.queries.keys) {
            if var query = entry.queries[slot] {
                scheduleCleanupLocked(&query, actions: &actions)
                entry.queries[slot] = query
            }
        }
        state.entries[invocationID] = entry
        if changedPhase { changedLocked(&state, owner: entry.job.owner) }
    }

    private func finish(_ job: Job, error: Error?) async {
        let startFinish = state.withLock { state -> (slots: [QuerySlot], actions: CancelActions)? in
            guard let id = matchingEntryIDLocked(state, for: job),
                  var entry = state.entries[id] else { return nil }
            entry.finishing = true
            var actions = CancelActions()
            if error != nil || job.isCancellationRequested {
                for slot in Array(entry.queries.keys) {
                    if var query = entry.queries[slot] {
                        scheduleCleanupLocked(&query, actions: &actions)
                        entry.queries[slot] = query
                    }
                }
            }
            let slots = Array(entry.queries.keys)
            state.entries[id] = entry
            return (slots, actions)
        }
        guard let startFinish else { return }
        job.handoff.abortPending()
        startFinish.actions.execute()

        for slot in startFinish.slots {
            await job.joinQueryCleanup(slot: slot)
        }

        let drainSaves = state.withLock { state -> (@Sendable () async -> Void)? in
            guard let id = matchingEntryIDLocked(state, for: job) else { return nil }
            let drain = state.entries[id]?.drainSaves
            state.entries[id]?.drainSaves = nil
            return drain
        }
        if job.handoff.isCommitted { await drainSaves?() }

        // Stop may have arrived while joining another lane or draining saves. It installs
        // every cleanup atomically under the lock. Keep the reservation until those tasks finish.
        if job.isCancellationRequested {
            let cleanupTasks = state.withLock { state -> [Task<Void, Never>] in
                guard let id = matchingEntryIDLocked(state, for: job),
                      let entry = state.entries[id] else { return [] }
                return entry.queries.values.compactMap(\.cleanup)
            }
            for cleanup in cleanupTasks {
                await cleanup.value
            }
        }

        state.withLock { state in
            guard let id = matchingEntryIDLocked(state, for: job),
                  var entry = state.entries[id] else { return }
            entry.queries.removeAll()
            entry.task = nil
            state.owners[job.owner]?.liveInvocationIDs.remove(id)
            if let reference = entry.reference, case let .single(handle, _) = reference.target {
                state.activeSingles.removeValue(forKey: handle.chatID)
            }
            if job.handoff.isCommitted {
                entry.phase = entry.published || entry.singleOutcome != nil ? .settled : .orphaned
                state.entries[id] = entry
                changedLocked(&state, owner: job.owner)
            } else {
                state.entries[id] = entry
                discardLocked(&state, invocationID: id)
            }
            pruneLocked(&state)
        }
        job.handoff.releaseWorker()
        job.readyLatch.resolve(.failure(error ?? RegistryError.invalidExecution))
        notifyAvailabilityChanged(job.owner)
    }

    private func discardLocked(_ state: inout State, invocationID: UUID) {
        guard let entry = state.entries[invocationID] else { return }
        if let reference = entry.reference, case let .single(handle, _) = reference.target {
            state.singleInvocations.removeValue(forKey: handle)
            state.singleHandlesByChat[handle.chatID]?.remove(handle)
            if state.singleHandlesByChat[handle.chatID]?.isEmpty == true {
                state.singleHandlesByChat.removeValue(forKey: handle.chatID)
            }
        }
        let key = entry.job.owner.sessionKey
        state.entries.removeValue(forKey: invocationID)
        state.discovery[key]?.invocationIDs.remove(invocationID)
        if let history = state.discovery[key], history.invocationIDs.isEmpty, !history.truncated {
            state.discovery.removeValue(forKey: key)
        }
    }

    private func older(_ lhs: Entry, _ rhs: Entry) -> Bool {
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        let left = lhs.reference.map { ($0.groupID?.rawValue.uuidString ?? "") + $0.turnID.rawValue.uuidString } ?? lhs.job.provenance.invocationID.uuidString
        let right = rhs.reference.map { ($0.groupID?.rawValue.uuidString ?? "") + $0.turnID.rawValue.uuidString } ?? rhs.job.provenance.invocationID.uuidString
        return left < right
    }

    private func pruneLocked(_ state: inout State) {
        var retained: [SessionKey: Int] = [:]
        var total = 0
        let settledEntries = state.entries.values
            .filter { !$0.phase.isLive }
            .sorted(by: older)
            .reversed()
        for entry in settledEntries {
            let key = entry.job.owner.sessionKey
            if retained[key, default: 0] >= Self.inactiveSessionLimit || total >= Self.inactiveProcessLimit {
                state.discovery[key, default: SessionDiscovery()].truncated = true
                discardLocked(&state, invocationID: entry.job.provenance.invocationID)
                changedLocked(&state, owner: entry.job.owner)
            } else {
                retained[key, default: 0] += 1
                total += 1
            }
        }
    }
}
