import Foundation

/// Identifies a live consumer attached to a process-owned workspace runtime.
/// GUI windows, headless MCP/Remote sessions, and independent Agent hosts all attach
/// through this single identity type so active-workspace ownership is uniform across
/// GUI and headless execution paths.
package enum DomainWorkspaceViewportID: Hashable, Codable, Sendable {
    case window(Int)
    case headless(UUID)
    case agentHost(UUID)

    package var windowID: Int? {
        if case let .window(id) = self { return id }
        return nil
    }
}

/// Describes one attached viewport's current binding to an active workspace runtime.
package struct DomainWorkspaceViewportAttachment: Equatable, Sendable {
    package let viewportID: DomainWorkspaceViewportID
    package let workspaceID: UUID
    package let activeContextID: UUID?
    package let rootPaths: [String]
    package let attachedAt: Date

    package init(
        viewportID: DomainWorkspaceViewportID,
        workspaceID: UUID,
        activeContextID: UUID?,
        rootPaths: [String],
        attachedAt: Date
    ) {
        self.viewportID = viewportID
        self.workspaceID = workspaceID
        self.activeContextID = activeContextID
        self.rootPaths = rootPaths
        self.attachedAt = attachedAt
    }
}

/// Process-wide runtime state for one active workspace keyed by `workspaceID`.
package struct DomainWorkspaceRuntimeState: Equatable, Sendable {
    package let workspaceID: UUID
    package let rootPaths: [String]
    package let attachments: [DomainWorkspaceViewportAttachment]
    package let lifecycleGeneration: UInt64
    package let activatedAt: Date

    package var attachedWindowIDs: Set<Int> {
        Set(attachments.compactMap(\.viewportID.windowID))
    }

    package var attachedViewportIDs: Set<DomainWorkspaceViewportID> {
        Set(attachments.map(\.viewportID))
    }

    package init(
        workspaceID: UUID,
        rootPaths: [String],
        attachments: [DomainWorkspaceViewportAttachment],
        lifecycleGeneration: UInt64,
        activatedAt: Date
    ) {
        self.workspaceID = workspaceID
        self.rootPaths = rootPaths
        self.attachments = attachments
        self.lifecycleGeneration = lifecycleGeneration
        self.activatedAt = activatedAt
    }
}

/// Point-in-time snapshot of every active workspace runtime and viewport attachment.
package struct DomainWorkspaceRuntimeSnapshot: Equatable, Sendable {
    package let publicationSequence: UInt64
    package let activeRuntimes: [UUID: DomainWorkspaceRuntimeState]
    package let attachmentsByViewport: [DomainWorkspaceViewportID: DomainWorkspaceViewportAttachment]

    package init(
        publicationSequence: UInt64,
        activeRuntimes: [UUID: DomainWorkspaceRuntimeState],
        attachmentsByViewport: [DomainWorkspaceViewportID: DomainWorkspaceViewportAttachment]
    ) {
        self.publicationSequence = publicationSequence
        self.activeRuntimes = activeRuntimes
        self.attachmentsByViewport = attachmentsByViewport
    }
}

package enum DomainWorkspaceRuntimeEventKind: Equatable, Sendable {
    case workspaceActivated(workspaceID: UUID, lifecycleGeneration: UInt64)
    case workspaceDeactivated(workspaceID: UUID, lifecycleGeneration: UInt64)
    case viewportAttached(DomainWorkspaceViewportAttachment)
    case viewportDetached(viewportID: DomainWorkspaceViewportID, workspaceID: UUID)
    case viewportContextChanged(viewportID: DomainWorkspaceViewportID, workspaceID: UUID, contextID: UUID?)
    case rootsUpdated(workspaceID: UUID, rootPaths: [String])
}

package struct DomainWorkspaceRuntimeEvent: Equatable, Sendable {
    package let sequence: UInt64
    package let kind: DomainWorkspaceRuntimeEventKind

    package init(sequence: UInt64, kind: DomainWorkspaceRuntimeEventKind) {
        self.sequence = sequence
        self.kind = kind
    }
}

