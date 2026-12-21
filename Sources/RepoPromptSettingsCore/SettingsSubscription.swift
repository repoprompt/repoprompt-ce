import Foundation
import os

/// Cancellation can also run off the main actor when the owner is released.
package final class SettingsSubscription: Sendable {
    private let cancellation: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    init(_ cancel: @escaping @Sendable () -> Void) {
        cancellation = OSAllocatedUnfairLock(initialState: cancel)
    }

    package func cancel() {
        let action = cancellation.withLock { current in
            defer { current = nil }
            return current
        }
        action?()
    }

    deinit {
        cancel()
    }
}

/// Keep ordering and cancellation thread-safe. The store invokes each typed
/// callback on its own actor, outside the lock.
final class SettingsObservers<Value>: Sendable {
    private struct State {
        var order: [UUID] = []
        var callbacks: [UUID: SettingsObserver<Value>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func observe(_ receive: @escaping SettingsObserver<Value>) -> SettingsSubscription {
        let id = UUID()
        state.withLock {
            $0.order.append(id)
            $0.callbacks[id] = receive
        }
        return SettingsSubscription { [weak self] in
            self?.remove(id)
        }
    }

    private func remove(_ id: UUID) {
        let removed = state.withLock {
            $0.order.removeAll { $0 == id }
            return $0.callbacks.removeValue(forKey: id)
        }
        // Releasing a captured token can re-enter removal.
        withExtendedLifetime(removed) {}
    }

    func forEach(_ deliver: (SettingsObserver<Value>) -> Void) {
        // Additions wait for the next edit. An earlier callback can cancel a later one.
        let ids = state.withLock { $0.order }
        for id in ids {
            if let receive = state.withLock({ $0.callbacks[id] }) {
                deliver(receive)
            }
        }
    }
}
