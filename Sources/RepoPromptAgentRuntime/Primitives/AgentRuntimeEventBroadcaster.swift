import Foundation

/// The owner may cancel explicitly or release its subscription. Run teardown at most once.
package final class AgentRuntimeSubscription {
    private let lock = NSLock()
    private var cancelAction: (() -> Void)?

    package init(_ cancel: @escaping () -> Void) {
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
final class AgentRuntimeEventBroadcaster<Value> {
    private let lock = NSLock()
    private var order: [UUID] = []
    private var observers: [UUID: (Value) -> Void] = [:]

    func observe(_ receive: @escaping (Value) -> Void) -> AgentRuntimeSubscription {
        let id = UUID()
        lock.withLock {
            order.append(id)
            observers[id] = receive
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

    func send(_ value: Value) {
        // Defer new observers to the next event and honor cancellation by earlier observers.
        let ids = lock.withLock { order }
        for id in ids {
            let receive = lock.withLock { observers[id] }
            receive?(value)
        }
    }
}
