import Darwin
import Foundation
import os

struct DomainPendingSave: Codable {
    let operationID: UUID
    let documentDigest: String
}

struct DomainWorkingJournal: Codable {
    static let schemaVersion = 2

    let version: Int
    let workspaceID: UUID
    let fileURL: URL
    private(set) var revisions: DomainRevisionState
    let savedDigest: String
    /// Legacy inline Base64 working document payload (read-only for backwards compatibility;
    /// new writes store raw UTF-8 bytes in `working-documents/<workspaceID>-<digest>.json`).
    let workingDocument: Data?
    /// SHA-256 hex digest of the external working document payload in `working-documents/`.
    let workingDocumentDigest: String?
    let contextRevisions: [UUID: DomainRevisionState]
    let contextDigests: [UUID: String]
    let contextTombstones: [UUID: UInt64]
    let operations: [DomainRecordedOperation]
    let pendingSave: DomainPendingSave?
    let updatedAt: Date

    init(
        workspaceID: UUID,
        fileURL: URL,
        revisions: DomainRevisionState,
        savedDigest: String,
        workingDocument: Data?,
        workingDocumentDigest: String? = nil,
        contextRevisions: [UUID: DomainRevisionState],
        contextDigests: [UUID: String],
        contextTombstones: [UUID: UInt64],
        operations: [DomainRecordedOperation],
        pendingSave: DomainPendingSave? = nil,
        updatedAt: Date
    ) {
        version = workingDocumentDigest == nil ? 1 : Self.schemaVersion
        self.workspaceID = workspaceID
        self.fileURL = fileURL
        self.revisions = revisions
        self.savedDigest = savedDigest
        self.workingDocument = workingDocument
        self.workingDocumentDigest = workingDocumentDigest
        self.contextRevisions = contextRevisions
        self.contextDigests = contextDigests
        self.contextTombstones = contextTombstones
        self.operations = operations
        self.pendingSave = pendingSave
        self.updatedAt = updatedAt
    }

    var hasWorkingDocument: Bool {
        workingDocument != nil || workingDocumentDigest != nil
    }

    /// A pending save is an intent until the document digest confirms it. Recovery
    /// removes the pending marker only after matching the canonical bytes.
    var committedOperations: [DomainRecordedOperation] {
        guard let pendingSave else { return operations }
        return operations.filter { $0.operationID != pendingSave.operationID }
    }

    /// A completed receipt can be durable before the actor has observed the commit.
    func requireNewOperation(_ operation: DomainRecordedOperation?) throws {
        if let id = operation?.operationID, pendingSave?.operationID != id,
           let prior = operations.last(where: { $0.operationID == id })
        {
            throw DomainPersistenceError.operationAlreadyRecorded(prior)
        }
    }

    /// Keep the dirty document and its identity intact. Only the saved baseline lagged.
    func reconcilingSavedRevision(_ savedRevision: UInt64) -> Self {
        guard savedRevision > revisions.savedRevision, savedRevision < revisions.workingRevision else { return self }
        var journal = self
        journal.revisions = DomainRevisionState(
            workingRevision: revisions.workingRevision,
            savedRevision: savedRevision,
            dirtyRevision: revisions.dirtyRevision
        )
        return journal
    }
}

struct DomainSavedRevisionRecord: Codable {
    static let schemaVersion = 1

    let version: Int
    let workspaceID: UUID
    let savedRevision: UInt64
    let documentDigest: String
    let operationID: UUID
    let updatedAt: Date

    init(workspaceID: UUID, savedRevision: UInt64, documentDigest: String, operationID: UUID, updatedAt: Date) {
        version = Self.schemaVersion
        self.workspaceID = workspaceID
        self.savedRevision = savedRevision
        self.documentDigest = documentDigest
        self.operationID = operationID
        self.updatedAt = updatedAt
    }
}

struct DomainDeletionTombstone: Codable {
    static let schemaVersion = 1

    let version: Int
    let workspaceID: UUID
    let fileURL: URL
    let retainedOperations: [DomainRecordedOperation]?
    let operation: DomainRecordedOperation
    let deletedAt: Date

    init(
        workspaceID: UUID,
        fileURL: URL,
        retainedOperations: [DomainRecordedOperation] = [],
        operation: DomainRecordedOperation,
        deletedAt: Date
    ) {
        version = Self.schemaVersion
        self.workspaceID = workspaceID
        self.fileURL = fileURL
        self.retainedOperations = retainedOperations.isEmpty ? nil : retainedOperations
        self.operation = operation
        self.deletedAt = deletedAt
    }

    var recordedOperations: [DomainRecordedOperation] {
        (retainedOperations ?? []) + [operation]
    }
}

struct DomainFileMetadata: Codable, Equatable, Sendable {
    let exists: Bool
    let byteCount: UInt64
    let modificationNanoseconds: Int64
    let fileSystemNumber: UInt64
    let fileNumber: UInt64

    static let missing = DomainFileMetadata(
        exists: false,
        byteCount: 0,
        modificationNanoseconds: 0,
        fileSystemNumber: 0,
        fileNumber: 0
    )
}

struct DomainWorkspaceReloadStamp: Equatable {
    /// An I/O error is not proof of absence. Include ctime so a repair that
    /// preserves size and mtime (or only changes permissions) still invalidates.
    fileprivate struct File: Equatable {
        let metadata: DomainFileMetadata
        let changeNanoseconds: Int64

        init?(at url: URL) {
            var info = Darwin.stat()
            guard stat(url.path, &info) == 0 else {
                guard errno == ENOENT else { return nil }
                metadata = .missing
                changeNanoseconds = 0
                return
            }
            guard info.st_mode & S_IFMT == S_IFREG else { return nil }
            metadata = DomainFileMetadata(observing: info)
            changeNanoseconds = Int64(info.st_ctimespec.tv_sec) &* 1_000_000_000 &+ Int64(info.st_ctimespec.tv_nsec)
        }
    }

    let workspaceID: UUID
    let fileURL: URL
    fileprivate let document: File
    fileprivate let journal: File
    fileprivate let revision: File
}

enum DomainWorkspaceReloadResult {
    case unchanged
    case loaded(workspace: DomainPersistenceBootstrap.Workspace, unchangedStamp: DomainWorkspaceReloadStamp?)
    case unavailable(unchangedStamp: DomainWorkspaceReloadStamp?)

    var workspace: DomainPersistenceBootstrap.Workspace? {
        if case let .loaded(workspace, _) = self { return workspace }
        return nil
    }
}

enum DomainExternalDocumentProbe {
    case unchanged(DomainFileMetadata)
    case changed(DomainWorkspaceDocument, DomainFileMetadata)
    case missing(DomainFileMetadata)
    case invalid(DomainFileMetadata)
    case cancelled
}

enum DomainSavedConsolidationMarkerStatus: Sendable {
    case unmarked
    case marked
    case unreadable
}

struct DomainPersistenceBootstrap {
    struct Workspace {
        let document: DomainWorkspaceDocument
        let savedDigest: String
        let revisions: DomainRevisionState
        let contextRevisions: [UUID: DomainRevisionState]
        let contextTombstones: [UUID: UInt64]
        let operations: [DomainRecordedOperation]
        let health: DomainAuthorityHealth
        let fileMetadata: DomainFileMetadata
        let journalMetadata: DomainFileMetadata
        var workingDocumentStamp: DomainWorkingDocumentStore.Stamp?
    }

    struct UnavailableWorkspace: Equatable {
        let workspaceID: UUID
        let fileURL: URL
        let reason: String
        let fileMetadata: DomainFileMetadata
    }

    let workspaces: [Workspace]
    let unavailableWorkspaces: [UnavailableWorkspace]
    let deletedOperations: [DomainRecordedOperation]
    let deletedWorkspaceIDs: Set<UUID>
    let health: DomainAuthorityHealth
    let catalogRevision: UInt64
}

struct DomainPersistenceFastCatalogSummary: Sendable {
    let entries: [DomainWorkspaceCatalogEntry]
    let unavailableWorkspaceIDs: Set<UUID>
    let health: DomainAuthorityHealth
    let catalogRevision: UInt64
}

struct DomainPersistenceWorkspaceRefresh {
    let workspace: DomainPersistenceBootstrap.Workspace?
    let workspaceIsDeleted: Bool
    let health: DomainAuthorityHealth
    let catalogRevision: UInt64
}

struct DomainPersistenceWorkingCommit {
    let journal: DomainWorkingJournal
    let catalogRevision: UInt64
}

struct DomainPersistenceSavedCommit {
    let journal: DomainWorkingJournal
    let catalogRevision: UInt64
}

struct DomainPersistenceDeleteCommit {
    let catalogRevision: UInt64
    let tombstone: DomainDeletionTombstone
    let artifactCleanupWarnings: [String]
}

enum DomainPersistenceError: Error, Equatable {
    case stateConflict(expected: UInt64, actual: UInt64)
    case externalDocumentConflict
    case futureJournal(Int)
    case corruptJournal
    case operationAlreadyRecorded(DomainRecordedOperation)
    case invalidWorkspaceDocument
    case writeFailed(String)
    case lockTimedOut
    case cancelled
    case recoveryBackupRequired(location: String, reason: String)
}

package struct DomainPersistenceDataSnapshot: Sendable {
    package let data: Data?
    package let digest: String?

    package init(data: Data?) {
        self.data = data
        digest = data.map(DomainContentDigest.sha256)
    }
}

package final class DomainBlockingCancellation: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)

    func cancel() {
        state.withLock { $0 = true }
    }

    func check() throws {
        if state.withLock({ $0 }) {
            throw DomainPersistenceError.cancelled
        }
    }
}