package struct DomainWorkspaceRuntimeAttachmentReceipt: Equatable, Sendable {
    package let attachment: DomainWorkspaceViewportAttachment
    package let previousWorkspaceID: UUID?
    package let activatedWorkspace: Bool
    package let deactivatedPreviousWorkspace: Bool
    package let lifecycleGeneration: UInt64
    package let sequence: UInt64
}

package struct DomainWorkspaceRuntimeDetachmentReceipt: Equatable, Sendable {
    package let viewportID: DomainWorkspaceViewportID
    package let previousWorkspaceID: UUID
    package let deactivatedWorkspace: Bool
    package let sequence: UInt64
}

/// Process-owned registry in `RepoPromptDomainRuntime` tracking active workspace runtimes
/// and every attached GUI window, headless MCP session, or independent Agent host.
package actor DomainWorkspaceRuntimeRegistry {
    private struct MutableRuntimeEntry {
        let workspaceID: UUID
        var rootPaths: [String]
        var attachmentsByViewport: [DomainWorkspaceViewportID: DomainWorkspaceViewportAttachment]
        let lifecycleGeneration: UInt64
        let activatedAt: Date

        func snapshot() -> DomainWorkspaceRuntimeState {
            DomainWorkspaceRuntimeState(
                workspaceID: workspaceID,
                rootPaths: rootPaths,
                attachments: attachmentsByViewport.values.sorted { lhs, rhs in
                    if lhs.attachedAt != rhs.attachedAt { return lhs.attachedAt < rhs.attachedAt }
                    return String(describing: lhs.viewportID) < String(describing: rhs.viewportID)
                },
                lifecycleGeneration: lifecycleGeneration,
                activatedAt: activatedAt
            )
        }

        mutating func replaceRoots(_ rootPaths: [String]) {
            self.rootPaths = rootPaths
            for (viewportID, attachment) in attachmentsByViewport {
                attachmentsByViewport[viewportID] = DomainWorkspaceViewportAttachment(
                    viewportID: viewportID,
                    workspaceID: attachment.workspaceID,
                    activeContextID: attachment.activeContextID,
                    rootPaths: rootPaths,
                    attachedAt: attachment.attachedAt
                )
            }
        }
    }

    private var entriesByWorkspaceID: [UUID: MutableRuntimeEntry] = [:]
    private var workspaceIDByViewport: [DomainWorkspaceViewportID: UUID] = [:]
    private var nextLifecycleGeneration: UInt64 = 0
    private var publicationSequence: UInt64 = 0
    private var subscribers: [UUID: AsyncStream<DomainWorkspaceRuntimeEvent>.Continuation] = [:]

    package init() {}

    // MARK: - Queries

    package func snapshot() -> DomainWorkspaceRuntimeSnapshot {
        let activeRuntimes = entriesByWorkspaceID.mapValues { $0.snapshot() }
        var attachmentsByViewport: [DomainWorkspaceViewportID: DomainWorkspaceViewportAttachment] = [:]
        for entry in entriesByWorkspaceID.values {
            for (viewportID, attachment) in entry.attachmentsByViewport {
                attachmentsByViewport[viewportID] = attachment
            }
        }
        return DomainWorkspaceRuntimeSnapshot(
            publicationSequence: publicationSequence,
            activeRuntimes: activeRuntimes,
            attachmentsByViewport: attachmentsByViewport
        )
    }

    package func runtimeState(for workspaceID: UUID) -> DomainWorkspaceRuntimeState? {
        entriesByWorkspaceID[workspaceID]?.snapshot()
    }

    package func attachment(for viewportID: DomainWorkspaceViewportID) -> DomainWorkspaceViewportAttachment? {
        guard let workspaceID = workspaceIDByViewport[viewportID] else { return nil }
        return entriesByWorkspaceID[workspaceID]?.attachmentsByViewport[viewportID]
    }

    package func attachedViewportIDs(for workspaceID: UUID) -> Set<DomainWorkspaceViewportID> {
        guard let entry = entriesByWorkspaceID[workspaceID] else { return [] }
        return Set(entry.attachmentsByViewport.keys)
    }

    package func attachedWindowIDs(for workspaceID: UUID) -> Set<Int> {
        guard let entry = entriesByWorkspaceID[workspaceID] else { return [] }
        return Set(entry.attachmentsByViewport.keys.compactMap(\.windowID))
    }

    package func isWorkspaceActive(_ workspaceID: UUID) -> Bool {
        entriesByWorkspaceID[workspaceID] != nil
    }

    package func activeWorkspaceIDs() -> Set<UUID> {
        Set(entriesByWorkspaceID.keys)
    }

    package func subscribe() -> (
        snapshot: DomainWorkspaceRuntimeSnapshot,
        events: AsyncStream<DomainWorkspaceRuntimeEvent>
    ) {
        let subscriberID = UUID()
        let currentSnapshot = snapshot()
        let stream = AsyncStream<DomainWorkspaceRuntimeEvent> { continuation in
            subscribers[subscriberID] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in
                    await self?.removeSubscriber(subscriberID)
                }
            }
        }
        return (currentSnapshot, stream)
    }

    // MARK: - Mutations

    /// Attaches `viewportID` to `workspaceID`, atomically detaching any prior workspace held
    /// by `viewportID`. Re-attaching the same viewport to the same workspace updates context
    /// and root paths without deactivating or re-activating the runtime.
    @discardableResult
    package func attach(
        viewportID: DomainWorkspaceViewportID,
        workspaceID: UUID,
        contextID: UUID? = nil,
        rootPaths: [String] = [],
        now: Date = Date()
    ) -> DomainWorkspaceRuntimeAttachmentReceipt {
        let previousWorkspaceID = workspaceIDByViewport[viewportID]
        var deactivatedPreviousWorkspace = false

        if let previousWorkspaceID, previousWorkspaceID != workspaceID {
            if let detachment = detachInternal(viewportID: viewportID) {
                deactivatedPreviousWorkspace = detachment.deactivatedWorkspace
            }
        }

        let activatedWorkspace: Bool
        var entry: MutableRuntimeEntry
        if let existing = entriesByWorkspaceID[workspaceID] {
            entry = existing
            activatedWorkspace = false
            if !rootPaths.isEmpty, entry.rootPaths != rootPaths {
                entry.replaceRoots(rootPaths)
                emit(.rootsUpdated(workspaceID: workspaceID, rootPaths: rootPaths))
            }
        } else {
            nextLifecycleGeneration &+= 1
            entry = MutableRuntimeEntry(
                workspaceID: workspaceID,
                rootPaths: rootPaths,
                attachmentsByViewport: [:],
                lifecycleGeneration: nextLifecycleGeneration,
                activatedAt: now
            )
            activatedWorkspace = true
            emit(.workspaceActivated(workspaceID: workspaceID, lifecycleGeneration: entry.lifecycleGeneration))
        }

        let effectiveRootPaths = rootPaths.isEmpty ? entry.rootPaths : rootPaths
        let attachment = DomainWorkspaceViewportAttachment(
            viewportID: viewportID,
            workspaceID: workspaceID,
            activeContextID: contextID,
            rootPaths: effectiveRootPaths,
            attachedAt: entry.attachmentsByViewport[viewportID]?.attachedAt ?? now
        )
        let previousAttachment = entry.attachmentsByViewport[viewportID]
        entry.attachmentsByViewport[viewportID] = attachment
        entriesByWorkspaceID[workspaceID] = entry
        workspaceIDByViewport[viewportID] = workspaceID

        if previousAttachment == nil {
            emit(.viewportAttached(attachment))
        } else if previousAttachment?.activeContextID != contextID {
            emit(.viewportContextChanged(viewportID: viewportID, workspaceID: workspaceID, contextID: contextID))
        }

        return DomainWorkspaceRuntimeAttachmentReceipt(
            attachment: attachment,
            previousWorkspaceID: previousWorkspaceID,
            activatedWorkspace: activatedWorkspace,
            deactivatedPreviousWorkspace: deactivatedPreviousWorkspace,
            lifecycleGeneration: entry.lifecycleGeneration,
            sequence: publicationSequence
        )
    }

    @discardableResult
    package func updateContext(
        viewportID: DomainWorkspaceViewportID,
        contextID: UUID?
    ) -> Bool {
        guard let workspaceID = workspaceIDByViewport[viewportID],
              var entry = entriesByWorkspaceID[workspaceID],
              let current = entry.attachmentsByViewport[viewportID]
        else { return false }
        guard current.activeContextID != contextID else { return false }
        entry.attachmentsByViewport[viewportID] = DomainWorkspaceViewportAttachment(
            viewportID: viewportID,
            workspaceID: workspaceID,
            activeContextID: contextID,
            rootPaths: current.rootPaths,
            attachedAt: current.attachedAt
        )
        entriesByWorkspaceID[workspaceID] = entry
        emit(.viewportContextChanged(viewportID: viewportID, workspaceID: workspaceID, contextID: contextID))
        return true
    }

    @discardableResult
    package func updateRoots(
        workspaceID: UUID,
        rootPaths: [String]
    ) -> Bool {
        guard var entry = entriesByWorkspaceID[workspaceID] else { return false }
        guard entry.rootPaths != rootPaths else { return false }
        entry.replaceRoots(rootPaths)
        entriesByWorkspaceID[workspaceID] = entry
        emit(.rootsUpdated(workspaceID: workspaceID, rootPaths: rootPaths))
        return true
    }

    @discardableResult
    package func detach(viewportID: DomainWorkspaceViewportID) -> DomainWorkspaceRuntimeDetachmentReceipt? {
        detachInternal(viewportID: viewportID)
    }

    package func shutdown() {
        let viewports = Array(workspaceIDByViewport.keys)
        for viewportID in viewports {
            _ = detachInternal(viewportID: viewportID)
        }
        entriesByWorkspaceID.removeAll()
        workspaceIDByViewport.removeAll()
        let activeSubscribers = subscribers
        subscribers.removeAll()
        for continuation in activeSubscribers.values {
            continuation.finish()
        }
    }

    // MARK: - Private

    private func detachInternal(viewportID: DomainWorkspaceViewportID) -> DomainWorkspaceRuntimeDetachmentReceipt? {
        guard let workspaceID = workspaceIDByViewport.removeValue(forKey: viewportID),
              var entry = entriesByWorkspaceID[workspaceID]
        else { return nil }
        entry.attachmentsByViewport.removeValue(forKey: viewportID)
        emit(.viewportDetached(viewportID: viewportID, workspaceID: workspaceID))

        let deactivatedWorkspace: Bool
        if entry.attachmentsByViewport.isEmpty {
            entriesByWorkspaceID.removeValue(forKey: workspaceID)
            deactivatedWorkspace = true
            emit(.workspaceDeactivated(workspaceID: workspaceID, lifecycleGeneration: entry.lifecycleGeneration))
        } else {
            entriesByWorkspaceID[workspaceID] = entry
            deactivatedWorkspace = false
        }

        return DomainWorkspaceRuntimeDetachmentReceipt(
            viewportID: viewportID,
            previousWorkspaceID: workspaceID,
            deactivatedWorkspace: deactivatedWorkspace,
            sequence: publicationSequence
        )
    }

    private func emit(_ kind: DomainWorkspaceRuntimeEventKind) {
        publicationSequence &+= 1
        let event = DomainWorkspaceRuntimeEvent(sequence: publicationSequence, kind: kind)
        for continuation in subscribers.values {
            continuation.yield(event)
        }
    }

    private func removeSubscriber(_ subscriberID: UUID) {
        subscribers.removeValue(forKey: subscriberID)
    }
}
