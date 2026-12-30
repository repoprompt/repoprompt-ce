import Foundation

/// Coordinates one accepted input from its source publication to the owning provider queue.
/// The host supplies its writer and storage operations. A presenter only observes committed input.
@MainActor
package final class AgentSessionMessageDelivery {
    package enum Admission: Equatable {
        case queued
        case refused(String)
    }

    package enum ProviderOutcome {
        case accepted
        case notDispatched(String, unwrittenRunID: UUID? = nil)
        case deliveryUncertain(String)
    }

    package enum DiagnosticKind: String {
        case notDispatched
        case deliveryUncertain
    }

    /// A queue owns this receipt until it can distinguish a refusal from a possible write.
    /// Resolve before invoking recovery so a reentrant notification cannot settle twice.
    @MainActor
    package final class Receipt {
        private var isSettled = false
        private let restore: (String, UUID?) -> Bool
        private let record: (DiagnosticKind, String) -> Void
        private var preWriteStopFence: AgentRunStartStopFence?
        private var preWriteCleanup: (() -> Void)?
        package private(set) var didAttemptProviderWrite = false

        fileprivate init(restore: @escaping (String, UUID?) -> Bool, record: @escaping (DiagnosticKind, String) -> Void) {
            self.restore = restore
            self.record = record
        }

        /// Workspace, permission and handoff refusals share this path, so the text names no cause.
        package static func unsentStartupMessage(providerDisplayName: String) -> String {
            "\(providerDisplayName) did not send this message because startup ended before it could be sent."
        }

        package func armPreWriteDelivery(stopFence: AgentRunStartStopFence) {
            preWriteStopFence = stopFence
        }

        package func setPreWriteCleanup(_ cleanup: (() -> Void)?) {
            preWriteCleanup = cleanup
        }

        package func canRecoverPreWrite(for session: AgentTabSession) -> Bool {
            guard !isSettled, !didAttemptProviderWrite, !Task.isCancelled,
                  let stopFence = preWriteStopFence
            else { return false }
            return stopFence.permitsStart(of: session)
        }

        package func preparePreWriteRecovery(for session: AgentTabSession, eligible: Bool) -> Bool {
            guard eligible, canRecoverPreWrite(for: session) else { return false }
            preWriteCleanup?()
            return true
        }

        package func confirmWriteAttempted() {
            didAttemptProviderWrite = true
            settle(.accepted)
        }

        @discardableResult
        package func recoverNotDispatched(
            for session: AgentTabSession,
            message: String,
            unwrittenRunID: UUID?
        ) -> Bool {
            guard canRecoverPreWrite(for: session) else {
                settle(.accepted)
                return false
            }
            return settle(.notDispatched(message, unwrittenRunID: unwrittenRunID))
        }

        package func finishAfterFinalize(
            for session: AgentTabSession,
            shouldRecover: Bool,
            providerDisplayName: String,
            unwrittenRunID: UUID?,
            attemptID: UUID,
            writer: AgentSessionRuntimeStore.WriterReceipt,
            revision: AgentRunTerminalCommitRevision?
        ) {
            // Terminal publication suspends. A rejected commit or successor on the
            // same writer cannot authorize restoring input into the new attempt.
            if shouldRecover, let revision,
               revision.ownership.attemptID == attemptID, revision.expectedRunID == unwrittenRunID,
               writer.disposition(for: session) == .current,
               session.activeRunOwnership == nil, session.lastTerminalCommitRevision == revision,
               case .accepted(successorEpoch: nil) = session.lastTerminalPublicationResult
            {
                recoverNotDispatched(
                    for: session,
                    message: Self.unsentStartupMessage(providerDisplayName: providerDisplayName),
                    unwrittenRunID: unwrittenRunID
                )
            } else {
                settle(.accepted)
            }
        }

        package func abandonPreWrite() {
            settle(.accepted)
        }

        @discardableResult
        package func settle(_ outcome: ProviderOutcome) -> Bool {
            guard !isSettled else { return false }
            isSettled = true
            preWriteCleanup = nil
            switch outcome {
            case .accepted:
                return false
            case let .notDispatched(message, unwrittenRunID):
                if restore(message, unwrittenRunID) {
                    return true
                }
                record(.notDispatched, message)
            case let .deliveryUncertain(message):
                record(.deliveryUncertain, message)
            }
            return false
        }
    }

    /// Transfer is synchronous. On success a retained producer or provider queue already
    /// owns the input when the host publishes the accepted state to its observers.
    package func submit<Input>(
        publicationFailure: String,
        publish: () -> Input?,
        restore: @escaping (Input, String) -> Bool,
        record: @escaping (Input, DiagnosticKind, String) -> Void,
        enqueue: (Input, Receipt) -> String?,
        didEnqueue: (Input) -> Void
    ) -> Admission {
        submit(
            publicationFailure: publicationFailure,
            publish: publish,
            restoreWithRunID: { input, message, _ in restore(input, message) },
            record: record,
            enqueue: enqueue,
            didEnqueue: didEnqueue
        )
    }

    package func submit<Input>(
        publicationFailure: String,
        publish: () -> Input?,
        restoreWithRunID restore: @escaping (Input, String, UUID?) -> Bool,
        record: @escaping (Input, DiagnosticKind, String) -> Void,
        enqueue: (Input, Receipt) -> String?,
        didEnqueue: (Input) -> Void
    ) -> Admission {
        guard let input = publish() else { return .refused(publicationFailure) }
        let receipt = Receipt(
            restore: { restore(input, $0, $1) },
            record: { record(input, $0, $1) }
        )
        if let rejection = enqueue(input, receipt) {
            receipt.settle(.notDispatched(rejection))
            return .refused(rejection)
        }
        didEnqueue(input)
        return .queued
    }

    private struct PendingEffect {
        let session: ObjectIdentifier
        let join: @MainActor () async -> Void
    }

    /// Producer joins are separate from terminal and persistence joins. An input producer
    /// may await the previous turn's terminal work, so those joins must not wait on input.
    private var effects: [UUID: PendingEffect] = [:]

    package init() {}

    @discardableResult
    package func retain<Outcome: Sendable>(
        for session: ObjectIdentifier,
        onSettled: @escaping @MainActor () -> Void,
        operation: @escaping @MainActor () async -> Outcome
    ) -> Task<Outcome, Never> {
        let id = UUID()
        let task = Task {
            defer {
                effects.removeValue(forKey: id)
                onSettled()
            }
            return await operation()
        }
        effects[id] = .init(session: session, join: { _ = await task.value })
        return task
    }

    package func hasPending(for session: ObjectIdentifier? = nil) -> Bool {
        guard let session else { return !effects.isEmpty }
        return effects.values.contains { $0.session == session }
    }

    package func drain(for session: ObjectIdentifier? = nil) async {
        while let effect = effects.values.first(where: { session == nil || $0.session == session }) {
            await effect.join()
        }
    }
}
