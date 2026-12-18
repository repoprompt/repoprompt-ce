import Foundation
import os

package final class PerKeyTaskStore<Key: Hashable & Sendable>: Sendable {
    private let tasks = OSAllocatedUnfairLock(initialState: [Key: Task<Void, Never>]())

    package init() {}

    package func hasTask(for key: Key) -> Bool {
        tasks.withLock { $0[key] != nil }
    }

    package func set(_ key: Key, task: Task<Void, Never>) {
        let existing = tasks.withLock { state -> Task<Void, Never>? in
            let previous = state.removeValue(forKey: key)
            state[key] = task
            return previous
        }
        existing?.cancel()
    }

    package func remove(_ key: Key) {
        _ = tasks.withLock { $0.removeValue(forKey: key) }
    }

    package func cancel(_ key: Key) {
        let task = tasks.withLock { $0.removeValue(forKey: key) }
        task?.cancel()
    }

    package func cancelAll() {
        let activeTasks = tasks.withLock { state -> [Task<Void, Never>] in
            let values = Array(state.values)
            state.removeAll()
            return values
        }
        for task in activeTasks {
            task.cancel()
        }
    }
}
