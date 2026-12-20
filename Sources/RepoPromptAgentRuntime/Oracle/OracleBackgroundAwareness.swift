import Foundation
import os
import RepoPromptDomainRuntime

/// Provider-only, process-local reservation/acceptance. No transcript row, disk read or wake.
package final class OracleBackgroundAwareness: Sendable {
    private static func text(open: Int, ready: Int, groupID: UUID, turnID: UUID) -> String {
        AgentSessionLinkPromptBudgets.oracleAwarenessText(open: open, ready: ready, groupID: groupID, turnID: turnID)
    }

    package static let maximumTextScalars = AgentSessionLinkPromptBudgets.oracleAwarenessMaximumTextScalars

    package struct Context: Equatable {
        package let owner: OracleBackgroundInvocationRegistry.Owner
        package let runID: UUID
        package let providerID: ObjectIdentifier?
        package let generation: UUID

        package init(
            owner: OracleBackgroundInvocationRegistry.Owner,
            runID: UUID,
            providerID: ObjectIdentifier?,
            generation: UUID
        ) {
            self.owner = owner
            self.runID = runID
            self.providerID = providerID
            self.generation = generation
        }
    }

    package struct Reservation {
        package let id: UUID
        package let context: Context
        package let epoch: UUID?
        package let revision: UInt64
        package let text: String
        package func decorating(_ base: String) -> String {
            base.isEmpty ? text : base + "\n\n" + text
        }

        package func decorating(_ base: AgentMessage) -> AgentMessage {
            var message = base
            message.userMessage = decorating(base.userMessage)
            return message
        }

        package init(
            id: UUID,
            context: Context,
            epoch: UUID?,
            revision: UInt64,
            text: String
        ) {
            self.id = id
            self.context = context
            self.epoch = epoch
            self.revision = revision
            self.text = text
        }
    }

    private struct State {
        var contextGeneration = UUID()
        var currentContext: Context?
        var cachedEpoch: UUID?
        var cachedRevision: UInt64?
        var cachedText: String?
        var accepted: (UUID?, UInt64)?
        var inFlight: Reservation?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package func resetContext() {
        state.withLock { state in
            state.contextGeneration = UUID()
            state.currentContext = nil
            state.accepted = nil
            state.inFlight = nil
        }
    }

    package func reserve(
        owner: OracleBackgroundInvocationRegistry.Owner,
        runID: UUID,
        providerID: ObjectIdentifier?,
        registry: OracleBackgroundInvocationRegistry
    ) -> Reservation? {
        // The only nested acquisition is awareness -> registry. The registry never invokes
        // observers under its lock. A reset or a new context cannot interleave with this read.
        state.withLock { state in
            guard let version = registry.awarenessSnapshot(
                for: owner, cachedEpoch: state.cachedEpoch, cachedRevision: state.cachedRevision
            ) else { return nil }
            let context = Context(owner: owner, runID: runID, providerID: providerID, generation: state.contextGeneration)
            if state.currentContext != context {
                state.currentContext = context
                state.accepted = nil
                state.inFlight = nil
            }
            if let live = version.live {
                state.cachedEpoch = version.epoch
                state.cachedRevision = version.generation
                state.cachedText = Self.renderAwarenessText(live)
            }
            guard let text = state.cachedText, state.inFlight == nil,
                  state.accepted?.0 != version.epoch || state.accepted?.1 != version.generation else { return nil }
            let reservation = Reservation(id: UUID(), context: context, epoch: version.epoch, revision: version.generation, text: text)
            state.inFlight = reservation
            return reservation
        }
    }

    private static func renderAwarenessText(_ open: [OracleBackgroundInvocationRegistry.Snapshot]) -> String? {
        guard let first = open.last else { return nil }
        let ready = open.reduce(0) { $0 + $1.laneOutcomes.values.count(where: { $0 == .completed }) }
        if let groupID = first.reference.groupID {
            return text(open: open.count, ready: ready, groupID: groupID.rawValue, turnID: first.reference.turnID.rawValue)
        }
        return "Oracle: \(open.count) open, \(ready) answers ready. Collect without IDs."
    }

    package func release(_ reservation: Reservation?) {
        guard let reservation else { return }
        state.withLock { state in
            guard state.inFlight?.id == reservation.id else { return }
            state.inFlight = nil
        }
    }

    package func accept(_ reservation: Reservation?, registry: OracleBackgroundInvocationRegistry? = nil) {
        guard let reservation else { return }
        let registry = registry ?? OracleBackgroundInvocationRegistry.shared
        state.withLock { state in
            guard state.inFlight?.id == reservation.id, state.currentContext == reservation.context else { return }
            guard registry.awarenessVersion(for: reservation.context.owner).epoch == reservation.epoch else {
                state.inFlight = nil
                return
            }
            state.accepted = (reservation.epoch, reservation.revision)
            state.inFlight = nil
        }
    }

    package init() {}
}
