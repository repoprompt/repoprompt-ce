import Combine
import Foundation
import RepoPromptDomainRuntime

/// A retained join/recovery obligation over the existing scope, not a run or writer store.
/// Composition must pass its executable host as `owner` and request retirement only for an
/// authorized lifetime transition. Detach, Stop, and terminal publication do not call this.
@MainActor
package final class AgentSessionHostDrainRuntime {
    package typealias SessionRemoval = AgentSessionRemovalReason

    package enum Outcome: Equatable {
        case released, retained(String), timedOut, cancelled
    }

    /// Pure query plus the existing owner's exact-object join. These callbacks do not own
    /// tasks, infer cancellation, or re-resolve a session by persistent UUID.
    package struct EffectJoin {
        package let hasPending: @MainActor (AgentTabSession) -> Bool
        package let drain: @MainActor (AgentTabSession) async -> Void
        package let hasPendingInScope: @MainActor () -> Bool
        package let drainScope: @MainActor () async -> Void

        package init(
            hasPending: @escaping @MainActor (AgentTabSession) -> Bool,
            drain: @escaping @MainActor (AgentTabSession) async -> Void,
            hasPendingInScope: @escaping @MainActor () -> Bool,
            drainScope: @escaping @MainActor () async -> Void
        ) {
            self.hasPending = hasPending
            self.drain = drain
            self.hasPendingInScope = hasPendingInScope
            self.drainScope = drainScope
        }

        package static func messageInput(_ scope: AgentSessionRuntimeStore.Scope) -> Self {
            .init(hasPending: { session in
                scope.messageDelivery.hasPending(for: ObjectIdentifier(session))
            }, drain: { session in
                await scope.messageDelivery.drain(for: ObjectIdentifier(session))
            }, hasPendingInScope: {
                scope.messageDelivery.hasPending()
            }, drainScope: {
                await scope.messageDelivery.drain()
            })
        }
    }

    package struct Adapters {
        package let managedInput: EffectJoin?
        package let selfCompact: EffectJoin?
        /// Join provider AND terminal teardown using their originating receipts, including
        /// any terminal barrier task whose completion has no readiness publication. This is
        /// a join, never implicit cancellation, and must not resolve a successor.
        package struct Provider {
            package let finish: @MainActor () async throws -> Void
            package let probe: @MainActor (@escaping @MainActor () -> Bool) async throws -> Bool

            package init(
                finish: @escaping @MainActor () async throws -> Void,
                probe: @escaping @MainActor (@escaping @MainActor () -> Bool) async throws -> Bool
            ) {
                self.finish = finish
                self.probe = probe
            }
        }

        package let captureProvider: @MainActor (AgentTabSession) throws -> Provider

        package init(
            managedInput: EffectJoin?, selfCompact: EffectJoin?,
            captureProvider: @escaping @MainActor (AgentTabSession) throws -> Provider
        ) {
            self.managedInput = managedInput
            self.selfCompact = selfCompact
            self.captureProvider = captureProvider
        }

        package init(
            managedInput: EffectJoin?, selfCompact: EffectJoin?,
            finishProvider: @escaping @MainActor (AgentTabSession) async throws -> Void,
            probe: @escaping @MainActor (AgentTabSession, @escaping @MainActor () -> Bool) async throws -> Bool
        ) {
            self.init(managedInput: managedInput, selfCompact: selfCompact, captureProvider: { session in
                Provider(finish: { try await finishProvider(session) }, probe: { try await probe(session, $0) })
            })
        }
    }

    package struct SessionOutcome {
        package let membership: AgentSessionRuntimeStore.MembershipIdentity?
        package let sessionID: UUID?
        package let outcome: Outcome
    }

    @MainActor
    private final class Participant {
        let session: AgentTabSession
        let membership: AgentSessionRuntimeStore.Membership?
        let sessionID: UUID?
        let overlappingRemoval: AgentSessionHostDrainRuntime?
        var provider: Adapters.Provider?
        var providerIsCurrent: (@MainActor () -> Bool)?

        init(session: AgentTabSession, scope: AgentSessionRuntimeStore.Scope) {
            self.session = session
            membership = scope.membership(of: session)
            sessionID = session.activeAgentSessionID
            overlappingRemoval = scope.sessionRemovalDrains[ObjectIdentifier(session)]
        }
    }

    package let scope: AgentSessionRuntimeStore.Scope
    package let recoveryID = UUID()
    private var recoveryObserver: (@MainActor (Outcome) -> Void)?
    private var participants: [Participant]
    private let removedSessionIdentity: ObjectIdentifier?
    package let sessionRemoval: SessionRemoval?
    /// Exact acknowledgements returned by Scope.releaseWriterClaim, not elected writers.
    private var releasedParticipants: Set<ObjectIdentifier> = []
    private var acknowledgedDeletions: Set<UUID> = []
    private var retainedOwner: (any AgentSessionDrainOwner)?
    private var adapters: Adapters?
    private var releaseResources: (@MainActor () async -> Void)?
    private var task: Task<Void, Never>?
    private var shutdownPreparation: Task<Void, Never>?
    private var shutdownPreparationFinished = false
    private var observations: Set<AnyCancellable> = []
    private var waiters: [UUID: CheckedContinuation<Outcome, Never>] = [:]
    private var deferredVisits: [UUID: @MainActor () -> Void] = [:]
    private var dispatchingDeferredVisits = false
    package private(set) var outcome: Outcome?
    /// Diagnostic receipts only; authority remains with the scope's exact membership.
    package private(set) var sessionOutcomes: [UUID: SessionOutcome] = [:]

    package var hasEffectCapabilities: Bool {
        adapters?.managedInput != nil && adapters?.selfCompact != nil
    }

    package var hasPendingScopeEffects: Bool {
        guard let managedInput = adapters?.managedInput, let selfCompact = adapters?.selfCompact else { return true }
        return managedInput.hasPendingInScope() || selfCompact.hasPendingInScope()
    }

    /// Only a retained host opts into these stronger checks; legacy prepared release keeps its
    /// compatibility projection. Capability absence is not idle/provider completion evidence.
    package func effectBlockers(for session: AgentTabSession) -> Set<AgentSessionRuntimeStore.Scope.Settlement.Blocker> {
        // Final app shutdown may normalize provider pointers through their original cancellation
        // owners. Do not capture a drain identity in the middle of that authorized transition.
        if shutdownPreparation != nil, !shutdownPreparationFinished { return [.drainCapability] }
        guard let managedInput = adapters?.managedInput, let selfCompact = adapters?.selfCompact else { return [.drainCapability] }
        return managedInput.hasPending(session) || selfCompact.hasPending(session) ? [.effects] : []
    }

    /// Repeated shutdown/recovery requests reuse the original owner and its adapters. They
    /// cannot construct competing coordinators or replace resources of a retained obligation.
    package static func begin(
        scope: AgentSessionRuntimeStore.Scope, owner: any AgentSessionDrainOwner, adapters: Adapters,
        releaseResources: @escaping @MainActor () async -> Void = {}
    ) -> AgentSessionHostDrainRuntime {
        if let retained = scope.retainedDrain { return retained }
        return AgentSessionHostDrainRuntime(scope: scope, owner: owner, adapters: adapters, releaseResources: releaseResources)
    }

    /// Fences admission and installs strong retention synchronously, before any await.
    private init(
        scope: AgentSessionRuntimeStore.Scope, owner: any AgentSessionDrainOwner, adapters: Adapters,
        releaseResources: @escaping @MainActor () async -> Void,
        removed: (AgentTabSession, SessionRemoval)? = nil
    ) {
        self.scope = scope
        removedSessionIdentity = removed.map { ObjectIdentifier($0.0) }
        sessionRemoval = removed?.1
        retainedOwner = owner
        self.adapters = adapters
        self.releaseResources = releaseResources
        let sessions = removed.map { [$0.0] } ?? Array(scope.sessions.values)
        participants = sessions.map {
            Participant(session: $0, scope: scope)
        }
        if let removedSessionIdentity {
            scope.sessionRemovalDrains[removedSessionIdentity] = self
            removed?.0.invalidateWriterState()
        } else {
            scope.beginRetirement()
            scope.retainDrain(self)
        }
        for session in sessions {
            session.monitorReadinessChangePublisher.sink { [weak scope] _ in
                Task { @MainActor [weak scope] in scope?.noteSettlementChanged() }
            }.store(in: &observations)
        }
    }

    /// A committed single-session removal uses the same participant protocol without
    /// withdrawing admission or releasing the shared route/root/settings leases.
    package static func beginSessionRemoval(
        _ operation: SessionRemoval, scope: AgentSessionRuntimeStore.Scope, session: AgentTabSession,
        owner: any AgentSessionDrainOwner, adapters: Adapters
    ) -> AgentSessionHostDrainRuntime {
        if let existing = scope.sessionRemovalDrains[ObjectIdentifier(session)] { return existing }
        return AgentSessionHostDrainRuntime(scope: scope, owner: owner, adapters: adapters, releaseResources: {}, removed: (session, operation))
    }

    /// Final shutdown installs this original producer. A deadline/cancelled waiter cannot
    /// cancel it, and repeated shutdown cannot replace it with a later session census. Ordinary
    /// presentation detach and provider logout never install a whole-host shutdown preparation.
    package func prepareForFinalShutdown(
        withdrawScheduledStarts: @MainActor () -> Void = {},
        _ operation: @escaping @MainActor () async -> Void
    ) {
        guard outcome != .released, shutdownPreparation == nil else { return }
        shutdownPreparation = Task { [self] in
            await operation()
            shutdownPreparationFinished = true
            scope.noteSettlementChanged()
        }
        // Publish the original producer before synchronous withdrawal can notify another owner.
        // Its main-actor task cannot execute until this once-only admission boundary returns.
        withdrawScheduledStarts()
    }

    /// One pending visit per presenter. The destination check runs at the release boundary,
    /// not when the visit is queued. Registering a visit never retries a failed save.
    /// Capture presenters weakly and withdraw on teardown, since recovery can be deferred.
    package func deferVisit(
        presenterID: UUID, isDestinationCurrent: @escaping @MainActor () -> Bool,
        resume: @escaping @MainActor () -> Void
    ) {
        let visit: @MainActor () -> Void = {
            if isDestinationCurrent() { resume() }
        }
        if outcome == .released, !dispatchingDeferredVisits {
            visit()
        } else {
            deferredVisits[presenterID] = visit
        }
    }

    package func withdrawDeferredVisit(presenterID: UUID) {
        deferredVisits.removeValue(forKey: presenterID)
    }

    /// Track the producer, not any bounded waiting UI task. A later failure or success still
    /// updates the warning even when the original visit or recovery observer stopped waiting.
    package func observeRecovery(_ observer: @escaping @MainActor (Outcome) -> Void) {
        if outcome != .released { recoveryObserver = observer }
        if let outcome { observer(outcome) }
    }

    /// Automatic lifecycle entry starts an unstarted drain; it never retries a failure.
    package func startIfNeeded() {
        guard task == nil, outcome == nil else { return }
        attemptRecovery()
    }

    /// Transfer an already failed, exact final save to this drain without starting a second write.
    package func retainObservedFinalSaveFailure(
        _ message: String, for writer: AgentSessionRuntimeStore.Writer
    ) {
        guard task == nil, outcome == nil, writer.scope === scope,
              let participant = participants.first(where: { $0.session === writer.session }),
              let membership = participant.membership, membership.isCurrent, writer.ownsPersistentClaim
        else { return }
        let retained = Outcome.retained("Final save failed: \(message)")
        sessionOutcomes[writer.session.tabID] = .init(
            membership: membership.identity, sessionID: writer.identity.sessionID, outcome: retained
        )
        outcome = retained
        recoveryObserver?(retained)
    }

    /// A committed deletion is a new durable acknowledgement, not a retry of the failed save.
    /// It can release effects for the original object once, without following a new claimant.
    package func settleAfterDurableDeletion(sessionID: UUID) {
        guard case .retained? = outcome,
              scope.store.deletionStatus(sessionID) == .deleted,
              participants.contains(where: { $0.sessionID == sessionID && $0.membership?.isCurrent == true }),
              acknowledgedDeletions.insert(sessionID).inserted else { return }
        withdrawDeferredVisit(presenterID: sessionID)
        attemptRecovery(afterDeleting: sessionID)
    }

    /// A failed attempt is retried only by this explicit action, never a timer or inventory read.
    package func attemptRecovery() {
        attemptRecovery(afterDeleting: nil)
    }

    private func attemptRecovery(afterDeleting sessionID: UUID?) {
        guard outcome != .released else { return }
        if task != nil {
            // An explicit recovery action may recheck a non-published blocker, without
            // cancelling its originating joins or launching a second save attempt.
            scope.noteSettlementChanged()
            return
        }
        outcome = nil
        if sessionID == nil {
            sessionOutcomes = sessionOutcomes.filter { $0.value.outcome == .released }
        }
        task = Task { [self] in
            await shutdownPreparation?.value
            let result = await drain(onlyDeletedSessionID: sessionID)
            if result == .released {
                // Keep the exact host and its release obligation retained until resource cleanup
                // itself completes. A cancelled/deadline waiter cannot skip this producer.
                await releaseResources?()
                releaseResources = nil
                shutdownPreparation = nil
            }
            task = nil
            outcome = result
            let completions = waiters.values
            waiters.removeAll()
            for completion in completions {
                completion.resume(returning: result)
            }
            if result == .released {
                observations.removeAll()
                // A host-supplied teardown closure can itself capture its owner/resources.
                adapters = nil
                participants.removeAll()
                releasedParticipants.removeAll()
                retainedOwner = nil
                if let removedSessionIdentity {
                    scope.sessionRemovalDrains.removeValue(forKey: removedSessionIdentity)
                    scope.noteSettlementChanged()
                } else {
                    scope.acknowledgeDrain()
                }
                dispatchingDeferredVisits = true
                while let presenterID = deferredVisits.keys.first {
                    deferredVisits.removeValue(forKey: presenterID)?()
                }
                dispatchingDeferredVisits = false
            }
            let notify = recoveryObserver
            if result == .released { recoveryObserver = nil }
            notify?(result)
        }
    }

    /// Observer cancellation/deadline never cancels a producer or releases recovery ownership.
    /// A caller performing shutdown supplies the SAME deadline to every host in its snapshot.
    package func wait(until deadline: ContinuousClock.Instant) async -> Outcome {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: .cancelled)
                    return
                }
                if let outcome { continuation.resume(returning: outcome)
                    return
                }
                waiters[id] = continuation
                Task { [weak self] in
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    self?.waiters.removeValue(forKey: id)?.resume(returning: .timedOut)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.waiters.removeValue(forKey: id)?.resume(returning: .cancelled)
            }
        }
    }

    /// One total budget; all hosts start before waiting on any one of them. The strong snapshot
    /// survives timeout; the canonical store retains unfinished hosts for explicit recovery.
    package static func shutdown(_ hosts: [AgentSessionHostDrainRuntime]) async -> [Outcome] {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        for host in hosts {
            host.attemptRecovery()
        }
        var results: [Outcome] = []
        for host in hosts {
            await results.append(host.wait(until: deadline))
        }
        return results
    }

    private func drain(onlyDeletedSessionID: UUID?) async -> Outcome {
        if participants.isEmpty, !hasEffectCapabilities {
            return .retained("Exact managed-input or self-compaction drain capability is unavailable.")
        }
        let tasks = participants.filter {
            !releasedParticipants.contains(ObjectIdentifier($0.session)) && (onlyDeletedSessionID == nil || $0.sessionID == onlyDeletedSessionID)
        }.map { participant in
            Task { @MainActor [self] in
                let result: Outcome
                if let removal = participant.overlappingRemoval {
                    // An overlapping Quit joins the original single-session acknowledgement.
                    await removal.task?.value
                    result = removal.outcome ?? .retained("Session removal drain is unsettled.")
                } else {
                    result = await drainSession(participant)
                }
                sessionOutcomes[participant.session.tabID] = .init(
                    membership: participant.membership?.identity, sessionID: participant.sessionID, outcome: result
                )
                return result
            }
        }
        var failure: Outcome?
        for task in tasks {
            let result = await task.value
            if result != .released { failure = result }
        }
        if let failure { return failure }
        if onlyDeletedSessionID != nil, releasedParticipants.count != participants.count {
            return .retained("Other sessions still require explicit recovery.")
        }
        if removedSessionIdentity != nil { return .released }
        // Scope resources may still have exact cleanup for an object removed before retirement.
        // Aggregate retention is distinct from each sibling's already acknowledged claim.
        guard let managedInput = adapters?.managedInput, let selfCompact = adapters?.selfCompact else {
            return .retained("Scope effect-join capabilities are unavailable.")
        }
        await scope.continuation.drainPendingStarts()
        await scope.appDelegate?.drainAttachmentRetention()
        await scope.appDelegate?.drainInteractionEffects()
        await scope.appDelegate?.drainLinkSendAndStopEffects()
        await managedInput.drainScope()
        await selfCompact.drainScope()
        await scope.appDelegate?.drainWorktreeTransitions()
        // Queue completion only joins storage access. It is not a durable-save receipt for a
        // removed object, and cannot substitute for a participant's required final save.
        while let sessionID = scope.saveQueue.inFlightSessionIDs.first {
            await scope.persistence.waitForInFlightSave(sessionID: sessionID)
        }
        guard scope.releaseWriterClaimsAfterHostDrain() else { return .retained("Scope-wide work remains unsettled.") }
        return .released
    }

    private func drainSession(_ participant: Participant) async -> Outcome {
        let session = participant.session
        // Registration precedes every settlement check, including nonterminal producer joins.
        let (observationID, changes) = scope.observeSettlement()
        defer { scope.removeSettlementObserver(observationID) }
        var iterator = changes.makeAsyncIterator()
        guard let membership = participant.membership, let adapters else { return .retained("Missing scope membership or drain adapters.") }
        guard let managedInput = adapters.managedInput, let selfCompact = adapters.selfCompact else {
            return .retained("Exact managed-input or self-compaction drain capability is unavailable.")
        }
        while true {
            guard membership.isCurrent else { return .retained("The originating membership changed.") }
            let settlement = scope.settlement(for: session)
            if settlement.canJoinHostDrain { break }
            guard await iterator.next() != nil else { return .retained("Settlement observation ended.") }
        }
        let binding = session.currentRestorationBindingToken
        let ownership = session.activeRunOwnership
        let runID = session.runID, attemptID = session.activeRunAttemptID
        let claude = session.claudeController, acp = session.acpController, codex = session.codexControllerHandle
        let current: @MainActor () -> Bool = {
            membership.isCurrent && session.currentRestorationBindingToken == binding
                && session.activeRunOwnership == ownership && session.runID == runID && session.activeRunAttemptID == attemptID
                && session.claudeController === claude && session.acpController === acp && session.codexControllerHandle === codex
        }
        let provider: Adapters.Provider
        do {
            if let captured = participant.provider { provider = captured }
            else {
                provider = try adapters.captureProvider(session)
                participant.provider = provider
                participant.providerIsCurrent = current
            }
        } catch { return .retained("Provider receipt capture failed: \(error.localizedDescription)") }
        guard participant.providerIsCurrent?() == true else {
            return .retained("Recovery cannot adopt a replacement provider execution.")
        }
        await scope.continuation.drainPendingStarts(for: session)
        guard current() else { return .retained("Execution changed while joining starts.") }
        await scope.appDelegate?.drainAttachmentRetention(for: session)
        guard current() else { return .retained("Execution changed while joining attachments.") }
        await scope.appDelegate?.drainInteractionEffects(for: session)
        guard current() else { return .retained("Execution changed while joining interactions.") }
        await scope.appDelegate?.drainLinkSendEffects(for: session)
        guard current() else { return .retained("Execution changed while joining sends.") }
        await scope.appDelegate?.drainLinkStopEffects(for: session)
        guard current() else { return .retained("Execution changed while joining Stops.") }
        // Separate from Send/Stop and terminal publication: these producers can themselves
        // await terminal settlement. Cancellation/state disappearance is not their exit.
        await managedInput.drain(session)
        guard current() else { return .retained("Execution changed while joining managed input.") }
        await selfCompact.drain(session)
        guard current() else { return .retained("Execution changed while joining self-compaction.") }
        await scope.appDelegate?.drainWorktreeTransitions()
        guard current() else { return .retained("Execution changed while joining worktrees.") }
        if let id = session.activeAgentSessionID {
            await scope.persistence.waitForInFlightSave(sessionID: id)
            guard current() else { return .retained("Execution changed while joining saves.") }
        }
        do {
            try await provider.finish()
            guard current() else { return .retained("Provider teardown changed the originating execution.") }
            let idle = try await provider.probe(current)
            guard current(), idle else { return .retained("Provider or domain execution remains unsettled.") }
        } catch {
            return .retained("Provider drain failed: \(error.localizedDescription)")
        }
        guard scope.settlement(for: session).isQuiescent else { return .retained("New mandatory work appeared during the probe.") }
        if scope.settlement(for: session).blockers.contains(.durability) {
            guard let id = session.activeAgentSessionID,
                  case let .unique(writer) = scope.resolveWriter(sessionID: id), writer.session === session,
                  writer.scope === scope else { return .retained("Final save has no exact originating writer.") }
            switch await scope.persistence.flushSaveRequired(writer: writer) {
            case .success: break
            case let .failure(failure): return .retained("Final save failed: \(failure.message)")
            }
            guard current() else { return .retained("The originating execution changed during final save.") }
        }
        guard current(), scope.releaseWriterClaim(for: session, after: sessionRemoval) else {
            return .retained("Final synchronous settlement did not acknowledge release.")
        }
        releasedParticipants.insert(ObjectIdentifier(session))
        return .released
    }
}