package enum DomainBlockingIO {
    /// Keep the physical permit until the worker actually settles, including on cancellation.
    static func runAdmitted<T: Sendable>(
        _ kind: HostResourceBudget.Kind,
        _ body: @escaping @Sendable (DomainBlockingCancellation) throws -> T
    ) async throws -> T {
        try await HostResourceBudget.shared.withPermit(kind) {
            do {
                let value = try await run(body)
                try Task.checkCancellation()
                return value
            } catch DomainPersistenceError.cancelled {
                throw CancellationError()
            }
        }
    }

    static func run<T: Sendable>(
        qos: DispatchQoS.QoSClass = .utility,
        _ operation: @escaping @Sendable (DomainBlockingCancellation) throws -> T
    ) async throws -> T {
        let cancellation = DomainBlockingCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: qos).async {
                    do {
                        try cancellation.check()
                        try continuation.resume(returning: operation(cancellation))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}

package struct DomainPersistenceCoordinator {
    private struct RuntimeWorkspaceCatalog: Codable {
        static let schemaVersion = 1

        struct Entry: Codable, Equatable {
            let workspaceID: UUID
            let fileURL: URL
        }

        let version: Int
        let revision: UInt64
        let entries: [Entry]
        let deletions: [DomainDeletionTombstone]?
        let updatedAt: Date

        init(
            version: Int,
            revision: UInt64,
            entries: [Entry],
            deletions: [DomainDeletionTombstone] = [],
            updatedAt: Date
        ) {
            self.version = version
            self.revision = revision
            self.entries = entries
            self.deletions = deletions
            self.updatedAt = updatedAt
        }
    }

    private struct RuntimeWorkspaceCatalogCache: Codable {
        static let schemaVersion = 2

        struct Entry: Codable, Equatable {
            let workspaceID: UUID
            let fileURL: URL
            let fileMetadata: DomainFileMetadata
            let journalMetadata: DomainFileMetadata
            let workingDocumentStamp: DomainWorkingDocumentStore.Stamp?
            let name: String
            let repoPaths: [String]
            let color: String?
            let dateModified: Date
            let lastUsed: Date
            let customStoragePath: URL?
            let isSystemWorkspace: Bool
            let isHiddenInMenus: Bool
            let consolidatedIntoWorkspaceID: UUID?
            let isEphemeral: Bool
            let isSavedWorkspace: Bool?
            let activeContextID: UUID?
            let revisions: DomainRevisionState

            func catalogEntry() -> DomainWorkspaceCatalogEntry {
                DomainWorkspaceCatalogEntry(
                    workspaceID: workspaceID,
                    name: name,
                    repoPaths: repoPaths,
                    color: color,
                    dateModified: dateModified,
                    lastUsed: lastUsed,
                    customStoragePath: customStoragePath,
                    fileURL: fileURL,
                    isSystemWorkspace: isSystemWorkspace,
                    isHiddenInMenus: isHiddenInMenus,
                    consolidatedIntoWorkspaceID: consolidatedIntoWorkspaceID,
                    isEphemeral: isEphemeral,
                    isSavedWorkspace: isSavedWorkspace,
                    activeContextID: activeContextID,
                    revisions: revisions,
                    health: .writable
                )
            }
        }

        let version: Int
        let catalogRevision: UInt64
        let entries: [Entry]
        let updatedAt: Date
    }

    private struct LegacyWorkspaceIndexEntry: Codable {
        let id: UUID
        let name: String
        let customStoragePath: URL?
        let isSystemWorkspace: Bool
        let isHiddenInMenus: Bool
    }

    private struct RuntimePolicyDocument: Codable {
        static let schemaVersion = 1
        let version: Int
        let profileIdentifier: String
        let legacyDefaultsPreserved: Bool
        let rollbackDirectoryName: String
        let migratedAt: Date
    }

    private struct RollbackManifest: Codable {
        static let schemaVersion = 1
        struct Artifact: Codable {
            let relativePath: String
            let digest: String
        }

        let version: Int
        let profileIdentifier: String
        let runtimeID: UUID
        let runtimeGeneration: UInt64
        let createdAt: Date
        let artifacts: [Artifact]
        let legacyDefaultKeys: [String]
    }

    private let configuration: DomainRuntimeConfiguration
    private let identity: DomainRuntimeIdentity
    private let runtimeRoot: URL
    private var cancellation: DomainBlockingCancellation?
    // Queue writers for the same workspace before starting the cross-process
    // lock timeout. A save in another workspace can still make progress.
    private let workspaceWrites = MCPDomainToolResourceAdmissionController(limit: 1)

    package init(
        configuration: DomainRuntimeConfiguration,
        identity: DomainRuntimeIdentity
    ) {
        self.configuration = configuration
        self.identity = identity
        runtimeRoot = configuration.storageDirectory.appendingPathComponent(
            Self.runtimeDirectoryName(profileIdentifier: configuration.profileIdentifier), isDirectory: true
        )
        cancellation = nil
    }

    private var fileManager: FileManager {
        .default
    }

    private func validateMetadata(_ url: URL) throws {
        try configuration.metadataPathPolicy?.validate(url)
    }

    private func validateReadOnlyNonReleasePath(_ url: URL) throws {
        try configuration.metadataPathPolicy?.validateReadOnlyNonReleasePath(url)
    }

    /// Runs the host recovery-backup guard for bytes a durable replacement is about to discard.
    /// Called inside the workspace locks and before any journal or document mutation, so a refusal
    /// leaves every durable byte untouched.
    private func protectDurableReplacement(
        workspaceID: UUID,
        documentURL: URL,
        location: DomainDurableReplacement.Location,
        discarding discarded: Data?,
        replacement: Data
    ) throws {
        guard let durableReplacementGuard = configuration.durableReplacementGuard,
              let discarded,
              discarded != replacement
        else { return }
        do {
            try durableReplacementGuard.protect(DomainDurableReplacement(
                workspaceID: workspaceID,
                documentURL: documentURL,
                location: location,
                discardedBytes: discarded,
                replacementBytes: replacement
            ))
        } catch {
            throw DomainPersistenceError.recoveryBackupRequired(
                location: location.rawValue,
                reason: String(describing: error)
            )
        }
    }

    private func atomicWrite(_ data: Data, to url: URL) throws {
        try validateMetadata(url)
        try DomainPersistenceLock.atomicWrite(data, to: url)
    }

    private func removeMetadata(at url: URL) throws {
        try validateMetadata(url)
        try fileManager.removeItem(at: url)
    }

    private var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private var decoder: JSONDecoder {
        JSONDecoder()
    }

    private func blockingWorker(_ cancellation: DomainBlockingCancellation) -> Self {
        var worker = self
        worker.cancellation = cancellation
        return worker
    }

    struct OriginRevoked: Error {}

    /// No validation or I/O has started. The caller must release the catalog
    /// gate before waiting, then re-read the command's preconditions.
    struct WorkspaceWriteBusy: Error {}

    private func acquireWorkspaceWrite(
        _ workspaceID: UUID, waitIfBusy: Bool
    ) async throws -> MCPDomainToolResourceAdmissionController.Lease {
        let resource = MCPDomainToolResourceAdmissionController.Resource.workspace(workspaceID)
        do {
            if waitIfBusy { return try await workspaceWrites.acquire(resource) }
            guard let lease = try workspaceWrites.tryAcquire(resource) else { throw WorkspaceWriteBusy() }
            return lease
        } catch is CancellationError {
            throw DomainPersistenceError.cancelled
        }
    }

    func waitForPendingWrite(to workspaceID: UUID) async throws {
        do {
            try await workspaceWrites.waitForAvailability(.workspace(workspaceID))
        } catch is CancellationError {
            throw DomainPersistenceError.cancelled
        }
    }

    private func runWorkspaceWrite<T: Sendable>(
        for workspaceID: UUID,
        waitIfBusy: Bool = true,
        validatesOrigin: (@Sendable () async -> Bool)? = nil,
        _ operation: @escaping @Sendable (Self) throws -> T
    ) async throws -> T {
        let lease = try await acquireWorkspaceWrite(workspaceID, waitIfBusy: waitIfBusy)
        defer { lease.release() }
        // A source can be withdrawn while queued. Check it after admission,
        // before entering blocking I/O or holding either file lock.
        if let validatesOrigin {
            guard await validatesOrigin(), !Task.isCancelled else { throw OriginRevoked() }
        }
        // The foreground send waits for this write. Preserve its priority even
        // when the machine is busy with lower-priority indexing and builds.
        let priority = Task.currentPriority
        let qos: DispatchQoS.QoSClass = priority >= .high ? .userInitiated : (priority >= .medium ? .default : .utility)
        return try await DomainBlockingIO.run(qos: qos) { cancellation in
            try operation(blockingWorker(cancellation))
        }
    }

    #if DEBUG
        func queuedWorkspaceWritesForTesting(_ workspaceID: UUID) -> Int {
            workspaceWrites.waiterCount(for: .workspace(workspaceID))
        }
    #endif

    private func withLock<T>(at url: URL, shared: Bool = false, _ body: () throws -> T) throws -> T {
        try validateMetadata(url)
        return try DomainPersistenceLock.withLock(at: url, shared: shared, cancellation: cancellation, body)
    }

    private var workspaceRoot: URL {
        configuration.workspaceStorageDirectory
    }

    /// Stable persistence format path, shared with read-only profile snapshotting.
    package static func runtimeDirectoryName(profileIdentifier: String) -> String {
        let safe = profileIdentifier
            .unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }
            .joined()
            .prefix(48)
        let digest = DomainContentDigest.sha256(Data(profileIdentifier.utf8)).prefix(12)
        return "DomainRuntime/v1/\(safe)-\(digest)"
    }

    package var oracleStorageRoot: URL {
        runtimeRoot.appendingPathComponent("oracle", isDirectory: true)
    }

    private var journalDirectory: URL { runtimeRoot.appendingPathComponent("working-journals", isDirectory: true) }
    private var revisionDirectory: URL { runtimeRoot.appendingPathComponent("revisions", isDirectory: true) }

    private var workingDocuments: DomainWorkingDocumentStore {
        DomainWorkingDocumentStore(root: runtimeRoot, pathPolicy: configuration.metadataPathPolicy)
    }

    /// Verify the committed bytes before replacing their reference. A matching
    /// stamp permits a pending save to reuse exactly those bytes without a second read.
    @discardableResult
    private func protectWorkingDocument(
        _ journal: DomainWorkingJournal,
        replacingWith replacement: Data,
        validate: (Data?) throws -> Void = { _ in }
    ) throws -> DomainWorkingDocumentStore.Stamp? {
        let original: (bytes: Data, stamp: DomainWorkingDocumentStore.Stamp?)?
        do {
            original = try workingDocuments.read(journal)
        } catch {
            guard configuration.durableReplacementGuard != nil else { throw DomainPersistenceError.corruptJournal }
            throw DomainPersistenceError.recoveryBackupRequired(
                location: DomainDurableReplacement.Location.workingDocument.rawValue,
                reason: "working_document_unreadable"
            )
        }
        try validate(original?.bytes)
        guard let original else { return nil }
        if original.bytes == replacement { return original.stamp }
        try protectDurableReplacement(
            workspaceID: journal.workspaceID,
            documentURL: journal.fileURL,
            location: .workingDocument,
            discarding: original.bytes,
            replacement: replacement
        )
        return nil
    }

    @discardableResult
    private func publishJournal(
        _ journal: DomainWorkingJournal,
        document: DomainWorkspaceDocument,
        reusing verified: DomainWorkingDocumentStore.Stamp? = nil,
        replacing old: DomainWorkingJournal? = nil
    ) throws -> DomainWorkingDocumentStore.Stamp? {
        let bytes = try encoder.encode(journal)
        let url = journalURL(document.workspaceID)
        let stamp: DomainWorkingDocumentStore.Stamp?
        if let digest = journal.workingDocumentDigest {
            guard digest == document.contentDigest else { throw DomainPersistenceError.invalidWorkspaceDocument }
            stamp = try workingDocuments.publish(document, reusing: verified) {
                try atomicWrite(bytes, to: url)
            }
        } else {
            try atomicWrite(bytes, to: url)
            stamp = nil
        }
        workingDocuments.removeSuperseded(old, keeping: journal.workingDocumentDigest)
        return stamp
    }

    private var deletionDirectory: URL { runtimeRoot.appendingPathComponent("deletion-tombstones", isDirectory: true) }
    private var lockDirectory: URL { runtimeRoot.appendingPathComponent("locks", isDirectory: true) }
    private var settingsDirectory: URL { runtimeRoot.appendingPathComponent("settings", isDirectory: true) }
    private var rollbackRoot: URL { runtimeRoot.appendingPathComponent("rollback", isDirectory: true) }
    private var policyURL: URL { settingsDirectory.appendingPathComponent("runtime-policy.json") }

    private var protectedMutationPolicyURL: URL {
        settingsDirectory.appendingPathComponent("protected-mutations.json")
    }

    private var protectedMutationPolicyLockURL: URL {
        lockDirectory.appendingPathComponent("protected-mutations.lock")
    }

    private var protectedMutationJournalURL: URL {
        settingsDirectory.appendingPathComponent("protected-mutation-journal.json")
    }

    private var protectedMutationJournalLockURL: URL {
        lockDirectory.appendingPathComponent("protected-mutation-journal.lock")
    }

    private var agentSessionMetadataURL: URL {
        settingsDirectory.appendingPathComponent("agent-sessions.json")
    }

    private var agentSessionMetadataLockURL: URL {
        lockDirectory.appendingPathComponent("agent-sessions.lock")
    }

    private var directSettingsURL: URL {
        settingsDirectory.appendingPathComponent("direct-settings.json")
    }

    private var directSettingsLockURL: URL {
        lockDirectory.appendingPathComponent("direct-settings.lock")
    }

    private var agentWorktreeBindingsURL: URL {
        settingsDirectory.appendingPathComponent("agent-worktree-bindings.json")
    }

    private var agentWorktreeBindingsLockURL: URL {
        lockDirectory.appendingPathComponent("agent-worktree-bindings.lock")
    }

    private var legacyAgentSessionMetadataURL: URL {
        configuration.storageDirectory
            .appendingPathComponent("DomainRuntime", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("agent-sessions.json")
    }

    private var catalogURL: URL { runtimeRoot.appendingPathComponent("workspace-catalog.json") }
    private var catalogCacheURL: URL { runtimeRoot.appendingPathComponent("workspace-catalog-cache.json") }
    private var indexURL: URL { workspaceRoot.appendingPathComponent("workspacesIndex.json") }

    private func journalURL(_ workspaceID: UUID) -> URL {
        journalDirectory.appendingPathComponent("\(workspaceID.uuidString).json")
    }

    private func revisionURL(_ workspaceID: UUID) -> URL {
        revisionDirectory.appendingPathComponent("\(workspaceID.uuidString).json")
    }

    private func deletionURL(_ workspaceID: UUID) -> URL {
        deletionDirectory.appendingPathComponent("\(workspaceID.uuidString).json")
    }

    private func lockURL(_ workspaceID: UUID) -> URL {
        lockDirectory.appendingPathComponent("workspace-\(workspaceID.uuidString).lock")
    }

    func bootstrap() async -> DomainPersistenceBootstrap {
        do {
            return try await DomainBlockingIO.run(qos: .userInitiated) { cancellation in
                try cancellation.check()
                return blockingWorker(cancellation).bootstrapBlocking()
            }
        } catch {
            return DomainPersistenceBootstrap(
                workspaces: [],
                unavailableWorkspaces: [],
                deletedOperations: [],
                deletedWorkspaceIDs: [],
                health: .degradedReadOnly(reason: "bootstrap_cancelled"),
                catalogRevision: 0
            )
        }
    }

    /// Loads lightweight workspace catalog entries using `workspace-catalog-cache.json` validated
    /// by `stat()` fingerprints on each workspace file and working journal, falling back to full
    /// workspace decode only for missing/stale entries and self-healing the sidecar cache.
    func loadFastCatalogSummary() async -> DomainPersistenceFastCatalogSummary {
        do {
            // The first chooser waits for this summary before full bootstrap completes.
            return try await DomainBlockingIO.run(qos: .userInitiated) { cancellation in
                try cancellation.check()
                return blockingWorker(cancellation).loadFastCatalogSummaryBlocking()
            }
        } catch {
            return DomainPersistenceFastCatalogSummary(
                entries: [],
                unavailableWorkspaceIDs: [],
                health: .degradedReadOnly(reason: "fast_catalog_summary_cancelled"),
                catalogRevision: 0
            )
        }
    }

    package func loadProtectedMutationPolicyData() async throws -> Data? {
        try await DomainBlockingIO.run { cancellation in
            try cancellation.check()
            let worker = blockingWorker(cancellation)
            guard worker.fileManager.fileExists(atPath: worker.protectedMutationPolicyURL.path) else {
                return nil
            }
            return try Data(contentsOf: worker.protectedMutationPolicyURL)
        }
    }

    package func compareAndSwapProtectedMutationPolicyData(
        expectedDigest: String?,
        data: Data
    ) async throws {
        try await DomainBlockingIO.run { cancellation in
            let worker = blockingWorker(cancellation)
            try cancellation.check()
            try worker.withLock(at: worker.protectedMutationPolicyLockURL) {
                try cancellation.check()
                let currentData = try? Data(contentsOf: worker.protectedMutationPolicyURL)
                let currentDigest = currentData.map(DomainContentDigest.sha256)
                guard currentDigest == expectedDigest else {
                    throw DomainPersistenceError.externalDocumentConflict
                }
                try atomicWrite(data, to: worker.protectedMutationPolicyURL)
            }
        }
    }

    package func loadProtectedMutationJournalData() async throws -> Data? {
        try await DomainBlockingIO.run { cancellation in
            try cancellation.check()
            let worker = blockingWorker(cancellation)
            guard worker.fileManager.fileExists(atPath: worker.protectedMutationJournalURL.path) else {
                return nil
            }
            return try Data(contentsOf: worker.protectedMutationJournalURL)
        }
    }

    package func compareAndSwapProtectedMutationJournalData(
        expectedDigest: String?,
        data: Data
    ) async throws {
        try await DomainBlockingIO.run { cancellation in
            let worker = blockingWorker(cancellation)
            try cancellation.check()
            try worker.withLock(at: worker.protectedMutationJournalLockURL) {
                try cancellation.check()
                let currentData = try? Data(contentsOf: worker.protectedMutationJournalURL)
                let currentDigest = currentData.map(DomainContentDigest.sha256)
                guard currentDigest == expectedDigest else {
                    throw DomainPersistenceError.externalDocumentConflict
                }
                try atomicWrite(data, to: worker.protectedMutationJournalURL)
            }
        }
    }

    package func loadDirectSettingsData() async throws -> DomainPersistenceDataSnapshot {
        try await DomainBlockingIO.run { cancellation in
            try cancellation.check()
            let worker = blockingWorker(cancellation)
            let data = worker.fileManager.fileExists(atPath: worker.directSettingsURL.path)
                ? try Data(contentsOf: worker.directSettingsURL)
                : nil
            return DomainPersistenceDataSnapshot(data: data)
        }
    }

    package func compareAndSwapDirectSettingsData(
        expectedDigest: String?,
        data: Data
    ) async throws {
        try await DomainBlockingIO.run { cancellation in
            let worker = blockingWorker(cancellation)
            try cancellation.check()
            try worker.withLock(at: worker.directSettingsLockURL) {
                try cancellation.check()
                let currentData = worker.fileManager.fileExists(atPath: worker.directSettingsURL.path)
                    ? try Data(contentsOf: worker.directSettingsURL)
                    : nil
                let currentDigest = currentData.map(DomainContentDigest.sha256)
                guard currentDigest == expectedDigest else {
                    throw DomainPersistenceError.externalDocumentConflict
                }
                try atomicWrite(data, to: worker.directSettingsURL)
            }
        }
    }

    package func loadAgentWorktreeBindingsData() async throws -> DomainPersistenceDataSnapshot {
        try await DomainBlockingIO.run { cancellation in
            try cancellation.check()
            let worker = blockingWorker(cancellation)
            let data = worker.fileManager.fileExists(atPath: worker.agentWorktreeBindingsURL.path)
                ? try Data(contentsOf: worker.agentWorktreeBindingsURL)
                : nil
            return DomainPersistenceDataSnapshot(data: data)
        }
    }

    package func compareAndSwapAgentWorktreeBindingsData(
        expectedDigest: String?,
        data: Data
    ) async throws {
        try await DomainBlockingIO.run { cancellation in
            let worker = blockingWorker(cancellation)
            try cancellation.check()
            try worker.withLock(at: worker.agentWorktreeBindingsLockURL) {
                try cancellation.check()
                let currentData = worker.fileManager.fileExists(atPath: worker.agentWorktreeBindingsURL.path)
                    ? try Data(contentsOf: worker.agentWorktreeBindingsURL)
                    : nil
                let currentDigest = currentData.map(DomainContentDigest.sha256)
                guard currentDigest == expectedDigest else {
                    throw DomainPersistenceError.externalDocumentConflict
                }
                try atomicWrite(data, to: worker.agentWorktreeBindingsURL)
            }
        }
    }

    package func loadAgentSessionMetadataData() async throws -> DomainPersistenceDataSnapshot {
        try await DomainBlockingIO.run { cancellation in
            try cancellation.check()
            let worker = blockingWorker(cancellation)
            let data = worker.fileManager.fileExists(atPath: worker.agentSessionMetadataURL.path)
                ? try Data(contentsOf: worker.agentSessionMetadataURL)
                : nil
            return DomainPersistenceDataSnapshot(data: data)
        }
    }

    package func loadLegacyAgentSessionMetadataData() async throws -> DomainPersistenceDataSnapshot {
        try await DomainBlockingIO.run { cancellation in
            try cancellation.check()
            let worker = blockingWorker(cancellation)
            let data = worker.fileManager.fileExists(atPath: worker.legacyAgentSessionMetadataURL.path)
                ? try Data(contentsOf: worker.legacyAgentSessionMetadataURL)
                : nil
            return DomainPersistenceDataSnapshot(data: data)
        }
    }

    package func compareAndSwapAgentSessionMetadataData(
        expectedDigest: String?,
        data: Data
    ) async throws {
        try await DomainBlockingIO.run { cancellation in
            let worker = blockingWorker(cancellation)
            try cancellation.check()
            try worker.withLock(at: worker.agentSessionMetadataLockURL) {
                try cancellation.check()
                let currentData = worker.fileManager.fileExists(atPath: worker.agentSessionMetadataURL.path)
                    ? try Data(contentsOf: worker.agentSessionMetadataURL)
                    : nil
                let currentDigest = currentData.map(DomainContentDigest.sha256)
                guard currentDigest == expectedDigest else {
                    throw DomainPersistenceError.externalDocumentConflict
                }
                try atomicWrite(data, to: worker.agentSessionMetadataURL)
            }
        }
    }

    func persistCreated(
        document: DomainWorkspaceDocument,
        expectedCatalogRevision: UInt64?,
        operationID: UUID,
        contextRevisions: [UUID: DomainRevisionState],
        operation: DomainRecordedOperation,
        validatesOrigin: (@Sendable () async -> Bool)? = nil,
        now: Date
    ) async throws -> DomainPersistenceSavedCommit {
        try await runWorkspaceWrite(for: document.workspaceID, validatesOrigin: validatesOrigin) { worker in
            try worker.persistCreatedBlocking(
                document: document,
                expectedCatalogRevision: expectedCatalogRevision,
                operationID: operationID,
                contextRevisions: contextRevisions,
                operation: operation,
                now: now
            )
        }
    }

    func repairRecoveredCreate(
        document: DomainWorkspaceDocument,
        now: Date
    ) async throws -> UInt64 {
        try await runWorkspaceWrite(for: document.workspaceID) { worker in
            try worker.withExistingWorkspaceLocks(document: document, now: now) { revision in
                revision
            }
        }
    }

    func persistUnchanged(
        document: DomainWorkspaceDocument,
        expectedRevision: UInt64,
        operation: DomainRecordedOperation,
        waitIfBusy: Bool = true,
        now: Date
    ) async throws -> DomainPersistenceWorkingCommit {
        try await runWorkspaceWrite(for: document.workspaceID, waitIfBusy: waitIfBusy) { worker in
            try worker.persistUnchangedBlocking(
                document: document,
                expectedRevision: expectedRevision,
                operation: operation,
                now: now
            )
        }
    }

    func savedConsolidationMarkerStatus(
        for document: DomainWorkspaceDocument
    ) async throws -> DomainSavedConsolidationMarkerStatus {
        try await DomainBlockingIO.run { cancellation in
            let worker = blockingWorker(cancellation)
            try cancellation.check()
            guard let savedBytes = try? Data(contentsOf: document.fileURL) else {
                try cancellation.check()
                return .unreadable
            }
            try cancellation.check()
            guard let savedDocument = worker.decodeWorkspaceDocument(
                savedBytes,
                fileURL: document.fileURL,
                expectedWorkspaceID: document.workspaceID
            ) else {
                return .unreadable
            }
            try cancellation.check()
            return savedDocument.metadata.consolidatedIntoWorkspaceID == nil
                ? .unmarked
                : .marked
        }
    }

    func persistWorking(
        document: DomainWorkspaceDocument,
        expectedRevision: UInt64,
        newRevision: DomainRevisionState,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        operation: DomainRecordedOperation?,
        requiresMatchingConsolidationLifecycle: Bool = false,
        requiresMatchingSavedDigest: Bool = true,
        validatesOrigin: (@Sendable () async -> Bool)? = nil,
        waitIfBusy: Bool = true,
        now: Date
    ) async throws -> DomainPersistenceWorkingCommit {
        try await runWorkspaceWrite(for: document.workspaceID, waitIfBusy: waitIfBusy, validatesOrigin: validatesOrigin) { worker in
            try worker.persistWorkingBlocking(
                document: document,
                expectedRevision: expectedRevision,
                newRevision: newRevision,
                contextRevisions: contextRevisions,
                contextTombstones: contextTombstones,
                operation: operation,
                requiresMatchingConsolidationLifecycle: requiresMatchingConsolidationLifecycle,
                requiresMatchingSavedDigest: requiresMatchingSavedDigest,
                now: now
            )
        }
    }

    func persistSaved(
        document: DomainWorkspaceDocument,
        expectedWorkingRevision: UInt64,
        expectedCatalogRevision: UInt64? = nil,
        expectedWorkingOperationID: UUID? = nil,
        metadataBaseDigest: String? = nil,
        operation: DomainRecordedOperation,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        waitIfBusy: Bool = true,
        now: Date
    ) async throws -> DomainPersistenceSavedCommit {
        try await runWorkspaceWrite(for: document.workspaceID, waitIfBusy: waitIfBusy) { worker in
            try worker.persistSavedBlocking(
                document: document,
                expectedWorkingRevision: expectedWorkingRevision,
                expectedCatalogRevision: expectedCatalogRevision,
                expectedWorkingOperationID: expectedWorkingOperationID,
                metadataBaseDigest: metadataBaseDigest,
                operation: operation,
                contextRevisions: contextRevisions,
                contextTombstones: contextTombstones,
                now: now
            )
        }
    }

    func persistExternalReload(
        document: DomainWorkspaceDocument,
        expectedRevision: UInt64,
        newRevision: UInt64,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        operations: [DomainRecordedOperation],
        now: Date
    ) async throws -> DomainPersistenceSavedCommit {
        try await runWorkspaceWrite(for: document.workspaceID) { worker in
            try worker.persistExternalReloadBlocking(
                document: document,
                expectedRevision: expectedRevision,
                newRevision: newRevision,
                contextRevisions: contextRevisions,
                contextTombstones: contextTombstones,
                operations: operations,
                now: now
            )
        }
    }

    func persistConflictRebase(
        document: DomainWorkspaceDocument,
        externalSavedDigest: String,
        expectedRevisions: DomainRevisionState,
        newRevisions: DomainRevisionState,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        operations: [DomainRecordedOperation],
        now: Date
    ) async throws -> DomainPersistenceWorkingCommit {
        try await runWorkspaceWrite(for: document.workspaceID) { worker in
            try worker.persistConflictRebaseBlocking(
                document: document,
                externalSavedDigest: externalSavedDigest,
                expectedRevisions: expectedRevisions,
                newRevisions: newRevisions,
                contextRevisions: contextRevisions,
                contextTombstones: contextTombstones,
                operations: operations,
                now: now
            )
        }
    }

    func persistDeleted(
        document: DomainWorkspaceDocument,
        expectedWorkspaceRevision: UInt64,
        expectedCatalogRevision: UInt64?,
        operation: DomainRecordedOperation,
        now: Date
    ) async throws -> DomainPersistenceDeleteCommit {
        try await runWorkspaceWrite(for: document.workspaceID) { worker in
            try worker.persistDeletedBlocking(
                document: document,
                expectedWorkspaceRevision: expectedWorkspaceRevision,
                expectedCatalogRevision: expectedCatalogRevision,
                operation: operation,
                now: now
            )
        }
    }

    func currentCatalogRevision() async throws -> UInt64? {
        try await DomainBlockingIO.run { cancellation in
            try cancellation.check()
            let worker = blockingWorker(cancellation)
            guard worker.fileManager.fileExists(atPath: worker.catalogURL.path) else { return nil }
            let data = try Data(contentsOf: worker.catalogURL)
            let catalog = try worker.decoder.decode(RuntimeWorkspaceCatalog.self, from: data)
            guard catalog.version <= RuntimeWorkspaceCatalog.schemaVersion else {
                throw DomainPersistenceError.futureJournal(catalog.version)
            }
            return catalog.revision
        }
    }

    func externalDocument(
        for snapshot: DomainWorkspaceSnapshot,
        savedDigest: String,
        knownMetadata: DomainFileMetadata
    ) async -> DomainExternalDocumentProbe {
        do {
            return try await DomainBlockingIO.run { cancellation in
                try cancellation.check()
                return blockingWorker(cancellation).externalDocumentBlocking(
                    for: snapshot,
                    savedDigest: savedDigest,
                    knownMetadata: knownMetadata
                )
            }
        } catch DomainPersistenceError.cancelled {
            return .cancelled
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .invalid(knownMetadata)
        }
    }

    func reloadWorkspaceIfChanged(
        workspaceID: UUID,
        fileURL: URL,
        unchangedStamp: DomainWorkspaceReloadStamp?
    ) async -> DomainWorkspaceReloadResult {
        do {
            return try await DomainBlockingIO.run { cancellation in
                try cancellation.check()
                let worker = blockingWorker(cancellation)
                return worker.loadWorkspace(
                    workspaceID: workspaceID, fileURL: fileURL, mode: .recovery(unchangedStamp)
                )
            }
        } catch {
            return .unavailable(unchangedStamp: nil)
        }
    }

    /// Read-only probe shared by workspace creation and saved-target lookup.
    /// Never acquire persistence locks: even opening a lock can recreate a directory.
    func unavailableDocumentsAreProvenAbsent(
        _ candidates: [DomainPersistenceBootstrap.UnavailableWorkspace],
        catalogRevision: UInt64 = 0,
        registrations: [UUID: URL] = [:]
    ) async -> Bool {
        do {
            return try await DomainBlockingIO.run { cancellation in
                guard let device = try absenceProofReferenceDevice() else { return false }
                var verifiedTemporaryRoots: [String: String] = [:]
                // Reject an uncertain batch before reading any potentially large working journals.
                for candidate in candidates {
                    try cancellation.check()
                    guard try hasMissingTemporaryParent(
                        candidate.fileURL,
                        device: device,
                        verifiedRoots: &verifiedTemporaryRoots
                    ) else { return false }
                }
                for candidate in candidates {
                    try cancellation.check()
                    let url = journalURL(candidate.workspaceID)
                    try validateMetadata(url)
                    var info = stat()
                    if lstat(url.path, &info) != 0 {
                        guard errno == ENOENT else { return false }
                        continue
                    }
                    // Decode only the journal. Recovery can follow a dirty journal to a
                    // revision record, which a read-only absence check must never consult.
                    guard info.st_mode & S_IFMT == S_IFREG, info.st_dev == device else { return false }
                    let journal = try decoder.decode(DomainWorkingJournal.self, from: Data(contentsOf: url))
                    guard journal.version == 1,
                          journal.workspaceID == candidate.workspaceID,
                          journal.fileURL.standardizedFileURL == candidate.fileURL.standardizedFileURL,
                          !journal.hasWorkingDocument, journal.pendingSave == nil, journal.revisions.dirtyRevision == nil,
                          journal.revisions.workingRevision == journal.revisions.savedRevision else { return false }
                }
                try cancellation.check()
                guard try absenceProofReferenceDevice() == device else { return false }
                return try catalogMatches(revision: catalogRevision, registrations: registrations)
            }
        } catch {
            // Cancellation and metadata policy refusals are uncertainty, never evidence of absence.
            return false
        }
    }

    // Another runtime can change membership while this authority's snapshot is still cached.
    // Match both the revision and the registered URLs, including legacy profiles at revision zero.
    private func catalogMatches(revision: UInt64, registrations: [UUID: URL]) throws -> Bool {
        try validateMetadata(catalogURL)
        var info = stat()
        let entries: [RuntimeWorkspaceCatalog.Entry]
        if lstat(catalogURL.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG else { return false }
            let catalog = try decoder.decode(RuntimeWorkspaceCatalog.self, from: Data(contentsOf: catalogURL))
            guard catalog.version == RuntimeWorkspaceCatalog.schemaVersion, catalog.revision == revision,
                  !(catalog.deletions ?? []).contains(where: { registrations[$0.workspaceID] != nil }) else { return false }
            entries = catalog.entries
        } else {
            guard errno == ENOENT, revision == 0 else { return false }
            try validateMetadata(indexURL)
            guard lstat(indexURL.path, &info) == 0 else { return errno == ENOENT && registrations.isEmpty }
            guard info.st_mode & S_IFMT == S_IFREG else { return false }
            entries = try legacyCatalogEntries()
        }
        try validateUniqueCatalogEntries(entries)
        guard entries.count == registrations.count,
              entries.allSatisfy({ registrations[$0.workspaceID] == $0.fileURL }) else { return false }

        // A restored catalog may predate a deletion sidecar. Read the directory names
        // once without following or decoding individual tombstones.
        try validateMetadata(deletionDirectory)
        guard lstat(deletionDirectory.path, &info) == 0 else { return errno == ENOENT }
        guard info.st_mode & S_IFMT == S_IFDIR else { return false }
        let names = try fileManager.contentsOfDirectory(atPath: deletionDirectory.path)
        return !names.contains { name in
            guard name.hasSuffix(".json"), let id = UUID(uuidString: String(name.dropLast(5))) else { return false }
            return registrations[id] != nil
        }
    }

    private func absenceProofReferenceDevice() throws -> dev_t? {
        // Walk from the owned root down, even when the journal directory already exists.
        var directories = [journalDirectory]
        while let directory = directories.last, directory.path != configuration.storageDirectory.path {
            let parent = directory.deletingLastPathComponent()
            guard parent.path != directory.path else { return nil }
            directories.append(parent)
        }
        var device: dev_t?
        for directory in directories.reversed() {
            try validateMetadata(directory)
            var info = stat()
            if lstat(directory.path, &info) != 0 {
                return errno == ENOENT ? device : nil
            }
            guard info.st_mode & S_IFMT == S_IFDIR, access(directory.path, R_OK | X_OK) == 0,
                  device == nil || info.st_dev == device else { return nil }
            device = info.st_dev
        }
        return device
    }

    private func verifiedTemporaryRoot(_ root: String, device: dev_t) -> String? {
        guard let resolved = realpath(root, nil) else { return nil }
        defer { free(resolved) }
        let ancestor = String(cString: resolved)
        var info = stat()
        guard ancestor == (root.hasPrefix("/private/") ? root : "/private" + root),
              lstat(ancestor, &info) == 0, info.st_dev == device, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return ancestor
    }

    /// Only local macOS temporary storage qualifies. ENOENT elsewhere can mean an offline volume.
    /// Resolve the system alias alone; walk descendants without following even a dangling link.
    private func hasMissingTemporaryParent(
        _ url: URL,
        device: dev_t,
        verifiedRoots: inout [String: String]
    ) throws -> Bool {
        let path = url.path
        guard url.isFileURL, url.baseURL == nil, path.hasPrefix("/"), !path.utf8.contains(0),
              url == URL(fileURLWithPath: path, isDirectory: false), path.hasSuffix("/workspace.json"),
              let root = ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"].first(where: { path.hasPrefix($0 + "/") })
        else { return false }
        let components = path.dropFirst(root.count + 1).split(separator: "/", omittingEmptySubsequences: false)
        guard components.count >= 2, !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return false }
        let resolvedRoot: String
        if let cached = verifiedRoots[root] {
            resolvedRoot = cached
        } else {
            guard let verified = verifiedTemporaryRoot(root, device: device) else { return false }
            verifiedRoots[root] = verified
            resolvedRoot = verified
        }
        var ancestor = resolvedRoot
        var info = stat()
        for component in components.dropLast() {
            let child = ancestor + "/" + component
            if lstat(child, &info) != 0 {
                guard errno == ENOENT, access(ancestor, R_OK | X_OK) == 0 else { return false }
                // Canonicalization must not traverse an unchecked symlink first.
                try validateReadOnlyNonReleasePath(url)
                return lstat(path, &info) != 0 && errno == ENOENT
            }
            guard info.st_dev == device, info.st_mode & S_IFMT == S_IFDIR else { return false }
            ancestor = child
        }
        return false // An existing parent could be mid-save, even with no document.
    }

    func refreshWorkspace(
        workspaceID: UUID,
        fallbackFileURL: URL,
        requireCatalogMembership: Bool = false
    ) async -> DomainPersistenceWorkspaceRefresh? {
        do {
            return try await DomainBlockingIO.run { cancellation in
                try cancellation.check()
                return blockingWorker(cancellation).refreshWorkspaceBlocking(
                    workspaceID: workspaceID,
                    fallbackFileURL: fallbackFileURL,
                    requireCatalogMembership: requireCatalogMembership
                )
            }
        } catch DomainPersistenceError.cancelled {
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            return DomainPersistenceWorkspaceRefresh(
                workspace: nil,
                workspaceIsDeleted: false,
                health: .degradedReadOnly(reason: "workspace_catalog_probe_failed"),
                catalogRevision: 0
            )
        }
    }

    private func refreshWorkspaceBlocking(
        workspaceID: UUID,
        fallbackFileURL: URL,
        requireCatalogMembership: Bool
    ) -> DomainPersistenceWorkspaceRefresh {
        if requireCatalogMembership, fileManager.fileExists(atPath: deletionURL(workspaceID).path) {
            return DomainPersistenceWorkspaceRefresh(
                workspace: nil, workspaceIsDeleted: true, health: .writable, catalogRevision: 0
            )
        }
        guard let catalogData = try? Data(contentsOf: catalogURL) else {
            return DomainPersistenceWorkspaceRefresh(
                workspace: loadWorkspace(workspaceID: workspaceID, fileURL: fallbackFileURL).workspace,
                workspaceIsDeleted: false,
                health: .writable,
                catalogRevision: 0
            )
        }
        guard let catalog = try? decoder.decode(RuntimeWorkspaceCatalog.self, from: catalogData) else {
            return DomainPersistenceWorkspaceRefresh(
                workspace: nil,
                workspaceIsDeleted: false,
                health: .degradedReadOnly(reason: "workspace_catalog_decode_failed"),
                catalogRevision: 0
            )
        }
        guard catalog.version <= RuntimeWorkspaceCatalog.schemaVersion else {
            return DomainPersistenceWorkspaceRefresh(
                workspace: nil,
                workspaceIsDeleted: false,
                health: .degradedReadOnly(reason: "future_workspace_catalog"),
                catalogRevision: catalog.revision
            )
        }
        let isDeleted = (catalog.deletions ?? []).contains { $0.workspaceID == workspaceID }
        let matchingEntries = catalog.entries.filter { $0.workspaceID == workspaceID }
        guard matchingEntries.count <= 1 else {
            return DomainPersistenceWorkspaceRefresh(
                workspace: nil,
                workspaceIsDeleted: isDeleted,
                health: .degradedReadOnly(reason: "duplicate_workspace_catalog_id"),
                catalogRevision: catalog.revision
            )
        }
        if requireCatalogMembership, matchingEntries.isEmpty {
            return DomainPersistenceWorkspaceRefresh(workspace: nil, workspaceIsDeleted: isDeleted, health: .removed, catalogRevision: catalog.revision)
        }
        let fileURL = matchingEntries.first?.fileURL ?? fallbackFileURL
        return DomainPersistenceWorkspaceRefresh(
            workspace: isDeleted ? nil : loadWorkspace(workspaceID: workspaceID, fileURL: fileURL).workspace,
            workspaceIsDeleted: isDeleted,
            health: .writable,
            catalogRevision: catalog.revision
        )
    }

    private func bootstrapBlocking() -> DomainPersistenceBootstrap {
        var globalHealth: DomainAuthorityHealth = .writable
        let catalog: RuntimeWorkspaceCatalog?
        if let data = try? Data(contentsOf: catalogURL) {
            do {
                let decoded = try decoder.decode(RuntimeWorkspaceCatalog.self, from: data)
                if decoded.version <= RuntimeWorkspaceCatalog.schemaVersion {
                    catalog = decoded
                } else {
                    catalog = nil
                    globalHealth = .degradedReadOnly(reason: "future_workspace_catalog")
                }
            } catch {
                catalog = nil
                globalHealth = .degradedReadOnly(reason: "workspace_catalog_decode_failed")
            }
        } else {
            catalog = nil
        }

        let deletionURLs = (try? fileManager.contentsOfDirectory(
            at: deletionDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        let sidecarTombstones = deletionURLs.compactMap { url -> DomainDeletionTombstone? in
            guard url.pathExtension == "json",
                  let data = try? Data(contentsOf: url),
                  let tombstone = try? decoder.decode(DomainDeletionTombstone.self, from: data),
                  tombstone.version <= DomainDeletionTombstone.schemaVersion
            else { return nil }
            return tombstone
        }
        // The catalog remains deletion authority. When both records exist, prefer the
        // sidecar's operation outcome because cleanup status is recorded there after the
        // authoritative catalog tombstone is committed.
        let deletionTombstones = Dictionary(
            ((catalog?.deletions ?? []) + sidecarTombstones).map { ($0.workspaceID, $0) },
            uniquingKeysWith: { _, latest in latest }
        ).values.sorted { $0.workspaceID.uuidString < $1.workspaceID.uuidString }
        let deletedIDs = Set(deletionTombstones.map(\.workspaceID))

        let entries: [RuntimeWorkspaceCatalog.Entry]
        if let catalog {
            entries = catalog.entries.filter { !deletedIDs.contains($0.workspaceID) }
        } else {
            do {
                entries = try legacyCatalogEntries().filter { !deletedIDs.contains($0.workspaceID) }
            } catch {
                return DomainPersistenceBootstrap(
                    workspaces: [],
                    unavailableWorkspaces: [],
                    deletedOperations: deletionTombstones.flatMap(\.recordedOperations),
                    deletedWorkspaceIDs: deletedIDs,
                    health: .degradedReadOnly(reason: "workspace_index_decode_failed"),
                    catalogRevision: 0
                )
            }
        }

        var loaded: [DomainPersistenceBootstrap.Workspace] = []
        var unavailable: [DomainPersistenceBootstrap.UnavailableWorkspace] = []
        var loadedIDs = Set<UUID>()
        let entriesByWorkspaceID = Dictionary(grouping: entries, by: \.workspaceID)
        let duplicateWorkspaceIDs = Set(entriesByWorkspaceID.compactMap { workspaceID, matchingEntries in
            matchingEntries.count > 1 ? workspaceID : nil
        })
        if !duplicateWorkspaceIDs.isEmpty {
            globalHealth = .degradedReadOnly(reason: "duplicate_workspace_catalog_id")
        }
        let uniqueEntries = entries.filter { loadedIDs.insert($0.workspaceID).inserted }
        enum BootstrapEntryOutcome: Sendable {
            case loaded(DomainPersistenceBootstrap.Workspace)
            case unavailable(DomainPersistenceBootstrap.UnavailableWorkspace)
        }
        let outcomes = OSAllocatedUnfairLock(
            initialState: [BootstrapEntryOutcome?](repeating: nil, count: uniqueEntries.count)
        )
        let loadEntry: @Sendable (Int) -> Void = { index in
            let entry = uniqueEntries[index]
            let outcome: BootstrapEntryOutcome = if duplicateWorkspaceIDs.contains(entry.workspaceID) {
                .unavailable(.init(
                    workspaceID: entry.workspaceID,
                    fileURL: entry.fileURL,
                    reason: "duplicate_workspace_catalog_id",
                    fileMetadata: fileMetadata(at: entry.fileURL)
                ))
            } else if let result = loadWorkspace(workspaceID: entry.workspaceID, fileURL: entry.fileURL).workspace {
                .loaded(result)
            } else {
                .unavailable(.init(
                    workspaceID: entry.workspaceID,
                    fileURL: entry.fileURL,
                    reason: "workspace_document_unavailable",
                    fileMetadata: fileMetadata(at: entry.fileURL)
                ))
            }
            outcomes.withLock { $0[index] = outcome }
        }
        if uniqueEntries.count <= 1 {
            for index in uniqueEntries.indices {
                loadEntry(index)
            }
        } else {
            // Bound startup decode concurrency so bootstrapping large workspace corpora uses
            // multiple cores without starving the main thread during initial window layout.
            let workerCount = min(
                uniqueEntries.count,
                min(max(2, ProcessInfo.processInfo.activeProcessorCount / 2), 6)
            )
            DispatchQueue.concurrentPerform(iterations: workerCount) { workerIndex in
                var index = workerIndex
                while index < uniqueEntries.count {
                    loadEntry(index)
                    index += workerCount
                }
            }
        }
        loaded.reserveCapacity(uniqueEntries.count)
        for outcome in outcomes.withLock({ $0 }) {
            switch outcome {
            case let .loaded(workspace):
                loaded.append(workspace)
            case let .unavailable(item):
                unavailable.append(item)
            case nil:
                break
            }
        }

        // A crash between an atomic journal commit and catalog publication is recovered by
        // scanning only the bounded runtime-owned journal directory.
        let journalURLs = (try? fileManager.contentsOfDirectory(
            at: journalDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        for journalURL in journalURLs where journalURL.pathExtension == "json" {
            guard let workspaceID = UUID(uuidString: journalURL.deletingPathExtension().lastPathComponent),
                  !loadedIDs.contains(workspaceID),
                  !deletedIDs.contains(workspaceID),
                  case let .success(journal?) = loadJournal(workspaceID: workspaceID),
                  journal.version <= DomainWorkingJournal.schemaVersion,
                  let result = loadWorkspace(workspaceID: workspaceID, fileURL: journal.fileURL).workspace
            else { continue }
            loaded.append(result)
            loadedIDs.insert(workspaceID)
        }

        if catalog != nil {
            withCatalogCacheLock {
                writeCatalogCacheBestEffort(
                    entries: loaded.compactMap(makeCatalogCacheEntry(from:)),
                    catalogRevision: catalog?.revision ?? 0,
                    now: Date()
                )
            }
        }

        return DomainPersistenceBootstrap(
            workspaces: loaded,
            unavailableWorkspaces: unavailable,
            deletedOperations: deletionTombstones.flatMap(\.recordedOperations),
            deletedWorkspaceIDs: deletedIDs,
            health: globalHealth,
            catalogRevision: catalog?.revision ?? 0
        )
    }

    private func loadFastCatalogSummaryBlocking() -> DomainPersistenceFastCatalogSummary {
        var globalHealth: DomainAuthorityHealth = .writable
        let catalog: RuntimeWorkspaceCatalog?
        if let data = try? Data(contentsOf: catalogURL) {
            do {
                let decoded = try decoder.decode(RuntimeWorkspaceCatalog.self, from: data)
                if decoded.version <= RuntimeWorkspaceCatalog.schemaVersion {
                    catalog = decoded
                } else {
                    catalog = nil
                    globalHealth = .degradedReadOnly(reason: "future_workspace_catalog")
                }
            } catch {
                catalog = nil
                globalHealth = .degradedReadOnly(reason: "workspace_catalog_decode_failed")
            }
        } else {
            catalog = nil
        }

        let deletionURLs = (try? fileManager.contentsOfDirectory(
            at: deletionDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        let sidecarTombstones = deletionURLs.compactMap { url -> DomainDeletionTombstone? in
            guard url.pathExtension == "json",
                  let data = try? Data(contentsOf: url),
                  let tombstone = try? decoder.decode(DomainDeletionTombstone.self, from: data),
                  tombstone.version <= DomainDeletionTombstone.schemaVersion
            else { return nil }
            return tombstone
        }
        let deletedIDs = Set(((catalog?.deletions ?? []) + sidecarTombstones).map(\.workspaceID))

        let catalogEntries: [RuntimeWorkspaceCatalog.Entry]
        if let catalog {
            catalogEntries = catalog.entries.filter { !deletedIDs.contains($0.workspaceID) }
        } else {
            do {
                catalogEntries = try legacyCatalogEntries().filter { !deletedIDs.contains($0.workspaceID) }
            } catch {
                return DomainPersistenceFastCatalogSummary(
                    entries: [],
                    unavailableWorkspaceIDs: [],
                    health: .degradedReadOnly(reason: "workspace_index_decode_failed"),
                    catalogRevision: 0
                )
            }
        }

        let cachedMap = loadCatalogCacheEntriesBestEffort()
        let entriesByWorkspaceID = Dictionary(grouping: catalogEntries, by: \.workspaceID)
        let duplicateWorkspaceIDs = Set(entriesByWorkspaceID.compactMap { workspaceID, matching in
            matching.count > 1 ? workspaceID : nil
        })
        if !duplicateWorkspaceIDs.isEmpty {
            globalHealth = .degradedReadOnly(reason: "duplicate_workspace_catalog_id")
        }

        var summaryEntries: [DomainWorkspaceCatalogEntry] = []
        summaryEntries.reserveCapacity(catalogEntries.count)
        var nextCacheEntries: [RuntimeWorkspaceCatalogCache.Entry] = []
        nextCacheEntries.reserveCapacity(catalogEntries.count)
        var unavailableIDs = Set<UUID>()
        var seenIDs = Set<UUID>()
        var cacheNeedsRewrite = cachedMap.count != catalogEntries.count

        for entry in catalogEntries {
            guard seenIDs.insert(entry.workspaceID).inserted else { continue }
            if duplicateWorkspaceIDs.contains(entry.workspaceID) {
                unavailableIDs.insert(entry.workspaceID)
                cacheNeedsRewrite = true
                continue
            }
            let observedFileMetadata = fileMetadata(at: entry.fileURL)
            let observedJournalMetadata = fileMetadata(at: journalURL(entry.workspaceID))
            if let cached = cachedMap[entry.workspaceID],
               observedFileMetadata.exists,
               cached.fileURL.standardizedFileURL == entry.fileURL.standardizedFileURL,
               cached.fileMetadata == observedFileMetadata,
               cached.journalMetadata == observedJournalMetadata,
               workingDocuments.matches(cached.workingDocumentStamp, workspaceID: entry.workspaceID)
            {
                summaryEntries.append(cached.catalogEntry())
                nextCacheEntries.append(cached)
            } else {
                cacheNeedsRewrite = true
                if let loaded = loadWorkspace(workspaceID: entry.workspaceID, fileURL: entry.fileURL).workspace {
                    summaryEntries.append(makeCatalogEntry(from: loaded))
                    if let refreshedCacheEntry = makeCatalogCacheEntry(from: loaded) {
                        nextCacheEntries.append(refreshedCacheEntry)
                    }
                } else {
                    unavailableIDs.insert(entry.workspaceID)
                }
            }
        }

        let journalURLs = (try? fileManager.contentsOfDirectory(
            at: journalDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        for journalFileURL in journalURLs where journalFileURL.pathExtension == "json" {
            guard let workspaceID = UUID(uuidString: journalFileURL.deletingPathExtension().lastPathComponent),
                  !seenIDs.contains(workspaceID),
                  !deletedIDs.contains(workspaceID),
                  case let .success(journal?) = loadJournal(workspaceID: workspaceID),
                  journal.version <= DomainWorkingJournal.schemaVersion,
                  let loaded = loadWorkspace(workspaceID: workspaceID, fileURL: journal.fileURL).workspace
            else { continue }
            seenIDs.insert(workspaceID)
            summaryEntries.append(makeCatalogEntry(from: loaded))
            if let refreshedCacheEntry = makeCatalogCacheEntry(from: loaded) {
                nextCacheEntries.append(refreshedCacheEntry)
            }
            cacheNeedsRewrite = true
        }

        let catalogRevision = catalog?.revision ?? 0
        if cacheNeedsRewrite {
            withCatalogCacheLock {
                writeCatalogCacheBestEffort(
                    entries: nextCacheEntries,
                    catalogRevision: catalogRevision,
                    now: Date()
                )
            }
        }

        summaryEntries.sort {
            let lhs = $0.name.localizedCaseInsensitiveCompare($1.name)
            if lhs != .orderedSame { return lhs == .orderedAscending }
            return $0.workspaceID.uuidString < $1.workspaceID.uuidString
        }
        return DomainPersistenceFastCatalogSummary(
            entries: summaryEntries,
            unavailableWorkspaceIDs: unavailableIDs,
            health: globalHealth,
            catalogRevision: catalogRevision
        )
    }

    private func makeCatalogEntry(
        from workspace: DomainPersistenceBootstrap.Workspace
    ) -> DomainWorkspaceCatalogEntry {
        let metadata = workspace.document.metadata
        return DomainWorkspaceCatalogEntry(
            workspaceID: metadata.workspaceID,
            name: metadata.name,
            repoPaths: metadata.repoPaths,
            color: metadata.color,
            dateModified: metadata.dateModified,
            lastUsed: metadata.lastUsed,
            customStoragePath: metadata.customStoragePath,
            fileURL: workspace.document.fileURL,
            isSystemWorkspace: metadata.isSystemWorkspace,
            isHiddenInMenus: metadata.isHiddenInMenus,
            consolidatedIntoWorkspaceID: metadata.consolidatedIntoWorkspaceID,
            isEphemeral: metadata.isEphemeral,
            isSavedWorkspace: metadata.isSavedWorkspace,
            activeContextID: metadata.activeContextID,
            revisions: workspace.revisions,
            health: workspace.health
        )
    }

    private func makeCatalogCacheEntry(
        from workspace: DomainPersistenceBootstrap.Workspace
    ) -> RuntimeWorkspaceCatalogCache.Entry? {
        guard workspace.health.acceptsMutations, workspace.fileMetadata.exists else { return nil }
        return makeCatalogCacheEntry(
            document: workspace.document,
            revisions: workspace.revisions,
            fileMetadata: workspace.fileMetadata,
            journalMetadata: workspace.journalMetadata,
            workingDocumentStamp: workspace.workingDocumentStamp
        )
    }

    private func makeCatalogCacheEntry(
        document: DomainWorkspaceDocument,
        revisions: DomainRevisionState,
        fileMetadata: DomainFileMetadata,
        journalMetadata: DomainFileMetadata,
        workingDocumentStamp: DomainWorkingDocumentStore.Stamp?
    ) -> RuntimeWorkspaceCatalogCache.Entry {
        let metadata = document.metadata
        return RuntimeWorkspaceCatalogCache.Entry(
            workspaceID: metadata.workspaceID,
            fileURL: document.fileURL,
            fileMetadata: fileMetadata,
            journalMetadata: journalMetadata,
            workingDocumentStamp: workingDocumentStamp,
            name: metadata.name,
            repoPaths: metadata.repoPaths,
            color: metadata.color,
            dateModified: metadata.dateModified,
            lastUsed: metadata.lastUsed,
            customStoragePath: metadata.customStoragePath,
            isSystemWorkspace: metadata.isSystemWorkspace,
            isHiddenInMenus: metadata.isHiddenInMenus,
            consolidatedIntoWorkspaceID: metadata.consolidatedIntoWorkspaceID,
            isEphemeral: metadata.isEphemeral,
            isSavedWorkspace: metadata.isSavedWorkspace,
            activeContextID: metadata.activeContextID,
            revisions: revisions
        )
    }

    private func loadCatalogCacheEntriesBestEffort() -> [UUID: RuntimeWorkspaceCatalogCache.Entry] {
        guard let data = try? Data(contentsOf: catalogCacheURL),
              let cache = try? decoder.decode(RuntimeWorkspaceCatalogCache.self, from: data),
              cache.version == RuntimeWorkspaceCatalogCache.schemaVersion
        else { return [:] }
        return Dictionary(cache.entries.map { ($0.workspaceID, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    /// A cache miss can be rebuilt. Never stall a durable write behind a cache
    /// refresh, and serialize full rebuilds with single-workspace updates.
    private func withCatalogCacheLock(_ update: () -> Void) {
        let url = lockDirectory.appendingPathComponent("workspace-catalog-cache.lock")
        do {
            try validateMetadata(url)
            try DomainPersistenceLock.withLock(at: url, waitIfBusy: false, cancellation: cancellation, update)
        } catch {
            // Advisory only. Readers validate all file identities before trusting an entry.
        }
    }

    private func writeCatalogCacheBestEffort(
        entries: [RuntimeWorkspaceCatalogCache.Entry],
        catalogRevision: UInt64,
        now: Date
    ) {
        let cache = RuntimeWorkspaceCatalogCache(
            version: RuntimeWorkspaceCatalogCache.schemaVersion,
            catalogRevision: catalogRevision,
            entries: entries.sorted { $0.workspaceID.uuidString < $1.workspaceID.uuidString },
            updatedAt: now
        )
        guard let data = try? encoder.encode(cache) else { return }
        try? atomicWrite(data, to: catalogCacheURL)
    }

    private func upsertCatalogCacheEntryBestEffort(
        document: DomainWorkspaceDocument,
        workingDocumentStamp: DomainWorkingDocumentStore.Stamp? = nil,
        revisions: DomainRevisionState,
        catalogRevision: UInt64,
        now: Date
    ) {
        let fileMeta = fileMetadata(at: document.fileURL)
        guard fileMeta.exists else { return }
        withCatalogCacheLock {
            var entries = loadCatalogCacheEntriesBestEffort()
            entries[document.workspaceID] = makeCatalogCacheEntry(
                document: document,
                revisions: revisions,
                fileMetadata: fileMeta,
                journalMetadata: fileMetadata(at: journalURL(document.workspaceID)),
                workingDocumentStamp: workingDocumentStamp
            )
            writeCatalogCacheBestEffort(
                entries: Array(entries.values),
                catalogRevision: catalogRevision,
                now: now
            )
        }
    }

    private func removeCatalogCacheEntryBestEffort(
        workspaceID: UUID,
        catalogRevision: UInt64,
        now: Date
    ) {
        withCatalogCacheLock {
            var entries = loadCatalogCacheEntriesBestEffort()
            guard entries.removeValue(forKey: workspaceID) != nil else { return }
            writeCatalogCacheBestEffort(
                entries: Array(entries.values),
                catalogRevision: catalogRevision,
                now: now
            )
        }
    }

    private func legacyCatalogEntries() throws -> [RuntimeWorkspaceCatalog.Entry] {
        guard fileManager.fileExists(atPath: indexURL.path) else { return [] }
        return try decoder.decode([LegacyWorkspaceIndexEntry].self, from: Data(contentsOf: indexURL)).map { entry in
            let fileURL = entry.customStoragePath?.appendingPathComponent("workspace.json")
                ?? workspaceRoot
                .appendingPathComponent(
                    DomainWorkspaceStoragePath.directoryName(name: entry.name, id: entry.id),
                    isDirectory: true
                )
                .appendingPathComponent("workspace.json")
            return RuntimeWorkspaceCatalog.Entry(workspaceID: entry.id, fileURL: fileURL)
        }
    }

    private enum WorkspaceLoadMode: Equatable {
        case full
        case recovery(DomainWorkspaceReloadStamp?)
        case underLock
    }

    private func workspaceReloadStamp(workspaceID: UUID, fileURL: URL) -> DomainWorkspaceReloadStamp? {
        guard let document = DomainWorkspaceReloadStamp.File(at: fileURL),
              let journal = DomainWorkspaceReloadStamp.File(at: journalURL(workspaceID)),
              let revision = DomainWorkspaceReloadStamp.File(at: revisionURL(workspaceID))
        else { return nil }
        return DomainWorkspaceReloadStamp(
            workspaceID: workspaceID, fileURL: fileURL, document: document, journal: journal, revision: revision
        )
    }

    private func loadWorkspace(
        workspaceID: UUID,
        fileURL: URL,
        mode: WorkspaceLoadMode = .full
    ) -> DomainWorkspaceReloadResult {
        do { try validateMetadata(fileURL) } catch { return .unavailable(unchangedStamp: nil) }
        let stamp: DomainWorkspaceReloadStamp?
        if case let .recovery(previous) = mode {
            stamp = workspaceReloadStamp(workspaceID: workspaceID, fileURL: fileURL)
            if let previous, stamp == previous { return .unchanged }
        } else {
            stamp = nil
        }
        // Associate reads with their original files, never with later replacements.
        let observedMetadata = stamp?.document.metadata ?? fileMetadata(at: fileURL)
        let observedJournalMetadata = stamp?.journal.metadata ?? fileMetadata(at: journalURL(workspaceID))
        let savedBytes = try? Data(contentsOf: fileURL)
        // Only deterministic failures may skip a future read. An existing file
        // that failed to open can become readable again without a write.
        let stableInput = savedBytes != nil || !observedMetadata.exists ? stamp : nil
        let savedBytesDigest = savedBytes.map(DomainContentDigest.sha256)
        let savedDocument = savedBytes.flatMap {
            decodeWorkspaceDocument(
                $0,
                fileURL: fileURL,
                expectedWorkspaceID: workspaceID,
                precomputedContentDigest: savedBytesDigest
            )
        }
        /// Metadata is only a trusted "no external change" fast-path baseline when the
        /// on-disk bytes still match the journal's saved digest. Otherwise the first
        /// external-document probe must fall back to a full read + digest comparison,
        /// or an edit made while the runtime was down would be masked forever.
        func trustedMetadata(matching savedDigest: String) -> DomainFileMetadata {
            savedBytesDigest == savedDigest ? observedMetadata : .missing
        }
        func degradedSavedWorkspace(
            reason: String,
            journal: DomainWorkingJournal? = nil,
            unchangedStamp: DomainWorkspaceReloadStamp? = nil
        ) -> DomainWorkspaceReloadResult {
            guard let savedDocument else { return .unavailable(unchangedStamp: unchangedStamp) }
            let savedRevision = journal?.revisions.savedRevision ?? 0
            let revisions = DomainRevisionState(
                workingRevision: savedRevision,
                savedRevision: savedRevision,
                dirtyRevision: nil
            )
            return .loaded(workspace: .init(
                document: savedDocument,
                savedDigest: savedDocument.contentDigest,
                revisions: revisions,
                contextRevisions: Dictionary(uniqueKeysWithValues: savedDocument.metadata.contexts.map {
                    ($0.identity.contextID, revisions)
                }),
                contextTombstones: journal?.contextTombstones ?? [:],
                operations: journal?.committedOperations ?? [],
                health: .degradedReadOnly(reason: reason),
                fileMetadata: observedMetadata,
                journalMetadata: observedJournalMetadata
            ), unchangedStamp: unchangedStamp)
        }

        switch loadJournal(workspaceID: workspaceID) {
        case let .success(journal?):
            guard journal.workspaceID == workspaceID,
                  journal.fileURL.standardizedFileURL == fileURL.standardizedFileURL
            else {
                return degradedSavedWorkspace(reason: "working_journal_identity_mismatch", unchangedStamp: stableInput)
            }
            guard journal.version <= DomainWorkingJournal.schemaVersion else {
                return degradedSavedWorkspace(reason: "future_working_journal", unchangedStamp: stableInput)
            }
            if let recovered = resolvedPendingSave(journal, expectedWorkspaceID: workspaceID) {
                return .loaded(workspace: .init(
                    document: recovered.document,
                    savedDigest: recovered.journal.savedDigest,
                    revisions: recovered.journal.revisions,
                    contextRevisions: recovered.journal.contextRevisions,
                    contextTombstones: recovered.journal.contextTombstones,
                    operations: recovered.journal.operations,
                    health: .writable,
                    fileMetadata: trustedMetadata(matching: recovered.journal.savedDigest),
                    journalMetadata: observedJournalMetadata
                ), unchangedStamp: nil)
            }
            if journal.hasWorkingDocument {
                guard let working = try? workingDocuments.read(journal),
                      let document = decodeWorkspaceDocument(
                          working.bytes,
                          fileURL: fileURL,
                          expectedWorkspaceID: workspaceID,
                          precomputedContentDigest: journal.workingDocumentDigest
                      )
                else {
                    // A writer can replace the journal and unlink its previous
                    // payload between these reads. Reopen the pair under the
                    // workspace lock only when the journal actually changed.
                    if mode != .underLock, journal.workingDocumentDigest != nil,
                       observedJournalMetadata != fileMetadata(at: journalURL(workspaceID))
                    {
                        do {
                            return try withLock(at: lockURL(workspaceID), shared: true) {
                                loadWorkspace(workspaceID: workspaceID, fileURL: fileURL, mode: .underLock)
                            }
                        } catch {
                            return degradedSavedWorkspace(reason: "working_journal_refresh_failed", journal: journal)
                        }
                    }
                    // The external working payload can be repaired independently
                    // of all three files, including when the saved document is absent.
                    return degradedSavedWorkspace(
                        reason: "working_document_decode_failed",
                        journal: journal
                    )
                }
                return .loaded(workspace: .init(
                    document: document,
                    savedDigest: journal.savedDigest,
                    revisions: journal.revisions,
                    contextRevisions: journal.contextRevisions,
                    contextTombstones: journal.contextTombstones,
                    operations: journal.committedOperations,
                    health: .writable,
                    fileMetadata: trustedMetadata(matching: journal.savedDigest),
                    journalMetadata: observedJournalMetadata,
                    workingDocumentStamp: working.stamp
                ), unchangedStamp: nil)
            }
            guard let savedDocument else { return .unavailable(unchangedStamp: stableInput) }
            return .loaded(workspace: .init(
                document: savedDocument,
                savedDigest: journal.savedDigest,
                revisions: journal.revisions,
                contextRevisions: journal.contextRevisions,
                contextTombstones: journal.contextTombstones,
                operations: journal.committedOperations,
                health: .writable,
                fileMetadata: trustedMetadata(matching: journal.savedDigest),
                journalMetadata: observedJournalMetadata
            ), unchangedStamp: nil)
        case .success(nil):
            guard let savedDocument else {
                return .unavailable(unchangedStamp: observedJournalMetadata.exists ? nil : stableInput)
            }
            let revisions = loadSavedRevision(workspaceID: workspaceID, digest: savedDocument.contentDigest)
            return .loaded(workspace: .init(
                document: savedDocument,
                savedDigest: savedDocument.contentDigest,
                revisions: revisions,
                contextRevisions: Dictionary(uniqueKeysWithValues: savedDocument.metadata.contexts.map {
                    ($0.identity.contextID, revisions)
                }),
                contextTombstones: [:],
                operations: [],
                health: .writable,
                fileMetadata: observedMetadata,
                journalMetadata: observedJournalMetadata
            ), unchangedStamp: nil)
        case let .failure(error):
            // Decode errors describe the bytes. Read failures can clear without
            // any metadata change and must always be retried.
            let reusable = switch error {
            case is DecodingError, DomainPersistenceError.corruptJournal: true
            default: false
            }
            return degradedSavedWorkspace(
                reason: "working_journal_decode_failed", unchangedStamp: reusable ? stableInput : nil
            )
        }
    }

    private func decodeWorkspaceDocument(
        _ bytes: Data,
        fileURL: URL,
        expectedWorkspaceID: UUID,
        precomputedContentDigest: String? = nil
    ) -> DomainWorkspaceDocument? {
        guard let document = try? DomainWorkspaceDocument.decode(
            documentBytes: bytes,
            fileURL: fileURL,
            precomputedContentDigest: precomputedContentDigest
        ),
            document.workspaceID == expectedWorkspaceID
        else { return nil }
        return document
    }

    private func persistCreatedBlocking(
        document: DomainWorkspaceDocument,
        expectedCatalogRevision: UInt64?,
        operationID: UUID,
        contextRevisions: [UUID: DomainRevisionState],
        operation: DomainRecordedOperation,
        now: Date
    ) throws -> DomainPersistenceSavedCommit {
        try ensureLazyMigration(now: now)
        let contextDigests = document.contextDigests()
        return try withLock(at: lockDirectory.appendingPathComponent("workspace-catalog.lock")) {
            let currentCatalog = try loadCurrentCatalog(now: now)
            if let expectedCatalogRevision,
               expectedCatalogRevision != currentCatalog.revision
            {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedCatalogRevision,
                    actual: currentCatalog.revision
                )
            }
            guard !currentCatalog.entries.contains(where: {
                $0.workspaceID == document.workspaceID
            }) else {
                throw DomainPersistenceError.stateConflict(expected: 0, actual: 1)
            }

            let cleanRevisions = DomainRevisionState(
                workingRevision: 1,
                savedRevision: 1,
                dirtyRevision: nil
            )
            let journal = try withLock(at: lockURL(document.workspaceID)) {
                if let existing = try loadJournal(workspaceID: document.workspaceID).get() {
                    throw DomainPersistenceError.stateConflict(
                        expected: 0,
                        actual: existing.revisions.workingRevision
                    )
                }
                guard !fileManager.fileExists(atPath: document.fileURL.path) else {
                    throw DomainPersistenceError.stateConflict(expected: 0, actual: 1)
                }
                let pendingRevisions = DomainRevisionState(
                    workingRevision: 1,
                    savedRevision: 0,
                    dirtyRevision: 1
                )
                let pending = DomainWorkingJournal(
                    workspaceID: document.workspaceID,
                    fileURL: document.fileURL,
                    revisions: pendingRevisions,
                    savedDigest: DomainContentDigest.sha256(Data()),
                    workingDocument: nil,
                    workingDocumentDigest: document.contentDigest,
                    contextRevisions: contextRevisions,
                    contextDigests: contextDigests,
                    contextTombstones: [:],
                    operations: [operation],
                    pendingSave: DomainPendingSave(
                        operationID: operationID,
                        documentDigest: document.contentDigest
                    ),
                    updatedAt: now
                )
                try publishJournal(pending, document: document)
                try atomicWrite(document.documentBytes, to: document.fileURL)
                let committed = DomainWorkingJournal(
                    workspaceID: document.workspaceID,
                    fileURL: document.fileURL,
                    revisions: cleanRevisions,
                    savedDigest: document.contentDigest,
                    workingDocument: nil,
                    workingDocumentDigest: nil,
                    contextRevisions: contextRevisions.mapValues { state in
                        DomainRevisionState(
                            workingRevision: state.workingRevision,
                            savedRevision: state.workingRevision,
                            dirtyRevision: nil
                        )
                    },
                    contextDigests: contextDigests,
                    contextTombstones: [:],
                    operations: [operation],
                    updatedAt: now
                )
                try publishJournal(committed, document: document, replacing: pending)
                try atomicWrite(
                    encoder.encode(DomainSavedRevisionRecord(
                        workspaceID: document.workspaceID,
                        savedRevision: 1,
                        documentDigest: document.contentDigest,
                        operationID: operationID,
                        updatedAt: now
                    )),
                    to: revisionURL(document.workspaceID)
                )
                return committed
            }

            var entries = currentCatalog.entries.filter {
                $0.workspaceID != document.workspaceID
            }
            entries.append(.init(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL
            ))
            let nextCatalog = RuntimeWorkspaceCatalog(
                version: RuntimeWorkspaceCatalog.schemaVersion,
                revision: currentCatalog.revision &+ 1,
                entries: entries.sorted { $0.workspaceID.uuidString < $1.workspaceID.uuidString },
                deletions: (currentCatalog.deletions ?? []).filter {
                    $0.workspaceID != document.workspaceID
                },
                updatedAt: now
            )
            do {
                let priorDeletionURL = deletionURL(document.workspaceID)
                if fileManager.fileExists(atPath: priorDeletionURL.path) {
                    // Remove the crash-recovery sidecar before publishing recreated identity. If
                    // catalog publication then fails, the still-authoritative catalog tombstone
                    // continues to suppress the workspace; a stale sidecar can never suppress a
                    // successfully recreated identity on the next launch.
                    try removeMetadata(at: priorDeletionURL)
                }
                try atomicWrite(encoder.encode(nextCatalog), to: catalogURL)
            } catch {
                // Catalog publication is the create authority point. Roll back the earlier
                // intent/document artifacts when publication fails in-process; a process crash
                // is instead recovered from the create-marked journal on the next mutation.
                try? removeMetadata(at: journalURL(document.workspaceID))
                try? removeMetadata(at: revisionURL(document.workspaceID))
                try? removeMetadata(at: document.fileURL)
                throw error
            }
            upsertCatalogCacheEntryBestEffort(
                document: document,
                revisions: journal.revisions,
                catalogRevision: nextCatalog.revision,
                now: now
            )
            return DomainPersistenceSavedCommit(
                journal: journal,
                catalogRevision: nextCatalog.revision
            )
        }
    }

    private func persistUnchangedBlocking(
        document: DomainWorkspaceDocument,
        expectedRevision: UInt64,
        operation: DomainRecordedOperation,
        now: Date
    ) throws -> DomainPersistenceWorkingCommit {
        try ensureLazyMigration(now: now)
        return try withExistingWorkspaceLocks(document: document, now: now) { catalogRevision in
            let (durable, onDisk) = try readCurrentJournalOrSeed(document: document)
            try durable.requireNewOperation(operation)
            guard durable.revisions.workingRevision == expectedRevision else {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedRevision,
                    actual: durable.revisions.workingRevision
                )
            }
            let stamp = try workingDocuments.read(durable)?.stamp
            let journal = DomainWorkingJournal(
                workspaceID: durable.workspaceID,
                fileURL: durable.fileURL,
                revisions: durable.revisions,
                savedDigest: durable.savedDigest,
                workingDocument: durable.workingDocument,
                workingDocumentDigest: durable.workingDocumentDigest,
                contextRevisions: durable.contextRevisions,
                contextDigests: durable.contextDigests,
                contextTombstones: durable.contextTombstones,
                operations: Self.trimmedOperations(durable.committedOperations + [operation], now: now),
                // An uncommitted intent must not hide a new receipt with the same ID.
                pendingSave: durable.pendingSave?.operationID == operation.operationID ? nil : durable.pendingSave,
                updatedAt: now
            )
            try atomicWrite(encoder.encode(journal), to: journalURL(document.workspaceID))
            workingDocuments.removeSuperseded(onDisk, keeping: journal.workingDocumentDigest)
            upsertCatalogCacheEntryBestEffort(
                document: document,
                workingDocumentStamp: stamp,
                revisions: journal.revisions,
                catalogRevision: catalogRevision,
                now: now
            )
            return DomainPersistenceWorkingCommit(journal: journal, catalogRevision: catalogRevision)
        }
    }

    private func persistWorkingBlocking(
        document: DomainWorkspaceDocument,
        expectedRevision: UInt64,
        newRevision: DomainRevisionState,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        operation: DomainRecordedOperation?,
        requiresMatchingConsolidationLifecycle: Bool,
        requiresMatchingSavedDigest: Bool,
        now: Date
    ) throws -> DomainPersistenceWorkingCommit {
        try ensureLazyMigration(now: now)
        let contextDigests = document.contextDigests()
        return try withExistingWorkspaceLocks(document: document, now: now) { catalogRevision in
            #if DEBUG
                try DomainPersistenceRecoveryFaultsForTesting.check(.working)
            #endif
            let (durable, onDisk) = try readCurrentJournalOrSeed(document: document)
            try durable.requireNewOperation(operation)
            guard durable.revisions.workingRevision == expectedRevision else {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedRevision,
                    actual: durable.revisions.workingRevision
                )
            }
            let previous = try protectWorkingDocument(durable, replacingWith: document.documentBytes) { workingBytes in
                if requiresMatchingConsolidationLifecycle {
                    try requireConsolidationLifecycleMatch(
                        document: document,
                        durable: durable,
                        workingBytes: workingBytes,
                        requiresMatchingSavedDigest: requiresMatchingSavedDigest
                    )
                }
            }
            // A save may have committed at this same working revision while the caller was
            // suspended. The locked journal owns both the saved baseline and retry history.
            let effectiveRevisions = DomainRevisionState(
                workingRevision: newRevision.workingRevision,
                savedRevision: max(durable.revisions.savedRevision, newRevision.savedRevision),
                dirtyRevision: newRevision.dirtyRevision
            )
            var effectiveContexts = contextRevisions
            if durable.revisions.savedRevision > newRevision.savedRevision {
                for (id, next) in contextRevisions {
                    guard let saved = durable.contextRevisions[id], saved.savedRevision > next.savedRevision else { continue }
                    effectiveContexts[id] = next.workingRevision == saved.workingRevision
                        ? saved
                        : DomainRevisionState(
                            workingRevision: next.workingRevision,
                            savedRevision: saved.savedRevision,
                            dirtyRevision: next.dirtyRevision
                        )
                }
            }
            var operations = durable.committedOperations
            if let operation {
                operations.append(operation.recordingAfter(effectiveRevisions))
            }
            let nextWorkingDigest = effectiveRevisions.dirtyRevision == nil ? nil : document.contentDigest
            let journal = DomainWorkingJournal(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL,
                revisions: effectiveRevisions,
                savedDigest: durable.savedDigest,
                workingDocument: nil,
                workingDocumentDigest: nextWorkingDigest,
                contextRevisions: effectiveContexts,
                contextDigests: contextDigests,
                contextTombstones: contextTombstones,
                operations: Self.trimmedOperations(operations, now: now),
                updatedAt: now
            )
            let stamp = try publishJournal(journal, document: document, reusing: previous, replacing: onDisk)
            upsertCatalogCacheEntryBestEffort(
                document: document,
                workingDocumentStamp: stamp,
                revisions: journal.revisions,
                catalogRevision: catalogRevision,
                now: now
            )
            return DomainPersistenceWorkingCommit(journal: journal, catalogRevision: catalogRevision)
        }
    }

    private func requireConsolidationLifecycleMatch(
        document: DomainWorkspaceDocument,
        durable: DomainWorkingJournal,
        workingBytes: Data?,
        requiresMatchingSavedDigest: Bool
    ) throws {
        guard let savedBytes = try? Data(contentsOf: document.fileURL),
              !requiresMatchingSavedDigest
              || DomainContentDigest.sha256(savedBytes) == durable.savedDigest,
              let savedDocument = try? DomainWorkspaceDocument.decode(
                  documentBytes: savedBytes,
                  fileURL: document.fileURL
              ),
              let workingDocument = try? DomainWorkspaceDocument.decode(
                  documentBytes: workingBytes ?? savedBytes,
                  fileURL: document.fileURL,
                  precomputedContentDigest: durable.workingDocumentDigest
              ),
              savedDocument.workspaceID == document.workspaceID,
              workingDocument.workspaceID == document.workspaceID,
              savedDocument.metadata.consolidatedIntoWorkspaceID
              == document.metadata.consolidatedIntoWorkspaceID,
              workingDocument.metadata.consolidatedIntoWorkspaceID
              == document.metadata.consolidatedIntoWorkspaceID
        else {
            throw DomainPersistenceError.stateConflict(
                expected: durable.revisions.workingRevision,
                actual: durable.revisions.workingRevision
            )
        }
    }

    private func persistSavedBlocking(
        document: DomainWorkspaceDocument,
        expectedWorkingRevision: UInt64,
        expectedCatalogRevision: UInt64?,
        expectedWorkingOperationID: UUID?,
        metadataBaseDigest: String?,
        operation: DomainRecordedOperation,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        now: Date
    ) throws -> DomainPersistenceSavedCommit {
        try ensureLazyMigration(now: now)
        let contextDigests = document.contextDigests()
        return try withExistingWorkspaceLocks(document: document, now: now) { catalogRevision in
            // A delete and recreation can reuse the URL, UUID and working revision
            // after admission. Recheck the generation while both locks protect the write.
            if let expectedCatalogRevision, catalogRevision != expectedCatalogRevision {
                throw DomainPersistenceError.stateConflict(expected: expectedCatalogRevision, actual: catalogRevision)
            }
            let (durable, onDisk) = try readCurrentJournalOrSeed(document: document)
            try durable.requireNewOperation(operation)
            // An unrelated workspace can refresh the global catalog without refreshing
            // this record. The original tool receipt must still back the dirty revision.
            if let expectedWorkingOperationID,
               !durable.committedOperations.contains(where: {
                   $0.operationID == expectedWorkingOperationID
                       && $0.after?.workingRevision == expectedWorkingRevision
                       && $0.resultingDigest == document.contentDigest
               })
            {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedWorkingRevision, actual: durable.revisions.workingRevision
                )
            }
            guard durable.revisions.workingRevision == expectedWorkingRevision else {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedWorkingRevision,
                    actual: durable.revisions.workingRevision
                )
            }
            // With a recovery guard, only a missing file counts as absent: an unreadable original
            // (EACCES, EIO) must never be renamed over unprotected.
            let diskBytes: Data?
            if configuration.durableReplacementGuard != nil {
                do {
                    diskBytes = try DomainRecoveryBackup.existingBytes(at: document.fileURL)
                } catch {
                    throw DomainPersistenceError.recoveryBackupRequired(
                        location: DomainDurableReplacement.Location.savedDocument.rawValue,
                        reason: "saved_document_unreadable: \(error.localizedDescription)"
                    )
                }
            } else {
                diskBytes = try? Data(contentsOf: document.fileURL)
            }
            // Metadata edits advance the working revision and save in the same critical section.
            // Check the exact base before writing even a pending journal. A rejected patch
            // must never survive as a local edit or replace an existing dirty document.
            let pendingRevisions: DomainRevisionState
            if let metadataBaseDigest {
                guard let diskBytes, DomainContentDigest.sha256(diskBytes) == metadataBaseDigest else {
                    throw DomainPersistenceError.externalDocumentConflict
                }
                #if DEBUG
                    // This transaction also replaces the working journal.
                    try DomainPersistenceRecoveryFaultsForTesting.check(.working)
                #endif
                let next = expectedWorkingRevision &+ 1
                pendingRevisions = DomainRevisionState(
                    workingRevision: next, savedRevision: durable.revisions.savedRevision, dirtyRevision: next
                )
            } else {
                pendingRevisions = durable.revisions
                if let diskBytes {
                    let diskDigest = DomainContentDigest.sha256(diskBytes)
                    guard diskDigest == durable.savedDigest || diskDigest == document.contentDigest else {
                        throw DomainPersistenceError.externalDocumentConflict
                    }
                }
            }
            // Both originals this save discards are protected independently: the working copy the
            // pending journal replaces, and the canonical document the save overwrites. A missing
            // canonical document has nothing to protect.
            let previous = try protectWorkingDocument(durable, replacingWith: document.documentBytes)
            try protectDurableReplacement(
                workspaceID: document.workspaceID,
                documentURL: document.fileURL,
                location: .savedDocument,
                discarding: diskBytes,
                replacement: document.documentBytes
            )
            let cleanRevisions = DomainRevisionState(
                workingRevision: pendingRevisions.workingRevision,
                savedRevision: pendingRevisions.workingRevision,
                dirtyRevision: nil
            )
            let operations = Self.trimmedOperations(durable.committedOperations + [operation], now: now)
            let pendingJournal = DomainWorkingJournal(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL,
                revisions: pendingRevisions,
                savedDigest: durable.savedDigest,
                workingDocument: nil,
                workingDocumentDigest: document.contentDigest,
                contextRevisions: contextRevisions,
                contextDigests: contextDigests,
                contextTombstones: contextTombstones,
                operations: operations,
                pendingSave: DomainPendingSave(
                    operationID: operation.operationID,
                    documentDigest: document.contentDigest
                ),
                updatedAt: now
            )
            try publishJournal(pendingJournal, document: document, reusing: previous, replacing: onDisk)
            try atomicWrite(document.documentBytes, to: document.fileURL)
            let revision = DomainSavedRevisionRecord(
                workspaceID: document.workspaceID,
                savedRevision: cleanRevisions.savedRevision,
                documentDigest: document.contentDigest,
                operationID: operation.operationID,
                updatedAt: now
            )
            let journal = DomainWorkingJournal(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL,
                revisions: cleanRevisions,
                savedDigest: document.contentDigest,
                workingDocument: nil,
                workingDocumentDigest: nil,
                contextRevisions: contextRevisions.mapValues { state in
                    DomainRevisionState(
                        workingRevision: state.workingRevision,
                        savedRevision: state.workingRevision,
                        dirtyRevision: nil
                    )
                },
                contextDigests: contextDigests,
                contextTombstones: contextTombstones,
                operations: operations,
                updatedAt: now
            )
            // The saved document is the authority point. Final sidecars are recoverable from
            // the pending journal plus document digest, so a post-document sidecar failure must
            // not report a false failed commit to a retrying caller.
            do {
                try publishJournal(journal, document: document, replacing: pendingJournal)
                try atomicWrite(encoder.encode(revision), to: revisionURL(document.workspaceID))
            } catch {
                // Leave the durable pending journal in place. resolvedPendingSave(_:) presents
                // and persists the same clean revision on the next load/mutation.
            }
            upsertCatalogCacheEntryBestEffort(
                document: document,
                revisions: journal.revisions,
                catalogRevision: catalogRevision,
                now: now
            )
            return DomainPersistenceSavedCommit(journal: journal, catalogRevision: catalogRevision)
        }
    }

    private func persistExternalReloadBlocking(
        document: DomainWorkspaceDocument,
        expectedRevision: UInt64,
        newRevision: UInt64,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        operations: [DomainRecordedOperation],
        now: Date
    ) throws -> DomainPersistenceSavedCommit {
        try ensureLazyMigration(now: now)
        let contextDigests = document.contextDigests()
        return try withExistingWorkspaceLocks(document: document, now: now) { catalogRevision in
            #if DEBUG
                try DomainPersistenceRecoveryFaultsForTesting.check(.externalReload)
            #endif
            let (current, onDisk) = try readCurrentJournalOrSeed(document: document)
            guard current.revisions.workingRevision == expectedRevision else {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedRevision,
                    actual: current.revisions.workingRevision
                )
            }
            // The external document becomes authoritative and the durable working copy is cleared.
            try protectWorkingDocument(current, replacingWith: document.documentBytes)
            let revisions = DomainRevisionState(
                workingRevision: newRevision,
                savedRevision: newRevision,
                dirtyRevision: nil
            )
            let operationID = UUID()
            let revisionRecord = DomainSavedRevisionRecord(
                workspaceID: document.workspaceID,
                savedRevision: newRevision,
                documentDigest: document.contentDigest,
                operationID: operationID,
                updatedAt: now
            )
            let journal = DomainWorkingJournal(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL,
                revisions: revisions,
                savedDigest: document.contentDigest,
                workingDocument: nil,
                workingDocumentDigest: nil,
                contextRevisions: contextRevisions.mapValues { state in
                    DomainRevisionState(
                        workingRevision: state.workingRevision,
                        savedRevision: state.workingRevision,
                        dirtyRevision: nil
                    )
                },
                contextDigests: contextDigests,
                contextTombstones: contextTombstones,
                operations: Self.trimmedOperations(operations, now: now),
                updatedAt: now
            )
            try publishJournal(journal, document: document, replacing: onDisk)
            try atomicWrite(
                encoder.encode(revisionRecord),
                to: revisionURL(document.workspaceID)
            )
            upsertCatalogCacheEntryBestEffort(
                document: document,
                revisions: journal.revisions,
                catalogRevision: catalogRevision,
                now: now
            )
            return DomainPersistenceSavedCommit(journal: journal, catalogRevision: catalogRevision)
        }
    }

    private func persistConflictRebaseBlocking(
        document: DomainWorkspaceDocument,
        externalSavedDigest: String,
        expectedRevisions: DomainRevisionState,
        newRevisions: DomainRevisionState,
        contextRevisions: [UUID: DomainRevisionState],
        contextTombstones: [UUID: UInt64],
        operations: [DomainRecordedOperation],
        now: Date
    ) throws -> DomainPersistenceWorkingCommit {
        try ensureLazyMigration(now: now)
        let contextDigests = document.contextDigests()
        return try withExistingWorkspaceLocks(document: document, now: now) { catalogRevision in
            #if DEBUG
                try DomainPersistenceRecoveryFaultsForTesting.check(.conflictRebase)
            #endif
            let (current, onDisk) = try readCurrentJournalOrSeed(document: document)
            guard current.revisions == expectedRevisions else {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedRevisions.workingRevision,
                    actual: current.revisions.workingRevision
                )
            }
            let keepsRevision = newRevisions == current.revisions
            let advancesRevision = newRevisions.workingRevision == current.revisions.workingRevision &+ 1
                && newRevisions.savedRevision == current.revisions.savedRevision
                && newRevisions.dirtyRevision == newRevisions.workingRevision
            guard keepsRevision || advancesRevision else {
                throw DomainPersistenceError.invalidWorkspaceDocument
            }
            guard let externalBytes = try? Data(contentsOf: document.fileURL),
                  DomainContentDigest.sha256(externalBytes) == externalSavedDigest
            else {
                throw DomainPersistenceError.externalDocumentConflict
            }
            let nextWorkingDigest = newRevisions.dirtyRevision == nil ? nil : document.contentDigest
            let previous = try protectWorkingDocument(
                current, replacingWith: nextWorkingDigest == nil ? externalBytes : document.documentBytes
            )
            let journal = DomainWorkingJournal(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL,
                revisions: newRevisions,
                savedDigest: externalSavedDigest,
                workingDocument: nil,
                workingDocumentDigest: nextWorkingDigest,
                contextRevisions: contextRevisions,
                contextDigests: contextDigests,
                contextTombstones: contextTombstones,
                operations: Self.trimmedOperations(operations, now: now),
                updatedAt: now
            )
            let stamp = try publishJournal(journal, document: document, reusing: previous, replacing: onDisk)
            upsertCatalogCacheEntryBestEffort(
                document: document,
                workingDocumentStamp: stamp,
                revisions: journal.revisions,
                catalogRevision: catalogRevision,
                now: now
            )
            return DomainPersistenceWorkingCommit(journal: journal, catalogRevision: catalogRevision)
        }
    }

    private func persistDeletedBlocking(
        document: DomainWorkspaceDocument,
        expectedWorkspaceRevision: UInt64,
        expectedCatalogRevision: UInt64?,
        operation: DomainRecordedOperation,
        now: Date
    ) throws -> DomainPersistenceDeleteCommit {
        try ensureLazyMigration(now: now)
        return try withLock(at: lockDirectory.appendingPathComponent("workspace-catalog.lock")) {
            let currentCatalog = try loadCurrentCatalog(now: now)
            if let expectedCatalogRevision,
               expectedCatalogRevision != currentCatalog.revision
            {
                throw DomainPersistenceError.stateConflict(
                    expected: expectedCatalogRevision,
                    actual: currentCatalog.revision
                )
            }
            return try withLock(at: lockURL(document.workspaceID)) {
                let (current, onDisk) = try readCurrentJournalOrSeed(document: document)
                guard current.revisions.workingRevision == expectedWorkspaceRevision else {
                    throw DomainPersistenceError.stateConflict(
                        expected: expectedWorkspaceRevision,
                        actual: current.revisions.workingRevision
                    )
                }
                let tombstone = DomainDeletionTombstone(
                    workspaceID: document.workspaceID,
                    fileURL: document.fileURL,
                    retainedOperations: current.committedOperations,
                    operation: operation,
                    deletedAt: now
                )
                let entries = currentCatalog.entries.filter {
                    $0.workspaceID != document.workspaceID
                }
                var deletions = (currentCatalog.deletions ?? []).filter {
                    $0.workspaceID != document.workspaceID
                }
                deletions.append(tombstone)
                let next = RuntimeWorkspaceCatalog(
                    version: RuntimeWorkspaceCatalog.schemaVersion,
                    revision: currentCatalog.revision &+ 1,
                    entries: entries,
                    deletions: deletions,
                    updatedAt: now
                )
                // Catalog deletion is the crash-safe authority point. The sidecar and artifact
                // cleanup follow while both identity and workspace locks remain held.
                try atomicWrite(encoder.encode(next), to: catalogURL)
                var artifactCleanupWarnings = [String]()
                // The catalog embeds the full tombstone. Its sidecar is a recoverable
                // convenience and cannot turn an already-authoritative delete into failure.
                do {
                    try atomicWrite(
                        encoder.encode(tombstone),
                        to: deletionURL(document.workspaceID)
                    )
                } catch {
                    artifactCleanupWarnings.append("deletion sidecar: \(error.localizedDescription)")
                }
                if let warning = removeDeletedArtifact(
                    at: journalURL(document.workspaceID),
                    label: "working journal"
                ) {
                    artifactCleanupWarnings.append(warning)
                }
                if let warning = workingDocuments.removeSuperseded(onDisk) {
                    artifactCleanupWarnings.append(warning)
                }
                if let warning = removeDeletedArtifact(
                    at: revisionURL(document.workspaceID),
                    label: "revision sidecar"
                ) {
                    artifactCleanupWarnings.append(warning)
                }
                if let warning = removeDeletedArtifact(
                    at: document.fileURL,
                    label: "workspace document"
                ) {
                    artifactCleanupWarnings.append(warning)
                }
                artifactCleanupWarnings.append(contentsOf: finalizeDeletedWorkspaceArtifacts(document))
                if let warning = pruneDeletedLegacyIndexEntries(
                    deletedWorkspaceIDs: Set(deletions.map(\.workspaceID))
                ) {
                    artifactCleanupWarnings.append(warning)
                }

                var recordedTombstone = tombstone
                if !artifactCleanupWarnings.isEmpty {
                    recordedTombstone = tombstoneRecordingCleanupWarnings(
                        tombstone,
                        warnings: artifactCleanupWarnings
                    )
                    do {
                        try atomicWrite(
                            encoder.encode(recordedTombstone),
                            to: deletionURL(document.workspaceID)
                        )
                    } catch {
                        artifactCleanupWarnings.append("cleanup status sidecar: \(error.localizedDescription)")
                        recordedTombstone = tombstoneRecordingCleanupWarnings(
                            tombstone,
                            warnings: artifactCleanupWarnings
                        )
                    }
                }
                removeCatalogCacheEntryBestEffort(
                    workspaceID: document.workspaceID,
                    catalogRevision: next.revision,
                    now: now
                )
                return DomainPersistenceDeleteCommit(
                    catalogRevision: next.revision,
                    tombstone: recordedTombstone,
                    artifactCleanupWarnings: artifactCleanupWarnings
                )
            }
        }
    }

    private func tombstoneRecordingCleanupWarnings(
        _ tombstone: DomainDeletionTombstone,
        warnings: [String]
    ) -> DomainDeletionTombstone {
        let operation = tombstone.operation
        let outcome = DomainCommandOutcome(
            operationID: operation.operationID,
            disposition: operation.disposition,
            before: operation.before,
            after: operation.after,
            catalogRevision: operation.catalogRevision,
            resultingDigest: operation.resultingDigest,
            errorCode: operation.errorCode,
            diagnostic: "artifact_cleanup_incomplete: \(warnings.joined(separator: "; "))"
        )
        return DomainDeletionTombstone(
            workspaceID: tombstone.workspaceID,
            fileURL: tombstone.fileURL,
            retainedOperations: tombstone.retainedOperations ?? [],
            operation: DomainRecordedOperation(
                fingerprint: operation.fingerprint,
                recordedAt: operation.recordedAt,
                outcome: outcome,
                resultingWorkspaceID: operation.resultingWorkspaceID
            ),
            deletedAt: tombstone.deletedAt
        )
    }

    /// The compatibility index still feeds legacy/bootstrap reads. The caller holds the catalog
    /// lock and has already committed deletion authority; index repair is best-effort cleanup.
    /// Preserve opaque fields on surviving rows rather than round-tripping the legacy DTO.
    private func pruneDeletedLegacyIndexEntries(deletedWorkspaceIDs: Set<UUID>) -> String? {
        guard !deletedWorkspaceIDs.isEmpty, fileManager.fileExists(atPath: indexURL.path) else { return nil }
        do {
            try validateMetadata(indexURL)
            let bytes = try Data(contentsOf: indexURL)
            guard let rows = try JSONSerialization.jsonObject(with: bytes) as? [[String: Any]] else {
                return "legacy workspace index: unrecognized document shape"
            }
            let retained = rows.filter { row in
                guard let rawID = row["id"] as? String, let id = UUID(uuidString: rawID) else { return true }
                return !deletedWorkspaceIDs.contains(id)
            }
            guard retained.count != rows.count else { return nil }
            try atomicWrite(JSONSerialization.data(withJSONObject: retained, options: [.sortedKeys]), to: indexURL)
            return nil
        } catch {
            return "legacy workspace index: \(error.localizedDescription)"
        }
    }

    private func finalizeDeletedWorkspaceArtifacts(_ document: DomainWorkspaceDocument) -> [String] {
        let fileURL = document.fileURL.standardizedFileURL
        guard fileURL.lastPathComponent == "workspace.json" else { return [] }
        let workspaceDirectory = fileURL.deletingLastPathComponent()
        if document.metadata.customStoragePath != nil {
            return removeDeletedArtifact(
                at: workspaceDirectory.appendingPathComponent("_git_data", isDirectory: true),
                label: "workspace git-data directory"
            ).map { [$0] } ?? []
        }

        let expectedParent = workspaceRoot.standardizedFileURL
        let identitySuffix = "-\(document.workspaceID.uuidString)"
        guard workspaceDirectory.deletingLastPathComponent().standardizedFileURL == expectedParent,
              workspaceDirectory.lastPathComponent.hasSuffix(identitySuffix)
        else { return [] }
        return removeDeletedArtifact(
            at: workspaceDirectory,
            label: "workspace artifact directory"
        ).map { [$0] } ?? []
    }

    private func removeDeletedArtifact(at url: URL, label: String) -> String? {
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        do {
            try removeMetadata(at: url)
            return nil
        } catch {
            return "\(label): \(error.localizedDescription)"
        }
    }

    private func externalDocumentBlocking(
        for snapshot: DomainWorkspaceSnapshot,
        savedDigest: String,
        knownMetadata: DomainFileMetadata
    ) -> DomainExternalDocumentProbe {
        let observedMetadata = fileMetadata(at: snapshot.document.fileURL)
        guard observedMetadata != knownMetadata else {
            return .unchanged(observedMetadata)
        }
        guard observedMetadata.exists else {
            return .missing(observedMetadata)
        }
        do {
            let bytes = try Data(contentsOf: snapshot.document.fileURL)
            let digest = DomainContentDigest.sha256(bytes)
            guard digest != savedDigest else { return .unchanged(observedMetadata) }
            let document = try DomainWorkspaceDocument.decode(
                documentBytes: bytes,
                fileURL: snapshot.document.fileURL
            )
            guard document.workspaceID == snapshot.document.workspaceID else {
                return .invalid(observedMetadata)
            }
            return .changed(document, observedMetadata)
        } catch {
            return .invalid(observedMetadata)
        }
    }

    private func fileMetadata(at url: URL) -> DomainFileMetadata {
        var st = Darwin.stat()
        guard stat(url.path, &st) == 0 else {
            return .missing
        }
        return DomainFileMetadata(observing: st)
    }

    private func resolvedPendingSave(
        _ journal: DomainWorkingJournal,
        expectedWorkspaceID: UUID
    ) -> (journal: DomainWorkingJournal, document: DomainWorkspaceDocument)? {
        guard journal.workspaceID == expectedWorkspaceID,
              let pendingSave = journal.pendingSave,
              let savedBytes = try? Data(contentsOf: journal.fileURL),
              DomainContentDigest.sha256(savedBytes) == pendingSave.documentDigest,
              let document = decodeWorkspaceDocument(
                  savedBytes,
                  fileURL: journal.fileURL,
                  expectedWorkspaceID: expectedWorkspaceID
              )
        else { return nil }
        let cleanRevisions = DomainRevisionState(
            workingRevision: journal.revisions.workingRevision,
            savedRevision: journal.revisions.workingRevision,
            dirtyRevision: nil
        )
        return (DomainWorkingJournal(
            workspaceID: journal.workspaceID,
            fileURL: journal.fileURL,
            revisions: cleanRevisions,
            savedDigest: pendingSave.documentDigest,
            workingDocument: nil,
            contextRevisions: journal.contextRevisions.mapValues { state in
                DomainRevisionState(
                    workingRevision: state.workingRevision,
                    savedRevision: state.workingRevision,
                    dirtyRevision: nil
                )
            },
            contextDigests: journal.contextDigests,
            contextTombstones: journal.contextTombstones,
            operations: journal.operations,
            updatedAt: journal.updatedAt
        ), document)
    }

    private func loadJournal(workspaceID: UUID) -> Result<DomainWorkingJournal?, Error> {
        let url = journalURL(workspaceID)
        guard fileManager.fileExists(atPath: url.path) else { return .success(nil) }
        do {
            let journal = try decoder.decode(DomainWorkingJournal.self, from: Data(contentsOf: url))
            // Reject unknown schemas and identities in the caller before allowing any mutation.
            guard journal.version <= DomainWorkingJournal.schemaVersion else { return .success(journal) }
            guard DomainWorkingDocumentStore.accepts(
                version: journal.version,
                hasInline: journal.workingDocument != nil,
                digest: journal.workingDocumentDigest,
                isDirty: journal.revisions.dirtyRevision != nil,
                pendingDigest: journal.pendingSave?.documentDigest
            ) else { return .failure(DomainPersistenceError.corruptJournal) }
            guard journal.workspaceID == workspaceID,
                  journal.pendingSave == nil, journal.hasWorkingDocument,
                  journal.revisions.dirtyRevision != nil,
                  let saved = savedRevisionRecord(workspaceID: workspaceID, digest: journal.savedDigest)
            else { return .success(journal) }
            return .success(journal.reconcilingSavedRevision(saved.savedRevision))
        } catch {
            return .failure(error)
        }
    }

    private func savedRevisionRecord(workspaceID: UUID, digest: String) -> DomainSavedRevisionRecord? {
        let url = revisionURL(workspaceID)
        guard let data = try? Data(contentsOf: url),
              let record = try? decoder.decode(DomainSavedRevisionRecord.self, from: data),
              record.version == DomainSavedRevisionRecord.schemaVersion,
              record.workspaceID == workspaceID, record.documentDigest == digest
        else { return nil }
        return record
    }

    private func loadSavedRevision(workspaceID: UUID, digest: String) -> DomainRevisionState {
        guard let record = savedRevisionRecord(workspaceID: workspaceID, digest: digest) else { return .initial }
        return DomainRevisionState(
            workingRevision: record.savedRevision,
            savedRevision: record.savedRevision,
            dirtyRevision: nil
        )
    }

    /// A completed pending save is logically clean. Keep the actual on-disk
    /// reference for cleanup only after the next journal commit or deletion.
    private func readCurrentJournalOrSeed(
        document: DomainWorkspaceDocument
    ) throws -> (current: DomainWorkingJournal, onDisk: DomainWorkingJournal?) {
        switch loadJournal(workspaceID: document.workspaceID) {
        case let .success(journal?):
            guard journal.version <= DomainWorkingJournal.schemaVersion else {
                throw DomainPersistenceError.futureJournal(journal.version)
            }
            guard journal.workspaceID == document.workspaceID,
                  journal.fileURL.standardizedFileURL == document.fileURL.standardizedFileURL
            else {
                throw DomainPersistenceError.invalidWorkspaceDocument
            }
            let recovered = resolvedPendingSave(journal, expectedWorkspaceID: document.workspaceID)
            return (recovered?.journal ?? journal, journal)
        case .success(nil):
            let savedBytes = (try? Data(contentsOf: document.fileURL)) ?? document.documentBytes
            let savedDigest = DomainContentDigest.sha256(savedBytes)
            let revisions = loadSavedRevision(workspaceID: document.workspaceID, digest: savedDigest)
            let seed = DomainWorkingJournal(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL,
                revisions: revisions,
                savedDigest: savedDigest,
                workingDocument: nil,
                contextRevisions: Dictionary(uniqueKeysWithValues: document.metadata.contexts.map {
                    ($0.identity.contextID, revisions)
                }),
                contextDigests: document.contextDigests(),
                contextTombstones: [:],
                operations: [],
                updatedAt: identity.createdAt
            )
            return (seed, nil)
        case .failure:
            throw DomainPersistenceError.corruptJournal
        }
    }

    private func withExistingWorkspaceLocks<T>(
        document: DomainWorkspaceDocument,
        now: Date,
        _ body: (UInt64) throws -> T
    ) throws -> T {
        let catalogLock = lockDirectory.appendingPathComponent("workspace-catalog.lock")
        func isRegistered(in catalog: RuntimeWorkspaceCatalog) throws -> Bool {
            let entry = catalog.entries.first { $0.workspaceID == document.workspaceID }
            guard !(catalog.deletions ?? []).contains(where: { $0.workspaceID == document.workspaceID }),
                  entry == nil || entry?.fileURL.standardizedFileURL == document.fileURL.standardizedFileURL
            else {
                throw DomainPersistenceError.stateConflict(
                    expected: catalog.revision,
                    actual: catalog.revision &+ 1
                )
            }
            return entry != nil
        }

        // Existing workspaces only read the catalog. Keep its shared lock through
        // the commit so create/delete cannot change identity under a writer.
        let registered: T? = try withLock(at: catalogLock, shared: true) {
            let catalog = try loadCurrentCatalog(now: now)
            guard try isRegistered(in: catalog) else { return nil }
            return try withLock(at: lockURL(document.workspaceID)) { try body(catalog.revision) }
        }
        if let registered { return registered }

        // Recovery can add a registration. Drop the shared lock before taking
        // the exclusive lock and revalidate against any intervening mutation.
        return try withLock(at: catalogLock) {
            let catalog = try loadCurrentCatalog(now: now)
            let alreadyRepaired = try isRegistered(in: catalog)
            return try withLock(at: lockURL(document.workspaceID)) {
                if alreadyRepaired { return try body(catalog.revision) }

                // A process may die after the create intent/document commit but before catalog
                // publication. Only that runtime-owned create marker may complete identity here;
                // an ordinary stale writer can never recreate a deleted/missing catalog entry.
                let recovered = try readCurrentJournalOrSeed(document: document).current
                guard recovered.fileURL.standardizedFileURL == document.fileURL.standardizedFileURL,
                      recovered.operations.contains(where: { $0.before == nil })
                else {
                    throw DomainPersistenceError.stateConflict(
                        expected: catalog.revision,
                        actual: catalog.revision &+ 1
                    )
                }
                var entries = catalog.entries
                entries.append(.init(
                    workspaceID: document.workspaceID,
                    fileURL: document.fileURL
                ))
                let repairedCatalog = RuntimeWorkspaceCatalog(
                    version: RuntimeWorkspaceCatalog.schemaVersion,
                    revision: catalog.revision &+ 1,
                    entries: entries.sorted { $0.workspaceID.uuidString < $1.workspaceID.uuidString },
                    deletions: catalog.deletions ?? [],
                    updatedAt: now
                )
                try atomicWrite(
                    encoder.encode(repairedCatalog),
                    to: catalogURL
                )
                return try body(repairedCatalog.revision)
            }
        }
    }

    private func loadCurrentCatalog(now: Date) throws -> RuntimeWorkspaceCatalog {
        if fileManager.fileExists(atPath: catalogURL.path) {
            let current = try decoder.decode(
                RuntimeWorkspaceCatalog.self,
                from: Data(contentsOf: catalogURL)
            )
            guard current.version <= RuntimeWorkspaceCatalog.schemaVersion else {
                throw DomainPersistenceError.futureJournal(current.version)
            }
            try validateUniqueCatalogEntries(current.entries)
            return current
        }
        let entries = try legacyCatalogEntries()
        try validateUniqueCatalogEntries(entries)
        return RuntimeWorkspaceCatalog(
            version: RuntimeWorkspaceCatalog.schemaVersion,
            revision: 0,
            entries: entries,
            updatedAt: now
        )
    }

    private func validateUniqueCatalogEntries(_ entries: [RuntimeWorkspaceCatalog.Entry]) throws {
        guard Set(entries.map(\.workspaceID)).count == entries.count else {
            throw DomainPersistenceError.invalidWorkspaceDocument
        }
    }

    private func ensureLazyMigration(now: Date) throws {
        guard !fileManager.fileExists(atPath: policyURL.path) else { return }
        try withLock(at: lockDirectory.appendingPathComponent("runtime-policy.lock")) {
            guard !fileManager.fileExists(atPath: policyURL.path) else { return }
            let rollbackName = "migration-\(Int(now.timeIntervalSince1970))-\(identity.runtimeID.uuidString)"
            let rollbackDirectory = rollbackRoot.appendingPathComponent(rollbackName, isDirectory: true)
            var artifacts: [RollbackManifest.Artifact] = []
            if let indexBytes = try? Data(contentsOf: indexURL) {
                let destination = rollbackDirectory.appendingPathComponent("workspacesIndex.json")
                try atomicWrite(indexBytes, to: destination)
                artifacts.append(.init(relativePath: "workspacesIndex.json", digest: DomainContentDigest.sha256(indexBytes)))
            }
            for entry in (try? decoder.decode([LegacyWorkspaceIndexEntry].self, from: Data(contentsOf: indexURL))) ?? [] {
                let url = entry.customStoragePath?.appendingPathComponent("workspace.json")
                    ?? workspaceRoot
                    .appendingPathComponent(
                        DomainWorkspaceStoragePath.directoryName(name: entry.name, id: entry.id),
                        isDirectory: true
                    )
                    .appendingPathComponent("workspace.json")
                guard let bytes = try? Data(contentsOf: url) else { continue }
                let relative = "workspaces/\(entry.id.uuidString).json"
                try atomicWrite(bytes, to: rollbackDirectory.appendingPathComponent(relative))
                artifacts.append(.init(relativePath: relative, digest: DomainContentDigest.sha256(bytes)))
            }
            if !fileManager.fileExists(atPath: catalogURL.path) {
                let catalog = try RuntimeWorkspaceCatalog(
                    version: RuntimeWorkspaceCatalog.schemaVersion,
                    revision: 0,
                    entries: legacyCatalogEntries(),
                    updatedAt: now
                )
                try atomicWrite(encoder.encode(catalog), to: catalogURL)
            }
            if !configuration.legacyRuntimeDefaults.isEmpty {
                let defaultsURL = rollbackDirectory.appendingPathComponent("legacy-runtime-defaults.json")
                let defaultsBytes = try encoder.encode(configuration.legacyRuntimeDefaults)
                try atomicWrite(defaultsBytes, to: defaultsURL)
                artifacts.append(.init(
                    relativePath: "legacy-runtime-defaults.json",
                    digest: DomainContentDigest.sha256(defaultsBytes)
                ))
            }
            let manifest = RollbackManifest(
                version: RollbackManifest.schemaVersion,
                profileIdentifier: configuration.profileIdentifier,
                runtimeID: identity.runtimeID,
                runtimeGeneration: identity.lifecycleGeneration,
                createdAt: now,
                artifacts: artifacts,
                legacyDefaultKeys: configuration.legacyRuntimeDefaults.keys.sorted()
            )
            try atomicWrite(
                encoder.encode(manifest),
                to: rollbackDirectory.appendingPathComponent("manifest.json")
            )
            let policy = RuntimePolicyDocument(
                version: RuntimePolicyDocument.schemaVersion,
                profileIdentifier: configuration.profileIdentifier,
                legacyDefaultsPreserved: true,
                rollbackDirectoryName: rollbackName,
                migratedAt: now
            )
            try atomicWrite(encoder.encode(policy), to: policyURL)
        }
    }

    private static let maximumRetainedOperationsPerWorkspace = 256

    private static func trimmedOperations(_ operations: [DomainRecordedOperation], now: Date) -> [DomainRecordedOperation] {
        let cutoff = now.addingTimeInterval(-7 * 24 * 60 * 60)
        return Array(
            operations.lazy
                .filter { $0.recordedAt >= cutoff }
                .suffix(maximumRetainedOperationsPerWorkspace)
        )
    }
}

package enum DomainPersistenceLock {
    private static let waitTimeoutNanoseconds: UInt64 = 2_000_000_000
    private static let retryDelayMicroseconds: useconds_t = 10000

    static func withLock<T>(
        at url: URL,
        shared: Bool = false,
        waitIfBusy: Bool = true,
        cancellation: DomainBlockingCancellation?,
        _ body: () throws -> T
    ) throws -> T {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw DomainPersistenceError.writeFailed("lock_open_failed_\(errno)")
        }
        defer { close(descriptor) }
        let deadline = DispatchTime.now().uptimeNanoseconds &+ waitTimeoutNanoseconds
        let mode = shared ? LOCK_SH : LOCK_EX
        while flock(descriptor, mode | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EAGAIN else {
                throw DomainPersistenceError.writeFailed("lock_acquire_failed_\(errno)")
            }
            try cancellation?.check()
            guard waitIfBusy, DispatchTime.now().uptimeNanoseconds < deadline else {
                throw DomainPersistenceError.lockTimedOut
            }
            usleep(retryDelayMicroseconds)
        }
        defer { flock(descriptor, LOCK_UN) }
        try cancellation?.check()
        return try body()
    }

    static func atomicWrite(_ data: Data, to destination: URL) throws {
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw DomainPersistenceError.writeFailed("temp_open_failed_\(errno)")
        }
        var descriptorIsOpen = true
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let count = Darwin.write(
                        descriptor,
                        baseAddress.advanced(by: written),
                        rawBuffer.count - written
                    )
                    guard count > 0 else {
                        throw DomainPersistenceError.writeFailed("write_failed_\(errno)")
                    }
                    written += count
                }
            }
            guard fsync(descriptor) == 0 else {
                throw DomainPersistenceError.writeFailed("fsync_failed_\(errno)")
            }
            close(descriptor)
            descriptorIsOpen = false
            guard rename(temporary.path, destination.path) == 0 else {
                throw DomainPersistenceError.writeFailed("rename_failed_\(errno)")
            }
            let directoryDescriptor = open(directory.path, O_RDONLY | O_CLOEXEC)
            if directoryDescriptor >= 0 {
                _ = fsync(directoryDescriptor)
                close(directoryDescriptor)
            }
        } catch {
            if descriptorIsOpen {
                close(descriptor)
            }
            unlink(temporary.path)
            throw error
        }
    }
}

#if DEBUG
    /// Injects a recovery-backup refusal at a persistence entry point, so tests can exercise the
    /// authority's handling on recovery sub-paths that rarely discard bytes in practice.
    package enum DomainPersistenceRecoveryFaultsForTesting {
        package enum Site: String, Sendable {
            case working
            case conflictRebase
            case externalReload
        }

        private static let armed = OSAllocatedUnfairLock<Set<Site>>(initialState: [])

        package static func arm(_ sites: Set<Site>) {
            armed.withLock { $0 = sites }
        }

        static func check(_ site: Site) throws {
            guard armed.withLock({ $0.contains(site) }) else { return }
            throw DomainPersistenceError.recoveryBackupRequired(
                location: DomainDurableReplacement.Location.workingDocument.rawValue,
                reason: "injected_\(site.rawValue)"
            )
        }
    }
#endif
