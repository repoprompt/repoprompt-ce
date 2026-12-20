import Foundation

/// The same connection ID can outlive a transport. Never send a queued
/// notification to the socket that replaced it.
package struct MCPRunCatalogSocketIncarnation: Hashable {
    package let connectionID: UUID
    package let connectionIdentity: ObjectIdentifier
    package let lifecycleGeneration: UInt64

    package init(connectionID: UUID, connectionIdentity: ObjectIdentifier, lifecycleGeneration: UInt64) {
        self.connectionID = connectionID
        self.connectionIdentity = connectionIdentity
        self.lifecycleGeneration = lifecycleGeneration
    }
}

/// Owned by the connection actor. A caller waits for the delivery covering its
/// change, even when more changes arrive while the transport is suspended.
package struct MCPToolListChangedDeliveryQueue {
    private struct Delivery {
        let forced: Bool
        var completions: [CheckedContinuation<Void, Never>] = []

        func finish() {
            for completion in completions {
                completion.resume()
            }
        }
    }

    private struct Drain {
        let task: Task<Void, Never>
        var pending: [Delivery] = []
        var active: Delivery?

        func cancel() {
            task.cancel()
            active?.finish()
            for delivery in pending {
                delivery.finish()
            }
        }

        mutating func append(force: Bool, completion: CheckedContinuation<Void, Never>?) {
            if !force, let index = pending.firstIndex(where: { !$0.forced }) {
                if let completion { pending[index].completions.append(completion) }
                return
            }
            var delivery = Delivery(forced: force)
            if let completion { delivery.completions.append(completion) }
            pending.append(delivery)
        }
    }

    private var drains: [MCPRunCatalogSocketIncarnation: Drain] = [:]

    package init() {}

    package mutating func enqueue(
        for socket: MCPRunCatalogSocketIncarnation,
        force: Bool,
        completion: CheckedContinuation<Void, Never>?,
        startDrain: () -> Task<Void, Never>
    ) {
        drains[socket, default: Drain(task: startDrain())].append(force: force, completion: completion)
    }

    /// Move the pending send out of the coalescing set before crossing the transport boundary.
    package mutating func beginSend(for socket: MCPRunCatalogSocketIncarnation) -> Bool {
        guard var drain = drains[socket], drain.active == nil, !drain.pending.isEmpty else { return false }
        drain.active = drain.pending.removeFirst()
        drains[socket] = drain
        return true
    }

    package mutating func finishSend(for socket: MCPRunCatalogSocketIncarnation) -> Bool {
        guard var drain = drains[socket], let active = drain.active else { return false }
        drain.active = nil
        let more = !drain.pending.isEmpty
        drains[socket] = more ? drain : nil
        active.finish()
        return more
    }

    package mutating func remove(for socket: MCPRunCatalogSocketIncarnation) {
        guard let drain = drains.removeValue(forKey: socket) else { return }
        drain.cancel()
    }

    package mutating func cancel(connectionID: UUID) {
        for socket in drains.keys where socket.connectionID == connectionID {
            remove(for: socket)
        }
    }

    package mutating func cancelAll() {
        let pending = drains.values
        drains.removeAll()
        for drain in pending {
            drain.cancel()
        }
    }

    #if DEBUG
        package func pendingForcedCount(for connectionID: UUID) -> Int {
            drains.reduce(0) { count, entry in
                entry.key.connectionID == connectionID ? count + entry.value.pending.count(where: \.forced) : count
            }
        }

        package func hasDeliveries(for connectionID: UUID?) -> Bool {
            guard let connectionID else { return !drains.isEmpty }
            return drains.keys.contains { $0.connectionID == connectionID }
        }
    #endif
}

/// Unbound or conflicting routes must participate. An admitted run's
/// authoritative destination takes precedence over stale connection hints.
package struct MCPToolListBroadcastScope {
    private let affected: Set<Int>
    private var windowsByRun: [UUID: Set<Int?>] = [:]

    package init(affectedWindowIDs: Set<Int>?) {
        affected = affectedWindowIDs ?? []
    }

    package mutating func recordConnection(runID: UUID, explicit: Int?, resolved: Int?) {
        windowsByRun[runID, default: []].insert(Self.connectionWindow(explicit: explicit, resolved: resolved))
    }

    private static func connectionWindow(explicit: Int?, resolved: Int?) -> Int? {
        if let explicit, let resolved, explicit != resolved { return nil }
        return explicit ?? resolved
    }

    private func includes(_ windowID: Int?) -> Bool {
        guard let windowID else { return true }
        return affected.isEmpty || affected.contains(windowID)
    }

    package func includesConnection(explicit: Int?, resolved: Int?) -> Bool {
        includes(Self.connectionWindow(explicit: explicit, resolved: resolved))
    }

    package func includesRun(_ id: UUID, policy: Int?, routed: Int?, observed: Int?) -> Bool {
        if let policy, let routed, policy != routed { return true }
        if let target = policy ?? routed { return includes(target) }
        var candidates = windowsByRun[id] ?? []
        if let observed { candidates.insert(observed) }
        guard candidates.count == 1, let candidate = candidates.first else { return true }
        return includes(candidate)
    }
}
