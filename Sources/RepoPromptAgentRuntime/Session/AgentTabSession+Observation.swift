import Foundation

package extension AgentTabSession {
    /// A mutation has one event, even if several kinds of reader need to see it.
    internal struct SessionChange: OptionSet {
        let rawValue: UInt8

        static let presentation = Self(rawValue: 1 << 0)
        static let monitor = Self(rawValue: 1 << 1)
        static let items = Self(rawValue: 1 << 2)
        static let mcp = Self(rawValue: 1 << 3)
        static let attention = Self(rawValue: 1 << 4)
        static let banner = Self(rawValue: 1 << 5)

        /// Readiness includes silent working-list replacements as well as runtime blockers.
        static let readiness: Self = [.monitor, .items]
    }

    internal func notifySourceItemsCommitted() {
        sessionChanges.send([.items, .mcp, .presentation])
    }

    internal func notifyInteractionStateChanged() {
        noteMonitorObservationInputsChanged(also: [.presentation, .mcp, .attention])
    }

    func noteMonitorObservationInputsChanged() {
        noteMonitorObservationInputsChanged(also: [])
    }

    internal func noteMonitorObservationInputsChanged(also changes: SessionChange) {
        invalidatePeriodicIdleSpanIfLocallyBlocked()
        sessionChanges.send(changes.union(.monitor))
        scheduleDirectSendIfReady()
    }

    func notifyStateChanged() {
        sessionChanges.send(.presentation)
    }

    func notifyBannerStateChanged() {
        sessionChanges.send(.banner)
    }

    func emitMonitorObservationSignal() {
        sessionChanges.send(.monitor)
    }

    /// Only the registered callback owns this delivery. Cancelling a subscription or
    /// dropping the session releases the callback before pending main-queue work runs.
    private final class DeferredObservation: Sendable {
        let deliver: SessionAction

        init(_ deliver: @escaping SessionAction) {
            self.deliver = deliver
        }
    }

    private func observe(
        _ interests: SessionChange,
        emitInitial: Bool = false,
        deliverOnMainAsync: Bool = false,
        _ handler: @escaping SessionAction
    ) -> AgentRuntimeSubscription {
        let notify: SessionAction
        if deliverOnMainAsync {
            let delivery = DeferredObservation(handler)
            notify = { [delivery] in
                DispatchQueue.main.async { [weak delivery] in delivery?.deliver() }
            }
        } else {
            notify = handler
        }
        let token = sessionChanges.observe { change in
            if !change.isDisjoint(with: interests) { notify() }
        }
        if emitInitial { notify() }
        return token
    }

    func observeMonitorObservationSignal(_ handler: @escaping SessionAction) -> AgentRuntimeSubscription {
        observe(.monitor, handler)
    }

    func observeStateChanges(_ handler: @escaping SessionAction) -> AgentRuntimeSubscription {
        observe(.presentation, handler)
    }

    func observeBannerStateChanges(_ handler: @escaping SessionAction) -> AgentRuntimeSubscription {
        observe(.banner, handler)
    }

    /// Only an open preview needs to notice individual source revisions.
    func observeProviderSwitchInputs(_ handler: @escaping SessionAction) -> AgentRuntimeSubscription {
        let changes = switchInputChanges ?? AgentRuntimeEventBroadcaster<Void>()
        switchInputChanges = changes
        let inputs = changes.observe { _ in handler() }
        let status = observe([.readiness, .presentation, .banner], handler)
        return AgentRuntimeSubscription { [changes] in
            withExtendedLifetime(changes) { inputs.cancel() }
            status.cancel()
        }
    }

    func observeMonitorReadinessChanges(
        emitInitial: Bool = false,
        deliverOnMainAsync: Bool = false,
        _ handler: @escaping SessionAction
    ) -> AgentRuntimeSubscription {
        observe(.readiness, emitInitial: emitInitial, deliverOnMainAsync: deliverOnMainAsync, handler)
    }

    /// The caller rechecks current readiness after a wake. A burst only needs one slot.
    func waitForMonitorReadinessChange() async {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let subscription = observeMonitorReadinessChanges { continuation.yield(()) }
        defer { subscription.cancel() }
        for await _ in stream {
            return
        }
    }

    func observeStateAndMonitorReadinessChanges(
        deliverOnMainAsync: Bool = false,
        _ handler: @escaping SessionAction
    ) -> AgentRuntimeSubscription {
        observe([.presentation, .readiness], deliverOnMainAsync: deliverOnMainAsync, handler)
    }

    func observeMCPStateChanges(
        emitInitial: Bool = false,
        _ handler: @escaping SessionAction
    ) -> AgentRuntimeSubscription {
        observe(.mcp, emitInitial: emitInitial, handler)
    }

    func observeAttentionStateChanges(
        deliverOnMainAsync: Bool = false,
        _ handler: @escaping SessionAction
    ) -> AgentRuntimeSubscription {
        observe(.attention, deliverOnMainAsync: deliverOnMainAsync, handler)
    }
}
