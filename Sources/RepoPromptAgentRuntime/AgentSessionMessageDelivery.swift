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
        case notDispatched(String)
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
        private let restore: (String) -> Bool
        private let record: (DiagnosticKind, String) -> Void

        fileprivate init(restore: @escaping (String) -> Bool, record: @escaping (DiagnosticKind, String) -> Void) {
            self.restore = restore
            self.record = record
        }

        @discardableResult
        package func settle(_ outcome: ProviderOutcome) -> Bool {
            guard !isSettled else { return false }
            isSettled = true
            switch outcome {
            case .accepted:
                return false
            case let .notDispatched(message):
                if restore(message) {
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
        guard let input = publish() else { return .refused(publicationFailure) }
        let receipt = Receipt(
            restore: { restore(input, $0) },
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
        let task = Task { @MainActor in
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
