import Foundation
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

/// Lease held by a GUI window, headless MCP session, or independent Agent host
/// while attached to a process-owned `WorkspaceRuntime`.
package struct WorkspaceRuntimeLease {
    package let viewportID: DomainWorkspaceViewportID
    package let workspaceID: UUID
    package let runtime: WorkspaceRuntime
    package let receipt: DomainWorkspaceRuntimeAttachmentReceipt

    package init(
        viewportID: DomainWorkspaceViewportID,
        workspaceID: UUID,
        runtime: WorkspaceRuntime,
        receipt: DomainWorkspaceRuntimeAttachmentReceipt
    ) {
        self.viewportID = viewportID
        self.workspaceID = workspaceID
        self.runtime = runtime
        self.receipt = receipt
    }
}

/// Process-owned registry of active `WorkspaceRuntime` instances keyed by `workspaceID`.
///
/// Backed by `DomainWorkspaceRuntimeRegistry` (from `MCPDomainRuntime.workspaceRuntimeRegistry`)
/// so GUI windows, headless MCP/Remote sessions, and independent Agent hosts share a single
/// `WorkspaceFileContextStore` and `WorkspaceSearchService` per active workspace, with
/// automatic reference-counted teardown when the last viewport detaches.
package actor WorkspaceRuntimeRegistry {
    private struct ActiveEntry {
        let runtime: WorkspaceRuntime
        var viewportIDs: Set<DomainWorkspaceViewportID>
    }

    package nonisolated let domainRegistry: DomainWorkspaceRuntimeRegistry
    private let makeFileContextStore: @Sendable () -> WorkspaceFileContextStore
    private let makeSearchService: @Sendable () -> WorkspaceSearchService
    private var activeByWorkspaceID: [UUID: ActiveEntry] = [:]
    private var workspaceIDByViewport: [DomainWorkspaceViewportID: UUID] = [:]
    private var viewportEpochs: [DomainWorkspaceViewportID: UInt64] = [:]
    private var nextRuntimeGeneration: UInt64 = 0

    package init(
        domainRegistry: DomainWorkspaceRuntimeRegistry = DomainWorkspaceRuntimeRegistry(),
        makeFileContextStore: @escaping @Sendable () -> WorkspaceFileContextStore,
        makeSearchService: @escaping @Sendable () -> WorkspaceSearchService = { WorkspaceSearchService() }
    ) {
        self.domainRegistry = domainRegistry
        self.makeFileContextStore = makeFileContextStore
        self.makeSearchService = makeSearchService
    }

    // MARK: - Lease Lifecycle

    /// Acquires (creating on first holder, reusing for subsequent holders) the shared
    /// `WorkspaceRuntime` for `workspaceID` and attaches `viewportID` to it.
    ///
    /// If `viewportID` was previously attached to a different workspace, that prior attachment
    /// is detached atomically and its `WorkspaceRuntime` is torn down if no holders remain.
    package func acquire(
        workspaceID: UUID,
        viewportID: DomainWorkspaceViewportID,
        contextID: UUID? = nil,
        rootPaths: [String] = []
    ) async -> WorkspaceRuntimeLease {
        viewportEpochs[viewportID, default: 0] &+= 1
        let epoch = viewportEpochs[viewportID] ?? 0

        var runtimeToTearDown: WorkspaceRuntime?
        if let previousWorkspaceID = workspaceIDByViewport[viewportID],
           previousWorkspaceID != workspaceID,
           var previousEntry = activeByWorkspaceID[previousWorkspaceID]
        {
            previousEntry.viewportIDs.remove(viewportID)
            if previousEntry.viewportIDs.isEmpty {
                activeByWorkspaceID.removeValue(forKey: previousWorkspaceID)
                runtimeToTearDown = previousEntry.runtime
            } else {
                activeByWorkspaceID[previousWorkspaceID] = previousEntry
            }
        }

        let runtime: WorkspaceRuntime
        if var existing = activeByWorkspaceID[workspaceID] {
            existing.viewportIDs.insert(viewportID)
            activeByWorkspaceID[workspaceID] = existing
            runtime = existing.runtime
        } else {
            nextRuntimeGeneration &+= 1
            let created = WorkspaceRuntime(
                workspaceID: workspaceID,
                lifecycleGeneration: nextRuntimeGeneration,
                fileContextStore: makeFileContextStore(),
                searchService: makeSearchService()
            )
            activeByWorkspaceID[workspaceID] = ActiveEntry(
                runtime: created,
                viewportIDs: [viewportID]
            )
            runtime = created
        }
        workspaceIDByViewport[viewportID] = workspaceID

        let receipt = await domainRegistry.attach(
            viewportID: viewportID,
            workspaceID: workspaceID,
            contextID: contextID,
            rootPaths: rootPaths
        )

        if let runtimeToTearDown {
            await runtimeToTearDown.tearDown()
        }

        // If a newer acquire or release superseded this viewport while suspended on domainRegistry,
        // re-sync domainRegistry to the latest viewport state so both registries never diverge.
        if viewportEpochs[viewportID] != epoch {
            if let currentWorkspaceID = workspaceIDByViewport[viewportID] {
                _ = await domainRegistry.attach(
                    viewportID: viewportID,
                    workspaceID: currentWorkspaceID,
                    contextID: nil,
                    rootPaths: []
                )
            } else {
                _ = await domainRegistry.detach(viewportID: viewportID)
            }
        }

        return WorkspaceRuntimeLease(
            viewportID: viewportID,
            workspaceID: workspaceID,
            runtime: runtime,
            receipt: receipt
        )
    }

    /// Detaches `viewportID` from its currently bound `WorkspaceRuntime`.
    /// When the last viewport detaches from a workspace, tears down its shared store and search service.
    @discardableResult
    package func release(viewportID: DomainWorkspaceViewportID) async -> Bool {
        viewportEpochs[viewportID, default: 0] &+= 1
        let epoch = viewportEpochs[viewportID] ?? 0
        guard let workspaceID = workspaceIDByViewport.removeValue(forKey: viewportID) else {
            _ = await domainRegistry.detach(viewportID: viewportID)
            return false
        }

        var runtimeToTearDown: WorkspaceRuntime?
        if var entry = activeByWorkspaceID[workspaceID] {
            entry.viewportIDs.remove(viewportID)
            if entry.viewportIDs.isEmpty {
                activeByWorkspaceID.removeValue(forKey: workspaceID)
                runtimeToTearDown = entry.runtime
            } else {
                activeByWorkspaceID[workspaceID] = entry
            }
        }

        _ = await domainRegistry.detach(viewportID: viewportID)
        if let runtimeToTearDown {
            await runtimeToTearDown.tearDown()
        }
        if viewportEpochs[viewportID] != epoch, let currentWorkspaceID = workspaceIDByViewport[viewportID] {
            _ = await domainRegistry.attach(
                viewportID: viewportID,
                workspaceID: currentWorkspaceID,
                contextID: nil,
                rootPaths: []
            )
        }
        return true
    }

    @discardableResult
    package func updateContext(
        viewportID: DomainWorkspaceViewportID,
        contextID: UUID?
    ) async -> Bool {
        await domainRegistry.updateContext(viewportID: viewportID, contextID: contextID)
    }

    @discardableResult
    package func updateRoots(
        workspaceID: UUID,
        rootPaths: [String]
    ) async -> Bool {
        await domainRegistry.updateRoots(workspaceID: workspaceID, rootPaths: rootPaths)
    }

    // MARK: - Queries

    package func runtime(for workspaceID: UUID) -> WorkspaceRuntime? {
        activeByWorkspaceID[workspaceID]?.runtime
    }

    package func runtime(for viewportID: DomainWorkspaceViewportID) -> WorkspaceRuntime? {
        guard let workspaceID = workspaceIDByViewport[viewportID] else { return nil }
        return activeByWorkspaceID[workspaceID]?.runtime
    }

    package func activeWorkspaceIDs() -> Set<UUID> {
        Set(activeByWorkspaceID.keys)
    }

    package func attachedViewportIDs(for workspaceID: UUID) -> Set<DomainWorkspaceViewportID> {
        activeByWorkspaceID[workspaceID]?.viewportIDs ?? []
    }

    package func attachedViewportCount(for workspaceID: UUID) -> Int {
        activeByWorkspaceID[workspaceID]?.viewportIDs.count ?? 0
    }

    /// Tears down every active workspace runtime (called during app/test runtime shutdown).
    package func shutdown() async {
        let runtimes = activeByWorkspaceID.values.map(\.runtime)
        activeByWorkspaceID.removeAll()
        workspaceIDByViewport.removeAll()
        await domainRegistry.shutdown()
        for runtime in runtimes {
            await runtime.tearDown()
        }
    }
}
