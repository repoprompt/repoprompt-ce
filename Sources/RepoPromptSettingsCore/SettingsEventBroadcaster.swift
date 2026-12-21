import Foundation

/// RAII subscription handle for `SettingsEventBroadcaster` observations.
/// Cancellation is idempotent and automatically runs on deallocation.
package final class SettingsSubscription: @unchecked Sendable {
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

/// Lock-protected synchronous event broadcaster for settings state changes.
/// Callers emit synchronously on `@MainActor`, while subscription teardown may
/// run from any thread during `deinit`.
package final class SettingsEventBroadcaster<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var order: [UUID] = []
    private var observers: [UUID: (Value) -> Void] = [:]

    package init() {}

    package func observe(_ receive: @escaping (Value) -> Void) -> SettingsSubscription {
        let id = UUID()
        lock.withLock {
            order.append(id)
            observers[id] = receive
        }
        return SettingsSubscription { [weak self] in
            self?.remove(id)
        }
    }

    private func remove(_ id: UUID) {
        let removed = lock.withLock {
            order.removeAll { $0 == id }
            return observers.removeValue(forKey: id)
        }
        // A captured subscription can re-enter removal when this callback is released.
        withExtendedLifetime(removed) {}
    }

    package func send(_ value: Value) {
        // Defer new observers to the next event and honor cancellation by earlier observers.
        let ids = lock.withLock { order }
        for id in ids {
            let receive = lock.withLock { observers[id] }
            receive?(value)
        }
    }
}

package extension SettingsEventBroadcaster where Value: Sendable {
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
