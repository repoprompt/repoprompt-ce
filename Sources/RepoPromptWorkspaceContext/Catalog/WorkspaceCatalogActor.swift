import Foundation
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptWorkspaceCore

/// Ignore-rule configuration owned per root by `WorkspaceCatalogActor`.
package struct CatalogIgnoreSettings: Equatable {
    package let respectRepoIgnore: Bool
    package let respectCursorignore: Bool
    package let skipSymlinks: Bool
    package let enableHierarchicalIgnores: Bool

    package init(
        respectRepoIgnore: Bool,
        respectCursorignore: Bool,
        skipSymlinks: Bool,
        enableHierarchicalIgnores: Bool
    ) {
        self.respectRepoIgnore = respectRepoIgnore
        self.respectCursorignore = respectCursorignore
        self.skipSymlinks = skipSymlinks
        self.enableHierarchicalIgnores = enableHierarchicalIgnores
    }
}

/// Origin of a published `CatalogSnapshot`.
package enum CatalogSnapshotSource: Equatable {
    case initialLoad
    case debouncedEvents
    case diskReconciliation
    case ignoreSettingsRefresh
    case externalSync
}

/// Execution priority for `WorkspaceCatalogActor` work.
/// Explicit foreground demand preserves caller priority; background/debounced work runs at `.utility`.
package enum CatalogOperationPriority: Equatable {
    case demand
    case background

    var detachedTaskPriority: TaskPriority {
        switch self {
        case .demand: Task.currentPriority
        case .background: .utility
        }
    }
}

/// Immutable, generation-numbered catalog snapshot published by `WorkspaceCatalogActor`.
package struct CatalogSnapshot: Equatable {
    package let rootID: UUID
    package let rootLifetimeID: UUID
    package let generation: UInt64
    package let root: WorkspaceRootRecord
    package let ignoreSettings: CatalogIgnoreSettings
    package let relativeFolderPaths: [String]
    package let relativeFilePaths: [String]
    package let deltas: [FileSystemDelta]
    package let requiresFullResync: Bool
    package let source: CatalogSnapshotSource

    package init(
        rootID: UUID,
        rootLifetimeID: UUID,
        generation: UInt64,
        root: WorkspaceRootRecord,
        ignoreSettings: CatalogIgnoreSettings,
        relativeFolderPaths: [String],
        relativeFilePaths: [String],
        deltas: [FileSystemDelta],
        requiresFullResync: Bool,
        source: CatalogSnapshotSource
    ) {
        self.rootID = rootID
        self.rootLifetimeID = rootLifetimeID
        self.generation = generation
        self.root = root
        self.ignoreSettings = ignoreSettings
        self.relativeFolderPaths = relativeFolderPaths
        self.relativeFilePaths = relativeFilePaths
        self.deltas = deltas
        self.requiresFullResync = requiresFullResync
        self.source = source
    }
}

/// Single folder-scan batch output consumed by `WorkspaceCatalogActor`.
package struct CatalogFolderScanBatch: Equatable {
    package let deltas: [FileSystemDelta]
    package let scannedFolders: Set<String>

    package init(deltas: [FileSystemDelta], scannedFolders: Set<String>) {
        self.deltas = deltas
        self.scannedFolders = scannedFolders
    }
}

/// Outcome of an off-mailbox disk catalog reconciliation executed by `WorkspaceCatalogActor`.
package enum CatalogRescanOutcome: Equatable {
    case published(snapshot: CatalogSnapshot, accumulatedDeltas: [FileSystemDelta])
    case unchanged(snapshot: CatalogSnapshot)
    case stale
    case failed(accumulatedDeltas: [FileSystemDelta])

    package var succeeded: Bool {
        switch self {
        case .published, .unchanged: true
        case .stale, .failed: false
        }
    }

    package var deltas: [FileSystemDelta] {
        switch self {
        case let .published(_, deltas): deltas
        case .unchanged, .stale: []
        case let .failed(deltas): deltas
        }
    }

    package var snapshot: CatalogSnapshot? {
        switch self {
        case let .published(snapshot, _), let .unchanged(snapshot): snapshot
        case .stale, .failed: nil
        }
    }
}

