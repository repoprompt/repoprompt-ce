import Foundation

enum ContextBuilderTeardownPublicationOutcome: Equatable {
    case peerEOFDetached
    case detachedAfterResponseDeliveryDrained(reason: String)
    case detachedWithoutOrderlyPeerEOF(reason: String)
    case resolvedWithoutPeerEOFDetachment(reason: String)
    case timedOut
    case cancelled

    var completedDiscoveryCanCommit: Bool {
        switch self {
        case .peerEOFDetached, .detachedAfterResponseDeliveryDrained:
            true
        case .detachedWithoutOrderlyPeerEOF, .resolvedWithoutPeerEOFDetachment, .timedOut, .cancelled:
            false
        }
    }

    var diagnosticSource: String {
        switch self {
        case .peerEOFDetached:
            "peer_eof_detached"
        case let .detachedAfterResponseDeliveryDrained(reason):
            "detached_after_response_delivery_drained:\(reason)"
        case let .detachedWithoutOrderlyPeerEOF(reason):
            "detached_without_orderly_peer_eof:\(reason)"
        case let .resolvedWithoutPeerEOFDetachment(reason):
            "resolved_without_detachment:\(reason)"
        case .timedOut:
            "timeout"
        case .cancelled:
            "cancelled"
        }
    }
}

@MainActor
final class ContextBuilderTeardownPublicationCoordinator {
    struct Key: Hashable {
        let runID: UUID
        let connectionID: UUID
    }

    private struct Waiter {
        let continuation: CheckedContinuation<ContextBuilderTeardownPublicationOutcome, Never>
        let timeoutWorkItem: DispatchWorkItem
    }

    private var retainedOutcomes: [Key: ContextBuilderTeardownPublicationOutcome] = [:]
    private var retainedOutcomeOrder: [Key] = []
    private var waiters: [Key: [UUID: Waiter]] = [:]
    private let retainedOutcomeLimit = 64

    func publish(
        _ outcome: ContextBuilderTeardownPublicationOutcome,
        runID: UUID,
        connectionID: UUID
    ) {
        let key = Key(runID: runID, connectionID: connectionID)
        guard retainedOutcomes[key] == nil else { return }
        retainedOutcomes[key] = outcome
        retainedOutcomeOrder.removeAll { $0 == key }
        retainedOutcomeOrder.append(key)
        while retainedOutcomeOrder.count > retainedOutcomeLimit {
            let expired = retainedOutcomeOrder.removeFirst()
            retainedOutcomes.removeValue(forKey: expired)
        }
        let pending = waiters.removeValue(forKey: key)?.values ?? [:].values
        for waiter in pending {
            waiter.timeoutWorkItem.cancel()
            waiter.continuation.resume(returning: outcome)
        }
    }

    func wait(
        runID: UUID,
        connectionID: UUID,
        timeoutSeconds: TimeInterval
    ) async -> ContextBuilderTeardownPublicationOutcome {
        let key = Key(runID: runID, connectionID: connectionID)
        if let outcome = retainedOutcomes[key] { return outcome }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let outcome = retainedOutcomes[key] {
                    continuation.resume(returning: outcome)
                    return
                }
                let timeoutWorkItem = DispatchWorkItem { [weak self] in
                    Task { @MainActor in
                        self?.resolveWaiter(
                            key: key,
                            waiterID: waiterID,
                            outcome: .timedOut
                        )
                    }
                }
                waiters[key, default: [:]][waiterID] = Waiter(
                    continuation: continuation,
                    timeoutWorkItem: timeoutWorkItem
                )
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + timeoutSeconds,
                    execute: timeoutWorkItem
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resolveWaiter(
                    key: key,
                    waiterID: waiterID,
                    outcome: .cancelled
                )
            }
        }
    }

    private func resolveWaiter(
        key: Key,
        waiterID: UUID,
        outcome: ContextBuilderTeardownPublicationOutcome
    ) {
        guard let waiter = waiters[key]?.removeValue(forKey: waiterID) else { return }
        if waiters[key]?.isEmpty == true {
            waiters.removeValue(forKey: key)
        }
        waiter.timeoutWorkItem.cancel()
        waiter.continuation.resume(returning: outcome)
    }
}
