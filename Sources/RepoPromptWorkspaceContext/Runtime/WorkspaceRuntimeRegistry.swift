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
    private var mutationInProgress = false
    private var mutationWaiters: [CheckedContinuation<Void, Never>] = []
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

    /// Only the two registry mutations share this gate. File cleanup may suspend
    /// for much longer and must never replay a stale attachment when it finishes.
    private func beginMutation() async {
        guard mutationInProgress else {
            mutationInProgress = true
            return
        }
        await withCheckedContinuation { mutationWaiters.append($0) }
    }

    private func endMutation() {
        if mutationWaiters.isEmpty {
            mutationInProgress = false
        } else {
            mutationWaiters.removeFirst().resume()
        }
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
        await beginMutation()

        var runtimeToTearDown: WorkspaceRuntime?
        var runtimeToDetachViewport: WorkspaceRuntime?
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
                runtimeToDetachViewport = previousEntry.runtime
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

        endMutation()
        if let runtimeToDetachViewport {
            await runtimeToDetachViewport.detachViewport(viewportID)
        }
        if let runtimeToTearDown {
            await runtimeToTearDown.tearDown()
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
        await beginMutation()
        guard let workspaceID = workspaceIDByViewport.removeValue(forKey: viewportID) else {
            _ = await domainRegistry.detach(viewportID: viewportID)
            endMutation()
            return false
        }

        var runtimeToTearDown: WorkspaceRuntime?
        var runtimeToDetachViewport: WorkspaceRuntime?
        if var entry = activeByWorkspaceID[workspaceID] {
            entry.viewportIDs.remove(viewportID)
            if entry.viewportIDs.isEmpty {
                activeByWorkspaceID.removeValue(forKey: workspaceID)
                runtimeToTearDown = entry.runtime
            } else {
                activeByWorkspaceID[workspaceID] = entry
                runtimeToDetachViewport = entry.runtime
            }
        }

        _ = await domainRegistry.detach(viewportID: viewportID)
        endMutation()
        if let runtimeToDetachViewport {
            await runtimeToDetachViewport.detachViewport(viewportID)
        }
        if let runtimeToTearDown {
            await runtimeToTearDown.tearDown()
        }
        return true
    }

    @discardableResult
    package func updateContext(
        viewportID: DomainWorkspaceViewportID,
        contextID: UUID?
    ) async -> Bool {
        await beginMutation()
        defer { endMutation() }
        return await domainRegistry.updateContext(viewportID: viewportID, contextID: contextID)
    }

    @discardableResult
    package func updateRoots(
        workspaceID: UUID,
        rootPaths: [String]
    ) async -> Bool {
        await beginMutation()
        defer { endMutation() }
        return await domainRegistry.updateRoots(workspaceID: workspaceID, rootPaths: rootPaths)
    }

    /// Headless viewports have no window subscription. Fan out to each shared store once.
    package func applyCodeMapSettings(_ snapshot: GlobalSettingsStore.CodeMapSettingsSnapshot) async {
        let stores = activeByWorkspaceID.values.map(\.runtime.fileContextStore)
        for store in stores {
            await store.applyCodeMapSettings(snapshot)
        }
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
        await beginMutation()
        let runtimes = activeByWorkspaceID.values.map(\.runtime)
        activeByWorkspaceID.removeAll()
        workspaceIDByViewport.removeAll()
        await domainRegistry.shutdown()
        endMutation()
        for runtime in runtimes {
            await runtime.tearDown()
        }
    }
}

package extension WorkspaceFileContextStore {
    func applyCodeMapSettings(_ snapshot: GlobalSettingsStore.CodeMapSettingsSnapshot) async {
        await setNonGitCodeMapsEnabled(snapshot.nonGitCodeMapsEnabled, settingsRevision: snapshot.nonGitSettingRevision)
        await setCodeMapsGloballyDisabled(snapshot.codeMapsGloballyDisabled, settingsRevision: snapshot.globalSettingRevision)
    }
}
