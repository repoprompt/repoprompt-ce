import Foundation
import os

/// RAII subscription handle that automatically cancels on `deinit`.
package final class AgentRuntimeSubscription: @unchecked Sendable {
    private let cancelAction: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    package init(_ cancel: @escaping @Sendable () -> Void) {
        cancelAction = OSAllocatedUnfairLock(initialState: cancel)
    }

    package func cancel() {
        let action = cancelAction.withLock { state -> (@Sendable () -> Void)? in
            let current = state
            state = nil
            return current
        }
        action?()
    }

    deinit {
        cancel()
    }
}

/// Lock-backed synchronous event broadcaster preserving observer registration order.
package final class AgentRuntimeEventBroadcaster<Value>: @unchecked Sendable {
    private struct ObserverBox: @unchecked Sendable {
        let id: UUID
        let receive: (Value) -> Void
    }

    private let observers = OSAllocatedUnfairLock<[ObserverBox]>(initialState: [])

    package init() {}

    package func observe(_ receive: @escaping (Value) -> Void) -> AgentRuntimeSubscription {
        let id = UUID()
        let box = ObserverBox(id: id, receive: receive)
        observers.withLock { $0.append(box) }
        return AgentRuntimeSubscription { [weak self] in
            self?.observers.withLock { list in
                list.removeAll { $0.id == id }
            }
        }
    }

    package func send(_ value: Value) {
        let snapshot = observers.withLock { $0 }
        for observer in snapshot {
            observer.receive(value)
        }
    }
}
