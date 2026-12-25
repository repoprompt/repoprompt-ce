import Foundation
import Observation
import RepoPromptDomainRuntime
import RepoPromptWorkspaceCore

/// Process-owned, lightweight workspace catalog store backed by `DomainWorkspaceStore`.
///
/// Serves workspace metadata (name, roots, color, recency, visibility, saved/temporary membership)
/// from `DomainWorkspaceCatalogEntry` records and the `workspace-catalog-cache.json` sidecar
/// without decoding monolithic compose-tab/prompt/selection documents.
///
/// One store instance is shared across all windows bound to the same `MCPDomainRuntime`.
@MainActor
@Observable
final class WorkspaceCatalogStore {
    private(set) var entries: [DomainWorkspaceCatalogEntry] = []
    private(set) var entriesByID: [UUID: DomainWorkspaceCatalogEntry] = [:]
    private(set) var unavailableWorkspaceIDs: Set<UUID> = []
    private(set) var catalogRevision: UInt64 = 0
    private(set) var publicationSequence: UInt64 = 0
    private(set) var health: DomainAuthorityHealth = .writable
    private(set) var isLoaded = false
    private(set) var isBootstrapped = false

    private struct CachedDecodedWorkspace {
        let contentDigest: String
        let fileURL: URL
        let revisions: DomainRevisionState
        let decodedByteCost: Int
        let model: WorkspaceModel
    }

    @ObservationIgnored private let store: DomainWorkspaceStore
    @ObservationIgnored private var subscriptionTask: Task<Void, Never>?
    @ObservationIgnored private var loadedWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var lastAppliedSequence: UInt64 = 0
    @ObservationIgnored private var activeRunID: UUID?
    /// Process-wide canonical `WorkspaceModel` decode cache keyed by workspace ID + exact
    /// `(contentDigest, fileURL)`. Shared across all windows bound to this runtime so opening
    /// additional windows never re-decodes unchanged `workspace.json` documents. Bounded by
    /// decoded heap cost and entry count, and invalidated immediately when publications supersede
    /// a workspace's revision or location.
    @ObservationIgnored private var decodedModelsByID: [UUID: CachedDecodedWorkspace] = [:]
    @ObservationIgnored private var decodedModelOrder: [UUID] = [] // oldest first (LRU)
    @ObservationIgnored private var cachedDecodedModelBytes = 0
    @ObservationIgnored private var decodedModelEntryLimit = 64
    @ObservationIgnored private var decodedModelByteLimit = 32 * 1024 * 1024

    #if DEBUG
        @ObservationIgnored private(set) var decodedCacheHitsForTesting: Int = 0
        @ObservationIgnored private(set) var decodedCacheMissesForTesting: Int = 0

        func resetDecodedCacheMetricsForTesting() {
            decodedCacheHitsForTesting = 0
            decodedCacheMissesForTesting = 0
        }

        func decodedCacheStatsForTesting() -> (entries: Int, orderCount: Int, decodedBytes: Int) {
            (decodedModelsByID.count, decodedModelOrder.count, cachedDecodedModelBytes)
        }

        func decodedCacheLimitsForTesting() -> (maxEntries: Int, maxDecodedBytes: Int) {
            (decodedModelEntryLimit, decodedModelByteLimit)
        }

        func setDecodedCacheLimitsForTesting(maxEntries: Int, maxDecodedBytes: Int) {
            decodedModelEntryLimit = maxEntries
            decodedModelByteLimit = maxDecodedBytes
            evictDecodedModelsIfNeeded()
        }
    #endif

    init(store: DomainWorkspaceStore) {
        self.store = store
    }

    deinit {
        subscriptionTask?.cancel()
    }

    // MARK: - Lifecycle

    func start() {
        guard subscriptionTask == nil else { return }
        let runID = UUID()
        activeRunID = runID
        subscriptionTask = Task { @MainActor [weak self, store] in
            let subscription = await store.catalogSummarySubscription()
            guard let self, activeRunID == runID, !Task.isCancelled else { return }
            apply(subscription.snapshot)
            finishLoadedWaiters()

            for await event in subscription.events {
                guard activeRunID == runID, !Task.isCancelled else { return }
                await consume(event, runID: runID)
            }
        }
    }

    func stop() {
        activeRunID = nil
        subscriptionTask?.cancel()
        subscriptionTask = nil
        evictDecodedModels()
        finishLoadedWaiters()
    }

