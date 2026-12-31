import Darwin
import Foundation
import os
import RepoPromptWorkspaceCore

package enum DomainExternalReloadActivity: Equatable {
    case changed
    case unchanged
    case recoveryPending
}

#if DEBUG
    /// Read-only evidence from the existing canonical record, not a saved-document API.
    package struct DomainWorkspaceSavedStateForTesting: Equatable {
        package let revision: UInt64
        package let digest: String
    }
#endif

/// Protects one publication from canonical replacements that do not take the catalog gate.
package final class DomainWorkspacePublicationFence: @unchecked Sendable {
    private let lock = NSLock()
    private var current = true

    fileprivate func invalidate() {
        lock.withLock { current = false }
    }

    package func publishIfCurrent(_ publish: () -> Bool) -> Bool {
        lock.withLock { current && publish() }
    }

    #if DEBUG
        @TaskLocal package static var isHeldForTesting = false
    #endif
}

package struct DomainWorkspaceStore {
    private let authority: DomainWorkspaceContextAuthority

    init(authority: DomainWorkspaceContextAuthority) {
        self.authority = authority
    }

    package func legacyWorkspaceCandidates(_ ids: Set<UUID>) async -> Set<UUID> {
        await authority.legacyWorkspaceCandidates(ids)
    }

    package func snapshot() async -> DomainWorkspaceCatalogSnapshot {
        await authority.readySnapshot()
    }

    /// May run inside `createAgentWorkspace`'s `validatesOrigin`. Never call `acquireCatalogMutation()`
    /// here or in the probe: the caller already holds that gate and would deadlock.
    package func unavailableWorkspacesAreProvenAbsent(_ ids: Set<UUID>) async -> Bool {
        await authority.unavailableWorkspacesAreProvenAbsent(ids)
    }

    /// A stale registration with neither a workspace document nor session storage cannot
    /// contribute a carrier or a persisted child. Probe off the authority actor and only
    /// for explicit retirement checks. Permission errors and ambiguous locations block.
    package func unavailableSessionStorageIsAbsent(for ids: Set<UUID>) async -> Bool {
        guard !ids.isEmpty else { return true }
        let documents = await authority.unavailableDocumentURLs(for: ids)
        guard documents.count == ids.count else { return false }
        func isAbsent(_ url: URL) -> Bool {
            // ENOENT can also mean an ancestor is a dangling symlink. Walk to an
            // accessible directory and reconfirm the missing component under it.
            var child = url
            var info = stat()
            while lstat(child.path, &info) != 0, errno == ENOENT {
                let parent = child.deletingLastPathComponent()
                guard parent.path != child.path else { return false }
                if lstat(parent.path, &info) == 0 {
                    guard access(parent.path, R_OK | X_OK) == 0 else { return false }
                    return lstat(child.path, &info) != 0 && errno == ENOENT
                }
                guard errno == ENOENT else { return false }
                child = parent
            }
            return false
        }
        return documents.allSatisfy { document in
            isAbsent(document) && isAbsent(document.deletingLastPathComponent().appendingPathComponent("AgentSessions"))
        }
    }

    /// Lightweight catalog read backed by `workspace-catalog-cache.json` + `stat()` validation.
    /// Does not block on whole-catalog full-document bootstrap when not yet bootstrapped.
    package func fastCatalogSummarySnapshot() async -> DomainWorkspaceCatalogSummarySnapshot {
        await authority.fastCatalogSummarySnapshot()
    }

    package func catalogSummarySnapshot() async -> DomainWorkspaceCatalogSummarySnapshot {
        await authority.readyCatalogSummarySnapshot()
    }

    package func catalogSummarySubscription() async -> DomainWorkspaceCatalogSummarySubscription {
        await authority.catalogSummarySubscription()
    }

    /// A bounded routing read. It never starts or waits for whole-catalog bootstrap.
    package func readLocation(matching selector: DomainWorkspaceReadSelector) async -> DomainWorkspaceLocationSelection {
        await authority.readLocation(matching: selector)
    }

    package func activationSnapshot(workspaceID: UUID, fileURL: URL) async -> DomainWorkspaceActivationSnapshot {
        await authority.activationSnapshot(workspaceID: workspaceID, fileURL: fileURL)
    }

    package func exactRootSelection(canonicalRootPath: String) async throws -> DomainExactRootSelection {
        try await authority.exactRootSelection(canonicalRootPath: canonicalRootPath)
    }

    package func subscribe() async -> DomainWorkspaceSnapshotSubscription {
        await authority.readySubscription()
    }

    package func execute(_ command: DomainWorkspaceCommandEnvelope) async -> DomainCommandOutcome {
        await authority.execute(command)
    }

    /// A folder selected by an overseer needs a live, one-use origin check
    /// after waiting for the catalog writer. The proof never enters the journal.
    package func createAgentWorkspace(
        _ envelope: DomainWorkspaceCommandEnvelope, validatesOrigin: @escaping @Sendable () async -> Bool
    ) async -> DomainCommandOutcome {
        guard case .createWorkspace = envelope.command else { preconditionFailure("Expected a workspace creation") }
        return await authority.executeContextMutation(envelope, validatesOrigin: validatesOrigin)
    }

    // MARK: - Headless Atomic Metadata Mutations

    @discardableResult
    package func updateWorkspaceMetadata(
        workspaceID: UUID,
        patch: DomainWorkspaceMetadataPatch,
        origin: DomainCommandOrigin = .standalone,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        await execute(
            DomainWorkspaceCommandEnvelope(
                operationID: operationID,
                origin: origin,
                command: .updateWorkspaceMetadata(workspaceID: workspaceID, patch: patch)
            )
        )
    }

    @discardableResult
    package func renameWorkspace(
        workspaceID: UUID,
        newName: String,
        expectedCompatibleNames: [String]? = nil,
        dateModified: Date = Date(),
        origin: DomainCommandOrigin = .standalone,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        await updateWorkspaceMetadata(
            workspaceID: workspaceID,
            patch: DomainWorkspaceMetadataPatch(
                name: .set(newName),
                dateModified: .set(dateModified),
                expectedCompatibleNames: expectedCompatibleNames
            ),
            origin: origin,
            operationID: operationID
        )
    }

    @discardableResult
    package func setWorkspaceColor(
        workspaceID: UUID,
        colorRawValue: String?,
        expectedCompatibleColors: [String?]? = nil,
        dateModified: Date = Date(),
        origin: DomainCommandOrigin = .standalone,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        await updateWorkspaceMetadata(
            workspaceID: workspaceID,
            patch: DomainWorkspaceMetadataPatch(
                color: .set(colorRawValue),
                dateModified: .set(dateModified),
                rejectSystemWorkspace: true,
                rejectConsolidatedRecoveryCopy: true,
                expectedCompatibleColors: expectedCompatibleColors
            ),
            origin: origin,
            operationID: operationID
        )
    }

    @discardableResult
    package func setWorkspaceHiddenInMenus(
        workspaceID: UUID,
        hidden: Bool,
        expectedConsolidatedIntoWorkspaceID: DomainWorkspaceMetadataPatchField<UUID?> = .unchanged,
        dateModified: Date = Date(),
        origin: DomainCommandOrigin = .standalone,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        await updateWorkspaceMetadata(
            workspaceID: workspaceID,
            patch: DomainWorkspaceMetadataPatch(
                isHiddenInMenus: .set(hidden),
                dateModified: .set(dateModified),
                expectedConsolidatedIntoWorkspaceID: expectedConsolidatedIntoWorkspaceID
            ),
            origin: origin,
            operationID: operationID
        )
    }

    @discardableResult
    package func setWorkspaceLibraryMembership(
        workspaceID: UUID,
        saved: Bool,
        dateModified: Date = Date(),
        origin: DomainCommandOrigin = .standalone,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        await updateWorkspaceMetadata(
            workspaceID: workspaceID,
            patch: DomainWorkspaceMetadataPatch(
                isSavedWorkspace: .set(saved),
                dateModified: .set(dateModified)
            ),
            origin: origin,
            operationID: operationID
        )
    }

    @discardableResult
    package func touchWorkspaceLastUsed(
        workspaceID: UUID,
        date: Date = Date(),
        origin: DomainCommandOrigin = .standalone,
        operationID: UUID = UUID()
    ) async -> DomainCommandOutcome {
        await updateWorkspaceMetadata(
            workspaceID: workspaceID,
            patch: DomainWorkspaceMetadataPatch(lastUsed: .set(date)),
            origin: origin,
            operationID: operationID
        )
    }

    /// A host tool changes one canonical context against its original read revisions. The
    /// nonpersistent authority check runs after the mutation gate, before entering disk IO.
    package func replaceWorkingContext(
        document: DomainWorkspaceDocument, workspaceRevision: UInt64, contextRevision: UInt64,
        connectionID: UUID, validatesOrigin: @escaping @Sendable () async -> Bool
    ) async -> DomainCommandOutcome {
        await authority.executeContextMutation(.init(
            operationID: UUID(), expectedWorkspaceRevision: workspaceRevision,
            expectedContextRevision: contextRevision, conflictRecoveryPolicy: .failClosed,
            origin: .appMCP(connectionID: connectionID), command: .replaceWorkingDocument(document)
        ), validatesOrigin: validatesOrigin)
    }

    /// Agent carriers in the working journal are recoverable after restart. Require the
    /// saved workspace to still be the same disk document before publishing or removing one.
    package func replaceWorkingAgentCarrier(
        document: DomainWorkspaceDocument, workspaceRevision: UInt64, origin: DomainCommandOrigin,
        operationID: UUID, validatesOrigin: @escaping @Sendable () async -> Bool
    ) async -> DomainCommandOutcome {
        let envelope = DomainWorkspaceCommandEnvelope(
            operationID: operationID, expectedWorkspaceRevision: workspaceRevision,
            conflictRecoveryPolicy: .failClosed, origin: origin, command: .replaceWorkingDocument(document)
        )
        let first = await authority.executeContextMutation(envelope, requiresMatchingSavedDocument: true, validatesOrigin: validatesOrigin)
        guard first.disposition == .failed, first.errorCode == .lockTimedOut, !Task.isCancelled else { return first }
        return await authority.executeContextMutation(envelope, requiresMatchingSavedDocument: true, validatesOrigin: validatesOrigin)
    }

    /// The dirty working revision, only while every unsaved change since the last save came from
    /// agent tools. Such state has no window that owns it and holds nobody's pending edit, so a
    /// caller may save exactly this revision. Nil means clean, mixed with another writer's change,
    /// or reconstructed after a relaunch.
    package func agentToolWorkingRevision(_ workspaceID: UUID) async -> (workspace: UInt64, catalog: UInt64, operationID: UUID)? {
        await authority.agentToolWorkingRevision(workspaceID)
    }

    @discardableResult
    package func reloadExternalChanges() async -> DomainExternalReloadActivity {
        await authority.reloadExternalChanges()
    }

    #if DEBUG
        package func testSetCanonicalPublicationQueued(_ handler: (@Sendable () -> Void)?) async {
            await authority.testSetCanonicalPublicationQueued(handler)
        }

        package func testSetBeforeBootstrapPersistence(_ hook: (@Sendable () async -> Void)?) async {
            await authority.testSetBeforeBootstrapPersistence(hook)
        }

        package func testSetAfterExactRootSavedMarkerRead(
            _ hook: (@Sendable (UUID) async -> Void)?
        ) async {
            await authority.testSetAfterExactRootSavedMarkerRead(hook)
        }

        package func savedStateForTesting(_ workspaceID: UUID) async -> DomainWorkspaceSavedStateForTesting? {
            await authority.savedStateForTesting(workspaceID)
        }

        package func testSetBeforeExternalReconciliation(
            _ hook: (@Sendable (UUID) async -> Void)?
        ) async {
            await authority.testSetBeforeExternalReconciliation(hook)
        }

        package func testSetBeforeWorkingPersistence(
            _ hook: (@Sendable (UUID) async -> Void)?
        ) async {
            await authority.testSetBeforeWorkingPersistence(hook)
        }

        package func testSetBeforeSavedPersistence(
            _ hook: (@Sendable (UUID) async -> Void)?
        ) async {
            await authority.testSetBeforeSavedPersistence(hook)
        }

        package func testSetAfterWorkspaceMutationGateAcquired(
            _ hook: (@Sendable (UUID) async -> Void)?
        ) async {
            await authority.testSetAfterWorkspaceMutationGateAcquired(hook)
        }
    #endif

    /// Registers the app's current in-memory document as an awaited read authority.
    ///
    /// This compatibility seam is intentionally transient: it makes newly created and ephemeral
    /// workspaces immediately routable without waiting for debounced durable publication, while
    /// leaving the normal command/persistence path authoritative for mutations.
    package func registerReadDocument(_ document: DomainWorkspaceDocument) async -> DomainWorkspaceSnapshot {
        await authority.registerReadDocument(document)
    }

    package func workspaceSnapshot(_ workspaceID: UUID) async -> DomainWorkspaceSnapshot? {
        await authority.workspaceSnapshot(workspaceID)
    }

    /// Returns only persisted command-authority state. Read registrations are routing overlays and
    /// must not influence mutation admission, recovery CAS baselines, or authority health.
    package func canonicalWorkspaceSnapshot(_ workspaceID: UUID) async -> DomainWorkspaceSnapshot? {
        await authority.canonicalWorkspaceSnapshot(workspaceID)
    }

    /// The editor can be missing both before and after a peer publishes and removes it.
    /// Consult the authority's removal history in the same turn as the revision read.
    package func agentCarrierRebaseSnapshot(
        workspaceID: UUID, contextID: UUID, sinceWorkingRevision: UInt64
    ) async -> DomainWorkspaceSnapshot? {
        await authority.agentCarrierRebaseSnapshot(
            workspaceID: workspaceID, contextID: contextID, sinceWorkingRevision: sinceWorkingRevision
        )
    }

    /// Read a bounded set of canonical membership carriers in one actor turn.
    package func canonicalWorkspaceSnapshots(_ workspaceIDs: Set<UUID>) async -> [UUID: DomainWorkspaceSnapshot] {
        await authority.canonicalWorkspaceSnapshots(workspaceIDs)
    }

    /// Orders a bounded root probe and synchronous publication against canonical mutations.
    /// Do not call back into the workspace store while the gate is held.
    package func withCanonicalWorkspacePublication<Result: Sendable>(
        _ workspaceID: UUID,
        _ publish: @Sendable (DomainWorkspaceSnapshot?, DomainWorkspacePublicationFence) async -> Result
    ) async -> Result {
        await authority.withCanonicalWorkspacePublication(workspaceID, publish)
    }

    package func agentAdmissionSnapshot(_ workspaceID: UUID) async -> DomainWorkspaceAdmissionSnapshot {
        await authority.agentAdmissionSnapshot(workspaceID)
    }

    package func transitionDiagnostics(_ workspaceID: UUID) async -> [DomainWorkspaceTransitionDiagnostic] {
        await authority.transitionDiagnostics(workspaceID)
    }
}

/// One-way revocation for the final synchronous provider handoff. The authority
/// issues it from a canonical snapshot and revokes it before replacing that record.
package final class DomainWorkspaceExecutionFence: Sendable {
    private let current = OSAllocatedUnfairLock(initialState: true)
    package var isCurrent: Bool {
        current.withLock { $0 }
    }

    fileprivate func invalidate() {
        current.withLock { $0 = false }
    }
}

package struct DomainContextStore {
    private let authority: DomainWorkspaceContextAuthority

    init(authority: DomainWorkspaceContextAuthority) {
        self.authority = authority
    }

    package func snapshot(_ identity: DomainContextIdentity) async -> DomainContextSnapshot? {
        await authority.contextSnapshot(identity)
    }

    package func executionFence(
        matching baseline: DomainWorkspaceSnapshot, contextID: UUID?
    ) async -> DomainWorkspaceExecutionFence? {
        await authority.executionFence(matching: baseline, contextID: contextID)
    }

    package func canonicalWorkspaceSnapshot(_ id: UUID) async -> DomainWorkspaceSnapshot? {
        await authority.canonicalWorkspaceSnapshot(id)
    }

    package func workspaceSnapshot(_ workspaceID: UUID) async -> DomainWorkspaceSnapshot? {
        await authority.workspaceSnapshot(workspaceID)
    }
}

struct BoundedDomainOperationIndex {
    private let capacity: Int
    private var values: [UUID: DomainRecordedOperation] = [:]
    private var order: [UUID] = []
    private var head = 0

    init(capacity: Int, operations: [DomainRecordedOperation] = []) {
        self.capacity = max(1, capacity)
        replace(with: operations)
    }

    subscript(operationID: UUID) -> DomainRecordedOperation? {
        values[operationID]
    }

    var count: Int {
        values.count
    }

    mutating func replace(with operations: [DomainRecordedOperation]) {
        values.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
        head = 0
        let retained = operations.sorted {
            if $0.recordedAt != $1.recordedAt { return $0.recordedAt < $1.recordedAt }
            return $0.operationID.uuidString < $1.operationID.uuidString
        }.suffix(capacity)
        for operation in retained {
            values[operation.operationID] = operation
            order.append(operation.operationID)
        }
    }

    mutating func insert(_ operation: DomainRecordedOperation) {
        if values.updateValue(operation, forKey: operation.operationID) != nil { return }
        order.append(operation.operationID)
        while values.count > capacity, head < order.count {
            values.removeValue(forKey: order[head])
            head += 1
        }
        if head >= capacity, head * 2 >= order.count {
            order.removeFirst(head)
            head = 0
        }
    }
}