/// Result of refreshing ignore rules through `WorkspaceCatalogActor`.
package struct CatalogIgnoreRefreshResult: Equatable {
    package let ignoreRulesChanged: Bool
    package let snapshot: CatalogSnapshot?

    package init(ignoreRulesChanged: Bool, snapshot: CatalogSnapshot?) {
        self.ignoreRulesChanged = ignoreRulesChanged
        self.snapshot = snapshot
    }
}

/// Dedicated actor owning root path catalog tracking, ignore-rule settings, FSEvents delta debouncing,
/// off-mailbox disk reconciliation, and immutable generation-numbered `CatalogSnapshot` publication.
///
/// Heavy folder scanning and ignore-rule refreshes execute off `WorkspaceFileContextStore`'s mailbox
/// (and off `WorkspaceCatalogActor`'s own mailbox via detached tasks) so reads, searches, and
/// snapshot lookups remain non-blocking while rescans or debounce bursts are in flight.
package actor WorkspaceCatalogActor {
    /// Trailing-edge debounce waiter invoked before flushing buffered FSEvents for `(rootID, debounceSequence)`.
    package typealias DebounceWaiter = @Sendable (UUID, UInt64) async throws -> Void

    /// Off-actor folder scan executor invoked per reconciliation batch.
    package typealias FolderScanExecutor = @Sendable (FileSystemService, [String]) async throws -> CatalogFolderScanBatch

    package static let defaultDebounceNanoseconds: UInt64 = 50_000_000

    #if DEBUG
        package struct DebugSnapshot: Equatable {
            package let registeredRootCount: Int
            package let generation: UInt64?
            package let pendingDebouncedEventCount: Int
            package let hasActiveDebounceTask: Bool
            package let activeRescanCount: Int
            package let debounceFlushCount: Int
            package let debounceCancellationCount: Int
            package let supersededRescanCount: Int
            package let publishedSnapshotCount: Int
        }
    #endif

    private struct RootCatalogEntry {
        let root: WorkspaceRootRecord
        let lifetimeID: UUID
        let service: FileSystemService
        var ignoreSettings: CatalogIgnoreSettings
        var folderPaths: Set<String>
        var filePaths: Set<String>
        var generation: UInt64
        var latestSnapshot: CatalogSnapshot
        var pendingDebouncedDeltas: [FileSystemDelta] = []
        var pendingDebouncedRequiresFullResync = false
        var debounceSequence: UInt64 = 0
        var debounceTask: Task<Void, Never>?
        var nextRescanSequence: UInt64 = 0
        var latestCommittedRescanSequence: UInt64 = 0
        var activeRescanCancellers: [UUID: @Sendable () -> Void] = [:]
    }

    private struct SnapshotSubscription {
        let rootID: UUID?
        let continuation: AsyncStream<CatalogSnapshot>.Continuation
    }

    private var rootsByID: [UUID: RootCatalogEntry] = [:]
    private var subscriptions: [UUID: SnapshotSubscription] = [:]
    private let debounceWaiter: DebounceWaiter
    private let folderScanExecutor: FolderScanExecutor

    #if DEBUG
        private var debounceFlushCount = 0
        private var debounceCancellationCount = 0
        private var supersededRescanCount = 0
        private var publishedSnapshotCount = 0
    #endif

    package init(
        debounceNanoseconds: UInt64 = WorkspaceCatalogActor.defaultDebounceNanoseconds,
        debounceWaiter: DebounceWaiter? = nil,
        folderScanExecutor: FolderScanExecutor? = nil
    ) {
        self.debounceWaiter = debounceWaiter ?? { _, _ in
            try await Task.sleep(nanoseconds: debounceNanoseconds)
        }
        self.folderScanExecutor = folderScanExecutor ?? { service, folders in
            let result = try await service.scanFoldersInParallel(folders)
            return CatalogFolderScanBatch(deltas: result.deltas, scannedFolders: result.scannedFolders)
        }
    }

    deinit {
        for entry in rootsByID.values {
            entry.debounceTask?.cancel()
            for cancel in entry.activeRescanCancellers.values {
                cancel()
            }
        }
        for subscription in subscriptions.values {
            subscription.continuation.finish()
        }
    }

    /// Registers (or replaces on lifetime change) a loaded root and publishes its generation-1 `CatalogSnapshot`.
    @discardableResult
    package func registerRoot(
        root: WorkspaceRootRecord,
        lifetimeID: UUID,
        service: FileSystemService,
        ignoreSettings: CatalogIgnoreSettings,
        folderPaths: Set<String>,
        filePaths: Set<String>
    ) -> CatalogSnapshot {
        if let existing = rootsByID[root.id], existing.lifetimeID == lifetimeID {
            return existing.latestSnapshot
        }
        if let previous = rootsByID.removeValue(forKey: root.id) {
            cancelTasks(for: previous)
        }
        let normalizedFolders = normalizeRelativePaths(folderPaths)
        let normalizedFiles = normalizeRelativePaths(filePaths)
        let snapshot = CatalogSnapshot(
            rootID: root.id,
            rootLifetimeID: lifetimeID,
            generation: 1,
            root: root,
            ignoreSettings: ignoreSettings,
            relativeFolderPaths: normalizedFolders.sorted(),
            relativeFilePaths: normalizedFiles.sorted(),
            deltas: [],
            requiresFullResync: false,
            source: .initialLoad
        )
        rootsByID[root.id] = RootCatalogEntry(
            root: root,
            lifetimeID: lifetimeID,
            service: service,
            ignoreSettings: ignoreSettings,
            folderPaths: normalizedFolders,
            filePaths: normalizedFiles,
            generation: 1,
            latestSnapshot: snapshot
        )
        publish(snapshot)
        return snapshot
    }

    /// Synchronizes path membership for an already-registered root lifetime without regressing generation.
    @discardableResult
    package func syncCatalogPaths(
        rootID: UUID,
        expectedLifetimeID: UUID,
        folderPaths: Set<String>,
        filePaths: Set<String>
    ) -> CatalogSnapshot? {
        guard var entry = rootsByID[rootID], entry.lifetimeID == expectedLifetimeID else {
            return nil
        }
        let normalizedFolders = normalizeRelativePaths(folderPaths)
        let normalizedFiles = normalizeRelativePaths(filePaths)
        guard entry.folderPaths != normalizedFolders || entry.filePaths != normalizedFiles else {
            return entry.latestSnapshot
        }
        entry.folderPaths = normalizedFolders
        entry.filePaths = normalizedFiles
        entry.generation &+= 1
        let snapshot = makeSnapshot(
            from: entry,
            deltas: [],
            requiresFullResync: false,
            source: .externalSync
        )
        entry.latestSnapshot = snapshot
        rootsByID[rootID] = entry
        publish(snapshot)
        return snapshot
    }

    /// Unregisters a root and cancels any pending debounce or rescan tasks belonging to it.
    package func unregisterRoot(id rootID: UUID, expectedLifetimeID: UUID? = nil) {
        guard let entry = rootsByID[rootID] else { return }
        if let expectedLifetimeID, entry.lifetimeID != expectedLifetimeID {
            return
        }
        rootsByID.removeValue(forKey: rootID)
        cancelTasks(for: entry)
    }

    /// Returns the latest immutable `CatalogSnapshot` for a registered root.
    package func latestSnapshot(forRootID rootID: UUID) -> CatalogSnapshot? {
        rootsByID[rootID]?.latestSnapshot
    }

    /// Subscribes to immutable `CatalogSnapshot` publications (optionally filtered to a single root).
    package func snapshots(forRootID rootID: UUID? = nil) -> AsyncStream<CatalogSnapshot> {
        let subscriptionID = UUID()
        return AsyncStream { continuation in
            subscriptions[subscriptionID] = SnapshotSubscription(
                rootID: rootID,
                continuation: continuation
            )
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscription(id: subscriptionID) }
            }
        }
    }

    /// Enqueues a burst of raw FSEvents/file-system deltas for trailing-edge debouncing.
    ///
    /// Each call cancels any prior pending debounce timer for the root and schedules a fresh
    /// `.utility` debounce wait so a rapid burst coalesces into a single `CatalogSnapshot`.
    @discardableResult
    package func enqueueFileSystemEvents(
        _ deltas: [FileSystemDelta],
        forRootID rootID: UUID,
        expectedLifetimeID: UUID? = nil,
        requiresFullResync: Bool = false
    ) -> UInt64? {
        guard var entry = rootsByID[rootID] else { return nil }
        if let expectedLifetimeID, entry.lifetimeID != expectedLifetimeID {
            return nil
        }
        guard !deltas.isEmpty || requiresFullResync else { return entry.debounceSequence }

        entry.pendingDebouncedDeltas.append(contentsOf: deltas)
        if requiresFullResync {
            entry.pendingDebouncedRequiresFullResync = true
        }
        if let previousTask = entry.debounceTask {
            previousTask.cancel()
            #if DEBUG
                debounceCancellationCount += 1
            #endif
        }
        entry.debounceSequence &+= 1
        let sequence = entry.debounceSequence
        let lifetimeID = entry.lifetimeID
        let waiter = debounceWaiter
        entry.debounceTask = Task.detached(priority: .utility) { [weak self] in
            do {
                try await waiter(rootID, sequence)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.finishDebouncedFlushIfCurrent(
                rootID: rootID,
                expectedLifetimeID: lifetimeID,
                expectedSequence: sequence
            )
        }
        rootsByID[rootID] = entry
        return sequence
    }

    /// Immediately coalesces and publishes any buffered FSEvents for a root, cancelling any pending debounce timer.
    @discardableResult
    package func flushDebouncedEvents(
        forRootID rootID: UUID,
        expectedLifetimeID: UUID? = nil
    ) -> CatalogSnapshot? {
        guard var entry = rootsByID[rootID] else { return nil }
        if let expectedLifetimeID, entry.lifetimeID != expectedLifetimeID {
            return nil
        }
        if let task = entry.debounceTask {
            task.cancel()
            entry.debounceTask = nil
            #if DEBUG
                debounceCancellationCount += 1
            #endif
        }
        guard !entry.pendingDebouncedDeltas.isEmpty || entry.pendingDebouncedRequiresFullResync else {
            rootsByID[rootID] = entry
            return entry.latestSnapshot
        }
        let rawDeltas = entry.pendingDebouncedDeltas
        let requiresFullResync = entry.pendingDebouncedRequiresFullResync
        entry.pendingDebouncedDeltas.removeAll(keepingCapacity: false)
        entry.pendingDebouncedRequiresFullResync = false
        entry.debounceSequence &+= 1
        let snapshot = commitDeltasLocked(
            rawDeltas,
            requiresFullResync: requiresFullResync,
            source: .debouncedEvents,
            entry: &entry
        )
        rootsByID[rootID] = entry
        #if DEBUG
            debounceFlushCount += 1
        #endif
        if let snapshot {
            publish(snapshot)
            return snapshot
        }
        return entry.latestSnapshot
    }

    /// Updates ignore-rule configuration on the root's `FileSystemService` off the store's mailbox
    /// and publishes a new `CatalogSnapshot` generation when ignore settings or rules change.
    package func refreshIgnoreSettings(
        rootID: UUID,
        expectedLifetimeID: UUID,
        settings: CatalogIgnoreSettings,
        priority: CatalogOperationPriority = .demand
    ) async throws -> CatalogIgnoreRefreshResult {
        guard let entry = rootsByID[rootID], entry.lifetimeID == expectedLifetimeID else {
            return CatalogIgnoreRefreshResult(ignoreRulesChanged: false, snapshot: nil)
        }
        let service = entry.service
        let previousSettings = entry.ignoreSettings
        let taskPriority = priority.detachedTaskPriority
        let workTask = Task.detached(priority: taskPriority) {
            if priority == .background {
                let lease = try await HostResourceBudget.shared.acquire(.cpu, background: true)
                defer { Task { await lease.release() } }
                return try await Self.applyIgnoreSettings(settings, to: service)
            }
            return try await Self.applyIgnoreSettings(settings, to: service)
        }
        let ignoreRulesChanged: Bool = try await withTaskCancellationHandler {
            try await workTask.value
        } onCancel: {
            workTask.cancel()
        }

        guard var currentEntry = rootsByID[rootID], currentEntry.lifetimeID == expectedLifetimeID else {
            return CatalogIgnoreRefreshResult(ignoreRulesChanged: ignoreRulesChanged, snapshot: nil)
        }
        guard ignoreRulesChanged || previousSettings != settings else {
            return CatalogIgnoreRefreshResult(ignoreRulesChanged: false, snapshot: currentEntry.latestSnapshot)
        }
        currentEntry.ignoreSettings = settings
        currentEntry.generation &+= 1
        let snapshot = makeSnapshot(
            from: currentEntry,
            deltas: [],
            requiresFullResync: ignoreRulesChanged,
            source: .ignoreSettingsRefresh
        )
        currentEntry.latestSnapshot = snapshot
        rootsByID[rootID] = currentEntry
        publish(snapshot)
        return CatalogIgnoreRefreshResult(ignoreRulesChanged: ignoreRulesChanged, snapshot: snapshot)
    }

    /// Reconciles a root's discoverable folder tree against disk off both `WorkspaceFileContextStore`
    /// and `WorkspaceCatalogActor`'s mailboxes, publishing immutable generation-numbered `CatalogSnapshot`s.
    ///
    /// If a newer rescan commits before an earlier overlapping rescan finishes, or if the root is
    /// unloaded/replaced in flight, the stale rescan is discarded without regressing `latestSnapshot`.
    package func reconcileRootWithDisk(
        rootID: UUID,
        expectedLifetimeID: UUID,
        folderPathsOverride: Set<String>? = nil,
        priority: CatalogOperationPriority = .demand,
        onBatchPublished: (@Sendable (CatalogSnapshot) async -> Void)? = nil
    ) async -> CatalogRescanOutcome {
        guard var entry = rootsByID[rootID], entry.lifetimeID == expectedLifetimeID else {
            return .stale
        }
        let folderPaths: Set<String> = if let folderPathsOverride {
            normalizeRelativePaths(folderPathsOverride)
        } else {
            entry.folderPaths
        }
        guard !folderPaths.isEmpty else {
            return .unchanged(snapshot: entry.latestSnapshot)
        }

        entry.nextRescanSequence &+= 1
        let rescanSequence = entry.nextRescanSequence
        let service = entry.service
        let rootPath = entry.root.standardizedFullPath
        let scanExecutor = folderScanExecutor
        let rescanID = UUID()
        rootsByID[rootID] = entry

        var remaining = folderPaths.sorted()
        var accumulatedDeltas: [FileSystemDelta] = []
        var latestPublishedSnapshot: CatalogSnapshot?
        let taskPriority = priority.detachedTaskPriority

        defer {
            if var current = rootsByID[rootID], current.lifetimeID == expectedLifetimeID {
                current.activeRescanCancellers.removeValue(forKey: rescanID)
                rootsByID[rootID] = current
            }
        }

        do {
            while !remaining.isEmpty {
                try Task.checkCancellation()
                let batchFolders = remaining
                let batchTask = Task.detached(priority: taskPriority) { () throws -> CatalogFolderScanBatch in
                    if priority == .background {
                        let lease = try await HostResourceBudget.shared.acquire(.cpu, background: true)
                        defer { Task { await lease.release() } }
                        return try await scanExecutor(service, batchFolders)
                    }
                    return try await scanExecutor(service, batchFolders)
                }
                if var current = rootsByID[rootID], current.lifetimeID == expectedLifetimeID {
                    current.activeRescanCancellers[rescanID] = { batchTask.cancel() }
                    rootsByID[rootID] = current
                }
                let result = try await withTaskCancellationHandler {
                    try await batchTask.value
                } onCancel: {
                    batchTask.cancel()
                }

                guard !result.scannedFolders.isEmpty else {
                    return .failed(accumulatedDeltas: accumulatedDeltas)
                }
                guard var currentEntry = rootsByID[rootID],
                      currentEntry.lifetimeID == expectedLifetimeID,
                      currentEntry.root.standardizedFullPath == rootPath
                else {
                    return .stale
                }
                guard rescanSequence >= currentEntry.latestCommittedRescanSequence else {
                    #if DEBUG
                        supersededRescanCount += 1
                    #endif
                    return .stale
                }

                if !result.deltas.isEmpty {
                    let snapshot = commitDeltasLocked(
                        result.deltas,
                        requiresFullResync: false,
                        source: .diskReconciliation,
                        entry: &currentEntry
                    )
                    currentEntry.latestCommittedRescanSequence = max(
                        currentEntry.latestCommittedRescanSequence,
                        rescanSequence
                    )
                    rootsByID[rootID] = currentEntry
                    accumulatedDeltas.append(contentsOf: result.deltas)
                    if let snapshot {
                        latestPublishedSnapshot = snapshot
                        publish(snapshot)
                        if let onBatchPublished {
                            await onBatchPublished(snapshot)
                        }
                    }
                } else {
                    currentEntry.latestCommittedRescanSequence = max(
                        currentEntry.latestCommittedRescanSequence,
                        rescanSequence
                    )
                    rootsByID[rootID] = currentEntry
                }

                remaining.removeAll { result.scannedFolders.contains($0) }
                guard let postBatchEntry = rootsByID[rootID],
                      postBatchEntry.lifetimeID == expectedLifetimeID
                else {
                    return .stale
                }
                guard rescanSequence >= postBatchEntry.latestCommittedRescanSequence else {
                    #if DEBUG
                        supersededRescanCount += 1
                    #endif
                    return .stale
                }
            }
        } catch {
            return .failed(accumulatedDeltas: accumulatedDeltas)
        }

        guard !Task.isCancelled,
              let finalEntry = rootsByID[rootID],
              finalEntry.lifetimeID == expectedLifetimeID,
              finalEntry.root.standardizedFullPath == rootPath
        else {
            return .stale
        }
        guard rescanSequence >= finalEntry.latestCommittedRescanSequence else {
            #if DEBUG
                supersededRescanCount += 1
            #endif
            return .stale
        }
        if let latestPublishedSnapshot {
            return .published(snapshot: latestPublishedSnapshot, accumulatedDeltas: accumulatedDeltas)
        }
        return .unchanged(snapshot: finalEntry.latestSnapshot)
    }

    #if DEBUG
        package func debugSnapshot(forRootID rootID: UUID) -> DebugSnapshot {
            let entry = rootsByID[rootID]
            return DebugSnapshot(
                registeredRootCount: rootsByID.count,
                generation: entry?.generation,
                pendingDebouncedEventCount: entry?.pendingDebouncedDeltas.count ?? 0,
                hasActiveDebounceTask: entry?.debounceTask != nil,
                activeRescanCount: entry?.activeRescanCancellers.count ?? 0,
                debounceFlushCount: debounceFlushCount,
                debounceCancellationCount: debounceCancellationCount,
                supersededRescanCount: supersededRescanCount,
                publishedSnapshotCount: publishedSnapshotCount
            )
        }
    #endif

    // MARK: - Private Helpers

    private static func applyIgnoreSettings(
        _ settings: CatalogIgnoreSettings,
        to service: FileSystemService
    ) async throws -> Bool {
        try await service.updateRespectRepoIgnore(settings.respectRepoIgnore)
        try await service.updateRespectCursorignore(settings.respectCursorignore)
        await service.updateSkipSymlinks(settings.skipSymlinks)
        await service.updateEnableHierarchicalIgnores(settings.enableHierarchicalIgnores)
        try await service.refreshIgnoreRules()
        return await service.takePendingIgnoreRulesChange() != nil
    }

    private func finishDebouncedFlushIfCurrent(
        rootID: UUID,
        expectedLifetimeID: UUID,
        expectedSequence: UInt64
    ) {
        guard var entry = rootsByID[rootID],
              entry.lifetimeID == expectedLifetimeID,
              entry.debounceSequence == expectedSequence
        else {
            return
        }
        entry.debounceTask = nil
        let rawDeltas = entry.pendingDebouncedDeltas
        let requiresFullResync = entry.pendingDebouncedRequiresFullResync
        entry.pendingDebouncedDeltas.removeAll(keepingCapacity: false)
        entry.pendingDebouncedRequiresFullResync = false
        guard !rawDeltas.isEmpty || requiresFullResync else {
            rootsByID[rootID] = entry
            return
        }
        let snapshot = commitDeltasLocked(
            rawDeltas,
            requiresFullResync: requiresFullResync,
            source: .debouncedEvents,
            entry: &entry
        )
        rootsByID[rootID] = entry
        #if DEBUG
            debounceFlushCount += 1
        #endif
        if let snapshot {
            publish(snapshot)
        }
    }

    private func commitDeltasLocked(
        _ rawDeltas: [FileSystemDelta],
        requiresFullResync: Bool,
        source: CatalogSnapshotSource,
        entry: inout RootCatalogEntry
    ) -> CatalogSnapshot? {
        let coalesced = FileSystemDeltaCoalescer.coalesce(
            rawDeltas,
            inRoot: entry.root.standardizedFullPath
        )
        guard !coalesced.isEmpty || requiresFullResync else {
            return nil
        }

        for delta in coalesced {
            switch delta {
            case let .fileAdded(rawPath):
                let relative = normalizeRelativePath(rawPath)
                guard !relative.isEmpty else { continue }
                entry.filePaths.insert(relative)
                insertAncestorFolders(for: relative, into: &entry.folderPaths)
            case let .fileRemoved(rawPath):
                let relative = normalizeRelativePath(rawPath)
                entry.filePaths.remove(relative)
            case let .folderAdded(rawPath):
                let relative = normalizeRelativePath(rawPath)
                entry.folderPaths.insert(relative)
                insertAncestorFolders(for: relative, into: &entry.folderPaths)
            case let .folderRemoved(rawPath):
                let relative = normalizeRelativePath(rawPath)
                if relative.isEmpty { continue }
                let prefix = relative + "/"
                entry.folderPaths = entry.folderPaths.filter { $0 != relative && !$0.hasPrefix(prefix) }
                entry.filePaths = entry.filePaths.filter { !$0.hasPrefix(prefix) }
            case .fileModified, .folderModified:
                break
            }
        }

        entry.generation &+= 1
        let snapshot = makeSnapshot(
            from: entry,
            deltas: coalesced,
            requiresFullResync: requiresFullResync,
            source: source
        )
        entry.latestSnapshot = snapshot
        return snapshot
    }

    private func makeSnapshot(
        from entry: RootCatalogEntry,
        deltas: [FileSystemDelta],
        requiresFullResync: Bool,
        source: CatalogSnapshotSource
    ) -> CatalogSnapshot {
        CatalogSnapshot(
            rootID: entry.root.id,
            rootLifetimeID: entry.lifetimeID,
            generation: entry.generation,
            root: entry.root,
            ignoreSettings: entry.ignoreSettings,
            relativeFolderPaths: entry.folderPaths.sorted(),
            relativeFilePaths: entry.filePaths.sorted(),
            deltas: deltas,
            requiresFullResync: requiresFullResync,
            source: source
        )
    }

    private func publish(_ snapshot: CatalogSnapshot) {
        #if DEBUG
            publishedSnapshotCount += 1
        #endif
        for subscription in subscriptions.values {
            if let filterRootID = subscription.rootID, filterRootID != snapshot.rootID {
                continue
            }
            subscription.continuation.yield(snapshot)
        }
    }

    private func removeSubscription(id: UUID) {
        subscriptions.removeValue(forKey: id)
    }

    private func cancelTasks(for entry: RootCatalogEntry) {
        entry.debounceTask?.cancel()
        for cancel in entry.activeRescanCancellers.values {
            cancel()
        }
    }

    private func normalizeRelativePaths(_ paths: Set<String>) -> Set<String> {
        var result = Set<String>()
        result.reserveCapacity(paths.count)
        for path in paths {
            result.insert(normalizeRelativePath(path))
        }
        return result
    }

    private func normalizeRelativePath(_ rawPath: String) -> String {
        let normalized = StandardizedPath.relative(rawPath)
        return normalized == "." ? "" : normalized
    }

    private func insertAncestorFolders(for relativePath: String, into folderPaths: inout Set<String>) {
        folderPaths.insert("")
        var parent = (relativePath as NSString).deletingLastPathComponent
        while !parent.isEmpty, parent != "." {
            folderPaths.insert(parent)
            parent = (parent as NSString).deletingLastPathComponent
        }
    }
}
