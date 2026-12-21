import Foundation

/// The owner may cancel explicitly or release its subscription. Run teardown at most once.
package final class AgentRuntimeSubscription: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelAction: (@Sendable () -> Void)?

    package init(_ cancel: @escaping @Sendable () -> Void) {
        cancelAction = cancel
    }

    package func cancel() {
        let action = lock.withLock {
            defer { cancelAction = nil }
            return cancelAction
        }
        action?()
    }

    deinit {
        cancel()
    }
}

/// The runtime owner emits synchronously on its own actor. Teardown can happen on
/// release, so protect registration and removal without making callbacks Sendable.
final class AgentRuntimeEventBroadcaster<Value>: @unchecked Sendable {
    private struct Observer {
        let deliverOnMainAsync: Bool
        let receive: (Value) -> Void
    }

    private let lock = NSLock()
    private var order: [UUID] = []
    private var observers: [UUID: Observer] = [:]

    func observe(_ receive: @escaping (Value) -> Void) -> AgentRuntimeSubscription {
        let id = UUID()
        lock.withLock {
            order.append(id)
            observers[id] = Observer(deliverOnMainAsync: false, receive: receive)
        }
        return AgentRuntimeSubscription { [weak self] in self?.remove(id) }
    }

    func observe(
        emitInitial: Bool = false,
        deliverOnMainAsync: Bool,
        _ receive: @escaping (Value) -> Void
    ) -> AgentRuntimeSubscription where Value == Void {
        let id = UUID()
        lock.withLock {
            order.append(id)
            observers[id] = Observer(deliverOnMainAsync: deliverOnMainAsync, receive: receive)
        }
        if emitInitial {
            if deliverOnMainAsync {
                DispatchQueue.main.async { [weak self] in
                    self?.deliverIfPresent(id: id, value: ())
                }
            } else {
                deliverIfPresent(id: id, value: ())
            }
        }
        return AgentRuntimeSubscription { [weak self] in self?.remove(id) }
    }

    private func remove(_ id: UUID) {
        let removed = lock.withLock {
            order.removeAll { $0 == id }
            return observers.removeValue(forKey: id)
        }
        // A captured subscription can re-enter removal when this callback is released.
        withExtendedLifetime(removed) {}
    }

    private func deliverIfPresent(id: UUID, value: Value) {
        let receive = lock.withLock { observers[id]?.receive }
        receive?(value)
    }

    func send(_ value: Value) {
        // Defer new observers to the next event and honor cancellation by earlier observers.
        let ids = lock.withLock { order }
        for id in ids {
            let receive = lock.withLock { observers[id]?.receive }
            receive?(value)
        }
    }

    func send(_ value: Value) where Value: Sendable {
        // Defer new observers to the next event and honor cancellation by earlier observers.
        let ids = lock.withLock { order }
        for id in ids {
            guard let observer = lock.withLock({ observers[id] }) else { continue }
            if observer.deliverOnMainAsync {
                DispatchQueue.main.async { [weak self] in
                    self?.deliverIfPresent(id: id, value: value)
                }
            } else {
                observer.receive(value)
            }
        }
    }
}

extension AgentRuntimeEventBroadcaster where Value: Sendable {
    func stream() -> AsyncStream<Value> {
        AsyncStream { continuation in
            let subscription = observe { value in
                continuation.yield(value)
            }
            continuation.onTermination = { _ in
                subscription.cancel()
            }
        }
    }
}