actor DomainWorkspaceContextAuthority {
    private static let maximumGlobalOperations = 4096
    private static let maximumWorkspaceOperations = 256
    private static let maximumCASRecoveryAttempts = 2

    #if DEBUG
        private var testBeforeBootstrapPersistence: (@Sendable () async -> Void)?

        func testSetBeforeBootstrapPersistence(_ hook: (@Sendable () async -> Void)?) {
            testBeforeBootstrapPersistence = hook
        }

        private var testAfterExactRootSavedMarkerRead: (@Sendable (UUID) async -> Void)?

        func testSetAfterExactRootSavedMarkerRead(_ hook: (@Sendable (UUID) async -> Void)?) {
            testAfterExactRootSavedMarkerRead = hook
        }

        private var testBeforeExternalReconciliation: (@Sendable (UUID) async -> Void)?
        private var testBeforeWorkingPersistence: (@Sendable (UUID) async -> Void)?
        private var testBeforeSavedPersistence: (@Sendable (UUID) async -> Void)?
        private var testAfterSavedPersistence: (@Sendable (UUID) async -> Void)?

        func testSetAfterSavedPersistence(_ hook: (@Sendable (UUID) async -> Void)?) {
            testAfterSavedPersistence = hook
        }

        private var testAfterUnchangedPersistence: (@Sendable (UUID) async -> Void)?

        func testSetAfterUnchangedPersistence(_ hook: (@Sendable (UUID) async -> Void)?) {
            testAfterUnchangedPersistence = hook
        }

        private var testAfterWorkspaceMutationGateAcquired: (@Sendable (UUID) async -> Void)?
    #endif

    private enum DirtyExternalRebaseResult {
        case applied
        case recoveryPending
        case failed
        /// A recovery backup was required and could not be made (#335). Health stays writable;
        /// the typed code reaches the caller through `persistenceFailureOutcome`.
        case recoveryBackupRequired(DomainPersistenceError)
    }

    private struct WorkspaceRecord {
        var document: DomainWorkspaceDocument
        var savedDigest: String
        var revisions: DomainRevisionState
        var executionRevision: UInt64 = 0
        var workspacePlacementRevision: UInt64 = 0
        var contextRevisions: [UUID: DomainRevisionState]
        var contextExecutionRevisions: [UUID: UInt64] = [:]
        var contextTombstones: [UUID: UInt64]
        var operations: [DomainRecordedOperation]
        var operationIndex: BoundedDomainOperationIndex
        var health: DomainAuthorityHealth
        var externalDocument: DomainWorkspaceDocument?
        var fileMetadata: DomainFileMetadata
        var diagnosticDirtyOrigin: DomainWorkspaceTransitionDiagnostic.DirtyOrigin?
        var diagnosticLastSave: DomainWorkspaceTransitionDiagnostic.LastSave?
        /// Newest working commit in an unbroken run of agent-tool commits since the saved baseline.
        /// Any other writer advances the revision past it, which ends the claim without a reset.
        var agentToolCommit: (revision: UInt64, digest: String, operationID: UUID)?

        mutating func mergeReceipts(from journal: DomainWorkingJournal) {
            let ids = Set(journal.operations.map(\.operationID))
            let concurrent = operations.filter { !ids.contains($0.operationID) }
            operations = Array((journal.operations + concurrent).suffix(DomainWorkspaceContextAuthority.maximumWorkspaceOperations))
            operationIndex.replace(with: operations)
        }
    }

    private let identity: DomainRuntimeIdentity
    private let persistence: DomainPersistenceCoordinator
    private let metrics: DomainRuntimeMetricsSink
    // At most one receipt per active context plus the exact saved-workspace receipt.
    private var executionFences: [UUID: [UUID?: DomainWorkspaceExecutionFence]] = [:]
    private var records: [UUID: WorkspaceRecord] = [:]
    private var workspaceExecutionRevisionFloor: [UUID: UInt64] = [:]
    private var workspacePlacementRevisionFloor: [UUID: UInt64] = [:]
    private var contextExecutionRevisionFloor: [DomainContextIdentity: UInt64] = [:]
    private var workspaceIDsByReadName: [String: Set<UUID>] = [:]
    private var workspaceLocationGenerations: [UUID: UInt64] = [:]
    private var unreadableLocationIDs: Set<UUID> = []
    private var nextWorkspaceLocationGeneration: UInt64 = 0
    #if DEBUG
        func savedStateForTesting(_ workspaceID: UUID) -> DomainWorkspaceSavedStateForTesting? {
            records[workspaceID].map { .init(revision: $0.revisions.savedRevision, digest: $0.savedDigest) }
        }
    #endif
    /// Awaited in-memory registrations used only by read routing. They are not catalog entries and
    /// never persist ephemeral/test workspaces. A later command invalidates the overlay.
    private var readRegistrations: [UUID: DomainWorkspaceSnapshot] = [:]
    private var unavailableWorkspaces: [UUID: DomainPersistenceBootstrap.UnavailableWorkspace] = [:]
    private var unchangedReloadStamps: [UUID: DomainWorkspaceReloadStamp] = [:]
    private var deletedWorkspaceIDs: Set<UUID> = []
    private var globalOperations = BoundedDomainOperationIndex(capacity: maximumGlobalOperations)
    private var health: DomainAuthorityHealth = .writable
    private var catalogRevision: UInt64 = 0
    private var publicationSequence: UInt64 = 0
    private var subscribers: [UUID: AsyncStream<DomainWorkspaceEvent>.Continuation] = [:]
    private var bootstrapTask: Task<DomainPersistenceBootstrap, Never>?
    private var catalogMutationInProgress = false
    private var catalogMutationWaiters: [CheckedContinuation<Void, Never>] = []
    private var didBootstrap = false
    private var transitionBuffer = DomainWorkspaceTransitionBuffer()
    private var nextSaveGeneration: UInt64 = 0
    private var pendingDiagnosticSaves: [UUID: (workspaceID: UUID, generation: UInt64, state: DomainWorkspaceTransitionDiagnostic.SaveState)] = [:]

    init(
        identity: DomainRuntimeIdentity,
        persistence: DomainPersistenceCoordinator,
        metrics: DomainRuntimeMetricsSink
    ) {
        self.identity = identity
        self.persistence = persistence
        self.metrics = metrics
    }

    func bootstrap() async {
        guard !didBootstrap else { return }
        let task: Task<DomainPersistenceBootstrap, Never>
        if let bootstrapTask {
            task = bootstrapTask
        } else {
            let persistence = persistence
            #if DEBUG
                let beforePersistence = testBeforeBootstrapPersistence
                let created = Task {
                    await beforePersistence?()
                    return await persistence.bootstrap()
                }
            #else
                let created = Task { await persistence.bootstrap() }
            #endif
            bootstrapTask = created
            task = created
        }
        let loaded = await task.value
        guard !didBootstrap else { return }
        health = loaded.health
        catalogRevision = loaded.catalogRevision
        let durableOperations = loaded.deletedOperations
            + loaded.workspaces.flatMap(\.operations)
        globalOperations.replace(with: durableOperations)
        deletedWorkspaceIDs = loaded.deletedWorkspaceIDs
        unavailableWorkspaces = Dictionary(uniqueKeysWithValues: loaded.unavailableWorkspaces.map {
            ($0.workspaceID, $0)
        })
        records = Dictionary(uniqueKeysWithValues: loaded.workspaces.map { workspace in
            let workspaceID = workspace.document.workspaceID
            let executionRevision = max(
                workspaceExecutionRevisionFloor[workspaceID, default: 0] &+ 1,
                workspace.revisions.workingRevision
            )
            workspaceExecutionRevisionFloor[workspaceID] = executionRevision
            let placementRevision = max(
                workspacePlacementRevisionFloor[workspaceID, default: 0] &+ 1,
                workspace.revisions.workingRevision
            )
            workspacePlacementRevisionFloor[workspaceID] = placementRevision
            var contextExecutionRevisions: [UUID: UInt64] = [:]
            contextExecutionRevisions.reserveCapacity(workspace.document.metadata.contexts.count)
            for context in workspace.document.metadata.contexts {
                let contextID = context.identity.contextID
                let contextWorking = workspace.contextRevisions[contextID]?.workingRevision ?? workspace.revisions.workingRevision
                let resolved = max(
                    contextExecutionRevisionFloor[context.identity, default: 0] &+ 1,
                    contextWorking
                )
                contextExecutionRevisionFloor[context.identity] = resolved
                contextExecutionRevisions[contextID] = resolved
            }
            let record = WorkspaceRecord(
                document: workspace.document,
                savedDigest: workspace.savedDigest,
                revisions: workspace.revisions,
                executionRevision: executionRevision,
                workspacePlacementRevision: placementRevision,
                contextRevisions: workspace.contextRevisions,
                contextExecutionRevisions: contextExecutionRevisions,
                contextTombstones: workspace.contextTombstones,
                operations: workspace.operations,
                operationIndex: BoundedDomainOperationIndex(
                    capacity: Self.maximumWorkspaceOperations,
                    operations: workspace.operations
                ),
                health: workspace.health,
                externalDocument: nil,
                fileMetadata: workspace.fileMetadata
            )
            return (workspaceID, record)
        })
        for record in records.values {
            updateWorkspaceLocationIndex(previous: nil, next: record)
        }
        for workspaceID in records.keys {
            recordReconstruction(workspaceID)
        }
        didBootstrap = true
        bootstrapTask = nil
        publish(
            kind: health.acceptsMutations ? .bootstrapped : .degraded,
            workspaceID: nil,
            contextID: nil,
            operationID: nil,
            revisions: nil,
            diagnostic: health.acceptsMutations ? nil : "runtime_bootstrap_degraded"
        )
    }

    /// Only pre-catalog folders may supply historical sidecars. A missing
    /// canonical snapshot also describes deleted or temporarily unavailable records.
    func legacyWorkspaceCandidates(_ ids: Set<UUID>) async -> Set<UUID> {
        await bootstrap()
        guard didBootstrap, health.acceptsMutations, !catalogMutationInProgress else { return [] }
        return ids.filter {
            records[$0] == nil && unavailableWorkspaces[$0] == nil && readRegistrations[$0] == nil
                && !deletedWorkspaceIDs.contains($0) && !unreadableLocationIDs.contains($0)
        }
    }

    func snapshot() -> DomainWorkspaceCatalogSnapshot {
        DomainWorkspaceCatalogSnapshot(
            runtimeIdentity: identity,
            isBootstrapped: didBootstrap,
            publicationSequence: publicationSequence,
            catalogRevision: catalogRevision,
            health: health,
            workspaces: records.values.map(makeSnapshot).sorted {
                let lhs = $0.document.metadata.name.localizedCaseInsensitiveCompare($1.document.metadata.name)
                if lhs != .orderedSame { return lhs == .orderedAscending }
                return $0.document.workspaceID.uuidString < $1.document.workspaceID.uuidString
            },
            // A stale unavailable entry must not declare a recovered or deleted member missing.
            unavailableWorkspaceIDs: Set(unavailableWorkspaces.keys)
                .subtracting(records.keys)
                .subtracting(deletedWorkspaceIDs)
        )
    }

    /// Canonical records alone issue location evidence. A read registration cannot revive a
    /// deleted identity, bypass unavailable storage, or publish a partial catalog during startup.
    func readLocation(matching selector: DomainWorkspaceReadSelector) -> DomainWorkspaceLocationSelection {
        guard didBootstrap else { return .notReady }
        let workspaceID: UUID
        switch selector {
        case let .id(id):
            workspaceID = id
        case let .exactName(name):
            // An unavailable member may have an unknown current name. Do not invent uniqueness.
            guard health.acceptsMutations, unavailableWorkspaces.isEmpty, unreadableLocationIDs.isEmpty else {
                return .unavailable
            }
            let matches = workspaceIDsByReadName[Self.readNameKey(name)] ?? []
            guard matches.count <= 1 else { return .ambiguous }
            guard let id = matches.first else { return .notRegistered }
            workspaceID = id
        }
        guard !deletedWorkspaceIDs.contains(workspaceID) else { return .notRegistered }
        guard let record = records[workspaceID] else {
            return unavailableWorkspaces[workspaceID] == nil ? .notRegistered : .unavailable
        }
        guard record.health.acceptsMutations,
              let generation = workspaceLocationGenerations[workspaceID]
        else { return .unavailable }
        return .matched(.init(
            runtimeID: identity.runtimeID, lifecycleGeneration: identity.lifecycleGeneration,
            locationGeneration: generation, workspaceID: workspaceID,
            name: record.document.metadata.name,
            directory: record.document.fileURL.deletingLastPathComponent().standardizedFileURL
        ))
    }

    private static func readNameKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    private func updateWorkspaceLocationIndex(previous: WorkspaceRecord?, next: WorkspaceRecord) {
        let id = next.document.workspaceID
        let nextName = Self.readNameKey(next.document.metadata.name)
        if let previous, Self.readNameKey(previous.document.metadata.name) != nextName {
            removeReadName(Self.readNameKey(previous.document.metadata.name), workspaceID: id)
        }
        workspaceIDsByReadName[nextName, default: []].insert(id)
        if next.health.acceptsMutations { unreadableLocationIDs.remove(id) }
        else { unreadableLocationIDs.insert(id) }
        if previous?.document.fileURL != next.document.fileURL
            || previous?.document.metadata.name != next.document.metadata.name
            || previous?.health.acceptsMutations != next.health.acceptsMutations
            || workspaceLocationGenerations[id] == nil
        {
            nextWorkspaceLocationGeneration &+= 1
            workspaceLocationGenerations[id] = nextWorkspaceLocationGeneration
        }
    }

    private func removeReadName(_ name: String, workspaceID: UUID) {
        workspaceIDsByReadName[name]?.remove(workspaceID)
        if workspaceIDsByReadName[name]?.isEmpty == true { workspaceIDsByReadName.removeValue(forKey: name) }
    }

    @discardableResult
    private func removeCanonicalRecord(_ id: UUID) -> WorkspaceRecord? {
        unchangedReloadStamps.removeValue(forKey: id)
        invalidateCanonicalPublication(for: id)
        executionFences.removeValue(forKey: id)?.values.forEach { $0.invalidate() }
        guard let previous = records.removeValue(forKey: id) else { return nil }
        workspaceExecutionRevisionFloor[id] = max(
            workspaceExecutionRevisionFloor[id, default: 0],
            previous.executionRevision
        ) &+ 1
        workspacePlacementRevisionFloor[id] = max(
            workspacePlacementRevisionFloor[id, default: 0],
            previous.workspacePlacementRevision
        ) &+ 1
        for context in previous.document.metadata.contexts {
            let previousContextRev = previous.contextExecutionRevisions[context.identity.contextID]
                ?? previous.contextRevisions[context.identity.contextID]?.workingRevision
                ?? previous.revisions.workingRevision
            contextExecutionRevisionFloor[context.identity] = max(
                contextExecutionRevisionFloor[context.identity, default: 0],
                previousContextRev
            ) &+ 1
        }
        removeReadName(Self.readNameKey(previous.document.metadata.name), workspaceID: id)
        workspaceLocationGenerations.removeValue(forKey: id)
        unreadableLocationIDs.remove(id)
        return previous
    }

    /// Monotonic execution-lineage revision per workspace ID. Preserved only when the authority
    /// directly observes a contiguous (0- or 1-step) transition whose execution-relevant digest,
    /// file URL, and health are unchanged. Any execution-relevant mutation, health change, gap in
    /// observed revisions, or delete/recreate advances the revision permanently (preventing ABA).
    private func resolvedExecutionRevision(
        workspaceID: UUID,
        previousDocument: DomainWorkspaceDocument?,
        previousHealth: DomainAuthorityHealth?,
        previousWorkingRevision: UInt64?,
        previousExecutionRevision: UInt64?,
        nextDocument: DomainWorkspaceDocument,
        nextHealth: DomainAuthorityHealth,
        nextWorkingRevision: UInt64,
        preservesCanonicalLineage: Bool
    ) -> UInt64 {
        let floor = workspaceExecutionRevisionFloor[workspaceID, default: 0]
        if let previousDocument,
           let previousHealth,
           let previousWorkingRevision,
           let previousExecutionRevision,
           previousDocument.fileURL == nextDocument.fileURL,
           previousHealth == nextHealth,
           nextWorkingRevision >= previousWorkingRevision,
           nextWorkingRevision - previousWorkingRevision <= 1,
           previousDocument.hasSameExecutionContent(as: nextDocument)
        {
            // Read registrations can raise the floor without changing the canonical record.
            if preservesCanonicalLineage { return previousExecutionRevision }
            let kept = max(previousExecutionRevision, floor)
            workspaceExecutionRevisionFloor[workspaceID] = kept
            return kept
        }
        let advanced = max(
            max(previousExecutionRevision ?? 0, floor) &+ 1,
            nextWorkingRevision
        )
        workspaceExecutionRevisionFloor[workspaceID] = advanced
        return advanced
    }

    /// Monotonic workspace-placement revision per workspace ID. Preserved on contiguous
    /// transitions whose workspace placement (`fileURL`, roots, storage, system/ephemeral,
    /// consolidation) and health are unchanged, regardless of compose tab edits. Any placement
    /// change, health change, gap, or delete/recreate advances the revision permanently.
    private func resolvedWorkspacePlacementRevision(
        workspaceID: UUID,
        previousDocument: DomainWorkspaceDocument?,
        previousHealth: DomainAuthorityHealth?,
        previousWorkingRevision: UInt64?,
        previousPlacementRevision: UInt64?,
        nextDocument: DomainWorkspaceDocument,
        nextHealth: DomainAuthorityHealth,
        nextWorkingRevision: UInt64,
        preservesCanonicalLineage: Bool
    ) -> UInt64 {
        let floor = workspacePlacementRevisionFloor[workspaceID, default: 0]
        if let previousDocument,
           let previousHealth,
           let previousWorkingRevision,
           let previousPlacementRevision,
           previousHealth == nextHealth,
           nextWorkingRevision >= previousWorkingRevision,
           nextWorkingRevision - previousWorkingRevision <= 1,
           nextDocument.hasSamePlacement(as: previousDocument)
        {
            if preservesCanonicalLineage { return previousPlacementRevision }
            let kept = max(previousPlacementRevision, floor)
            workspacePlacementRevisionFloor[workspaceID] = kept
            return kept
        }
        let advanced = max(
            max(previousPlacementRevision ?? 0, floor) &+ 1,
            nextWorkingRevision
        )
        workspacePlacementRevisionFloor[workspaceID] = advanced
        return advanced
    }

    /// Monotonic per-context execution-lineage revisions. Untouched tabs and tabs with only
    /// presentation-only changes preserve their revision across contiguous same-health workspace
    /// transitions. Any execution-relevant edit to a tab, tab removal/recreation, health change,
    /// or revision gap advances that tab's revision permanently (preventing ABA).
    private func resolvedContextExecutionRevisions(
        workspaceID: UUID,
        previousDocument: DomainWorkspaceDocument?,
        previousHealth: DomainAuthorityHealth?,
        previousWorkingRevision: UInt64?,
        previousContextExecutionRevisions: [UUID: UInt64],
        nextDocument: DomainWorkspaceDocument,
        nextHealth: DomainAuthorityHealth,
        nextWorkingRevision: UInt64,
        nextContextRevisions: [UUID: DomainRevisionState],
        preservesCanonicalLineage: Bool
    ) -> [UUID: UInt64] {
        let contiguousSameHealth: Bool = if let previousDocument,
                                            let previousHealth,
                                            let previousWorkingRevision
        {
            previousDocument.fileURL == nextDocument.fileURL
                && previousHealth == nextHealth
                && nextWorkingRevision >= previousWorkingRevision
                && nextWorkingRevision - previousWorkingRevision <= 1
        } else {
            false
        }

        // Fast path: identical document or workspace-wide presentation-only transition.
        // Preserves every existing context revision without extracting per-tab digests.
        if contiguousSameHealth, let previousDocument,
           (
               previousDocument.contentDigest == nextDocument.contentDigest
                   && previousDocument.documentBytes == nextDocument.documentBytes
           )
           || previousDocument.hasSameExecutionContent(as: nextDocument)
        {
            var result: [UUID: UInt64] = [:]
            result.reserveCapacity(nextDocument.metadata.contexts.count)
            for context in nextDocument.metadata.contexts {
                let contextID = context.identity.contextID
                let floor = contextExecutionRevisionFloor[context.identity, default: 0]
                let nextRev = nextContextRevisions[contextID]?.workingRevision ?? nextWorkingRevision
                if let existing = previousContextExecutionRevisions[contextID] {
                    if preservesCanonicalLineage {
                        result[contextID] = existing
                    } else {
                        let kept = max(existing, floor)
                        contextExecutionRevisionFloor[context.identity] = kept
                        result[contextID] = kept
                    }
                } else {
                    let advanced = max(floor &+ 1, nextRev)
                    contextExecutionRevisionFloor[context.identity] = advanced
                    result[contextID] = advanced
                }
            }
            return result
        }

        let nextContextIDs = Set(nextDocument.metadata.contexts.map(\.identity.contextID))
        if let previousDocument {
            for previousContext in previousDocument.metadata.contexts {
                let contextID = previousContext.identity.contextID
                guard !nextContextIDs.contains(contextID) else { continue }
                let floor = contextExecutionRevisionFloor[previousContext.identity, default: 0]
                let previousRev = previousContextExecutionRevisions[contextID] ?? 0
                contextExecutionRevisionFloor[previousContext.identity] = max(floor, previousRev) &+ 1
            }
        }

        var result: [UUID: UInt64] = [:]
        result.reserveCapacity(nextDocument.metadata.contexts.count)
        if contiguousSameHealth, let previousDocument {
            let oldDigests = previousDocument.contextDigests()
            let newDigests = nextDocument.contextDigests()
            let changed = Set(newDigests.compactMap { id, digest -> UUID? in
                guard previousContextExecutionRevisions[id] != nil,
                      let old = oldDigests[id], old != digest else { return nil }
                return id
            })
            let oldExecution = previousDocument.contextExecutionDigests(for: changed)
            let newExecution = nextDocument.contextExecutionDigests(for: changed)
            for context in nextDocument.metadata.contexts {
                let contextID = context.identity.contextID
                let floor = contextExecutionRevisionFloor[context.identity, default: 0]
                let nextRev = nextContextRevisions[contextID]?.workingRevision ?? nextWorkingRevision
                if let existing = previousContextExecutionRevisions[contextID],
                   let oldDigest = oldDigests[contextID],
                   let newDigest = newDigests[contextID],
                   oldDigest == newDigest
                   || (oldExecution[contextID] != nil && oldExecution[contextID] == newExecution[contextID])
                {
                    if preservesCanonicalLineage {
                        result[contextID] = existing
                    } else {
                        let kept = max(existing, floor)
                        contextExecutionRevisionFloor[context.identity] = kept
                        result[contextID] = kept
                    }
                } else {
                    let advanced = max(
                        max(previousContextExecutionRevisions[contextID] ?? 0, floor) &+ 1,
                        nextRev
                    )
                    contextExecutionRevisionFloor[context.identity] = advanced
                    result[contextID] = advanced
                }
            }
            return result
        }

        for context in nextDocument.metadata.contexts {
            let contextID = context.identity.contextID
            let floor = contextExecutionRevisionFloor[context.identity, default: 0]
            let nextRev = nextContextRevisions[contextID]?.workingRevision ?? nextWorkingRevision
            let advanced = max(
                max(previousContextExecutionRevisions[contextID] ?? 0, floor) &+ 1,
                nextRev
            )
            contextExecutionRevisionFloor[context.identity] = advanced
            result[contextID] = advanced
        }
        return result
    }

    func workspaceSnapshot(_ workspaceID: UUID) -> DomainWorkspaceSnapshot? {
        if let registration = readRegistrations[workspaceID] { return registration }
        guard let canonical = canonicalWorkspaceSnapshot(workspaceID) else { return nil }
        // Returning to a canonical fallback must not revalidate a routing receipt that
        // predates a discarded, execution-relevant read registration.
        let executionRevision = max(
            canonical.executionRevision,
            workspaceExecutionRevisionFloor[workspaceID, default: 0]
        )
        let placementRevision = max(
            canonical.workspacePlacementRevision,
            workspacePlacementRevisionFloor[workspaceID, default: 0]
        )
        var contextsChanged = false
        let contexts = canonical.contexts.map { context -> DomainContextSnapshot in
            let floor = contextExecutionRevisionFloor[context.metadata.identity, default: 0]
            guard floor > context.executionRevision else { return context }
            contextsChanged = true
            return DomainContextSnapshot(
                metadata: context.metadata,
                revisions: context.revisions,
                executionRevision: floor,
                health: context.health
            )
        }
        guard executionRevision > canonical.executionRevision
            || placementRevision > canonical.workspacePlacementRevision
            || contextsChanged
        else { return canonical }
        return DomainWorkspaceSnapshot(
            document: canonical.document,
            revisions: canonical.revisions,
            executionRevision: executionRevision,
            workspacePlacementRevision: placementRevision,
            health: canonical.health,
            contexts: contexts
        )
    }

    /// Command outcomes and mutation admission must report canonical record state; the read
    /// overlay is routing-only and must never leak into recovery health or revision baselines.
    func canonicalWorkspaceSnapshots(_ workspaceIDs: Set<UUID>) -> [UUID: DomainWorkspaceSnapshot] {
        var snapshots: [UUID: DomainWorkspaceSnapshot] = [:]
        for id in workspaceIDs {
            snapshots[id] = canonicalWorkspaceSnapshot(id)
        }
        return snapshots
    }

    func canonicalWorkspaceSnapshot(_ workspaceID: UUID) -> DomainWorkspaceSnapshot? {
        records[workspaceID].map(makeSnapshot)
    }

    func agentCarrierRebaseSnapshot(
        workspaceID: UUID, contextID: UUID, sinceWorkingRevision: UInt64
    ) -> DomainWorkspaceSnapshot? {
        guard let record = records[workspaceID],
              record.revisions.workingRevision >= sinceWorkingRevision,
              (record.contextTombstones[contextID] ?? 0) <= sinceWorkingRevision
        else { return nil }
        return makeSnapshot(record)
    }

    func executionFence(
        matching baseline: DomainWorkspaceSnapshot, contextID: UUID?
    ) -> DomainWorkspaceExecutionFence? {
        let id = baseline.document.workspaceID
        guard let current = canonicalWorkspaceSnapshot(id), current.health != .removed else { return nil }
        if let contextID {
            guard current.isInSameContextExecutionLineage(as: baseline, contextID: contextID) else { return nil }
        } else {
            guard current == baseline else { return nil }
        }
        if let existing = executionFences[id]?[contextID] { return existing }
        let fence = DomainWorkspaceExecutionFence()
        executionFences[id, default: [:]][contextID] = fence
        return fence
    }

    private func revokeChangedExecutionFences(previous: WorkspaceRecord?, next: WorkspaceRecord) {
        let id = next.document.workspaceID
        guard let active = executionFences[id] else { return }
        let remaining = active.filter { scope, fence in
            if let previous, previous.workspacePlacementRevision == next.workspacePlacementRevision {
                if let scope {
                    if let revision = previous.contextExecutionRevisions[scope],
                       revision == next.contextExecutionRevisions[scope] { return true }
                } else if previous.revisions == next.revisions, previous.document == next.document,
                          previous.contextRevisions == next.contextRevisions,
                          previous.executionRevision == next.executionRevision,
                          previous.contextExecutionRevisions == next.contextExecutionRevisions { return true }
            }
            fence.invalidate()
            return false
        }
        if remaining.count != active.count {
            executionFences[id] = remaining.isEmpty ? nil : remaining
        }
    }

    private var canonicalPublication: (UUID, DomainWorkspacePublicationFence)?

    private func invalidateCanonicalPublication(for workspaceID: UUID) {
        if let (id, fence) = canonicalPublication, id == workspaceID { fence.invalidate() }
    }

    #if DEBUG
        private var canonicalPublicationQueued: (@Sendable () -> Void)?

        func testSetCanonicalPublicationQueued(_ handler: (@Sendable () -> Void)?) {
            canonicalPublicationQueued = handler
        }
    #endif

    func withCanonicalWorkspacePublication<Result: Sendable>(
        _ workspaceID: UUID,
        _ publish: @Sendable (DomainWorkspaceSnapshot?, DomainWorkspacePublicationFence) async -> Result
    ) async -> Result {
        #if DEBUG
            await acquireCatalogMutation(onQueued: canonicalPublicationQueued)
        #else
            await acquireCatalogMutation()
        #endif
        let fence = DomainWorkspacePublicationFence()
        canonicalPublication = (workspaceID, fence)
        defer {
            fence.invalidate()
            canonicalPublication = nil
            releaseCatalogMutation()
        }
        let snapshot = canonicalWorkspaceSnapshot(workspaceID)
        #if DEBUG
            return await DomainWorkspacePublicationFence.$isHeldForTesting.withValue(true) { await publish(snapshot, fence) }
        #else
            return await publish(snapshot, fence)
        #endif
    }

    /// Read and evidence are captured in one actor turn. Routing overlays never participate.
    func agentAdmissionSnapshot(_ workspaceID: UUID) -> DomainWorkspaceAdmissionSnapshot {
        let snapshot = canonicalWorkspaceSnapshot(workspaceID)
        recordTransition(.admissionAttempted, workspaceID: workspaceID, operation: .agentAdmission)
        let accepted = snapshot?.health.acceptsMutations == true && snapshot?.revisions.dirtyRevision == nil
        let diagnostic = recordTransition(
            accepted ? .admissionPassed : .admissionRejected,
            workspaceID: workspaceID,
            operation: .agentAdmission
        )
        return .init(snapshot: snapshot, diagnostic: diagnostic)
    }

    func agentToolWorkingRevision(_ workspaceID: UUID) -> (workspace: UInt64, catalog: UInt64, operationID: UUID)? {
        guard let record = records[workspaceID], record.health.acceptsMutations,
              record.revisions.dirtyRevision != nil,
              let commit = record.agentToolCommit,
              commit.revision == record.revisions.workingRevision,
              commit.digest == record.document.contentDigest
        else { return nil }
        // A deleted and recreated workspace can reuse both the UUID and working
        // revision. Capture the catalog generation in this same authority turn.
        return (commit.revision, catalogRevision, commit.operationID)
    }

    func transitionDiagnostics(_ workspaceID: UUID) -> [DomainWorkspaceTransitionDiagnostic] {
        transitionBuffer.entries.filter { $0.workspaceID == workspaceID }
    }

    /// A persistence await can let another command finish and publish diagnostic evidence.
    /// Carry that live evidence forward, never a captured copy; all decision-bearing fields
    /// still come exclusively from the caller's existing canonical transition.
    private func installRecordPreservingDiagnostics(_ record: WorkspaceRecord) {
        let workspaceID = record.document.workspaceID
        let current = records[workspaceID]
        var replacement = record
        replacement.executionRevision = resolvedExecutionRevision(
            workspaceID: workspaceID,
            previousDocument: current?.document,
            previousHealth: current?.health,
            previousWorkingRevision: current?.revisions.workingRevision,
            previousExecutionRevision: current?.executionRevision,
            nextDocument: replacement.document,
            nextHealth: replacement.health,
            nextWorkingRevision: replacement.revisions.workingRevision,
            preservesCanonicalLineage: true
        )
        replacement.workspacePlacementRevision = resolvedWorkspacePlacementRevision(
            workspaceID: workspaceID,
            previousDocument: current?.document,
            previousHealth: current?.health,
            previousWorkingRevision: current?.revisions.workingRevision,
            previousPlacementRevision: current?.workspacePlacementRevision,
            nextDocument: replacement.document,
            nextHealth: replacement.health,
            nextWorkingRevision: replacement.revisions.workingRevision,
            preservesCanonicalLineage: true
        )
        replacement.contextExecutionRevisions = resolvedContextExecutionRevisions(
            workspaceID: workspaceID,
            previousDocument: current?.document,
            previousHealth: current?.health,
            previousWorkingRevision: current?.revisions.workingRevision,
            previousContextExecutionRevisions: current?.contextExecutionRevisions ?? [:],
            nextDocument: replacement.document,
            nextHealth: replacement.health,
            nextWorkingRevision: replacement.revisions.workingRevision,
            nextContextRevisions: replacement.contextRevisions,
            preservesCanonicalLineage: true
        )
        // A new saved baseline ends the old dirty lineage. Keep its origin only for a
        // clean transition's dirtyCleared event, or while the same dirty lineage advances.
        let continuesDirtyLineage = current?.revisions.dirtyRevision != nil
            && current?.revisions.savedRevision == record.revisions.savedRevision
            && (current?.revisions.workingRevision ?? 0) <= record.revisions.workingRevision
        replacement.diagnosticDirtyOrigin = record.revisions.dirtyRevision == nil || continuesDirtyLineage
            ? current?.diagnosticDirtyOrigin : nil
        replacement.diagnosticLastSave = current?.diagnosticLastSave
        updateWorkspaceLocationIndex(previous: current, next: replacement)
        if current?.document != replacement.document { invalidateCanonicalPublication(for: workspaceID) }
        revokeChangedExecutionFences(previous: current, next: replacement)
        unchangedReloadStamps.removeValue(forKey: workspaceID)
        records[workspaceID] = replacement
    }

    private func recordReconstruction(_ workspaceID: UUID) {
        if let dirty = records[workspaceID]?.revisions.dirtyRevision,
           records[workspaceID]?.diagnosticDirtyOrigin == nil
        {
            records[workspaceID]?.diagnosticDirtyOrigin = .init(revision: dirty, operation: .reconstruction, operationID: nil)
        }
        if records[workspaceID]?.revisions.dirtyRevision == nil,
           records[workspaceID]?.diagnosticDirtyOrigin != nil
        {
            recordTransition(.dirtyCleared, workspaceID: workspaceID, operation: .reconstruction)
            records[workspaceID]?.diagnosticDirtyOrigin = nil
        }
        recordTransition(.reconstructed, workspaceID: workspaceID, operation: .reconstruction)
    }

    @discardableResult
    private func recordTransition(
        _ transition: DomainWorkspaceTransitionDiagnostic.Transition,
        workspaceID: UUID,
        operation: DomainWorkspaceTransitionDiagnostic.Operation,
        operationID: UUID? = nil,
        saveGeneration: UInt64? = nil,
        error: DomainCommandErrorCode? = nil
    ) -> DomainWorkspaceTransitionDiagnostic {
        let record = records[workspaceID]
        let pending = pendingDiagnosticSaves.values.filter { $0.workspaceID == workspaceID }
        let entry = DomainWorkspaceTransitionDiagnostic(
            runtimeID: identity.runtimeID, lifecycleGeneration: identity.lifecycleGeneration,
            workspaceID: workspaceID, sequence: transitionBuffer.nextSequence(),
            uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds,
            catalogRevision: catalogRevision, snapshotSequence: publicationSequence,
            revisions: record?.revisions,
            workingDiffersFromSaved: record.map { $0.document.contentDigest != $0.savedDigest },
            dirtyOrigin: record?.diagnosticDirtyOrigin,
            pendingSaveState: pending.contains { $0.state == .started } ? .started : pending.isEmpty ? .none : .scheduled,
            lastSave: record?.diagnosticLastSave, pendingSaveCount: pending.count,
            saveGeneration: saveGeneration ?? pending.map(\.generation).max(),
            transition: transition, operation: operation, operationID: operationID,
            admissionState: .classify(health: record?.health, revisions: record?.revisions, pendingSaveCount: pending.count), error: error
        )
        transitionBuffer.append(entry)
        return entry
    }

    /// Opening one workspace must not wait for unrelated documents and recovery journals.
    /// Mutations still use the fully bootstrapped command authority. This cold read uses the
    /// same persisted catalog, tombstones and working journal as bootstrap, without publishing
    /// a partial catalog or installing a second mutable record store.
    func activationSnapshot(workspaceID: UUID, fileURL: URL) async -> DomainWorkspaceActivationSnapshot {
        if didBootstrap {
            return .init(workspace: canonicalWorkspaceSnapshot(workspaceID), publicationSequence: publicationSequence, catalogRevision: catalogRevision)
        }
        let refreshed = await persistence.refreshWorkspace(workspaceID: workspaceID, fallbackFileURL: fileURL, requireCatalogMembership: true)
        // Bootstrap may have completed while the file read was suspended. Its current working
        // state wins over the earlier disk read, including a concurrent retirement or deletion.
        if didBootstrap {
            return .init(workspace: canonicalWorkspaceSnapshot(workspaceID), publicationSequence: publicationSequence, catalogRevision: catalogRevision)
        }
        let workspace: DomainWorkspaceSnapshot? = if let refreshed, refreshed.health.acceptsMutations, !refreshed.workspaceIsDeleted,
                                                     let loaded = refreshed.workspace
        {
            DomainWorkspaceSnapshot(
                document: loaded.document,
                revisions: loaded.revisions,
                health: loaded.health,
                contexts: loaded.document.metadata.contexts.map {
                    DomainContextSnapshot(metadata: $0, revisions: loaded.contextRevisions[$0.identity.contextID] ?? loaded.revisions, health: loaded.health)
                }
            )
        } else {
            nil
        }
        return .init(workspace: workspace, publicationSequence: publicationSequence, catalogRevision: refreshed?.catalogRevision ?? catalogRevision)
    }

    func contextSnapshot(_ identity: DomainContextIdentity) -> DomainContextSnapshot? {
        workspaceSnapshot(identity.workspaceID)?.contexts.first {
            $0.metadata.identity.contextID == identity.contextID
        }
    }

    func registerReadDocument(_ document: DomainWorkspaceDocument) async -> DomainWorkspaceSnapshot {
        await bootstrap()
        let previous = workspaceSnapshot(document.workspaceID)
        if let previous, previous.document.contentDigest == document.contentDigest {
            return previous
        }

        let before = previous?.revisions ?? .initial
        let nextWorking = before.workingRevision &+ 1
        let revisions = DomainRevisionState(
            workingRevision: nextWorking,
            savedRevision: before.savedRevision,
            dirtyRevision: nextWorking
        )
        let contextRevisions: [UUID: DomainRevisionState] = if let previous {
            Self.updatedContextRevisions(
                previousDocument: previous.document,
                nextDocument: document,
                previousRevisions: Dictionary(uniqueKeysWithValues: previous.contexts.map {
                    ($0.metadata.identity.contextID, $0.revisions)
                }),
                workspaceRevision: revisions
            ).revisions
        } else {
            Dictionary(uniqueKeysWithValues: document.metadata.contexts.map {
                ($0.identity.contextID, revisions)
            })
        }
        let executionRevision = resolvedExecutionRevision(
            workspaceID: document.workspaceID,
            previousDocument: previous?.document,
            previousHealth: previous?.health,
            previousWorkingRevision: previous?.revisions.workingRevision,
            previousExecutionRevision: previous?.executionRevision,
            nextDocument: document,
            nextHealth: .writable,
            nextWorkingRevision: nextWorking,
            preservesCanonicalLineage: false
        )
        let placementRevision = resolvedWorkspacePlacementRevision(
            workspaceID: document.workspaceID,
            previousDocument: previous?.document,
            previousHealth: previous?.health,
            previousWorkingRevision: previous?.revisions.workingRevision,
            previousPlacementRevision: previous?.workspacePlacementRevision,
            nextDocument: document,
            nextHealth: .writable,
            nextWorkingRevision: nextWorking,
            preservesCanonicalLineage: false
        )
        let previousContextExecutionRevisions = previous.map {
            Dictionary(uniqueKeysWithValues: $0.contexts.map {
                ($0.metadata.identity.contextID, $0.executionRevision)
            })
        } ?? [:]
        let contextExecutionRevisions = resolvedContextExecutionRevisions(
            workspaceID: document.workspaceID,
            previousDocument: previous?.document,
            previousHealth: previous?.health,
            previousWorkingRevision: previous?.revisions.workingRevision,
            previousContextExecutionRevisions: previousContextExecutionRevisions,
            nextDocument: document,
            nextHealth: .writable,
            nextWorkingRevision: nextWorking,
            nextContextRevisions: contextRevisions,
            preservesCanonicalLineage: false
        )
        let registration = DomainWorkspaceSnapshot(
            document: document,
            revisions: revisions,
            executionRevision: executionRevision,
            workspacePlacementRevision: placementRevision,
            health: .writable,
            contexts: document.metadata.contexts.map { metadata in
                let contextRev = contextRevisions[metadata.identity.contextID] ?? revisions
                return DomainContextSnapshot(
                    metadata: metadata,
                    revisions: contextRev,
                    executionRevision: contextExecutionRevisions[metadata.identity.contextID] ?? contextRev.workingRevision,
                    health: .writable
                )
            }
        )
        readRegistrations[document.workspaceID] = registration
        return registration
    }

    private func unavailableDocumentCandidate(_ id: UUID) -> DomainPersistenceBootstrap.UnavailableWorkspace? {
        guard let entry = unavailableWorkspaces[id], entry.reason == "workspace_document_unavailable",
              records[id] == nil, !deletedWorkspaceIDs.contains(id), entry.fileURL.isFileURL,
              entry.fileURL.lastPathComponent == "workspace.json" else { return nil }
        return entry
    }

    func unavailableDocumentURLs(for ids: Set<UUID>) -> [URL] {
        ids.compactMap { unavailableDocumentCandidate($0)?.fileURL }
    }

    func unavailableWorkspacesAreProvenAbsent(_ ids: Set<UUID>) async -> Bool {
        guard !ids.isEmpty else { return true }
        guard didBootstrap, health.acceptsMutations, !Task.isCancelled else { return false }
        let revision = catalogRevision
        let candidates = ids.compactMap { unavailableDocumentCandidate($0) }
        guard candidates.count == ids.count else { return false }
        var registrations = records.mapValues { $0.document.fileURL }
        for candidate in candidates {
            registrations[candidate.workspaceID] = candidate.fileURL
        }
        guard await persistence.unavailableDocumentsAreProvenAbsent(
            candidates, catalogRevision: revision, registrations: registrations
        ), !Task.isCancelled, health.acceptsMutations, revision == catalogRevision else { return false }
        // Recovery may replace a registration without changing the durable catalog revision.
        return candidates.allSatisfy { unavailableDocumentCandidate($0.workspaceID) == $0 }
            && records.count + candidates.count == registrations.count
            && records.allSatisfy { registrations[$0.key] == $0.value.document.fileURL }
    }

    func readySnapshot() async -> DomainWorkspaceCatalogSnapshot {
        await bootstrap()
        return snapshot()
    }

    func fastCatalogSummarySnapshot() async -> DomainWorkspaceCatalogSummarySnapshot {
        if didBootstrap {
            return catalogSummarySnapshotFromRecords()
        }
        let loaded = await persistence.loadFastCatalogSummary()
        if didBootstrap {
            return catalogSummarySnapshotFromRecords()
        }
        return DomainWorkspaceCatalogSummarySnapshot(
            runtimeIdentity: identity,
            isBootstrapped: false,
            publicationSequence: publicationSequence,
            catalogRevision: loaded.catalogRevision,
            health: loaded.health,
            entries: loaded.entries,
            unavailableWorkspaceIDs: loaded.unavailableWorkspaceIDs
        )
    }

    func readyCatalogSummarySnapshot() async -> DomainWorkspaceCatalogSummarySnapshot {
        await bootstrap()
        return catalogSummarySnapshotFromRecords()
    }

    func catalogSummarySubscription() async -> DomainWorkspaceCatalogSummarySubscription {
        let token = UUID()
        let stream = AsyncStream<DomainWorkspaceEvent>(bufferingPolicy: .bufferingNewest(256)) { continuation in
            subscribers[token] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(token) }
            }
        }
        let initialSnapshot = await fastCatalogSummarySnapshot()
        return DomainWorkspaceCatalogSummarySubscription(snapshot: initialSnapshot, events: stream)
    }

    private func catalogSummarySnapshotFromRecords() -> DomainWorkspaceCatalogSummarySnapshot {
        let entries = records.values
            .map { DomainWorkspaceCatalogEntry(from: makeSnapshot($0)) }
            .sorted {
                let lhs = $0.name.localizedCaseInsensitiveCompare($1.name)
                if lhs != .orderedSame { return lhs == .orderedAscending }
                return $0.workspaceID.uuidString < $1.workspaceID.uuidString
            }
        return DomainWorkspaceCatalogSummarySnapshot(
            runtimeIdentity: identity,
            isBootstrapped: didBootstrap,
            publicationSequence: publicationSequence,
            catalogRevision: catalogRevision,
            health: health,
            entries: entries,
            unavailableWorkspaceIDs: Set(unavailableWorkspaces.keys)
                .subtracting(records.keys)
                .subtracting(deletedWorkspaceIDs)
        )
    }

    func exactRootSelection(canonicalRootPath: String) async throws -> DomainExactRootSelection {
        await bootstrap()
        await acquireCatalogMutation()
        defer { releaseCatalogMutation() }
        return try await selectExactRoot(canonicalRootPath: canonicalRootPath)
    }

    func readySubscription() async -> DomainWorkspaceSnapshotSubscription {
        await bootstrap()
        return subscribe()
    }

    private func subscribe() -> DomainWorkspaceSnapshotSubscription {
        let token = UUID()
        let stream = AsyncStream<DomainWorkspaceEvent>(bufferingPolicy: .bufferingNewest(256)) { continuation in
            subscribers[token] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(token) }
            }
        }
        return DomainWorkspaceSnapshotSubscription(snapshot: snapshot(), events: stream)
    }

    func execute(_ envelope: DomainWorkspaceCommandEnvelope) async -> DomainCommandOutcome {
        guard case let .saveWorkspaceDocument(workspaceID) = envelope.command else {
            return await executeCommand(envelope)
        }
        // Track the command lifetime, including validation/replay failures before disk I/O.
        // This does not claim ownership of any presentation-layer debounce or user intent.
        nextSaveGeneration &+= 1
        let generation = nextSaveGeneration
        let token = UUID()
        pendingDiagnosticSaves[token] = (workspaceID, generation, .scheduled)
        recordTransition(
            .saveScheduled,
            workspaceID: workspaceID,
            operation: .saveWorkspace,
            operationID: envelope.operationID,
            saveGeneration: generation
        )
        let outcome = await executeCommand(envelope, diagnosticSaveGeneration: generation)
        pendingDiagnosticSaves.removeValue(forKey: token)
        let terminal: DomainWorkspaceTransitionDiagnostic.Transition = switch outcome.disposition {
        case .applied, .unchanged:
            .saveCompleted
        case .deduplicated:
            outcome.errorCode == nil ? .saveCompleted : .saveFailed
        case .conflict:
            outcome.errorCode == .stateConflict ? .saveSuperseded : .saveFailed
        default:
            outcome.errorCode == .cancelled ? .saveCancelled : .saveFailed
        }
        records[workspaceID]?.diagnosticLastSave = .init(
            generation: generation, operationID: envelope.operationID,
            attemptedRevision: envelope.expectedWorkspaceRevision ?? outcome.before?.workingRevision, transition: terminal, error: outcome.errorCode
        )
        recordTransition(
            terminal,
            workspaceID: workspaceID,
            operation: .saveWorkspace,
            operationID: envelope.operationID,
            saveGeneration: generation,
            error: outcome.errorCode
        )
        return outcome
    }

    func executeContextMutation(
        _ envelope: DomainWorkspaceCommandEnvelope, requiresMatchingSavedDocument: Bool = false,
        validatesOrigin: @escaping @Sendable () async -> Bool
    ) async -> DomainCommandOutcome {
        await executeCommand(envelope, requiresMatchingSavedDocument: requiresMatchingSavedDocument, validatesOrigin: validatesOrigin)
    }

    private func executeCommand(
        _ envelope: DomainWorkspaceCommandEnvelope, diagnosticSaveGeneration: UInt64? = nil,
        requiresMatchingSavedDocument: Bool = false, validatesOrigin: (@Sendable () async -> Bool)? = nil
    ) async -> DomainCommandOutcome {
        await bootstrap()
        let fingerprint = envelope.fingerprint
        let workspaceID = envelope.workspaceID
        if let recorded = await recordedOutcome(
            for: envelope,
            fingerprint: fingerprint
        ) {
            return recorded
        }
        if let document = commandDocument(envelope.command),
           let diagnostic = invalidDocumentDiagnostic(document)
        {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .invalid,
                errorCode: .invalidDocument,
                diagnostic: diagnostic
            )
        }
        if rejectsEphemeralPersistence(envelope.command) {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .invalid,
                errorCode: .invalidDocument,
                diagnostic: "ephemeral_workspace_not_persistable"
            )
        }
        if let rejection = catalogRejection(for: envelope, fingerprint: fingerprint) { return rejection }
        if envelope.conflictRecoveryPolicy == .failClosed,
           envelope.expectedWorkspaceRevision == nil
        {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .invalid,
                errorCode: .stateConflict,
                diagnostic: "fail_closed_requires_workspace_revision"
            )
        }

        let outcome: DomainCommandOutcome = switch envelope.command {
        case let .createWorkspace(document):
            await createWorkspace(document, envelope: envelope, fingerprint: fingerprint, validatesOrigin: validatesOrigin)
        case let .resolveOrCreateWorkspaceForExactRoot(document, canonicalRootPath):
            await resolveOrCreateWorkspaceForExactRoot(
                document,
                canonicalRootPath: canonicalRootPath,
                envelope: envelope,
                fingerprint: fingerprint
            )
        case let .replaceWorkingDocument(document):
            await performWorkspaceMutation(document.workspaceID, envelope: envelope, fingerprint: fingerprint) { authority in
                try await authority.replaceWorkingDocument(
                    document, envelope: envelope, fingerprint: fingerprint,
                    requiresMatchingSavedDocument: requiresMatchingSavedDocument, validatesOrigin: validatesOrigin
                )
            }
        case let .updateWorkspaceMetadata(workspaceID, patch):
            await performWorkspaceMutation(workspaceID, envelope: envelope, fingerprint: fingerprint) { authority in
                try await authority.updateWorkspaceMetadata(workspaceID, patch: patch, envelope: envelope, fingerprint: fingerprint)
            }
        case let .saveWorkspaceDocument(workspaceID):
            await saveWorkspace(
                workspaceID,
                envelope: envelope,
                fingerprint: fingerprint,
                allowsCASRecovery: envelope.conflictRecoveryPolicy != .failClosed,
                allowsExternalRecovery: envelope.conflictRecoveryPolicy != .failClosed,
                diagnosticSaveGeneration: diagnosticSaveGeneration
            )
        case let .resolveExternalConflict(workspaceID, acceptExternal, protectedAgentIdentities):
            await resolveExternalConflict(
                workspaceID,
                acceptExternal: acceptExternal,
                protectedAgentIdentities: protectedAgentIdentities,
                envelope: envelope,
                fingerprint: fingerprint
            )
        case let .deleteWorkspace(workspaceID):
            await deleteWorkspace(workspaceID, envelope: envelope, fingerprint: fingerprint)
        }
        invalidateReadRegistrationIfSuperseded(
            workspaceID: workspaceID,
            disposition: outcome.disposition,
            resultingDigest: outcome.resultingDigest
        )
        return outcome
    }

    /// Keep the read overlay while persistence is suspended/re-entrant. Any completed canonical
    /// transition supersedes it, including a different newer document and a deduplicated replay
    /// of a completed command. A failed command must not reopen the publication race, so replayed
    /// transients key on the original recorded disposition, never on the replay's `.deduplicated`.
    private func invalidateReadRegistrationIfSuperseded(
        workspaceID: UUID?,
        disposition: DomainCommandDisposition,
        resultingDigest: String?
    ) {
        guard let workspaceID,
              let registration = readRegistrations[workspaceID]
        else { return }
        switch disposition {
        case .applied, .deduplicated:
            readRegistrations.removeValue(forKey: workspaceID)
        case .unchanged where resultingDigest == nil
            || resultingDigest == registration.document.contentDigest:
            readRegistrations.removeValue(forKey: workspaceID)
        default:
            break
        }
    }

    private func catalogRejection(
        for envelope: DomainWorkspaceCommandEnvelope, fingerprint: String
    ) -> DomainCommandOutcome? {
        if let workspaceID = envelope.workspaceID, unavailableWorkspaces[workspaceID] != nil {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .readOnly,
                errorCode: .runtimeReadOnlyDegraded,
                diagnostic: "workspace_document_unavailable"
            )
        }
        guard health.acceptsMutations else {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .readOnly,
                errorCode: .runtimeReadOnlyDegraded,
                diagnostic: "runtime_authority_not_writable"
            )
        }
        if let expected = envelope.expectedCatalogRevision, expected != catalogRevision {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .conflict,
                errorCode: .stateConflict,
                diagnostic: "catalog_revision_mismatch"
            )
        }
        return nil
    }

    private func rejectsEphemeralPersistence(_ command: DomainWorkspaceCommand) -> Bool {
        switch command {
        case let .createWorkspace(document),
             let .resolveOrCreateWorkspaceForExactRoot(document, _),
             let .replaceWorkingDocument(document):
            document.metadata.isEphemeral
        case let .saveWorkspaceDocument(workspaceID),
             let .updateWorkspaceMetadata(workspaceID, _),
             let .resolveExternalConflict(workspaceID, _, _):
            records[workspaceID]?.document.metadata.isEphemeral == true
        case .deleteWorkspace:
            false
        }
    }

    private func commandDocument(_ command: DomainWorkspaceCommand) -> DomainWorkspaceDocument? {
        switch command {
        case let .createWorkspace(document),
             let .resolveOrCreateWorkspaceForExactRoot(document, _),
             let .replaceWorkingDocument(document):
            document
        case .updateWorkspaceMetadata, .saveWorkspaceDocument, .deleteWorkspace, .resolveExternalConflict:
            nil
        }
    }

    private func invalidDocumentDiagnostic(_ document: DomainWorkspaceDocument) -> String? {
        guard document.metadata.workspaceID == document.workspaceID else {
            return "workspace_document_id_mismatch"
        }
        var contextIDs = Set<UUID>()
        for context in document.metadata.contexts {
            guard context.identity.workspaceID == document.workspaceID else {
                return "context_workspace_id_mismatch"
            }
            guard contextIDs.insert(context.identity.contextID).inserted else {
                return "duplicate_context_id"
            }
        }
        return nil
    }

    private func recordedOutcome(
        for envelope: DomainWorkspaceCommandEnvelope,
        fingerprint: String
    ) async -> DomainCommandOutcome? {
        let workspaceID = envelope.workspaceID
        if let record = workspaceID.flatMap({ records[$0] }),
           let prior = record.operationIndex[envelope.operationID]
        {
            guard prior.fingerprint == fingerprint else {
                return collisionOutcome(envelope.operationID, workspace: makeSnapshot(record))
            }
            if prior.disposition == .applied || prior.disposition == .unchanged,
               case let .createWorkspace(document) = envelope.command
            {
                do {
                    catalogRevision = try await max(
                        catalogRevision,
                        persistence.repairRecoveredCreate(document: document, now: Date())
                    )
                } catch {
                    return persistenceFailureOutcome(envelope, record: record, error: error)
                }
            }
            publish(
                kind: .operationDeduplicated,
                workspaceID: workspaceID,
                contextID: nil,
                operationID: envelope.operationID,
                origin: envelope.origin,
                revisions: record.revisions,
                diagnostic: nil
            )
            invalidateReadRegistrationIfSuperseded(
                workspaceID: workspaceID,
                disposition: prior.disposition,
                resultingDigest: prior.resultingDigest
            )
            return replayOutcome(
                prior,
                command: envelope.command,
                fallbackWorkspace: makeSnapshot(record)
            )
        }
        if let prior = globalOperations[envelope.operationID] {
            guard prior.fingerprint == fingerprint else {
                return collisionOutcome(envelope.operationID, workspace: nil)
            }
            if prior.disposition == .applied || prior.disposition == .unchanged,
               case let .createWorkspace(document) = envelope.command
            {
                do {
                    catalogRevision = try await max(
                        catalogRevision,
                        persistence.repairRecoveredCreate(document: document, now: Date())
                    )
                } catch {
                    return persistenceFailureOutcome(
                        envelope,
                        record: records[document.workspaceID],
                        error: error
                    )
                }
            }
            invalidateReadRegistrationIfSuperseded(
                workspaceID: workspaceID,
                disposition: prior.disposition,
                resultingDigest: prior.resultingDigest
            )
            return replayOutcome(
                prior,
                command: envelope.command,
                fallbackWorkspace: workspaceID.flatMap(canonicalWorkspaceSnapshot)
            )
        }
        return nil
    }

    private func replayOutcome(
        _ prior: DomainRecordedOperation,
        command: DomainWorkspaceCommand,
        fallbackWorkspace: DomainWorkspaceSnapshot?
    ) -> DomainCommandOutcome {
        guard case .resolveOrCreateWorkspaceForExactRoot = command,
              prior.disposition == .applied || prior.disposition == .unchanged
        else {
            return prior.outcome(workspace: fallbackWorkspace)
        }

        // Records retain only a command fingerprint, so validate where the command is known.
        // Exact-root success has always required identity and provenance; generic records have not.
        guard let resultingWorkspaceID = prior.resultingWorkspaceID,
              prior.exactRootResolution == .created || prior.exactRootResolution == .reused
        else {
            return failedReplayOutcome(
                prior,
                errorCode: .invalidDocument,
                diagnostic: "exact_root_record_missing_result_identity_or_provenance"
            )
        }
        if let record = records[resultingWorkspaceID] {
            return prior.outcome(workspace: makeSnapshot(record))
        }
        return failedReplayOutcome(
            prior,
            errorCode: .workspaceUnavailable,
            diagnostic: deletedWorkspaceIDs.contains(resultingWorkspaceID)
                ? "recorded_result_workspace_deleted"
                : "recorded_result_workspace_unavailable"
        )
    }

    private func failedReplayOutcome(
        _ prior: DomainRecordedOperation,
        errorCode: DomainCommandErrorCode,
        diagnostic: String
    ) -> DomainCommandOutcome {
        DomainCommandOutcome(
            operationID: prior.operationID,
            disposition: .failed,
            before: prior.before,
            after: prior.after,
            catalogRevision: catalogRevision,
            resultingDigest: prior.resultingDigest,
            errorCode: errorCode,
            diagnostic: diagnostic,
            workspace: nil,
            exactRootResolution: prior.exactRootResolution
        )
    }

    /// Apply a recovery read only after the caller revalidates the actor state
    /// it observed before suspending. A nil stamp clears any stale proof.
    private func recoveredWorkspace(
        _ result: DomainWorkspaceReloadResult,
        for id: UUID
    ) -> DomainPersistenceBootstrap.Workspace? {
        switch result {
        case .unchanged:
            return nil
        case let .unavailable(stamp):
            unchangedReloadStamps[id] = stamp
        case let .loaded(workspace, stamp):
            if workspace.health.acceptsMutations { return workspace }
            unchangedReloadStamps[id] = stamp
        }
        return nil
    }

    func reloadExternalChanges() async -> DomainExternalReloadActivity {
        await bootstrap()
        guard !Task.isCancelled else { return .recoveryPending }
        var changed = false
        var recoveryPending = false

        let observedCatalogRevision: UInt64?
        do {
            observedCatalogRevision = try await persistence.currentCatalogRevision()
        } catch DomainPersistenceError.cancelled {
            return .recoveryPending
        } catch is CancellationError {
            return .recoveryPending
        } catch {
            let degraded = DomainAuthorityHealth.degradedReadOnly(
                reason: "workspace_catalog_probe_failed"
            )
            if health != degraded {
                health = degraded
                publish(
                    kind: .degraded,
                    workspaceID: nil,
                    contextID: nil,
                    operationID: nil,
                    revisions: nil,
                    diagnostic: "workspace_catalog_probe_failed"
                )
            }
            return .recoveryPending
        }

        let catalogChanged = observedCatalogRevision.map { $0 != catalogRevision }
            ?? (catalogRevision != 0)
        if catalogChanged || !health.acceptsMutations {
            let durableCatalog = await persistence.bootstrap()
            guard !Task.isCancelled else { return .recoveryPending }
            let previousHealth = health
            health = durableCatalog.health
            catalogRevision = max(catalogRevision, durableCatalog.catalogRevision)
            deletedWorkspaceIDs = durableCatalog.deletedWorkspaceIDs
            for operation in durableCatalog.deletedOperations
                + durableCatalog.workspaces.flatMap(\.operations)
            {
                globalOperations.insert(operation)
            }
            for workspaceID in durableCatalog.deletedWorkspaceIDs.sorted(by: {
                $0.uuidString < $1.uuidString
            }) {
                unavailableWorkspaces.removeValue(forKey: workspaceID)
                if removeCanonicalRecord(workspaceID) != nil {
                    readRegistrations.removeValue(forKey: workspaceID)
                    changed = true
                    publish(
                        kind: .workspaceDeleted,
                        workspaceID: workspaceID,
                        contextID: nil,
                        operationID: nil,
                        revisions: nil,
                        diagnostic: "external_catalog_deletion"
                    )
                }
            }
            for unavailable in durableCatalog.unavailableWorkspaces {
                guard records[unavailable.workspaceID] == nil else { continue }
                unchangedReloadStamps.removeValue(forKey: unavailable.workspaceID)
                unavailableWorkspaces[unavailable.workspaceID] = unavailable
                recoveryPending = true
            }
            for workspace in durableCatalog.workspaces
                where records[workspace.document.workspaceID] == nil
            {
                let workspaceID = workspace.document.workspaceID
                installRecordPreservingDiagnostics(makeRecord(from: workspace))
                readRegistrations.removeValue(forKey: workspaceID)
                unavailableWorkspaces.removeValue(forKey: workspaceID)
                changed = true
                publish(
                    kind: .externalReloaded,
                    workspaceID: workspaceID,
                    contextID: nil,
                    operationID: nil,
                    revisions: workspace.revisions,
                    diagnostic: "external_catalog_addition"
                )
            }
            if previousHealth != health {
                changed = true
                publish(
                    kind: health.acceptsMutations ? .externalReloaded : .degraded,
                    workspaceID: nil,
                    contextID: nil,
                    operationID: nil,
                    revisions: nil,
                    diagnostic: health.acceptsMutations
                        ? "workspace_catalog_recovered"
                        : "workspace_catalog_degraded"
                )
            }
            recoveryPending = recoveryPending || !health.acceptsMutations
        }

        for workspaceID in unavailableWorkspaces.keys.sorted(by: {
            $0.uuidString < $1.uuidString
        }) {
            guard let unavailable = unavailableWorkspaces[workspaceID] else { continue }
            let reloadResult = await persistence.reloadWorkspaceIfChanged(
                workspaceID: workspaceID,
                fileURL: unavailable.fileURL,
                unchangedStamp: unchangedReloadStamps[workspaceID]
            )
            guard !Task.isCancelled else { return .recoveryPending }
            guard unavailableWorkspaces[workspaceID] == unavailable, records[workspaceID] == nil,
                  let recovered = recoveredWorkspace(reloadResult, for: workspaceID)
            else {
                recoveryPending = true
                continue
            }
            installRecordPreservingDiagnostics(makeRecord(from: recovered))
            readRegistrations.removeValue(forKey: workspaceID)
            unavailableWorkspaces.removeValue(forKey: workspaceID)
            changed = true
            publish(
                kind: .externalReloaded,
                workspaceID: workspaceID,
                contextID: nil,
                operationID: nil,
                revisions: recovered.revisions,
                diagnostic: "workspace_document_recovered"
            )
        }

        for workspaceID in records.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard var current = records[workspaceID] else { continue }
            if case .externalConflict = current.health { continue }
            if case let .degradedReadOnly(reason) = current.health, !reason.hasPrefix("external_") {
                // Journal/persistence-scoped degradation heals through a full reload once the
                // sidecar state is repaired. Saved-file-scoped ("external_*") degradation is
                // recovered by the metadata probe below instead, so a journal-backed reload
                // cannot flip health back to writable while the saved document is still bad.
                let reloadResult = await persistence.reloadWorkspaceIfChanged(
                    workspaceID: workspaceID,
                    fileURL: current.document.fileURL,
                    unchangedStamp: unchangedReloadStamps[workspaceID]
                )
                guard !Task.isCancelled else { return .recoveryPending }
                guard let live = records[workspaceID],
                      live.executionRevision == current.executionRevision,
                      live.revisions == current.revisions, live.health == current.health,
                      live.document.fileURL == current.document.fileURL
                else { continue }
                if let recovered = recoveredWorkspace(reloadResult, for: workspaceID) {
                    current = makeRecord(from: recovered)
                    installRecordPreservingDiagnostics(current)
                    readRegistrations.removeValue(forKey: workspaceID)
                    changed = true
                    publish(
                        kind: .externalReloaded,
                        workspaceID: workspaceID,
                        contextID: nil,
                        operationID: nil,
                        revisions: current.revisions,
                        diagnostic: "workspace_persistence_recovered"
                    )
                } else {
                    recoveryPending = true
                    continue
                }
            }

            let observedRevision = current.revisions
            let observedSavedDigest = current.savedDigest
            let observedMetadata = current.fileMetadata
            let external = await persistence.externalDocument(
                for: makeSnapshot(current),
                savedDigest: observedSavedDigest,
                knownMetadata: observedMetadata
            )
            guard !Task.isCancelled else { return .recoveryPending }
            guard var record = records[workspaceID],
                  record.revisions == observedRevision,
                  record.savedDigest == observedSavedDigest,
                  record.fileMetadata == observedMetadata
            else { continue }

            switch external {
            case .cancelled:
                return .recoveryPending
            case let .unchanged(metadata):
                let recoveredExternalDegradation: Bool
                if case let .degradedReadOnly(reason) = record.health,
                   reason.hasPrefix("external_"),
                   record.fileMetadata != metadata
                {
                    record.health = .writable
                    record.externalDocument = nil
                    recoveredExternalDegradation = true
                    changed = true
                } else {
                    recoveredExternalDegradation = false
                }
                if record.fileMetadata != metadata || recoveredExternalDegradation {
                    record.fileMetadata = metadata
                    installRecordPreservingDiagnostics(record)
                }
                if recoveredExternalDegradation {
                    publish(
                        kind: .externalReloaded,
                        workspaceID: workspaceID,
                        contextID: nil,
                        operationID: nil,
                        revisions: record.revisions,
                        diagnostic: "external_workspace_recovered"
                    )
                } else if !record.health.acceptsMutations {
                    recoveryPending = true
                }
            case let .missing(metadata):
                // A vanished saved document (unplugged volume, external cleanup) must not
                // brick the journal-backed workspace: an explicit save rewrites it and a
                // returning file is detected by the next metadata change.
                if record.fileMetadata != metadata {
                    record.fileMetadata = metadata
                    installRecordPreservingDiagnostics(record)
                }
                if !record.health.acceptsMutations {
                    recoveryPending = true
                }
            case let .invalid(metadata):
                let degraded = DomainAuthorityHealth.degradedReadOnly(
                    reason: "external_workspace_decode_failed"
                )
                let shouldPublish = record.health != degraded
                record.health = degraded
                record.fileMetadata = metadata
                installRecordPreservingDiagnostics(record)
                recoveryPending = true
                if shouldPublish {
                    publish(
                        kind: .degraded,
                        workspaceID: workspaceID,
                        contextID: nil,
                        operationID: nil,
                        revisions: record.revisions,
                        diagnostic: "external_workspace_decode_failed"
                    )
                }
            case let .changed(document, metadata):
                if document.metadata.isEphemeral || record.document.metadata.isEphemeral {
                    record.document = document
                    record.fileMetadata = metadata
                    installRecordPreservingDiagnostics(record)
                    readRegistrations.removeValue(forKey: workspaceID)
                    publish(
                        kind: .externalReloaded,
                        workspaceID: workspaceID,
                        contextID: nil,
                        operationID: nil,
                        revisions: record.revisions,
                        diagnostic: "ephemeral_external_reload_not_persisted"
                    )
                    changed = true
                    continue
                }
                #if DEBUG
                    if let testBeforeExternalReconciliation {
                        await testBeforeExternalReconciliation(workspaceID)
                    }
                #endif
                switch await reconcileExternalDocument(
                    workspaceID: workspaceID,
                    externalDocument: document,
                    fileMetadata: metadata
                ) {
                case .applied:
                    changed = true
                case .recoveryPending, .failed, .recoveryBackupRequired:
                    recoveryPending = true
                }
            }
        }

        if changed { return .changed }
        return recoveryPending ? .recoveryPending : .unchanged
    }

    #if DEBUG
        func testSetBeforeExternalReconciliation(
            _ hook: (@Sendable (UUID) async -> Void)?
        ) {
            testBeforeExternalReconciliation = hook
        }

        func testSetBeforeWorkingPersistence(
            _ hook: (@Sendable (UUID) async -> Void)?
        ) {
            testBeforeWorkingPersistence = hook
        }

        func testSetBeforeSavedPersistence(
            _ hook: (@Sendable (UUID) async -> Void)?
        ) {
            testBeforeSavedPersistence = hook
        }

        func testSetAfterWorkspaceMutationGateAcquired(
            _ hook: (@Sendable (UUID) async -> Void)?
        ) {
            testAfterWorkspaceMutationGateAcquired = hook
        }
    #endif

    private func makeRecord(
        from workspace: DomainPersistenceBootstrap.Workspace
    ) -> WorkspaceRecord {
        WorkspaceRecord(
            document: workspace.document,
            savedDigest: workspace.savedDigest,
            revisions: workspace.revisions,
            contextRevisions: workspace.contextRevisions,
            contextTombstones: workspace.contextTombstones,
            operations: workspace.operations,
            operationIndex: BoundedDomainOperationIndex(
                capacity: Self.maximumWorkspaceOperations,
                operations: workspace.operations
            ),
            health: workspace.health,
            externalDocument: nil,
            fileMetadata: workspace.fileMetadata
        )
    }

    private func rebaseDirtyWorkingDocument(
        workspaceID: UUID,
        local: WorkspaceRecord,
        externalDocument: DomainWorkspaceDocument,
        fileMetadata: DomainFileMetadata
    ) async -> DirtyExternalRebaseResult {
        let localDocument = local.document
        guard localDocument.workspaceID == workspaceID,
              externalDocument.workspaceID == workspaceID
        else { return .failed }

        // Serialize the whole retry loop with local edits. A different authority can
        // still change the durable baseline, but a newer edit here supersedes this save.
        await acquireCatalogMutation()
        defer { releaseCatalogMutation() }
        guard let current = records[workspaceID],
              current.revisions == local.revisions,
              current.document.contentDigest == localDocument.contentDigest,
              current.savedDigest == local.savedDigest,
              current.fileMetadata == local.fileMetadata
        else { return .recoveryPending }

        // Recovery intentionally replays the captured local document as a whole-document winner.
        // A refresh updates only its durable CAS baseline; substituting refreshed bytes here would
        // silently discard this runtime's unsaved user state. The bounded loop prevents livelock.
        for attempt in 0 ..< Self.maximumCASRecoveryAttempts {
            guard var record = records[workspaceID], record.health.acceptsMutations else {
                return .failed
            }
            guard record.document.metadata.consolidatedIntoWorkspaceID
                == localDocument.metadata.consolidatedIntoWorkspaceID,
                externalDocument.metadata.consolidatedIntoWorkspaceID
                == localDocument.metadata.consolidatedIntoWorkspaceID
            else { return .recoveryPending }
            // A stale process must not replay its whole workspace over Agent tabs (or pinned
            // tabs) that appeared in the newer saved document. Fail closed rather than silently
            // orphaning those sessions.
            guard Self.protectedAgentIdentityConflict(
                local: externalDocument,
                external: localDocument,
                callerClaims: []
            ) == nil else { return .recoveryPending }
            let before = record.revisions
            let restoresCapturedDocument = record.document.contentDigest != localDocument.contentDigest
            let revisions: DomainRevisionState
            let contextRevisions: [UUID: DomainRevisionState]
            let contextTombstones: [UUID: UInt64]
            if restoresCapturedDocument {
                let nextWorking = before.workingRevision &+ 1
                revisions = DomainRevisionState(
                    workingRevision: nextWorking,
                    savedRevision: before.savedRevision,
                    dirtyRevision: nextWorking
                )
                let contextUpdate = Self.updatedContextRevisions(
                    previousDocument: record.document,
                    nextDocument: localDocument,
                    previousRevisions: record.contextRevisions,
                    workspaceRevision: revisions
                )
                contextRevisions = contextUpdate.revisions
                contextTombstones = record.contextTombstones.merging(
                    contextUpdate.tombstones
                ) { _, new in new }
            } else {
                revisions = before
                contextRevisions = record.contextRevisions
                contextTombstones = record.contextTombstones
            }

            do {
                let persisted = try await persistence.persistConflictRebase(
                    document: localDocument,
                    externalSavedDigest: externalDocument.contentDigest,
                    expectedRevisions: before,
                    newRevisions: revisions,
                    contextRevisions: contextRevisions,
                    contextTombstones: contextTombstones,
                    operations: record.operations,
                    now: Date()
                )
                catalogRevision = max(catalogRevision, persisted.catalogRevision)
                record.document = localDocument
                record.savedDigest = persisted.journal.savedDigest
                record.revisions = persisted.journal.revisions
                record.contextRevisions = persisted.journal.contextRevisions
                record.contextTombstones = persisted.journal.contextTombstones
                record.operations = persisted.journal.operations
                record.operationIndex.replace(with: persisted.journal.operations)
                record.health = .writable
                record.externalDocument = nil
                record.fileMetadata = fileMetadata
                installRecordPreservingDiagnostics(record)
                readRegistrations.removeValue(forKey: workspaceID)
                publish(
                    kind: .workingStateCommitted,
                    workspaceID: workspaceID,
                    contextID: nil,
                    operationID: nil,
                    revisions: record.revisions,
                    diagnostic: restoresCapturedDocument
                        ? "external_document_rebased_after_revision_replay"
                        : "external_document_rebased_keeping_local"
                )
                return .applied
            } catch let error as DomainPersistenceError {
                switch error {
                case .stateConflict:
                    await refreshAfterCASConflict(
                        workspaceID: workspaceID,
                        fileURL: localDocument.fileURL
                    )
                    if Task.isCancelled { return .recoveryPending }
                    if attempt + 1 < Self.maximumCASRecoveryAttempts { continue }
                    return .recoveryPending
                case .externalDocumentConflict, .cancelled:
                    return .recoveryPending
                case .recoveryBackupRequired:
                    return .recoveryBackupRequired(error)
                default:
                    if var current = records[workspaceID] {
                        current.health = .degradedReadOnly(
                            reason: "workspace_persistence_rebase_failed"
                        )
                        installRecordPreservingDiagnostics(current)
                        publish(
                            kind: .degraded,
                            workspaceID: workspaceID,
                            contextID: nil,
                            operationID: nil,
                            revisions: current.revisions,
                            diagnostic: "workspace_persistence_rebase_failed"
                        )
                    }
                    return .failed
                }
            } catch is CancellationError {
                return .recoveryPending
            } catch {
                if var current = records[workspaceID] {
                    current.health = .degradedReadOnly(
                        reason: "workspace_persistence_rebase_failed"
                    )
                    installRecordPreservingDiagnostics(current)
                    publish(
                        kind: .degraded,
                        workspaceID: workspaceID,
                        contextID: nil,
                        operationID: nil,
                        revisions: current.revisions,
                        diagnostic: "workspace_persistence_rebase_failed"
                    )
                }
                return .failed
            }
        }
        return .recoveryPending
    }

    private func replayCapturedWorkingDocument(
        workspaceID: UUID,
        localDocument: DomainWorkspaceDocument
    ) async -> DirtyExternalRebaseResult {
        guard localDocument.workspaceID == workspaceID,
              var record = records[workspaceID],
              record.health.acceptsMutations
        else { return .failed }
        guard record.document.metadata.consolidatedIntoWorkspaceID
            == localDocument.metadata.consolidatedIntoWorkspaceID
        else { return .recoveryPending }
        guard record.document.contentDigest != localDocument.contentDigest else {
            return .applied
        }
        guard Self.protectedAgentIdentityConflict(
            local: record.document,
            external: localDocument,
            callerClaims: []
        ) == nil else { return .recoveryPending }

        let before = record.revisions
        let nextWorking = before.workingRevision &+ 1
        let revisions = DomainRevisionState(
            workingRevision: nextWorking,
            savedRevision: before.savedRevision,
            dirtyRevision: nextWorking
        )
        let contextUpdate = Self.updatedContextRevisions(
            previousDocument: record.document,
            nextDocument: localDocument,
            previousRevisions: record.contextRevisions,
            workspaceRevision: revisions
        )
        do {
            let persisted = try await persistence.persistWorking(
                document: localDocument,
                expectedRevision: before.workingRevision,
                newRevision: revisions,
                contextRevisions: contextUpdate.revisions,
                contextTombstones: record.contextTombstones.merging(
                    contextUpdate.tombstones
                ) { _, new in new },
                operation: nil,
                requiresMatchingConsolidationLifecycle: true,
                now: Date()
            )
            catalogRevision = max(catalogRevision, persisted.catalogRevision)
            record.document = localDocument
            record.savedDigest = persisted.journal.savedDigest
            record.revisions = persisted.journal.revisions
            record.contextRevisions = persisted.journal.contextRevisions
            record.contextTombstones = persisted.journal.contextTombstones
            record.operations = persisted.journal.operations
            record.operationIndex.replace(with: persisted.journal.operations)
            record.health = .writable
            record.externalDocument = nil
            installRecordPreservingDiagnostics(record)
            readRegistrations.removeValue(forKey: workspaceID)
            publish(
                kind: .workingStateCommitted,
                workspaceID: workspaceID,
                contextID: nil,
                operationID: nil,
                revisions: record.revisions,
                diagnostic: "working_document_replayed_after_save_revision_race"
            )
            return .applied
        } catch let error as DomainPersistenceError {
            if case .stateConflict = error {
                await refreshAfterCASConflict(
                    workspaceID: workspaceID,
                    fileURL: localDocument.fileURL
                )
                return .recoveryPending
            }
            if case .cancelled = error { return .recoveryPending }
            if case .recoveryBackupRequired = error { return .recoveryBackupRequired(error) }
            if var current = records[workspaceID] {
                current.health = .degradedReadOnly(
                    reason: "workspace_persistence_replay_failed"
                )
                installRecordPreservingDiagnostics(current)
                publish(
                    kind: .degraded,
                    workspaceID: workspaceID,
                    contextID: nil,
                    operationID: nil,
                    revisions: current.revisions,
                    diagnostic: "workspace_persistence_replay_failed"
                )
            }
            return .failed
        } catch is CancellationError {
            return .recoveryPending
        } catch {
            if var current = records[workspaceID] {
                current.health = .degradedReadOnly(
                    reason: "workspace_persistence_replay_failed"
                )
                installRecordPreservingDiagnostics(current)
                publish(
                    kind: .degraded,
                    workspaceID: workspaceID,
                    contextID: nil,
                    operationID: nil,
                    revisions: current.revisions,
                    diagnostic: "workspace_persistence_replay_failed"
                )
            }
            return .failed
        }
    }

    private func reconcileExternalDocument(
        workspaceID: UUID,
        externalDocument: DomainWorkspaceDocument,
        fileMetadata: DomainFileMetadata,
        allowDirtyRebase: Bool = true
    ) async -> DirtyExternalRebaseResult {
        for attempt in 0 ..< Self.maximumCASRecoveryAttempts {
            guard var record = records[workspaceID], record.health.acceptsMutations else {
                return .failed
            }
            if record.revisions.dirtyRevision != nil {
                guard allowDirtyRebase else { return .recoveryPending }
                return await rebaseDirtyWorkingDocument(
                    workspaceID: workspaceID,
                    local: record,
                    externalDocument: externalDocument,
                    fileMetadata: fileMetadata
                )
            }
            guard Self.protectedAgentIdentityConflict(
                local: record.document,
                external: externalDocument,
                callerClaims: []
            ) == nil else { return .recoveryPending }

            let before = record.revisions
            let next = before.workingRevision &+ 1
            let revisions = DomainRevisionState(
                workingRevision: next,
                savedRevision: next,
                dirtyRevision: nil
            )
            let contextUpdate = Self.updatedContextRevisions(
                previousDocument: record.document,
                nextDocument: externalDocument,
                previousRevisions: record.contextRevisions,
                workspaceRevision: revisions
            )
            do {
                let persisted = try await persistence.persistExternalReload(
                    document: externalDocument,
                    expectedRevision: before.workingRevision,
                    newRevision: next,
                    contextRevisions: contextUpdate.revisions,
                    contextTombstones: record.contextTombstones.merging(
                        contextUpdate.tombstones
                    ) { _, new in new },
                    operations: record.operations,
                    now: Date()
                )
                catalogRevision = max(catalogRevision, persisted.catalogRevision)
                record.document = externalDocument
                record.savedDigest = persisted.journal.savedDigest
                record.revisions = persisted.journal.revisions
                record.contextRevisions = persisted.journal.contextRevisions
                record.contextTombstones = persisted.journal.contextTombstones
                record.operations = persisted.journal.operations
                record.operationIndex.replace(with: persisted.journal.operations)
                record.health = .writable
                record.externalDocument = nil
                record.fileMetadata = fileMetadata
                installRecordPreservingDiagnostics(record)
                readRegistrations.removeValue(forKey: workspaceID)
                publish(
                    kind: .externalReloaded,
                    workspaceID: workspaceID,
                    contextID: nil,
                    operationID: nil,
                    revisions: record.revisions,
                    diagnostic: attempt == 0 ? nil : "external_reload_revision_replayed"
                )
                return .applied
            } catch let error as DomainPersistenceError {
                switch error {
                case .stateConflict:
                    await refreshAfterCASConflict(
                        workspaceID: workspaceID,
                        fileURL: externalDocument.fileURL
                    )
                    if Task.isCancelled { return .recoveryPending }
                    if attempt + 1 < Self.maximumCASRecoveryAttempts { continue }
                    return .recoveryPending
                case .cancelled:
                    return .recoveryPending
                case .recoveryBackupRequired:
                    return .recoveryBackupRequired(error)
                default:
                    if var current = records[workspaceID] {
                        current.health = .degradedReadOnly(
                            reason: "workspace_external_reload_persistence_failed"
                        )
                        installRecordPreservingDiagnostics(current)
                        publish(
                            kind: .degraded,
                            workspaceID: workspaceID,
                            contextID: nil,
                            operationID: nil,
                            revisions: current.revisions,
                            diagnostic: "workspace_external_reload_persistence_failed"
                        )
                    }
                    return .failed
                }
            } catch is CancellationError {
                return .recoveryPending
            } catch {
                if var current = records[workspaceID] {
                    current.health = .degradedReadOnly(
                        reason: "workspace_external_reload_persistence_failed"
                    )
                    installRecordPreservingDiagnostics(current)
                    publish(
                        kind: .degraded,
                        workspaceID: workspaceID,
                        contextID: nil,
                        operationID: nil,
                        revisions: current.revisions,
                        diagnostic: "workspace_external_reload_persistence_failed"
                    )
                }
                return .failed
            }
        }
        return .recoveryPending
    }

    private func resolveOrCreateWorkspaceForExactRoot(
        _ document: DomainWorkspaceDocument,
        canonicalRootPath: String,
        envelope: DomainWorkspaceCommandEnvelope,
        fingerprint: String
    ) async -> DomainCommandOutcome {
        await acquireCatalogMutation()
        defer { releaseCatalogMutation() }

        if let recorded = await recordedOutcome(for: envelope, fingerprint: fingerprint) {
            return recorded
        }
        guard WorkspaceExactRootPath.contains(
            canonicalComparisonPath: canonicalRootPath,
            in: document.metadata.repoPaths
        )
        else {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .invalid,
                errorCode: .invalidDocument,
                diagnostic: "folder_open_root_mismatch"
            )
        }

        let selection: DomainExactRootSelection
        do {
            selection = try await selectExactRoot(canonicalRootPath: canonicalRootPath)
        } catch {
            return persistenceFailureOutcome(envelope, record: nil, error: error)
        }
        if case let .matched(snapshot) = selection,
           let existing = records[snapshot.document.workspaceID]
        {
            return await unchangedOutcome(
                envelope,
                fingerprint: fingerprint,
                record: existing,
                exactRootResolution: .reused
            )
        }
        switch selection {
        case .recoveryBlocked:
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .conflict,
                errorCode: .stateConflict,
                diagnostic: "exact_root_restoration_incomplete",
                exactRootResolution: .recoveryBlocked
            )
        case .matched, .changed:
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .conflict,
                errorCode: .stateConflict,
                diagnostic: "exact_root_selection_changed"
            )
        case .noMatch:
            break
        }
        guard records[document.workspaceID] == nil else {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .conflict,
                errorCode: .stateConflict,
                diagnostic: "exact_root_workspace_id_collision"
            )
        }

        return await createWorkspace(
            document,
            envelope: envelope,
            fingerprint: fingerprint,
            acquireMutationGate: false,
            exactRootResolution: .created
        )
    }

    /// Both callers hold the catalog gate. Saves and external reloads can still reenter during
    /// saved-file I/O, so validate all exact-root candidates before returning a selection.
    private func selectExactRoot(canonicalRootPath: String) async throws -> DomainExactRootSelection {
        try Task.checkCancellation()
        let matchingRecords = exactRootRecords(canonicalRootPath: canonicalRootPath)
        let before = matchingRecords.mapValues(makeSnapshot)
        var eligibleMatches: [WorkspaceRecord] = []
        var hasRecoveryBlockedMatch = false
        for record in matchingRecords.values {
            let metadata = record.document.metadata
            guard !metadata.isSystemWorkspace,
                  !metadata.isHiddenInMenus,
                  !metadata.isEphemeral,
                  metadata.consolidatedIntoWorkspaceID == nil
            else { continue }
            guard record.revisions.dirtyRevision != nil else {
                eligibleMatches.append(record)
                continue
            }
            switch try await persistence.savedConsolidationMarkerStatus(for: record.document) {
            case .unmarked:
                eligibleMatches.append(record)
            case .marked, .unreadable:
                hasRecoveryBlockedMatch = true
            }
            #if DEBUG
                await testAfterExactRootSavedMarkerRead?(record.document.workspaceID)
            #endif
        }
        try Task.checkCancellation()
        guard before == exactRootRecords(canonicalRootPath: canonicalRootPath).mapValues(makeSnapshot) else {
            return .changed
        }

        eligibleMatches.sort {
            Self.exactRootCandidateRank(for: $0) < Self.exactRootCandidateRank(for: $1)
        }
        if let existing = eligibleMatches.first {
            return .matched(makeSnapshot(existing))
        }
        return hasRecoveryBlockedMatch ? .recoveryBlocked : .noMatch
    }

    private func exactRootRecords(canonicalRootPath: String) -> [UUID: WorkspaceRecord] {
        records.filter { _, record in
            WorkspaceExactRootPath.contains(
                canonicalComparisonPath: canonicalRootPath,
                in: record.document.metadata.repoPaths
            )
        }
    }

    private static func exactRootCandidateRank(for record: WorkspaceRecord) -> WorkspaceExactRootCandidateRank {
        let metadata = record.document.metadata
        return WorkspaceExactRootCandidateRank(
            lastUsed: metadata.lastUsed,
            name: metadata.name,
            workspaceID: metadata.workspaceID
        )
    }

    private func createWorkspace(
        _ document: DomainWorkspaceDocument,
        envelope: DomainWorkspaceCommandEnvelope,
        fingerprint: String,
        acquireMutationGate: Bool = true,
        exactRootResolution: DomainExactRootResolution? = nil,
        validatesOrigin: (@Sendable () async -> Bool)? = nil
    ) async -> DomainCommandOutcome {
        if acquireMutationGate {
            await acquireCatalogMutation()
        }
        defer {
            if acquireMutationGate {
                releaseCatalogMutation()
            }
        }
        if let recorded = await recordedOutcome(for: envelope, fingerprint: fingerprint) {
            return recorded
        }
        if let expected = envelope.expectedCatalogRevision, expected != catalogRevision {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .conflict,
                errorCode: .stateConflict,
                diagnostic: "catalog_revision_mismatch"
            )
        }
        if let existing = records[document.workspaceID] {
            if existing.document.contentDigest == document.contentDigest {
                return await unchangedOutcome(envelope, fingerprint: fingerprint, record: existing)
            }
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .conflict,
                errorCode: .stateConflict,
                diagnostic: "workspace_already_exists"
            )
        }
        guard envelope.expectedWorkspaceRevision == nil || envelope.expectedWorkspaceRevision == 0 else {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .conflict,
                errorCode: .stateConflict,
                diagnostic: "workspace_does_not_exist_at_expected_revision"
            )
        }
        let revisions = DomainRevisionState(
            workingRevision: 1,
            savedRevision: 1,
            dirtyRevision: nil
        )
        let contextRevisions = Dictionary(uniqueKeysWithValues: document.metadata.contexts.map {
            ($0.identity.contextID, revisions)
        })
        let provisional = DomainCommandOutcome(
            operationID: envelope.operationID,
            disposition: .applied,
            before: nil,
            after: revisions,
            catalogRevision: catalogRevision &+ 1,
            resultingDigest: document.contentDigest,
            exactRootResolution: exactRootResolution
        )
        let recorded = DomainRecordedOperation(
            fingerprint: fingerprint,
            recordedAt: Date(),
            outcome: provisional,
            resultingWorkspaceID: document.workspaceID
        )
        do {
            let persisted = try await persistence.persistCreated(
                document: document,
                expectedCatalogRevision: envelope.expectedCatalogRevision ?? catalogRevision,
                operationID: envelope.operationID,
                contextRevisions: contextRevisions,
                operation: recorded,
                validatesOrigin: validatesOrigin,
                now: recorded.recordedAt
            )
            catalogRevision = persisted.catalogRevision
            let record = WorkspaceRecord(
                document: document,
                savedDigest: persisted.journal.savedDigest,
                revisions: persisted.journal.revisions,
                contextRevisions: persisted.journal.contextRevisions,
                contextTombstones: persisted.journal.contextTombstones,
                operations: persisted.journal.operations,
                operationIndex: BoundedDomainOperationIndex(
                    capacity: Self.maximumWorkspaceOperations,
                    operations: persisted.journal.operations
                ),
                health: .writable,
                externalDocument: nil,
                fileMetadata: .missing
            )
            installRecordPreservingDiagnostics(record)
            deletedWorkspaceIDs.remove(document.workspaceID)
            globalOperations.insert(recorded)
            let outcome = DomainCommandOutcome(
                operationID: envelope.operationID,
                disposition: .applied,
                before: nil,
                after: record.revisions,
                catalogRevision: catalogRevision,
                resultingDigest: document.contentDigest,
                workspace: makeSnapshot(record),
                exactRootResolution: exactRootResolution
            )
            publish(
                kind: .workspaceCreated,
                workspaceID: document.workspaceID,
                contextID: nil,
                operationID: envelope.operationID,
                origin: envelope.origin,
                revisions: record.revisions,
                diagnostic: nil
            )
            recordMetric(envelope: envelope, outcome: outcome, byteCount: document.documentBytes.count)
            return outcome
        } catch is DomainPersistenceCoordinator.OriginRevoked {
            return recordTransientOutcome(
                envelope: envelope, fingerprint: fingerprint, disposition: .conflict,
                errorCode: .stateConflict, diagnostic: "agent_workspace_creation_revoked"
            )
        } catch let error as DomainPersistenceError {
            if case .stateConflict = error {
                await refreshAfterCASConflict(
                    workspaceID: document.workspaceID,
                    fileURL: document.fileURL
                )
                return DomainCommandOutcome(
                    operationID: envelope.operationID,
                    disposition: .conflict,
                    before: nil,
                    after: records[document.workspaceID]?.revisions,
                    catalogRevision: catalogRevision,
                    resultingDigest: records[document.workspaceID]?.document.contentDigest,
                    errorCode: .stateConflict,
                    diagnostic: "durable_create_conflict",
                    workspace: records[document.workspaceID].map(makeSnapshot)
                )
            }
            return persistenceFailureOutcome(envelope, record: nil, error: error)
        } catch {
            return persistenceFailureOutcome(envelope, record: nil, error: error)
        }
    }

    private func deleteWorkspace(
        _ workspaceID: UUID,
        envelope: DomainWorkspaceCommandEnvelope,
        fingerprint: String
    ) async -> DomainCommandOutcome {
        await acquireCatalogMutation()
        defer { releaseCatalogMutation() }
        if let recorded = await recordedOutcome(for: envelope, fingerprint: fingerprint) {
            return recorded
        }
        if let expected = envelope.expectedCatalogRevision, expected != catalogRevision {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .conflict,
                errorCode: .stateConflict,
                diagnostic: "catalog_revision_mismatch"
            )
        }
        guard let record = records[workspaceID] else {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .invalid,
                errorCode: .workspaceUnavailable,
                diagnostic: "workspace_not_found"
            )
        }
        guard record.health.acceptsMutations else {
            return healthRejectionOutcome(envelope, fingerprint: fingerprint, record: record)
        }
        if let expected = envelope.expectedWorkspaceRevision,
           expected != record.revisions.workingRevision
        {
            return conflictOutcome(envelope, record: record, diagnostic: "workspace_revision_mismatch")
        }
        let provisional = DomainCommandOutcome(
            operationID: envelope.operationID,
            disposition: .applied,
            before: record.revisions,
            after: nil,
            catalogRevision: catalogRevision &+ 1,
            resultingDigest: nil
        )
        let operation = DomainRecordedOperation(
            fingerprint: fingerprint,
            recordedAt: Date(),
            outcome: provisional
        )
        do {
            let deleted = try await persistence.persistDeleted(
                document: record.document,
                expectedWorkspaceRevision: record.revisions.workingRevision,
                expectedCatalogRevision: envelope.expectedCatalogRevision ?? catalogRevision,
                operation: operation,
                now: operation.recordedAt
            )
            removeCanonicalRecord(workspaceID)
            deletedWorkspaceIDs.insert(workspaceID)
            catalogRevision = deleted.catalogRevision
            let cleanupDiagnostic = deleted.tombstone.operation.diagnostic
            let outcome = DomainCommandOutcome(
                operationID: envelope.operationID,
                disposition: .applied,
                before: record.revisions,
                after: nil,
                catalogRevision: catalogRevision,
                resultingDigest: nil,
                diagnostic: cleanupDiagnostic
            )
            globalOperations.insert(DomainRecordedOperation(
                fingerprint: fingerprint,
                recordedAt: operation.recordedAt,
                outcome: outcome,
                resultingWorkspaceID: operation.resultingWorkspaceID
            ))
            publish(
                kind: .workspaceDeleted,
                workspaceID: workspaceID,
                contextID: nil,
                operationID: envelope.operationID,
                origin: envelope.origin,
                revisions: nil,
                diagnostic: cleanupDiagnostic
            )
            recordMetric(envelope: envelope, outcome: outcome, byteCount: 0)
            return outcome
        } catch let error as DomainPersistenceError {
            if case .stateConflict = error {
                await refreshAfterCASConflict(
                    workspaceID: workspaceID,
                    fileURL: record.document.fileURL
                )
                return DomainCommandOutcome(
                    operationID: envelope.operationID,
                    disposition: .conflict,
                    before: record.revisions,
                    after: records[workspaceID]?.revisions,
                    catalogRevision: catalogRevision,
                    resultingDigest: records[workspaceID]?.document.contentDigest,
                    errorCode: .stateConflict,
                    diagnostic: "durable_delete_conflict",
                    workspace: records[workspaceID].map(makeSnapshot)
                )
            }
            return persistenceFailureOutcome(envelope, record: record, error: error)
        } catch {
            return persistenceFailureOutcome(envelope, record: record, error: error)
        }
    }

    /// An autosave can begin even after catalog admission. Only wait for it outside
    /// this gate. Re-enter from the original envelope, including deduplication and
    /// revision checks, because the document may have changed while we waited.
    private func performWorkspaceMutation(
        _ workspaceID: UUID, envelope: DomainWorkspaceCommandEnvelope, fingerprint: String,
        _ apply: (isolated DomainWorkspaceContextAuthority) async throws -> DomainCommandOutcome
    ) async -> DomainCommandOutcome {
        do {
            while true {
                do {
                    await acquireCatalogMutation()
                    defer { releaseCatalogMutation() }
                    #if DEBUG
                        await testAfterWorkspaceMutationGateAcquired?(workspaceID)
                    #endif
                    if let recorded = await recordedOutcome(for: envelope, fingerprint: fingerprint) { return recorded }
                    if let rejection = catalogRejection(for: envelope, fingerprint: fingerprint) { return rejection }
                    return try await apply(self)
                } catch is DomainPersistenceCoordinator.WorkspaceWriteBusy {
                    try await persistence.waitForPendingWrite(to: workspaceID)
                }
            }
        } catch {
            return persistenceFailureOutcome(envelope, record: records[workspaceID], error: error)
        }
    }

    /// Atomically applies top-level workspace metadata edits directly onto the latest canonical
    /// document under the mutation gate and commits both working journal and saved `workspace.json`.
    /// Because compose tabs, stashed tabs, prompts, and selections are preserved byte-for-byte
    /// from the latest canonical record, concurrent tab edits never conflict with metadata edits.
    private func updateWorkspaceMetadata(
        _ workspaceID: UUID,
        patch: DomainWorkspaceMetadataPatch,
        envelope: DomainWorkspaceCommandEnvelope,
        fingerprint: String
    ) async throws -> DomainCommandOutcome {
        for attempt in 0 ..< Self.maximumCASRecoveryAttempts {
            guard var record = records[workspaceID] else {
                return recordTransientOutcome(
                    envelope: envelope,
                    fingerprint: fingerprint,
                    disposition: .invalid,
                    errorCode: .workspaceUnavailable,
                    diagnostic: "workspace_not_found"
                )
            }
            guard record.health.acceptsMutations else {
                return healthRejectionOutcome(envelope, fingerprint: fingerprint, record: record)
            }
            let metadata = record.document.metadata
            guard !metadata.isEphemeral else {
                return recordTransientOutcome(
                    envelope: envelope,
                    fingerprint: fingerprint,
                    disposition: .invalid,
                    errorCode: .invalidDocument,
                    diagnostic: "ephemeral_workspace_not_persistable"
                )
            }
            if let expected = envelope.expectedWorkspaceRevision,
               expected != record.revisions.workingRevision
            {
                return conflictOutcome(envelope, record: record, diagnostic: "workspace_revision_mismatch")
            }
            if patch.rejectSystemWorkspace, metadata.isSystemWorkspace {
                return conflictOutcome(
                    envelope,
                    record: record,
                    diagnostic: "metadata_patch_rejected_system_workspace"
                )
            }
            if patch.rejectConsolidatedRecoveryCopy, metadata.consolidatedIntoWorkspaceID != nil {
                return conflictOutcome(
                    envelope,
                    record: record,
                    diagnostic: "metadata_patch_rejected_consolidated_workspace"
                )
            }
            if case let .set(expectedConsolidated) = patch.expectedConsolidatedIntoWorkspaceID,
               metadata.consolidatedIntoWorkspaceID != expectedConsolidated
            {
                return conflictOutcome(
                    envelope,
                    record: record,
                    diagnostic: "metadata_patch_consolidation_lifecycle_mismatch"
                )
            }
            if let expectedCompatibleNames = patch.expectedCompatibleNames,
               !expectedCompatibleNames.contains(metadata.name)
            {
                return conflictOutcome(
                    envelope,
                    record: record,
                    diagnostic: "metadata_patch_incompatible_name"
                )
            }
            if let expectedCompatibleColors = patch.expectedCompatibleColors,
               !expectedCompatibleColors.contains(metadata.color)
            {
                return conflictOutcome(
                    envelope,
                    record: record,
                    diagnostic: "metadata_patch_incompatible_color"
                )
            }

            let patchedDocument: DomainWorkspaceDocument
            do {
                patchedDocument = try record.document.patchingMetadata(patch)
            } catch {
                return recordTransientOutcome(
                    envelope: envelope,
                    fingerprint: fingerprint,
                    disposition: .invalid,
                    errorCode: .invalidDocument,
                    diagnostic: "metadata_patch_encode_failed"
                )
            }

            if record.document.metadata.name != patchedDocument.metadata.name,
               record.document.metadata.customStoragePath == nil,
               !DomainWorkspaceStoragePath.permitsRename(
                   id: record.document.workspaceID, name: record.document.metadata.name,
                   to: patchedDocument.metadata.name, document: record.document.fileURL
               )
            {
                return conflictOutcome(envelope, record: record, diagnostic: "unresolved_session_history")
            }
            if patchedDocument.contentDigest == record.document.contentDigest,
               record.revisions.dirtyRevision == nil
            {
                return try await persistUnchangedOutcome(envelope, fingerprint: fingerprint, record: record, waitIfBusy: false)
            }

            let before = record.revisions
            let nextWorking = before.workingRevision &+ 1
            let workingRevisions = DomainRevisionState(
                workingRevision: nextWorking,
                savedRevision: before.savedRevision,
                dirtyRevision: nextWorking
            )
            let cleanRevisions = DomainRevisionState(
                workingRevision: nextWorking,
                savedRevision: nextWorking,
                dirtyRevision: nil
            )
            let contextUpdate = Self.updatedContextRevisions(
                previousDocument: record.document,
                nextDocument: patchedDocument,
                previousRevisions: record.contextRevisions,
                workspaceRevision: workingRevisions
            )
            let mergedTombstones = record.contextTombstones.merging(contextUpdate.tombstones) { _, new in new }
            let now = Date()
            let provisional = DomainCommandOutcome(
                operationID: envelope.operationID,
                disposition: .applied,
                before: before,
                after: cleanRevisions,
                catalogRevision: catalogRevision,
                resultingDigest: patchedDocument.contentDigest
            )
            let recorded = DomainRecordedOperation(fingerprint: fingerprint, recordedAt: now, outcome: provisional)

            do {
                #if DEBUG
                    await testBeforeWorkingPersistence?(workspaceID)
                    await testBeforeSavedPersistence?(workspaceID)
                #endif
                let savedCommit = try await persistence.persistSaved(
                    document: patchedDocument,
                    expectedWorkingRevision: before.workingRevision,
                    metadataBaseDigest: before.dirtyRevision == nil ? record.document.contentDigest : record.savedDigest,
                    operation: recorded,
                    contextRevisions: contextUpdate.revisions,
                    contextTombstones: mergedTombstones,
                    waitIfBusy: false,
                    now: now
                )
                catalogRevision = max(catalogRevision, savedCommit.catalogRevision)
                record.document = patchedDocument
                record.savedDigest = savedCommit.journal.savedDigest
                record.revisions = savedCommit.journal.revisions
                record.contextRevisions = savedCommit.journal.contextRevisions
                record.contextTombstones = savedCommit.journal.contextTombstones
                record.operations = savedCommit.journal.operations
                record.operationIndex.replace(with: savedCommit.journal.operations)
                installRecordPreservingDiagnostics(record)
                globalOperations.insert(recorded)
                readRegistrations.removeValue(forKey: workspaceID)
                let applied = DomainCommandOutcome(
                    operationID: envelope.operationID,
                    disposition: .applied,
                    before: before,
                    after: record.revisions,
                    catalogRevision: catalogRevision,
                    resultingDigest: patchedDocument.contentDigest,
                    workspace: makeSnapshot(record)
                )
                publish(
                    kind: .savedDocumentCommitted,
                    workspaceID: workspaceID,
                    contextID: nil,
                    operationID: envelope.operationID,
                    origin: envelope.origin,
                    revisions: record.revisions,
                    diagnostic: nil
                )
                recordMetric(envelope: envelope, outcome: applied, byteCount: patchedDocument.documentBytes.count)
                return applied
            } catch let busy as DomainPersistenceCoordinator.WorkspaceWriteBusy {
                throw busy
            } catch let error as DomainPersistenceError {
                if case .stateConflict = error {
                    await refreshAfterCASConflict(
                        workspaceID: workspaceID,
                        fileURL: record.document.fileURL
                    )
                    if let replayed = await recordedOutcome(for: envelope, fingerprint: fingerprint) {
                        return replayed
                    }
                    guard !Task.isCancelled else {
                        return persistenceFailureOutcome(
                            envelope,
                            record: records[workspaceID] ?? record,
                            error: DomainPersistenceError.cancelled
                        )
                    }
                    if attempt + 1 < Self.maximumCASRecoveryAttempts {
                        continue
                    }
                    return conflictOutcome(
                        envelope,
                        record: records[workspaceID] ?? record,
                        diagnostic: "durable_metadata_patch_conflict"
                    )
                }
                if case .externalDocumentConflict = error {
                    // Never treat the external copy as our dirty document. Without a
                    // common base we cannot safely combine two divergent edits. A clean
                    // record may adopt the unmodified file and recheck all preconditions.
                    if before.dirtyRevision == nil, attempt + 1 < Self.maximumCASRecoveryAttempts,
                       case let .changed(externalDoc, metadata) = await persistence.externalDocument(
                           for: makeSnapshot(record),
                           savedDigest: record.document.contentDigest,
                           knownMetadata: .missing
                       ),
                       case .applied = await reconcileExternalDocument(
                           workspaceID: workspaceID,
                           externalDocument: externalDoc,
                           fileMetadata: metadata,
                           allowDirtyRebase: false
                       )
                    {
                        continue
                    }
                    return conflictOutcome(
                        envelope,
                        record: records[workspaceID] ?? record,
                        diagnostic: "external_document_changed_during_metadata_patch"
                    )
                }
                return persistenceFailureOutcome(envelope, record: records[workspaceID] ?? record, error: error)
            } catch {
                return persistenceFailureOutcome(envelope, record: records[workspaceID] ?? record, error: error)
            }
        }
        if let record = records[workspaceID] {
            return conflictOutcome(
                envelope,
                record: record,
                diagnostic: "metadata_patch_recovery_exhausted"
            )
        }
        return recordTransientOutcome(
            envelope: envelope,
            fingerprint: fingerprint,
            disposition: .invalid,
            errorCode: .workspaceUnavailable,
            diagnostic: "workspace_not_found"
        )
    }

    private func replaceWorkingDocument(
        _ document: DomainWorkspaceDocument,
        envelope: DomainWorkspaceCommandEnvelope,
        fingerprint: String,
        requiresMatchingSavedDocument: Bool,
        validatesOrigin: (@Sendable () async -> Bool)?
    ) async throws -> DomainCommandOutcome {
        guard document.workspaceID == envelope.workspaceID else {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .invalid,
                errorCode: .invalidDocument,
                diagnostic: "workspace_identity_mismatch"
            )
        }

        var isDurableReplay = false
        while let current = records[document.workspaceID] {
            var record = current
            guard record.health.acceptsMutations else {
                return healthRejectionOutcome(envelope, fingerprint: fingerprint, record: record)
            }
            if isDurableReplay,
               record.document.metadata.consolidatedIntoWorkspaceID
               != document.metadata.consolidatedIntoWorkspaceID
            {
                return conflictOutcome(
                    envelope,
                    record: record,
                    diagnostic: "workspace_consolidation_lifecycle_changed_after_refresh"
                )
            }
            if !isDurableReplay,
               let expected = envelope.expectedWorkspaceRevision,
               expected != record.revisions.workingRevision
            {
                return conflictOutcome(envelope, record: record, diagnostic: "workspace_revision_mismatch")
            }
            if isDurableReplay,
               let identityConflict = Self.protectedAgentIdentityConflict(
                   local: record.document,
                   external: document,
                   callerClaims: []
               )
            {
                return conflictOutcome(
                    envelope,
                    record: record,
                    diagnostic: "durable_replay_\(identityConflict)"
                )
            }
            let changedContextIDs = Self.changedContextIDs(from: record.document, to: document)
            if let expectedContext = envelope.expectedContextRevision {
                guard changedContextIDs.count == 1,
                      let changedContextID = changedContextIDs.first
                else {
                    return conflictOutcome(
                        envelope,
                        record: record,
                        diagnostic: isDurableReplay
                            ? "context_revision_scope_mismatch_after_refresh"
                            : "context_revision_scope_mismatch"
                    )
                }
                if !isDurableReplay,
                   expectedContext != record.contextRevisions[changedContextID]?.workingRevision
                {
                    return conflictOutcome(envelope, record: record, diagnostic: "context_revision_mismatch")
                }
            }
            if record.document.metadata.name != document.metadata.name,
               record.document.metadata.customStoragePath == nil,
               !DomainWorkspaceStoragePath.permitsRename(
                   id: record.document.workspaceID, name: record.document.metadata.name,
                   to: document.metadata.name, document: record.document.fileURL
               )
            {
                return conflictOutcome(envelope, record: record, diagnostic: "unresolved_session_history")
            }
            guard record.document.contentDigest != document.contentDigest else {
                return try await persistUnchangedOutcome(envelope, fingerprint: fingerprint, record: record, waitIfBusy: false)
            }

            let changedContextID = changedContextIDs.count == 1 ? changedContextIDs.first : nil
            let before = record.revisions
            let nextWorking = before.workingRevision &+ 1
            let revisions = DomainRevisionState(
                workingRevision: nextWorking,
                savedRevision: before.savedRevision,
                dirtyRevision: nextWorking
            )
            let contextUpdate = Self.updatedContextRevisions(
                previousDocument: record.document,
                nextDocument: document,
                previousRevisions: record.contextRevisions,
                workspaceRevision: revisions
            )
            let provisional = DomainCommandOutcome(
                operationID: envelope.operationID,
                disposition: .applied,
                before: before,
                after: revisions,
                catalogRevision: catalogRevision,
                resultingDigest: document.contentDigest,
                workspace: nil
            )
            let recorded = DomainRecordedOperation(fingerprint: fingerprint, recordedAt: Date(), outcome: provisional)
            let requiresDirtyLifecycleFence = before.dirtyRevision != nil
                && envelope.conflictRecoveryPolicy != .failClosed
            let persisted: DomainPersistenceWorkingCommit
            do {
                #if DEBUG
                    await testBeforeWorkingPersistence?(document.workspaceID)
                #endif
                persisted = try await persistence.persistWorking(
                    document: document,
                    expectedRevision: before.workingRevision,
                    newRevision: revisions,
                    contextRevisions: contextUpdate.revisions,
                    contextTombstones: record.contextTombstones.merging(contextUpdate.tombstones) { _, new in new },
                    operation: recorded,
                    requiresMatchingConsolidationLifecycle: requiresMatchingSavedDocument || isDurableReplay || requiresDirtyLifecycleFence,
                    requiresMatchingSavedDigest: requiresMatchingSavedDocument || isDurableReplay,
                    validatesOrigin: validatesOrigin,
                    waitIfBusy: false,
                    now: recorded.recordedAt
                )
                catalogRevision = max(catalogRevision, persisted.catalogRevision)
            } catch let busy as DomainPersistenceCoordinator.WorkspaceWriteBusy {
                throw busy
            } catch is DomainPersistenceCoordinator.OriginRevoked {
                return conflictOutcome(envelope, record: record, diagnostic: "originating_context_revoked")
            } catch let error as DomainPersistenceError {
                if case .stateConflict = error {
                    await refreshAfterCASConflict(
                        workspaceID: document.workspaceID,
                        fileURL: document.fileURL
                    )
                    if let replayed = await recordedOutcome(
                        for: envelope,
                        fingerprint: fingerprint
                    ) {
                        return replayed
                    }
                    guard !Task.isCancelled else {
                        return persistenceFailureOutcome(
                            envelope,
                            record: records[document.workspaceID] ?? record,
                            error: DomainPersistenceError.cancelled
                        )
                    }
                    if envelope.conflictRecoveryPolicy == .failClosed {
                        let refreshed = records[document.workspaceID]
                        return DomainCommandOutcome(
                            operationID: envelope.operationID,
                            disposition: .conflict,
                            before: before,
                            after: refreshed?.revisions,
                            catalogRevision: catalogRevision,
                            resultingDigest: refreshed?.document.contentDigest,
                            errorCode: .stateConflict,
                            diagnostic: "durable_workspace_revision_mismatch",
                            workspace: refreshed.map(makeSnapshot)
                        )
                    }
                    if !isDurableReplay {
                        isDurableReplay = true
                        continue
                    }
                    let refreshed = records[document.workspaceID]
                    return DomainCommandOutcome(
                        operationID: envelope.operationID,
                        disposition: .conflict,
                        before: before,
                        after: refreshed?.revisions,
                        catalogRevision: catalogRevision,
                        resultingDigest: refreshed?.document.contentDigest,
                        errorCode: .stateConflict,
                        diagnostic: "durable_workspace_revision_mismatch_after_replay",
                        workspace: refreshed.map(makeSnapshot)
                    )
                }
                return persistenceFailureOutcome(envelope, record: record, error: error)
            } catch {
                return persistenceFailureOutcome(envelope, record: record, error: error)
            }
            // The journal's saved baseline also covers a save that finished while this commit waited.
            func extendsToolRun() -> Bool {
                if persisted.journal.revisions.savedRevision == before.workingRevision { return true }
                guard let last = record.agentToolCommit, last.revision == before.workingRevision,
                      last.digest == record.document.contentDigest else { return false }
                return persisted.journal.committedOperations.contains {
                    $0.operationID == last.operationID && $0.after?.workingRevision == last.revision && $0.resultingDigest == last.digest
                }
            }
            if case .appMCP = envelope.origin, extendsToolRun() {
                record.agentToolCommit = (persisted.journal.revisions.workingRevision, document.contentDigest, recorded.operationID)
            } else {
                record.agentToolCommit = nil
            }
            record.document = document
            record.savedDigest = persisted.journal.savedDigest
            record.revisions = persisted.journal.revisions
            record.contextRevisions = persisted.journal.contextRevisions
            record.contextTombstones = persisted.journal.contextTombstones
            record.operations = persisted.journal.operations
            record.operationIndex.replace(with: persisted.journal.operations)
            installRecordPreservingDiagnostics(record)
            globalOperations.insert(recorded.recordingAfter(record.revisions))
            let applied = DomainCommandOutcome(
                operationID: envelope.operationID,
                disposition: .applied,
                before: before,
                after: record.revisions,
                catalogRevision: catalogRevision,
                resultingDigest: document.contentDigest,
                workspace: makeSnapshot(record)
            )
            publish(
                kind: .workingStateCommitted,
                workspaceID: document.workspaceID,
                contextID: changedContextID,
                operationID: envelope.operationID,
                origin: envelope.origin,
                revisions: record.revisions,
                diagnostic: isDurableReplay ? "durable_workspace_revision_replayed" : nil
            )
            recordMetric(envelope: envelope, outcome: applied, byteCount: document.documentBytes.count)
            return applied
        }

        return recordTransientOutcome(
            envelope: envelope,
            fingerprint: fingerprint,
            disposition: .invalid,
            errorCode: .workspaceUnavailable,
            diagnostic: "workspace_requires_explicit_create_command"
        )
    }

    private func saveWorkspace(
        _ workspaceID: UUID,
        envelope: DomainWorkspaceCommandEnvelope,
        fingerprint: String,
        validateExpectedRevision: Bool = true,
        allowsCASRecovery: Bool = true,
        allowsExternalRecovery: Bool = true,
        diagnosticSaveGeneration: UInt64? = nil
    ) async -> DomainCommandOutcome {
        guard let record = records[workspaceID] else {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .invalid,
                errorCode: .workspaceUnavailable,
                diagnostic: "workspace_not_found"
            )
        }
        guard record.health.acceptsMutations else {
            return healthRejectionOutcome(envelope, fingerprint: fingerprint, record: record)
        }
        if validateExpectedRevision,
           let expected = envelope.expectedWorkspaceRevision,
           expected != record.revisions.workingRevision
        {
            return conflictOutcome(envelope, record: record, diagnostic: "workspace_revision_mismatch")
        }
        guard record.revisions.dirtyRevision != nil else {
            return await unchangedOutcome(envelope, fingerprint: fingerprint, record: record)
        }
        if let receipt = envelope.expectedAgentToolOperationID {
            guard envelope.conflictRecoveryPolicy == .failClosed,
                  let claim = agentToolWorkingRevision(workspaceID),
                  claim.operationID == receipt, claim.catalog == envelope.expectedCatalogRevision
            else {
                return conflictOutcome(envelope, record: record, diagnostic: "agent_tool_receipt_mismatch")
            }
        }
        let before = record.revisions
        let after = DomainRevisionState(
            workingRevision: before.workingRevision,
            savedRevision: before.workingRevision,
            dirtyRevision: nil
        )
        let provisional = DomainCommandOutcome(
            operationID: envelope.operationID,
            disposition: .applied,
            before: before,
            after: after,
            catalogRevision: catalogRevision,
            resultingDigest: record.document.contentDigest
        )
        let recorded = DomainRecordedOperation(fingerprint: fingerprint, recordedAt: Date(), outcome: provisional)
        if let token = pendingDiagnosticSaves.first(where: { $0.value.generation == diagnosticSaveGeneration })?.key {
            pendingDiagnosticSaves[token]?.state = .started
        }
        recordTransition(
            .saveStarted,
            workspaceID: workspaceID,
            operation: .saveWorkspace,
            operationID: envelope.operationID,
            saveGeneration: diagnosticSaveGeneration
        )
        do {
            #if DEBUG
                await testBeforeSavedPersistence?(workspaceID)
            #endif
            let saved = try await persistence.persistSaved(
                document: record.document,
                expectedWorkingRevision: before.workingRevision,
                expectedCatalogRevision: envelope.expectedCatalogRevision,
                expectedWorkingOperationID: envelope.expectedAgentToolOperationID,
                operation: recorded,
                contextRevisions: record.contextRevisions,
                contextTombstones: record.contextTombstones,
                now: recorded.recordedAt
            )
            #if DEBUG
                await testAfterSavedPersistence?(workspaceID)
            #endif
            catalogRevision = max(catalogRevision, saved.catalogRevision)
            // Only this exact working document can become clean. A later working commit
            // already inherited the saved baseline and receipt under the same file lock.
            if var current = records[workspaceID],
               current.revisions.workingRevision == before.workingRevision,
               current.document.contentDigest == record.document.contentDigest
            {
                current.savedDigest = saved.journal.savedDigest
                current.revisions = saved.journal.revisions
                current.contextRevisions = saved.journal.contextRevisions
                current.mergeReceipts(from: saved.journal)
                installRecordPreservingDiagnostics(current)
            }
            globalOperations.insert(recorded)
        } catch let error as DomainPersistenceError {
            if case .stateConflict = error {
                // Wait for a local working commit to publish before distinguishing it
                // from another authority's durable change. Never replay over a newer edit.
                let recovery: DirtyExternalRebaseResult
                do {
                    await acquireCatalogMutation()
                    defer { releaseCatalogMutation() }
                    guard let live = records[workspaceID] else {
                        return recordTransientOutcome(
                            envelope: envelope, fingerprint: fingerprint, disposition: .conflict,
                            errorCode: .stateConflict, diagnostic: "workspace_removed_during_save"
                        )
                    }
                    guard live.revisions.workingRevision == before.workingRevision,
                          live.document.contentDigest == record.document.contentDigest
                    else {
                        // This is the same durable mismatch that admission callers use for recovery.
                        return conflictOutcome(envelope, record: live, diagnostic: "durable_save_revision_mismatch")
                    }
                    await refreshAfterCASConflict(
                        workspaceID: workspaceID,
                        fileURL: record.document.fileURL
                    )
                    if let expected = envelope.expectedCatalogRevision, expected != catalogRevision {
                        return recordTransientOutcome(
                            envelope: envelope, fingerprint: fingerprint, disposition: .conflict,
                            errorCode: .stateConflict, diagnostic: "catalog_revision_mismatch"
                        )
                    }
                    guard allowsCASRecovery else {
                        return conflictOutcome(
                            envelope,
                            record: records[workspaceID] ?? record,
                            diagnostic: envelope.conflictRecoveryPolicy == .failClosed
                                ? "durable_save_revision_mismatch"
                                : "durable_save_revision_mismatch_after_replay"
                        )
                    }
                    recovery = await replayCapturedWorkingDocument(
                        workspaceID: workspaceID,
                        localDocument: record.document
                    )
                }
                switch recovery {
                case .applied:
                    return await saveWorkspace(
                        workspaceID,
                        envelope: envelope,
                        fingerprint: fingerprint,
                        validateExpectedRevision: false,
                        allowsCASRecovery: false,
                        allowsExternalRecovery: allowsExternalRecovery,
                        diagnosticSaveGeneration: diagnosticSaveGeneration
                    )
                case .recoveryPending:
                    return conflictOutcome(
                        envelope,
                        record: records[workspaceID] ?? record,
                        diagnostic: "durable_save_revision_replay_pending"
                    )
                case let .recoveryBackupRequired(error):
                    return persistenceFailureOutcome(envelope, record: records[workspaceID] ?? record, error: error)
                case .failed:
                    return healthRejectionOutcome(
                        envelope,
                        fingerprint: fingerprint,
                        record: records[workspaceID] ?? record
                    )
                }
            }
            guard case .externalDocumentConflict = error else {
                return persistenceFailureOutcome(envelope, record: record, error: error)
            }
            guard allowsExternalRecovery else {
                return conflictOutcome(
                    envelope,
                    record: record,
                    diagnostic: envelope.conflictRecoveryPolicy == .failClosed
                        ? "external_document_changed_during_save"
                        : "external_document_changed_during_recovered_save"
                )
            }

            let observedRevisions = record.revisions
            let observedSavedDigest = record.savedDigest
            let observedMetadata = record.fileMetadata
            let external = await persistence.externalDocument(
                for: makeSnapshot(record),
                savedDigest: observedSavedDigest,
                knownMetadata: observedMetadata
            )
            guard var current = records[workspaceID],
                  current.revisions == observedRevisions,
                  current.savedDigest == observedSavedDigest,
                  current.fileMetadata == observedMetadata
            else {
                return conflictOutcome(
                    envelope,
                    record: records[workspaceID] ?? record,
                    diagnostic: "external_document_changed_during_save_recovery"
                )
            }

            switch external {
            case let .changed(document, metadata):
                #if DEBUG
                    await testBeforeExternalReconciliation?(workspaceID)
                #endif
                switch await rebaseDirtyWorkingDocument(
                    workspaceID: workspaceID,
                    local: current,
                    externalDocument: document,
                    fileMetadata: metadata
                ) {
                case .applied:
                    return await saveWorkspace(
                        workspaceID,
                        envelope: envelope,
                        fingerprint: fingerprint,
                        validateExpectedRevision: false,
                        allowsCASRecovery: allowsCASRecovery,
                        allowsExternalRecovery: false,
                        diagnosticSaveGeneration: diagnosticSaveGeneration
                    )
                case .recoveryPending:
                    return conflictOutcome(
                        envelope,
                        record: records[workspaceID] ?? record,
                        diagnostic: "external_document_rebase_pending"
                    )
                case let .recoveryBackupRequired(error):
                    return persistenceFailureOutcome(envelope, record: records[workspaceID] ?? record, error: error)
                case .failed:
                    return healthRejectionOutcome(
                        envelope,
                        fingerprint: fingerprint,
                        record: records[workspaceID] ?? record
                    )
                }
            case let .invalid(metadata):
                current.health = .degradedReadOnly(reason: "external_workspace_decode_failed")
                current.externalDocument = nil
                current.fileMetadata = metadata
                installRecordPreservingDiagnostics(current)
                publish(
                    kind: .degraded,
                    workspaceID: workspaceID,
                    contextID: nil,
                    operationID: envelope.operationID,
                    origin: envelope.origin,
                    revisions: current.revisions,
                    diagnostic: "external_workspace_decode_failed"
                )
                return healthRejectionOutcome(envelope, fingerprint: fingerprint, record: current)
            case let .unchanged(metadata), let .missing(metadata):
                current.fileMetadata = metadata
                installRecordPreservingDiagnostics(current)
                return conflictOutcome(
                    envelope,
                    record: current,
                    diagnostic: "external_document_changed_during_save_recovery"
                )
            case .cancelled:
                return persistenceFailureOutcome(
                    envelope,
                    record: current,
                    error: DomainPersistenceError.cancelled
                )
            }
        } catch {
            return persistenceFailureOutcome(envelope, record: record, error: error)
        }
        // The receipt describes the bytes saved. The attached snapshot is live and
        // may already be dirty again, or absent if this workspace was deleted.
        let current = records[workspaceID]
        let applied = DomainCommandOutcome(
            operationID: envelope.operationID,
            disposition: .applied,
            before: before,
            after: after,
            catalogRevision: catalogRevision,
            resultingDigest: provisional.resultingDigest,
            workspace: current.map(makeSnapshot)
        )
        if let current {
            publish(
                kind: .savedDocumentCommitted,
                workspaceID: workspaceID,
                contextID: nil,
                operationID: envelope.operationID,
                origin: envelope.origin,
                revisions: current.revisions,
                diagnostic: allowsExternalRecovery ? nil : "external_document_rebased_and_saved"
            )
        }
        recordMetric(envelope: envelope, outcome: applied, byteCount: record.document.documentBytes.count)
        return applied
    }

    private func resolveExternalConflict(
        _ workspaceID: UUID,
        acceptExternal: Bool,
        protectedAgentIdentities: [DomainProtectedAgentIdentity],
        envelope: DomainWorkspaceCommandEnvelope,
        fingerprint: String
    ) async -> DomainCommandOutcome {
        await acquireCatalogMutation()
        defer { releaseCatalogMutation() }

        if let recorded = await recordedOutcome(for: envelope, fingerprint: fingerprint) {
            return recorded
        }
        if let expected = envelope.expectedCatalogRevision, expected != catalogRevision {
            return recordTransientOutcome(
                envelope: envelope, fingerprint: fingerprint, disposition: .conflict,
                errorCode: .stateConflict, diagnostic: "catalog_revision_mismatch"
            )
        }

        guard var record = records[workspaceID],
              case .externalConflict = record.health,
              let external = record.externalDocument
        else {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .invalid,
                errorCode: .workspaceUnavailable,
                diagnostic: "workspace_has_no_external_conflict"
            )
        }
        let before = record.revisions
        if let expected = envelope.expectedWorkspaceRevision,
           expected != before.workingRevision
        {
            return conflictOutcome(envelope, record: record, diagnostic: "workspace_revision_mismatch")
        }
        if acceptExternal,
           let diagnostic = Self.protectedAgentIdentityConflict(
               local: record.document,
               external: external,
               callerClaims: protectedAgentIdentities
           )
        {
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .conflict,
                errorCode: .protectedAgentIdentityConflict,
                diagnostic: diagnostic
            )
        }
        let now = Date()
        let after = acceptExternal
            ? DomainRevisionState(
                workingRevision: before.workingRevision &+ 1,
                savedRevision: before.workingRevision &+ 1,
                dirtyRevision: nil
            )
            : before
        let resultingDocument = acceptExternal ? external : record.document
        let provisional = DomainCommandOutcome(
            operationID: envelope.operationID,
            disposition: .applied,
            before: before,
            after: after,
            catalogRevision: catalogRevision,
            resultingDigest: resultingDocument.contentDigest
        )
        let operation = DomainRecordedOperation(fingerprint: fingerprint, recordedAt: now, outcome: provisional)
        let operations = record.operations + [operation]
        do {
            if acceptExternal {
                let contextRevisions = Dictionary(uniqueKeysWithValues: external.metadata.contexts.map {
                    ($0.identity.contextID, after)
                })
                let persisted = try await persistence.persistExternalReload(
                    document: external,
                    expectedRevision: before.workingRevision,
                    newRevision: after.workingRevision,
                    contextRevisions: contextRevisions,
                    contextTombstones: record.contextTombstones,
                    operations: operations,
                    now: now
                )
                catalogRevision = max(catalogRevision, persisted.catalogRevision)
                record.document = external
                record.savedDigest = persisted.journal.savedDigest
                record.revisions = persisted.journal.revisions
                record.contextRevisions = persisted.journal.contextRevisions
                record.operations = persisted.journal.operations
                record.operationIndex.replace(with: persisted.journal.operations)
            } else {
                let persisted = try await persistence.persistConflictRebase(
                    document: record.document,
                    externalSavedDigest: external.contentDigest,
                    expectedRevisions: before,
                    newRevisions: after,
                    contextRevisions: record.contextRevisions,
                    contextTombstones: record.contextTombstones,
                    operations: operations,
                    now: now
                )
                catalogRevision = max(catalogRevision, persisted.catalogRevision)
                record.savedDigest = persisted.journal.savedDigest
                record.revisions = persisted.journal.revisions
                record.operations = persisted.journal.operations
                record.operationIndex.replace(with: persisted.journal.operations)
            }
        } catch let error as DomainPersistenceError {
            if case .stateConflict = error {
                await refreshAfterCASConflict(
                    workspaceID: workspaceID,
                    fileURL: record.document.fileURL
                )
                let refreshed = records[workspaceID]
                return DomainCommandOutcome(
                    operationID: envelope.operationID,
                    disposition: .conflict,
                    before: before,
                    after: refreshed?.revisions,
                    catalogRevision: catalogRevision,
                    resultingDigest: refreshed?.document.contentDigest,
                    errorCode: .stateConflict,
                    diagnostic: "durable_workspace_revision_mismatch",
                    workspace: refreshed.map(makeSnapshot)
                )
            }
            return persistenceFailureOutcome(envelope, record: record, error: error)
        } catch {
            return persistenceFailureOutcome(envelope, record: record, error: error)
        }
        globalOperations.insert(operation)
        record.health = .writable
        record.externalDocument = nil
        installRecordPreservingDiagnostics(record)
        let outcome = DomainCommandOutcome(
            operationID: envelope.operationID,
            disposition: .applied,
            before: before,
            after: record.revisions,
            catalogRevision: catalogRevision,
            resultingDigest: record.document.contentDigest,
            workspace: makeSnapshot(record)
        )
        publish(
            kind: acceptExternal ? .externalReloaded : .workingStateCommitted,
            workspaceID: workspaceID,
            contextID: nil,
            operationID: envelope.operationID,
            origin: envelope.origin,
            revisions: record.revisions,
            diagnostic: acceptExternal ? "external_conflict_accepted" : "local_conflict_rebased"
        )
        return outcome
    }

    private func makeSnapshot(_ record: WorkspaceRecord) -> DomainWorkspaceSnapshot {
        let liveRecord = records[record.document.workspaceID]
        let executionRevision = liveRecord?.executionRevision ?? record.executionRevision
        let placementRevision = liveRecord?.workspacePlacementRevision ?? record.workspacePlacementRevision
        let contextExecutionRevisions = liveRecord?.contextExecutionRevisions ?? record.contextExecutionRevisions
        return DomainWorkspaceSnapshot(
            document: record.document,
            revisions: record.revisions,
            executionRevision: executionRevision,
            workspacePlacementRevision: placementRevision,
            health: record.health,
            contexts: record.document.metadata.contexts.map { metadata in
                let contextID = metadata.identity.contextID
                let contextRev = record.contextRevisions[contextID] ?? record.revisions
                return DomainContextSnapshot(
                    metadata: metadata,
                    revisions: contextRev,
                    executionRevision: contextExecutionRevisions[contextID] ?? contextRev.workingRevision,
                    health: record.health
                )
            }
        )
    }

    private func publish(
        kind: DomainWorkspaceEventKind,
        workspaceID: UUID?,
        contextID: UUID?,
        operationID: UUID?,
        origin: DomainCommandOrigin? = nil,
        revisions: DomainRevisionState?,
        diagnostic: String?
    ) {
        publicationSequence &+= 1
        if let workspaceID, var record = records[workspaceID] {
            let operation: DomainWorkspaceTransitionDiagnostic.Operation = switch kind {
            case .savedDocumentCommitted: .savedCommit
            case .externalReloaded: .externalReload
            default: .workingCommit
            }
            if let dirty = record.revisions.dirtyRevision {
                if record.diagnosticDirtyOrigin == nil {
                    record.diagnosticDirtyOrigin = .init(revision: dirty, operation: operation, operationID: operationID)
                    records[workspaceID] = record
                }
                if kind == .workingStateCommitted || kind == .externalReloaded {
                    recordTransition(.dirtySet, workspaceID: workspaceID, operation: operation, operationID: operationID)
                }
            } else if record.diagnosticDirtyOrigin != nil {
                recordTransition(.dirtyCleared, workspaceID: workspaceID, operation: operation, operationID: operationID)
                record.diagnosticDirtyOrigin = nil
                records[workspaceID] = record
            }
        }
        let event = DomainWorkspaceEvent(
            runtimeID: identity.runtimeID,
            sequence: publicationSequence,
            catalogRevision: catalogRevision,
            kind: kind,
            workspaceID: workspaceID,
            contextID: contextID,
            operationID: operationID,
            origin: origin,
            revisions: revisions,
            timestamp: Date(),
            diagnostic: diagnostic
        )
        for continuation in subscribers.values {
            continuation.yield(event)
        }
    }

    private func removeSubscriber(_ token: UUID) {
        subscribers.removeValue(forKey: token)
    }

    private func acquireCatalogMutation(onQueued: (@Sendable () -> Void)? = nil) async {
        guard catalogMutationInProgress else {
            catalogMutationInProgress = true
            return
        }
        await withCheckedContinuation { continuation in
            catalogMutationWaiters.append(continuation)
            onQueued?()
        }
    }

    private func releaseCatalogMutation() {
        guard !catalogMutationWaiters.isEmpty else {
            catalogMutationInProgress = false
            return
        }
        catalogMutationWaiters.removeFirst().resume()
    }

    private func refreshAfterCASConflict(workspaceID: UUID, fileURL: URL) async {
        let previous = records[workspaceID]
        guard let refreshed = await persistence.refreshWorkspace(
            workspaceID: workspaceID,
            fallbackFileURL: fileURL
        ) else { return }
        health = refreshed.health
        catalogRevision = max(catalogRevision, refreshed.catalogRevision)
        if refreshed.workspaceIsDeleted {
            removeCanonicalRecord(workspaceID)
            unavailableWorkspaces.removeValue(forKey: workspaceID)
            deletedWorkspaceIDs.insert(workspaceID)
            return
        }
        guard let workspace = refreshed.workspace else {
            if var previous {
                previous.health = .degradedReadOnly(reason: "workspace_document_unavailable")
                installRecordPreservingDiagnostics(previous)
            }
            return
        }
        for operation in workspace.operations {
            globalOperations.insert(operation)
        }
        let canPreserveConflict = previous?.document.contentDigest == workspace.document.contentDigest
            && previous?.revisions == workspace.revisions
        let priorConflictDocument: DomainWorkspaceDocument? = if canPreserveConflict,
                                                                 case .externalConflict = previous?.health
        {
            previous?.externalDocument
        } else {
            nil
        }
        deletedWorkspaceIDs.remove(workspaceID)
        installRecordPreservingDiagnostics(WorkspaceRecord(
            document: workspace.document,
            savedDigest: workspace.savedDigest,
            revisions: workspace.revisions,
            contextRevisions: workspace.contextRevisions,
            contextTombstones: workspace.contextTombstones,
            operations: workspace.operations,
            operationIndex: BoundedDomainOperationIndex(
                capacity: Self.maximumWorkspaceOperations,
                operations: workspace.operations
            ),
            health: priorConflictDocument == nil ? workspace.health : previous?.health ?? workspace.health,
            externalDocument: priorConflictDocument,
            fileMetadata: workspace.fileMetadata,
            agentToolCommit: previous?.agentToolCommit.flatMap { claim in
                guard canPreserveConflict, previous?.savedDigest == workspace.savedDigest,
                      workspace.operations.contains(where: { $0.operationID == claim.operationID })
                else { return nil }
                return claim
            }
        ))
        unavailableWorkspaces.removeValue(forKey: workspaceID)
        recordReconstruction(workspaceID)
    }

    private func healthRejectionOutcome(
        _ envelope: DomainWorkspaceCommandEnvelope,
        fingerprint: String,
        record: WorkspaceRecord
    ) -> DomainCommandOutcome {
        let disposition: DomainCommandDisposition
        let errorCode: DomainCommandErrorCode
        let diagnostic: String
        switch record.health {
        case .writable:
            return recordTransientOutcome(
                envelope: envelope,
                fingerprint: fingerprint,
                disposition: .failed,
                errorCode: .persistenceFailure,
                diagnostic: "unexpected_writable_health_rejection"
            )
        case let .externalConflict(reason):
            disposition = .conflict
            errorCode = .workspaceExternalConflict
            diagnostic = reason
        case let .degradedReadOnly(reason):
            disposition = .readOnly
            errorCode = .workspaceReadOnlyDegraded
            diagnostic = reason
        case .removed:
            disposition = .invalid
            errorCode = .workspaceUnavailable
            diagnostic = "workspace_removed"
        }
        return recordTransientOutcome(
            envelope: envelope,
            fingerprint: fingerprint,
            disposition: disposition,
            errorCode: errorCode,
            diagnostic: diagnostic
        )
    }

    private static func protectedAgentIdentityConflict(
        local: DomainWorkspaceDocument,
        external: DomainWorkspaceDocument,
        callerClaims: [DomainProtectedAgentIdentity]
    ) -> String? {
        var protectedByTabID = Dictionary(
            uniqueKeysWithValues: local.metadata.agentIdentityClaims
                .filter(\.requiresProtection)
                .map { ($0.tabID, $0) }
        )
        for callerClaim in callerClaims where callerClaim.requiresProtection {
            if let existing = protectedByTabID[callerClaim.tabID] {
                guard existing.location == callerClaim.location else {
                    return "protected_agent_identity_precondition_mismatch"
                }
                if let existingSessionID = existing.activeAgentSessionID,
                   let callerSessionID = callerClaim.activeAgentSessionID,
                   existingSessionID != callerSessionID
                {
                    return "protected_agent_identity_precondition_mismatch"
                }
                protectedByTabID[callerClaim.tabID] = DomainProtectedAgentIdentity(
                    tabID: callerClaim.tabID,
                    location: existing.location,
                    activeAgentSessionID: callerClaim.activeAgentSessionID ?? existing.activeAgentSessionID,
                    isPinned: existing.isPinned || callerClaim.isPinned
                )
            } else {
                protectedByTabID[callerClaim.tabID] = callerClaim
            }
        }

        let externalByTabID = Dictionary(
            uniqueKeysWithValues: external.metadata.agentIdentityClaims.map { ($0.tabID, $0) }
        )
        let sessionCounts = Dictionary(
            grouping: external.metadata.agentIdentityClaims.compactMap(\.activeAgentSessionID),
            by: { $0 }
        ).mapValues(\.count)
        for claim in protectedByTabID.values {
            guard let candidate = externalByTabID[claim.tabID] else {
                return "protected_agent_identity_missing"
            }
            guard candidate.location == claim.location else {
                return "protected_agent_identity_location_changed"
            }
            guard candidate.activeAgentSessionID == claim.activeAgentSessionID else {
                return "protected_agent_identity_rebound"
            }
            guard !claim.isPinned || candidate.isPinned else {
                return "protected_agent_identity_unpinned"
            }
            if let sessionID = claim.activeAgentSessionID,
               sessionCounts[sessionID] != 1
            {
                return "protected_agent_identity_duplicated"
            }
        }
        return nil
    }

    private func conflictOutcome(
        _ envelope: DomainWorkspaceCommandEnvelope,
        record: WorkspaceRecord,
        diagnostic: String
    ) -> DomainCommandOutcome {
        DomainCommandOutcome(
            operationID: envelope.operationID,
            disposition: .conflict,
            before: record.revisions,
            after: record.revisions,
            catalogRevision: catalogRevision,
            resultingDigest: record.document.contentDigest,
            errorCode: .stateConflict,
            diagnostic: diagnostic,
            workspace: makeSnapshot(record)
        )
    }

    private func unchangedOutcome(
        _ envelope: DomainWorkspaceCommandEnvelope,
        fingerprint: String,
        record original: WorkspaceRecord,
        exactRootResolution: DomainExactRootResolution? = nil
    ) async -> DomainCommandOutcome {
        do {
            return try await persistUnchangedOutcome(
                envelope, fingerprint: fingerprint, record: original, exactRootResolution: exactRootResolution, waitIfBusy: true
            )
        } catch {
            return persistenceFailureOutcome(envelope, record: original, error: error)
        }
    }

    private func persistUnchangedOutcome(
        _ envelope: DomainWorkspaceCommandEnvelope,
        fingerprint: String,
        record: WorkspaceRecord,
        exactRootResolution: DomainExactRootResolution? = nil,
        waitIfBusy: Bool
    ) async throws -> DomainCommandOutcome {
        let outcome = DomainCommandOutcome(
            operationID: envelope.operationID,
            disposition: .unchanged,
            before: record.revisions,
            after: record.revisions,
            catalogRevision: catalogRevision,
            resultingDigest: record.document.contentDigest,
            workspace: makeSnapshot(record),
            exactRootResolution: exactRootResolution
        )
        let operation = DomainRecordedOperation(
            fingerprint: fingerprint,
            recordedAt: Date(),
            outcome: outcome
        )
        let persisted = try await persistence.persistUnchanged(
            document: record.document,
            expectedRevision: record.revisions.workingRevision,
            operation: operation,
            waitIfBusy: waitIfBusy,
            now: operation.recordedAt
        )
        #if DEBUG
            await testAfterUnchangedPersistence?(record.document.workspaceID)
        #endif
        catalogRevision = max(catalogRevision, persisted.catalogRevision)
        // Only publish receipt bookkeeping. Save and external reconciliation can
        // advance the workspace while persistence is suspended, even with the
        // catalog gate held. Neither the captured record nor the returned journal
        // is permission to overwrite the current document, revisions, or health.
        if var current = records[record.document.workspaceID] {
            current.mergeReceipts(from: persisted.journal)
            installRecordPreservingDiagnostics(current)
        }
        globalOperations.insert(operation)
        // Keep the receipt's historical revision fields, as replay does, but
        // attach the current snapshot so callers cannot re-publish stale state.
        return DomainCommandOutcome(
            operationID: outcome.operationID,
            disposition: outcome.disposition,
            before: outcome.before,
            after: outcome.after,
            catalogRevision: catalogRevision,
            resultingDigest: outcome.resultingDigest,
            workspace: records[record.document.workspaceID].map(makeSnapshot),
            exactRootResolution: exactRootResolution
        )
    }

    private func collisionOutcome(
        _ operationID: UUID,
        workspace: DomainWorkspaceSnapshot?
    ) -> DomainCommandOutcome {
        DomainCommandOutcome(
            operationID: operationID,
            disposition: .invalid,
            before: workspace?.revisions,
            after: workspace?.revisions,
            catalogRevision: catalogRevision,
            resultingDigest: workspace?.document.contentDigest,
            errorCode: .operationIDCollision,
            diagnostic: "operation_id_reused_with_different_command",
            workspace: workspace
        )
    }

    private func persistenceFailureOutcome(
        _ envelope: DomainWorkspaceCommandEnvelope,
        record: WorkspaceRecord?,
        error: Error
    ) -> DomainCommandOutcome {
        if case let DomainPersistenceError.operationAlreadyRecorded(prior) = error {
            let current = envelope.workspaceID.flatMap(canonicalWorkspaceSnapshot)
            guard prior.fingerprint == envelope.fingerprint else {
                return collisionOutcome(envelope.operationID, workspace: current)
            }
            return replayOutcome(prior, command: envelope.command, fallbackWorkspace: current)
        }
        let code: DomainCommandErrorCode = switch error {
        case DomainPersistenceError.lockTimedOut: .lockTimedOut
        case DomainPersistenceError.cancelled: .cancelled
        case DomainPersistenceError.recoveryBackupRequired: .recoveryBackupRequired
        default: .persistenceFailure
        }
        var location: DomainDurableReplacement.Location?
        if case let DomainPersistenceError.recoveryBackupRequired(rawLocation, _) = error {
            location = DomainDurableReplacement.Location(rawValue: rawLocation)
        }
        return DomainCommandOutcome(
            operationID: envelope.operationID,
            disposition: .failed,
            before: record?.revisions,
            after: record?.revisions,
            catalogRevision: catalogRevision,
            resultingDigest: record?.document.contentDigest,
            errorCode: code,
            diagnostic: String(describing: error),
            workspace: record.map(makeSnapshot),
            recoveryBackupLocation: location
        )
    }

    private func recordTransientOutcome(
        envelope: DomainWorkspaceCommandEnvelope,
        fingerprint: String,
        disposition: DomainCommandDisposition,
        errorCode: DomainCommandErrorCode,
        diagnostic: String,
        exactRootResolution: DomainExactRootResolution? = nil
    ) -> DomainCommandOutcome {
        let workspace = envelope.workspaceID.flatMap(canonicalWorkspaceSnapshot)
        let outcome = DomainCommandOutcome(
            operationID: envelope.operationID,
            disposition: disposition,
            before: workspace?.revisions,
            after: workspace?.revisions,
            catalogRevision: catalogRevision,
            resultingDigest: workspace?.document.contentDigest,
            errorCode: errorCode,
            diagnostic: diagnostic,
            workspace: workspace,
            exactRootResolution: exactRootResolution
        )
        globalOperations.insert(DomainRecordedOperation(
            fingerprint: fingerprint,
            recordedAt: Date(),
            outcome: outcome
        ))
        return outcome
    }

    private func recordMetric(
        envelope: DomainWorkspaceCommandEnvelope,
        outcome: DomainCommandOutcome,
        byteCount: Int
    ) {
        metrics.record(DomainRuntimeMetric(
            phase: .commit,
            name: "EditFlow.DomainRuntime.Commit",
            dimensions: [
                "runtime_id": identity.runtimeID.uuidString,
                "runtime_generation": "\(identity.lifecycleGeneration)",
                "runtime_mode": identity.mode.rawValue,
                "operation_id": envelope.operationID.uuidString,
                "workspace_id": envelope.workspaceID?.uuidString ?? "none",
                "context_revision": envelope.expectedContextRevision.map(String.init) ?? "none",
                "catalog_revision": "\(outcome.catalogRevision)",
                "working_revision": outcome.after.map { "\($0.workingRevision)" } ?? "none",
                "saved_revision": outcome.after.map { "\($0.savedRevision)" } ?? "none",
                "dirty_revision": outcome.after?.dirtyRevision.map(String.init) ?? "none",
                "disposition": outcome.disposition.rawValue,
                "byte_count": "\(byteCount)"
            ]
        ))
    }

    private static func changedContextIDs(
        from previous: DomainWorkspaceDocument?,
        to next: DomainWorkspaceDocument
    ) -> Set<UUID> {
        guard let previous else { return [] }
        if previous.contentDigest == next.contentDigest,
           previous.documentBytes == next.documentBytes
        {
            return []
        }
        let old = previous.contextDigests()
        let new = next.contextDigests()
        return Set(old.keys).union(new.keys).filter { old[$0] != new[$0] }
    }

    private static func updatedContextRevisions(
        previousDocument: DomainWorkspaceDocument,
        nextDocument: DomainWorkspaceDocument,
        previousRevisions: [UUID: DomainRevisionState],
        workspaceRevision: DomainRevisionState
    ) -> (revisions: [UUID: DomainRevisionState], tombstones: [UUID: UInt64]) {
        if previousDocument.contentDigest == nextDocument.contentDigest,
           previousDocument.documentBytes == nextDocument.documentBytes
        {
            var revisions: [UUID: DomainRevisionState] = [:]
            revisions.reserveCapacity(nextDocument.metadata.contexts.count)
            for context in nextDocument.metadata.contexts {
                let contextID = context.identity.contextID
                if let existing = previousRevisions[contextID] {
                    revisions[contextID] = existing
                } else {
                    let nextWorking = DomainRevisionState.initial.workingRevision &+ 1
                    revisions[contextID] = DomainRevisionState(
                        workingRevision: nextWorking,
                        savedRevision: DomainRevisionState.initial.savedRevision,
                        dirtyRevision: nextWorking
                    )
                }
            }
            return (revisions, [:])
        }
        let old = previousDocument.contextDigests()
        let new = nextDocument.contextDigests()
        var revisions: [UUID: DomainRevisionState] = [:]
        for (contextID, digest) in new {
            if old[contextID] == digest, let existing = previousRevisions[contextID] {
                revisions[contextID] = existing
            } else {
                let previous = previousRevisions[contextID] ?? .initial
                let nextWorking = previous.workingRevision &+ 1
                revisions[contextID] = DomainRevisionState(
                    workingRevision: nextWorking,
                    savedRevision: previous.savedRevision,
                    dirtyRevision: nextWorking
                )
            }
        }
        let tombstones = Dictionary(uniqueKeysWithValues: old.keys.filter { new[$0] == nil }.map {
            ($0, workspaceRevision.workingRevision)
        })
        return (revisions, tombstones)
    }
}

private extension DomainWorkspaceCommandEnvelope {
    var workspaceID: UUID? {
        switch command {
        case let .createWorkspace(document): document.workspaceID
        case let .resolveOrCreateWorkspaceForExactRoot(document, _): document.workspaceID
        case let .replaceWorkingDocument(document): document.workspaceID
        case let .updateWorkspaceMetadata(workspaceID, _): workspaceID
        case let .saveWorkspaceDocument(workspaceID): workspaceID
        case let .deleteWorkspace(workspaceID): workspaceID
        case let .resolveExternalConflict(workspaceID, _, _): workspaceID
        }
    }
}