    func awaitLoaded() async {
        start()
        guard !isLoaded, !Task.isCancelled else { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !isLoaded, !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                loadedWaiters[waiterID] = continuation
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.loadedWaiters.removeValue(forKey: waiterID)?.resume()
            }
        }
    }

    func refresh() async {
        let summary = isBootstrapped
            ? await store.catalogSummarySnapshot()
            : await store.fastCatalogSummarySnapshot()
        apply(summary)
        finishLoadedWaiters()
    }

    func reloadExternalChanges() async {
        _ = await store.reloadExternalChanges()
        let summary = await store.catalogSummarySnapshot()
        apply(summary)
        finishLoadedWaiters()
    }

    // MARK: - Lightweight Queries

    func entry(id: UUID) -> DomainWorkspaceCatalogEntry? {
        entriesByID[id]
    }

    func menuEntries(query: WorkspaceMenuQuery = .init()) -> [DomainWorkspaceCatalogEntry] {
        WorkspaceMenuPolicy.items(in: entries, query: query)
    }

    func chooserEntries(for query: WorkspaceChooserQuery) -> [DomainWorkspaceCatalogEntry] {
        Self.chooserEntries(for: query, in: entries)
    }

    static func chooserEntries(
        for query: WorkspaceChooserQuery, in entries: [DomainWorkspaceCatalogEntry]
    ) -> [DomainWorkspaceCatalogEntry] {
        let rows = query.candidates(in: entries)
        if case let .compact(maxRecent) = query { return Array(rows.prefix(maxRecent)) }
        return rows
    }

    /// Presentation only. Do not project an unmigrated legacy index or a partial
    /// catalog as a successful load. Probe folder availability before limiting recents.
    func initialChooserEntries() async -> [DomainWorkspaceCatalogEntry]? {
        await awaitLoaded()
        guard isLoaded, health.acceptsMutations, unavailableWorkspaceIDs.isEmpty,
              isBootstrapped || catalogRevision > 0, !Task.isCancelled else { return nil }
        let snapshot = entries
        let candidates = snapshot.filter { !$0.isSystemWorkspace && !$0.isHiddenInMenus && $0.health.acceptsMutations }
        let targets = candidates.map { WorkspaceOpeningAvailability.Target(folders: $0.loadableRepoPaths) }
        let required = Set(targets.filter(\.requiresFolder))
        var evidence: [WorkspaceOpeningAvailability.Target: WorkspaceOpeningAvailability] = [:]
        if !required.isEmpty {
            guard let checked = try? await WorkspaceOpeningAvailability.inspect(required) else { return nil }
            evidence = checked
        }
        guard !Task.isCancelled, snapshot == entries, health.acceptsMutations, unavailableWorkspaceIDs.isEmpty else { return nil }
        return zip(candidates, targets).compactMap { entry, target in
            !target.requiresFolder || evidence[target] == .available ? entry : nil
        }
    }

    // MARK: - Shared Canonical Decode Cache

    /// Returns a process-shared canonical `WorkspaceModel` only when both `contentDigest` and
    /// `fileURL` match exactly. Local per-window drafts are never stored here.
    func cachedDecodedModel(
        workspaceID: UUID,
        contentDigest: String,
        fileURL: URL
    ) -> WorkspaceModel? {
        guard let cached = decodedModelsByID[workspaceID],
              cached.contentDigest == contentDigest,
              cached.fileURL == fileURL
        else {
            #if DEBUG
                decodedCacheMissesForTesting += 1
            #endif
            return nil
        }
        decodedModelOrder.removeAll { $0 == workspaceID }
        decodedModelOrder.append(workspaceID)
        #if DEBUG
            decodedCacheHitsForTesting += 1
        #endif
        return cached.model
    }

    func storeDecodedModels(
        _ models: [UUID: WorkspaceModel],
        for records: [DomainWorkspaceSnapshot]
    ) {
        for record in records {
            let id = record.document.workspaceID
            guard let model = models[id] else { continue }
            if let entry = entriesByID[id],
               entry.revisions.workingRevision > record.revisions.workingRevision
               || entry.revisions.savedRevision > record.revisions.savedRevision
            {
                continue
            }
            let decodedByteCost = WorkspaceFileDecodeCache.estimatedDecodedHeapBytes(
                for: model,
                inputByteCount: record.document.documentBytes.count
            )
            removeDecodedModel(for: id)
            guard decodedModelEntryLimit > 0, decodedByteCost <= decodedModelByteLimit else { continue }
            decodedModelsByID[id] = CachedDecodedWorkspace(
                contentDigest: record.document.contentDigest,
                fileURL: record.document.fileURL,
                revisions: record.revisions,
                decodedByteCost: decodedByteCost,
                model: model
            )
            decodedModelOrder.append(id)
            cachedDecodedModelBytes += decodedByteCost
        }
        evictDecodedModelsIfNeeded()
    }

    func pruneDecodedModels(keeping validWorkspaceIDs: Set<UUID>) {
        let staleIDs = decodedModelsByID.keys.filter { !validWorkspaceIDs.contains($0) }
        for staleID in staleIDs {
            removeDecodedModel(for: staleID)
        }
    }

    func evictDecodedModels() {
        decodedModelsByID.removeAll()
        decodedModelOrder.removeAll()
        cachedDecodedModelBytes = 0
    }

    private func removeDecodedModel(for workspaceID: UUID) {
        guard let removed = decodedModelsByID.removeValue(forKey: workspaceID) else { return }
        cachedDecodedModelBytes -= removed.decodedByteCost
        decodedModelOrder.removeAll { $0 == workspaceID }
    }

    private func evictDecodedModelsIfNeeded() {
        while decodedModelsByID.count > decodedModelEntryLimit
            || cachedDecodedModelBytes > decodedModelByteLimit,
            let oldestID = decodedModelOrder.first
        {
            removeDecodedModel(for: oldestID)
        }
    }

    // MARK: - Atomic Metadata Mutations

    private func recordCommittedMetadataOutcome(_ outcome: DomainCommandOutcome) -> DomainCommandOutcome {
        if let snapshot = outcome.workspace,
           outcome.disposition == .applied || outcome.disposition == .unchanged || outcome.disposition == .deduplicated
        {
            upsertEntry(
                DomainWorkspaceCatalogEntry(from: snapshot),
                catalogRevision: outcome.catalogRevision,
                contentDigest: snapshot.document.contentDigest
            )
        }
        return outcome
    }

    @discardableResult
    func updateMetadata(
        workspaceID: UUID,
        patch: DomainWorkspaceMetadataPatch,
        origin: DomainCommandOrigin = .standalone,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        let outcome = await store.updateWorkspaceMetadata(
            workspaceID: workspaceID,
            patch: patch,
            origin: origin,
            operationID: operationID
        )
        return recordCommittedMetadataOutcome(outcome)
    }

    @discardableResult
    func rename(
        workspaceID: UUID,
        newName: String,
        expectedCompatibleNames: [String]? = nil,
        dateModified: Date = Date(),
        origin: DomainCommandOrigin = .standalone,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        let outcome = await store.renameWorkspace(
            workspaceID: workspaceID,
            newName: newName,
            expectedCompatibleNames: expectedCompatibleNames,
            dateModified: dateModified,
            origin: origin,
            operationID: operationID
        )
        return recordCommittedMetadataOutcome(outcome)
    }

    @discardableResult
    func setColor(
        workspaceID: UUID,
        color: WorkspaceColor?,
        expectedCompatibleColors: [String?]? = nil,
        dateModified: Date = Date(),
        origin: DomainCommandOrigin = .standalone,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        let outcome = await store.setWorkspaceColor(
            workspaceID: workspaceID,
            colorRawValue: color?.rawValue,
            expectedCompatibleColors: expectedCompatibleColors,
            dateModified: dateModified,
            origin: origin,
            operationID: operationID
        )
        return recordCommittedMetadataOutcome(outcome)
    }

    @discardableResult
    func setHiddenInMenus(
        workspaceID: UUID,
        hidden: Bool,
        expectedConsolidatedIntoWorkspaceID: DomainWorkspaceMetadataPatchField<UUID?> = .unchanged,
        dateModified: Date = Date(),
        origin: DomainCommandOrigin = .standalone,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        let outcome = await store.setWorkspaceHiddenInMenus(
            workspaceID: workspaceID,
            hidden: hidden,
            expectedConsolidatedIntoWorkspaceID: expectedConsolidatedIntoWorkspaceID,
            dateModified: dateModified,
            origin: origin,
            operationID: operationID
        )
        return recordCommittedMetadataOutcome(outcome)
    }

    @discardableResult
    func setLibraryMembership(
        workspaceID: UUID,
        saved: Bool,
        dateModified: Date = Date(),
        origin: DomainCommandOrigin = .standalone,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        let outcome = await store.setWorkspaceLibraryMembership(
            workspaceID: workspaceID,
            saved: saved,
            dateModified: dateModified,
            origin: origin,
            operationID: operationID
        )
        return recordCommittedMetadataOutcome(outcome)
    }

    @discardableResult
    func touchLastUsed(
        workspaceID: UUID,
        date: Date = Date(),
        origin: DomainCommandOrigin = .standalone,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        let outcome = await store.touchWorkspaceLastUsed(
            workspaceID: workspaceID,
            date: date,
            origin: origin,
            operationID: operationID
        )
        return recordCommittedMetadataOutcome(outcome)
    }

    // MARK: - Event Application

    private func consume(_ event: DomainWorkspaceEvent, runID: UUID) async {
        guard event.sequence > lastAppliedSequence else { return }
        if event.sequence == lastAppliedSequence &+ 1 {
            switch event.kind {
            case .operationDeduplicated:
                lastAppliedSequence = max(lastAppliedSequence, event.sequence)
                publicationSequence = max(publicationSequence, event.sequence)
                return
            case .workspaceDeleted:
                if let workspaceID = event.workspaceID {
                    removeEntry(workspaceID: workspaceID, catalogRevision: event.catalogRevision, sequence: event.sequence)
                    return
                }
            case .workingStateCommitted, .savedDocumentCommitted:
                if let workspaceID = event.workspaceID,
                   let snapshot = await store.canonicalWorkspaceSnapshot(workspaceID)
                {
                    guard activeRunID == runID, !Task.isCancelled else { return }
                    upsertEntry(
                        DomainWorkspaceCatalogEntry(from: snapshot),
                        catalogRevision: event.catalogRevision,
                        sequence: event.sequence,
                        contentDigest: snapshot.document.contentDigest
                    )
                    return
                }
            case .bootstrapped, .workspaceCreated, .externalReloaded, .externalConflict, .degraded, .routingChanged:
                break
            }
        }
        let summary = await store.catalogSummarySnapshot()
        guard activeRunID == runID, !Task.isCancelled else { return }
        apply(summary)
    }

    private func apply(_ summary: DomainWorkspaceCatalogSummarySnapshot) {
        guard summary.publicationSequence >= lastAppliedSequence || !isLoaded else { return }
        lastAppliedSequence = max(lastAppliedSequence, summary.publicationSequence)
        publicationSequence = summary.publicationSequence
        catalogRevision = summary.catalogRevision
        health = summary.health
        unavailableWorkspaceIDs = summary.unavailableWorkspaceIDs
        entries = summary.entries
        entriesByID = Dictionary(summary.entries.map { ($0.workspaceID, $0) }, uniquingKeysWith: { _, latest in latest })
        pruneDecodedModels(keeping: Set(entriesByID.keys))
        for (workspaceID, entry) in entriesByID {
            if let cached = decodedModelsByID[workspaceID],
               cached.fileURL != entry.fileURL || cached.revisions != entry.revisions
            {
                removeDecodedModel(for: workspaceID)
            }
        }
        isBootstrapped = isBootstrapped || summary.isBootstrapped
        isLoaded = true
    }

    private func upsertEntry(
        _ entry: DomainWorkspaceCatalogEntry,
        catalogRevision: UInt64,
        sequence: UInt64? = nil,
        contentDigest: String? = nil
    ) {
        if let sequence {
            lastAppliedSequence = max(lastAppliedSequence, sequence)
            publicationSequence = max(publicationSequence, sequence)
        }
        self.catalogRevision = max(self.catalogRevision, catalogRevision)
        unavailableWorkspaceIDs.remove(entry.workspaceID)
        entriesByID[entry.workspaceID] = entry
        if let cached = decodedModelsByID[entry.workspaceID],
           cached.fileURL != entry.fileURL
           || cached.revisions != entry.revisions
           || (contentDigest != nil && cached.contentDigest != contentDigest)
        {
            removeDecodedModel(for: entry.workspaceID)
        }
        entries = Self.sortedEntries(Array(entriesByID.values))
        isLoaded = true
    }

    private func removeEntry(
        workspaceID: UUID,
        catalogRevision: UInt64,
        sequence: UInt64
    ) {
        lastAppliedSequence = max(lastAppliedSequence, sequence)
        publicationSequence = max(publicationSequence, sequence)
        self.catalogRevision = max(self.catalogRevision, catalogRevision)
        unavailableWorkspaceIDs.remove(workspaceID)
        entriesByID.removeValue(forKey: workspaceID)
        removeDecodedModel(for: workspaceID)
        entries = Self.sortedEntries(Array(entriesByID.values))
    }

    private func finishLoadedWaiters() {
        let waiters = loadedWaiters
        loadedWaiters.removeAll()
        for continuation in waiters.values {
            continuation.resume()
        }
    }

    private static func sortedEntries(_ entries: [DomainWorkspaceCatalogEntry]) -> [DomainWorkspaceCatalogEntry] {
        entries.sorted {
            let lhs = $0.name.localizedCaseInsensitiveCompare($1.name)
            if lhs != .orderedSame { return lhs == .orderedAscending }
            return $0.workspaceID.uuidString < $1.workspaceID.uuidString
        }
    }
}
