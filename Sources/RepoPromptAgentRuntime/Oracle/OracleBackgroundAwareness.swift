import Foundation
import RepoPromptDomainRuntime

/// Provider-only, process-local reservation/acceptance. No transcript row, disk read or wake.
@MainActor
package final class OracleBackgroundAwareness {
    private nonisolated static func text(open: Int, ready: Int, groupID: UUID, turnID: UUID) -> String {
        AgentSessionLinkPromptBudgets.oracleAwarenessText(open: open, ready: ready, groupID: groupID, turnID: turnID)
    }

    package nonisolated static let maximumTextScalars = AgentSessionLinkPromptBudgets.oracleAwarenessMaximumTextScalars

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

    private var contextGeneration = UUID()
    private var currentContext: Context?
    private var cachedEpoch: UUID?
    private var cachedRevision: UInt64?
    private var cachedText: String?
    private var accepted: (UUID?, UInt64)?
    private var inFlight: Reservation?

    package func resetContext() {
        contextGeneration = UUID()
        currentContext = nil
        accepted = nil
        inFlight = nil
    }

    package func reserve(owner: OracleBackgroundInvocationRegistry.Owner, runID: UUID, providerID: ObjectIdentifier?, registry: OracleBackgroundInvocationRegistry) -> Reservation? {
        guard !registry.admissionIsClosed(for: owner) else { return nil }
        let context = Context(owner: owner, runID: runID, providerID: providerID, generation: contextGeneration)
        if currentContext != context {
            currentContext = context
            accepted = nil
            inFlight = nil
        }
        let version = registry.awarenessVersion(for: owner)
        if cachedRevision != version.generation || cachedEpoch != version.epoch {
            cachedEpoch = version.epoch
            cachedRevision = version.generation
            let open = registry.liveInvocations(for: owner)
            if let first = open.last {
                let ready = open.reduce(0) { $0 + $1.laneOutcomes.values.count(where: { $0 == .completed }) }
                if let groupID = first.reference.groupID {
                    cachedText = Self.text(open: open.count, ready: ready, groupID: groupID.rawValue, turnID: first.reference.turnID.rawValue)
                } else {
                    cachedText = "Oracle: \(open.count) open, \(ready) answers ready. Collect without IDs."
                }
            } else { cachedText = nil }
        }
        guard let text = cachedText, inFlight == nil,
              accepted?.0 != version.epoch || accepted?.1 != version.generation else { return nil }
        let reservation = Reservation(id: UUID(), context: context, epoch: version.epoch, revision: version.generation, text: text)
        inFlight = reservation
        return reservation
    }

    package func release(_ reservation: Reservation?) {
        guard let reservation, inFlight?.id == reservation.id else { return }
        inFlight = nil
    }

    package func accept(_ reservation: Reservation?, registry: OracleBackgroundInvocationRegistry? = nil) {
        guard let reservation, inFlight?.id == reservation.id, currentContext == reservation.context else { return }
        let registry = registry ?? OracleBackgroundInvocationRegistry.shared
        guard registry.awarenessVersion(for: reservation.context.owner).epoch == reservation.epoch else {
            inFlight = nil
            return
        }
        accepted = (reservation.epoch, reservation.revision)
        inFlight = nil
    }

    package init() {}
}
