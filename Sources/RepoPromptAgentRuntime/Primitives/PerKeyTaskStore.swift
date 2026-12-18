import Foundation
import os

package final class PerKeyTaskStore<Key: Hashable & Sendable>: Sendable {
    private struct Entry {
        let registration: UUID
        let task: Task<Void, Never>
    }

    private let tasks = OSAllocatedUnfairLock(initialState: [Key: Entry]())

    package init() {}

    package func hasTask(for key: Key) -> Bool {
        tasks.withLock { $0[key] != nil }
    }

    package func set(_ key: Key, registration: UUID = UUID(), task: Task<Void, Never>) {
        let entry = Entry(registration: registration, task: task)
        let prior = tasks.withLock { $0.updateValue(entry, forKey: key) }
        if let prior, prior.task != task {
            prior.task.cancel()
        }
    }

    /// A cancelled task's cleanup may run after a replacement is already installed.
    @discardableResult
    package func remove(_ key: Key, matching registration: UUID) -> Bool {
        let removed = tasks.withLock { entries -> Entry? in
            guard entries[key]?.registration == registration else { return nil }
            return entries.removeValue(forKey: key)
        }
        return removed != nil
    }

    package func cancel(_ key: Key) {
        let task = tasks.withLock { $0.removeValue(forKey: key)?.task }
        task?.cancel()
    }

    package func cancelAll() {
        let activeTasks = tasks.withLock { state -> [Task<Void, Never>] in
            let values = state.values.map(\.task)
            state.removeAll()
            return values
        }
        for task in activeTasks {
            task.cancel()
        }
    }
}
