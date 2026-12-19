// swiftformat:disable redundantSendable
import Foundation
import os

/// Bounded, cancellable FIFO admission gate used to pace concurrent verified Antigravity
/// `tools/list` refreshes so parallel CLI helpers do not collide on local MCP schema writes.
///
/// The gate never holds its unfair lock across any `await` or continuation resumption.
/// Overflow and max-wait expiry proceed normally without failing requests.
package final class MCPToolListAdmissionPacer: Sendable {
    package struct Clock: Sendable {
        package let now: @Sendable () -> Duration
        package let sleep: @Sendable (Duration) async throws -> Void

        package init(
            now: @escaping @Sendable () -> Duration,
            sleep: @escaping @Sendable (Duration) async throws -> Void
        ) {
            self.now = now
            self.sleep = sleep
        }

        package static var live: Self {
            let clock = ContinuousClock()
            let origin = clock.now
            return Self(
                now: { origin.duration(to: clock.now) },
                sleep: { duration in
                    try await clock.sleep(for: duration)
                }
            )
        }
    }

    package enum Outcome: Equatable, Sendable {
        case immediate
        case paced
        case overflowBypass
        case maxWaitBypass
        case cancelled
        case dropped
    }

    package struct Diagnostics: Equatable, Sendable {
        package let immediateAdmissions: Int
        package let pacedAdmissions: Int
        package let overflowBypasses: Int
        package let maxWaitBypasses: Int
        package let cancelledWaiters: Int
        package let droppedWaiters: Int
        package let queuedWaiterCount: Int
    }

    package final class WaiterTicket: Equatable, Sendable {
        fileprivate let id = UUID()
        private let state = OSAllocatedUnfairLock(initialState: (claimed: false, early: Outcome?.none))

        fileprivate init() {}

        package static func == (lhs: WaiterTicket, rhs: WaiterTicket) -> Bool {
            lhs === rhs
        }

        /// Only the task that claims the ticket can attach or cancel its continuation.
        fileprivate func claim() -> Bool {
            state.withLock { current in
                guard !current.claimed else { return false }
                current.claimed = true
                return true
            }
        }

        fileprivate func recordBeforeAttachment(_ outcome: Outcome) {
            state.withLock { $0.early = outcome }
        }

        fileprivate var earlyOutcome: Outcome? {
            state.withLock { $0.early }
        }
    }

    package enum Reservation: Equatable, Sendable {
        case resolved(Outcome)
        case pending(WaiterTicket)
    }

    private struct Waiter: Sendable {
        let ticket: WaiterTicket
        var id: UUID {
            ticket.id
        }

        let connectionID: UUID
        let runID: UUID
        let deadline: Duration
        var continuation: CheckedContinuation<Outcome, Never>?
    }

    private struct State: Sendable {
        var nextEligibleAt: Duration?
        var waiters: [Waiter] = []
        var activePumpGeneration: UInt64 = 0
        var hasActivePump = false
        var activePumpTask: Task<Void, Never>?
        var activePumpWakeAt: Duration?
        var immediateAdmissions = 0
        var pacedAdmissions = 0
        var overflowBypasses = 0
        var maxWaitBypasses = 0
        var cancelledWaiters = 0
        var droppedWaiters = 0
    }

    private struct PumpTransition: Sendable {
        var cancelledPump: Task<Void, Never>?
        var startPump: (generation: UInt64, wakeAt: Duration)?
    }

    private struct PumpStepAction: Sendable {
        var resumptions: [(CheckedContinuation<Outcome, Never>, Outcome)] = []
        var nextWakeAt: Duration?
    }

    package static let defaultSpacing: Duration = .milliseconds(100)
    package static let defaultMaxQueuedWaiters = 15
    package static let defaultMaxWait: Duration = .milliseconds(1500)

    private let spacing: Duration
    private let maxQueuedWaiters: Int
    private let maxWait: Duration
    private let clock: Clock
    private let state = OSAllocatedUnfairLock(initialState: State())

    package init(
        spacing: Duration = MCPToolListAdmissionPacer.defaultSpacing,
        maxQueuedWaiters: Int = MCPToolListAdmissionPacer.defaultMaxQueuedWaiters,
        maxWait: Duration = MCPToolListAdmissionPacer.defaultMaxWait,
        clock: Clock = .live
    ) {
        self.spacing = spacing
        self.maxQueuedWaiters = max(0, maxQueuedWaiters)
        self.maxWait = maxWait
        self.clock = clock
    }

    deinit {
        let (pump, waiters) = state.withLock { state -> (Task<Void, Never>?, [Waiter]) in
            let pump = state.activePumpTask
            state.hasActivePump = false
            state.activePumpTask = nil
            state.activePumpWakeAt = nil
            state.activePumpGeneration &+= 1
            let waiters = state.waiters
            state.waiters.removeAll()
            return (pump, waiters)
        }
        pump?.cancel()
        for waiter in waiters {
            waiter.continuation?.resume(returning: .dropped)
        }
    }

    /// Synchronously resolves immediate admission/overflow or enqueues an ordered FIFO waiter slot
    /// before any actor suspension so synchronous invalidations and reverse continuation attachment
    /// preserve FIFO order without missing pre-suspended waiters.
    package func reserve(connectionID: UUID, runID: UUID) -> Reservation {
        if Task.isCancelled {
            state.withLock { $0.cancelledWaiters += 1 }
            return .resolved(.cancelled)
        }

        let (reservation, pumpTransition) = state.withLock { state -> (Reservation, PumpTransition) in
            let now = clock.now()
            let pruned = pruneExpiredUnattachedWaitersLocked(&state, now: now)
            if state.waiters.isEmpty,
               state.nextEligibleAt.map({ now >= $0 }) ?? true
            {
                state.nextEligibleAt = spacing > .zero ? now + spacing : now
                state.immediateAdmissions += 1
                let transition = pruned ? reconcilePumpLocked(&state, now: now) : PumpTransition()
                return (.resolved(.immediate), transition)
            }
            if state.waiters.count >= maxQueuedWaiters {
                state.overflowBypasses += 1
                let transition = pruned ? reconcilePumpLocked(&state, now: now) : PumpTransition()
                return (.resolved(.overflowBypass), transition)
            }
            let ticket = WaiterTicket()
            state.waiters.append(
                Waiter(
                    ticket: ticket,
                    connectionID: connectionID,
                    runID: runID,
                    deadline: now + maxWait,
                    continuation: nil
                )
            )
            let transition = pruned ? reconcilePumpLocked(&state, now: now) : PumpTransition()
            return (.pending(ticket), transition)
        }
        applyPumpTransition(pumpTransition)
        return reservation
    }

    package func wait(for ticket: WaiterTicket) async -> Outcome {
        guard ticket.claim() else { return .dropped }
        if Task.isCancelled {
            let (outcome, pumpTransition) = state.withLock { state -> (Outcome, PumpTransition) in
                if let preResolved = ticket.earlyOutcome {
                    return (preResolved, PumpTransition())
                }
                if let index = state.waiters.firstIndex(where: { $0.id == ticket.id }) {
                    state.waiters.remove(at: index)
                    state.cancelledWaiters += 1
                    let transition = reconcilePumpLocked(&state, now: clock.now())
                    return (.cancelled, transition)
                }
                return (.cancelled, PumpTransition())
            }
            applyPumpTransition(pumpTransition)
            return outcome
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let (immediateOutcome, pumpTransition) = registerContinuation(
                    ticket: ticket,
                    continuation: continuation
                )
                applyPumpTransition(pumpTransition)
                if let immediateOutcome {
                    continuation.resume(returning: immediateOutcome)
                }
            }
        } onCancel: {
            self.cancelWaiter(id: ticket.id)
        }
    }

    package func acquire(connectionID: UUID, runID: UUID) async -> Outcome {
        switch reserve(connectionID: connectionID, runID: runID) {
        case let .resolved(outcome):
            outcome
        case let .pending(ticket):
            await wait(for: ticket)
        }
    }

    package func dropWaiters(connectionID: UUID) {
        dropWaiters { $0.connectionID == connectionID }
    }

    package func dropWaiters(runID: UUID) {
        dropWaiters { $0.runID == runID }
    }

    package func dropAllWaiters() {
        dropWaiters { _ in true }
    }

    package func diagnostics() -> Diagnostics {
        state.withLock { state in
            let attachedCount = state.waiters.reduce(0) { partial, waiter in
                waiter.continuation != nil ? partial + 1 : partial
            }
            return Diagnostics(
                immediateAdmissions: state.immediateAdmissions,
                pacedAdmissions: state.pacedAdmissions,
                overflowBypasses: state.overflowBypasses,
                maxWaitBypasses: state.maxWaitBypasses,
                cancelledWaiters: state.cancelledWaiters,
                droppedWaiters: state.droppedWaiters,
                queuedWaiterCount: attachedCount
            )
        }
    }

    private func pruneExpiredUnattachedWaitersLocked(_ state: inout State, now: Duration) -> Bool {
        guard state.waiters.contains(where: { $0.continuation == nil && now >= $0.deadline }) else {
            return false
        }
        var remaining: [Waiter] = []
        remaining.reserveCapacity(state.waiters.count)
        for waiter in state.waiters {
            if waiter.continuation == nil, now >= waiter.deadline {
                state.maxWaitBypasses += 1
                waiter.ticket.recordBeforeAttachment(.maxWaitBypass)
            } else {
                remaining.append(waiter)
            }
        }
        state.waiters = remaining
        return true
    }

    private func registerContinuation(
        ticket: WaiterTicket,
        continuation: CheckedContinuation<Outcome, Never>
    ) -> (Outcome?, PumpTransition) {
        state.withLock { state in
            if let preResolved = ticket.earlyOutcome {
                return (preResolved, PumpTransition())
            }
            guard let index = state.waiters.firstIndex(where: { $0.id == ticket.id }) else {
                return (.dropped, PumpTransition())
            }
            let now = clock.now()
            // Check ticket deadline BEFORE slot/immediate admission so expired reservations
            // return maxWaitBypass without consuming or delaying the next spacing slot.
            if now >= state.waiters[index].deadline {
                state.waiters.remove(at: index)
                state.maxWaitBypasses += 1
                let transition = reconcilePumpLocked(&state, now: now)
                return (.maxWaitBypass, transition)
            }
            if index == 0, state.nextEligibleAt.map({ now >= $0 }) ?? true {
                state.waiters.remove(at: 0)
                state.nextEligibleAt = spacing > .zero ? now + spacing : now
                state.pacedAdmissions += 1
                let transition = reconcilePumpLocked(&state, now: now)
                return (.paced, transition)
            }
            state.waiters[index].continuation = continuation
            let transition = reconcilePumpLocked(&state, now: now)
            return (nil, transition)
        }
    }

    private func cancelWaiter(id waiterID: UUID) {
        let (removedContinuation, transition) = state.withLock { state -> (CheckedContinuation<Outcome, Never>?, PumpTransition) in
            guard let index = state.waiters.firstIndex(where: { $0.id == waiterID }) else {
                return (nil, PumpTransition())
            }
            let waiter = state.waiters.remove(at: index)
            state.cancelledWaiters += 1
            if waiter.continuation == nil {
                waiter.ticket.recordBeforeAttachment(.cancelled)
            }
            let transition = reconcilePumpLocked(&state, now: clock.now())
            return (waiter.continuation, transition)
        }
        applyPumpTransition(transition)
        removedContinuation?.resume(returning: .cancelled)
    }

    private func dropWaiters(matching predicate: @Sendable (ConnectionAndRun) -> Bool) {
        let (removedContinuations, transition) = state.withLock { state -> ([CheckedContinuation<Outcome, Never>], PumpTransition) in
            var droppedContinuations: [CheckedContinuation<Outcome, Never>] = []
            var remaining: [Waiter] = []
            remaining.reserveCapacity(state.waiters.count)
            var droppedAny = false
            for waiter in state.waiters {
                if predicate(ConnectionAndRun(connectionID: waiter.connectionID, runID: waiter.runID)) {
                    droppedAny = true
                    state.droppedWaiters += 1
                    if let continuation = waiter.continuation {
                        droppedContinuations.append(continuation)
                    } else {
                        waiter.ticket.recordBeforeAttachment(.dropped)
                    }
                } else {
                    remaining.append(waiter)
                }
            }
            guard droppedAny else {
                return ([], PumpTransition())
            }
            state.waiters = remaining
            let transition = reconcilePumpLocked(&state, now: clock.now())
            return (droppedContinuations, transition)
        }
        applyPumpTransition(transition)
        for continuation in removedContinuations {
            continuation.resume(returning: .dropped)
        }
    }

    private struct ConnectionAndRun {
        let connectionID: UUID
        let runID: UUID
    }

    private func reconcilePumpLocked(_ state: inout State, now: Duration) -> PumpTransition {
        guard let desiredWakeAt = nextPumpWakeAtLocked(state, now: now) else {
            let cancelled = state.activePumpTask
            let wasActive = state.hasActivePump
            state.hasActivePump = false
            state.activePumpTask = nil
            state.activePumpWakeAt = nil
            if wasActive || cancelled != nil {
                state.activePumpGeneration &+= 1
            }
            return PumpTransition(cancelledPump: cancelled, startPump: nil)
        }

        if state.hasActivePump, state.activePumpWakeAt == desiredWakeAt {
            return PumpTransition()
        }
        let cancelled = state.activePumpTask
        state.hasActivePump = true
        state.activePumpTask = nil
        state.activePumpGeneration &+= 1
        let generation = state.activePumpGeneration
        state.activePumpWakeAt = desiredWakeAt
        return PumpTransition(cancelledPump: cancelled, startPump: (generation, desiredWakeAt))
    }

    private func applyPumpTransition(_ transition: PumpTransition) {
        transition.cancelledPump?.cancel()
        guard let start = transition.startPump else { return }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await runPump(generation: start.generation, initialWakeAt: start.wakeAt)
        }
        let shouldCancelTask = state.withLock { state -> Bool in
            guard state.hasActivePump, state.activePumpGeneration == start.generation else {
                return true
            }
            state.activePumpTask = task
            return false
        }
        if shouldCancelTask {
            task.cancel()
        }
    }

    private func runPump(generation: UInt64, initialWakeAt: Duration) async {
        var targetWakeAt = initialWakeAt
        while true {
            let nowBeforeSleep = clock.now()
            let delay = targetWakeAt - nowBeforeSleep
            if delay > .zero {
                do {
                    try await clock.sleep(delay)
                } catch {
                    state.withLock { state in
                        if state.activePumpGeneration == generation {
                            state.hasActivePump = false
                            state.activePumpTask = nil
                            state.activePumpWakeAt = nil
                        }
                    }
                    return
                }
            }
            let action = drainAndScheduleNext(generation: generation)
            for (continuation, outcome) in action.resumptions {
                continuation.resume(returning: outcome)
            }
            guard let nextWakeAt = action.nextWakeAt else {
                return
            }
            targetWakeAt = nextWakeAt
        }
    }

    private func drainAndScheduleNext(generation: UInt64) -> PumpStepAction {
        state.withLock { state in
            guard state.activePumpGeneration == generation else {
                return PumpStepAction()
            }
            var action = PumpStepAction()
            let now = clock.now()

            var afterStrictExpiry: [Waiter] = []
            afterStrictExpiry.reserveCapacity(state.waiters.count)
            for waiter in state.waiters {
                if now > waiter.deadline {
                    state.maxWaitBypasses += 1
                    if let continuation = waiter.continuation {
                        action.resumptions.append((continuation, .maxWaitBypass))
                    } else {
                        waiter.ticket.recordBeforeAttachment(.maxWaitBypass)
                    }
                } else {
                    afterStrictExpiry.append(waiter)
                }
            }
            state.waiters = afterStrictExpiry

            while let head = state.waiters.first, head.continuation == nil, now >= head.deadline {
                state.waiters.removeFirst()
                state.maxWaitBypasses += 1
                head.ticket.recordBeforeAttachment(.maxWaitBypass)
            }

            if let head = state.waiters.first,
               let headContinuation = head.continuation,
               state.nextEligibleAt.map({ now >= $0 }) ?? true
            {
                state.waiters.removeFirst()
                state.nextEligibleAt = spacing > .zero ? now + spacing : now
                state.pacedAdmissions += 1
                action.resumptions.append((headContinuation, .paced))
            }

            if !state.waiters.isEmpty {
                var remaining: [Waiter] = []
                remaining.reserveCapacity(state.waiters.count)
                for waiter in state.waiters {
                    if now >= waiter.deadline {
                        state.maxWaitBypasses += 1
                        if let continuation = waiter.continuation {
                            action.resumptions.append((continuation, .maxWaitBypass))
                        } else {
                            waiter.ticket.recordBeforeAttachment(.maxWaitBypass)
                        }
                    } else {
                        remaining.append(waiter)
                    }
                }
                state.waiters = remaining
            }

            guard let nextWakeAt = nextPumpWakeAtLocked(state, now: now) else {
                state.hasActivePump = false
                state.activePumpTask = nil
                state.activePumpWakeAt = nil
                return action
            }

            state.activePumpWakeAt = nextWakeAt
            action.nextWakeAt = nextWakeAt
            return action
        }
    }

    private func nextPumpWakeAtLocked(_ state: State, now: Duration) -> Duration? {
        var earliestAttachedDeadline: Duration?
        for waiter in state.waiters where waiter.continuation != nil {
            if let current = earliestAttachedDeadline {
                if waiter.deadline < current {
                    earliestAttachedDeadline = waiter.deadline
                }
            } else {
                earliestAttachedDeadline = waiter.deadline
            }
        }
        guard let earliestAttachedDeadline else {
            return nil
        }
        var deadlineWakeAt = earliestAttachedDeadline
        if let head = state.waiters.first, head.continuation == nil {
            deadlineWakeAt = min(deadlineWakeAt, head.deadline)
        }
        let slotWakeAt = state.nextEligibleAt ?? now
        if state.waiters.first?.continuation != nil || slotWakeAt > now {
            return min(slotWakeAt, deadlineWakeAt)
        }
        return deadlineWakeAt
    }
}
