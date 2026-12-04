import Combine
import CryptoKit
import Foundation
import os
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

/// Free helper function not tied to any actor
private func defaultWorkspaceRoot() -> URL {
    WorkspaceStoragePaths.defaultRoot
}

private final class WorkspaceSearchReadinessFence: @unchecked Sendable {
    private let lock = NSLock()
    private var currentTicket: WorkspaceSearchReadinessTicket?

    func publish(_ ticket: WorkspaceSearchReadinessTicket?) {
        lock.lock()
        currentTicket = ticket
        lock.unlock()
    }

    func contains(_ ticket: WorkspaceSearchReadinessTicket) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return currentTicket == ticket
    }
}

private enum WorkspaceExitPerf {
    #if DEBUG || EDIT_FLOW_PERF
        typealias State = OSSignpostIntervalState
        static let signposter = OSSignposter(subsystem: "com.repoprompt.workspace", category: "exit-perf")
        static var isEnabled: Bool {
            UserDefaults.standard.bool(forKey: "enableWorkspaceExitPerfSignposts")
        }

        static func begin(_ name: StaticString) -> State? {
            guard isEnabled else { return nil }
            return signposter.beginInterval(name)
        }

        static func end(_ name: StaticString, _ state: State?) {
            guard isEnabled, let state else { return }
            signposter.endInterval(name, state)
        }
    #else
        struct State {}
        static var isEnabled: Bool {
            false
        }

        static func begin(_ name: StaticString) -> State? {
            nil
        }

        static func end(_ name: StaticString, _ state: State?) {}
    #endif
}

enum WorkspaceStoragePaths {
    /// The one-click backup uses a fixed destination (not a user-selected export).
    /// Debug must not replace or consume the release app's recovery archive.
    static var userDataBackupDirectoryName: String {
        MCPFilesystemIdentity.current.buildFlavor == .debug ? "RepoPrompt-Debug-Backup" : "RepoPrompt-Backup"
    }

    static let defaultRoot: URL = {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        return home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent(MCPFilesystemIdentity.current.applicationStateDirectoryName, isDirectory: true)
            .appendingPathComponent("Workspaces", isDirectory: true)
    }()
}

struct WorkspaceFileLoadResult {
    let workspace: WorkspaceModel
    let cacheHit: Bool
    let composeTabsNormalized: Bool

    var normalizationRequiresSave: Bool {
        composeTabsNormalized
    }

    let normalizationSaveTask: Task<Void, Never>?
}

private struct WorkspaceFileDecodeCacheKey: Hashable {
    let standardizedPath: String
    let fileSize: Int64
    let modificationDate: Date
}

private struct WorkspaceFileCachedLoadResult {
    let workspace: WorkspaceModel
    let cacheHit: Bool
    let composeTabsNormalized: Bool

    var normalizationRequiresSave: Bool {
        composeTabsNormalized
    }

    let cacheKey: WorkspaceFileDecodeCacheKey
}

final class WorkspaceFileDecodeCache: @unchecked Sendable {
    static let shared = WorkspaceFileDecodeCache()

    /// Serialize immutable codec preparation across windows under the existing cache owner,
    /// rather than introduce another process singleton or initialize the app/runtime for a codec.
    let documentPreparation = WorkspaceDocumentPreparation()

    private let lock = NSLock()
    private var cachedWorkspacesByKey: [WorkspaceFileDecodeCacheKey: WorkspaceModel] = [:]
    private var scheduledNormalizationSaveKeys: Set<WorkspaceFileDecodeCacheKey> = []

    /// Digest-keyed decode cache: `decodeWorkspace(documentBytes:)` is a pure
    /// function of the input bytes, so identical document payloads (the same
    /// workspace projected into N windows, or a file whose metadata changed but
    /// whose contents did not) decode once process-wide instead of once per
    /// consumer. Entries are LRU-evicted past the entry/byte bounds.
    private struct DigestCachedDecode {
        let workspace: WorkspaceModel
        let normalizationRequiresSave: Bool
        let inputByteCount: Int
    }

    private var cachedDecodesByDigest: [String: DigestCachedDecode] = [:]
    private var decodeOrder: [String] = [] // oldest first (LRU)
    private var cachedDecodeInputBytes = 0
    private var decodeCacheEntryLimit = 128
    private var decodeCacheByteLimit = 64 * 1024 * 1024
    private var decodeCacheHits = 0
    private var decodeCacheMisses = 0

    private init() {}

    fileprivate func loadWorkspace(at fileURL: URL) throws -> WorkspaceFileCachedLoadResult {
        let keyBeforeRead = try metadataKey(for: fileURL)
        lock.lock()
        if let cached = cachedWorkspacesByKey[keyBeforeRead] {
            lock.unlock()
            return WorkspaceFileCachedLoadResult(
                workspace: cached,
                cacheHit: true,
                composeTabsNormalized: cached.normalizationRequiresSave,
                cacheKey: keyBeforeRead
            )
        }
        lock.unlock()

        let standardizedURL = URL(fileURLWithPath: keyBeforeRead.standardizedPath)
        let data = try Data(contentsOf: standardizedURL)
        let decoded = try Self.decodeWorkspace(documentBytes: data)
        let workspace = decoded.workspace
        let normalizationRequiresSave = decoded.normalizationRequiresSave
        WorkspaceUnreadableDocumentBackup.preserveIfNeeded(
            documentBytes: data,
            documentURL: standardizedURL,
            droppedComposeTabCount: workspace.composeTabsDroppedDuringDecode
        )

        if let keyAfterRead = try? metadataKey(for: fileURL),
           keyAfterRead == keyBeforeRead
        {
            lock.lock()
            cachedWorkspacesByKey[keyBeforeRead] = workspace
            lock.unlock()
        }

        return WorkspaceFileCachedLoadResult(
            workspace: workspace,
            cacheHit: false,
            composeTabsNormalized: normalizationRequiresSave,
            cacheKey: keyBeforeRead
        )
    }

    static func decodeWorkspace(
        documentBytes: Data
    ) throws -> (workspace: WorkspaceModel, normalizationRequiresSave: Bool) {
        let digest = Data(SHA256.hash(data: documentBytes))
            .map { String(format: "%02x", $0) }
            .joined()
        if let cached = shared.cachedDecode(for: digest) {
            return cached
        }
        // The decode is only memoizable when it is a pure function of the
        // bytes: custom decoders and normalization synthesize UUID()/Date()
        // fallbacks for missing fields, and those results must stay
        // per-document (identical bytes at two files must keep independent
        // synthesized identities).
        let recorder = WorkspaceDecodeSynthesis.Recorder()
        let decoded = try WorkspaceDecodeSynthesis.$recorder.withValue(recorder) {
            var workspace = try JSONDecoder().decode(WorkspaceModel.self, from: documentBytes)
            let decodedRequiresSave = workspace.normalizationRequiresSave
            let normalized = workspace.normalizeComposeTabInvariants()
            let normalizationRequiresSave = decodedRequiresSave
                || normalized || workspace.normalizationRequiresSave
            workspace.normalizationRequiresSave = normalizationRequiresSave
            return (
                workspace: workspace,
                normalizationRequiresSave: normalizationRequiresSave
            )
        }
        if !recorder.occurred {
            shared.storeDecoded(
                decoded.workspace,
                normalizationRequiresSave: decoded.normalizationRequiresSave,
                digest: digest,
                inputByteCount: documentBytes.count
            )
        }
        return (decoded.workspace, decoded.normalizationRequiresSave)
    }

    private func cachedDecode(
        for digest: String
    ) -> (workspace: WorkspaceModel, normalizationRequiresSave: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        guard let hit = cachedDecodesByDigest[digest] else {
            decodeCacheMisses += 1
            return nil
        }
        decodeCacheHits += 1
        decodeOrder.removeAll { $0 == digest }
        decodeOrder.append(digest)
        return (hit.workspace, hit.normalizationRequiresSave)
    }

    private func storeDecoded(
        _ workspace: WorkspaceModel,
        normalizationRequiresSave: Bool,
        digest: String,
        inputByteCount: Int
    ) {
        lock.lock()
        defer { lock.unlock() }
        // A single document larger than the byte budget is never cached —
        // eviction could not bound memory for it anyway.
        guard inputByteCount <= decodeCacheByteLimit else { return }
        if let existing = cachedDecodesByDigest[digest] {
            cachedDecodeInputBytes -= existing.inputByteCount
            decodeOrder.removeAll { $0 == digest }
        }
        cachedDecodesByDigest[digest] = DigestCachedDecode(
            workspace: workspace,
            normalizationRequiresSave: normalizationRequiresSave,
            inputByteCount: inputByteCount
        )
        decodeOrder.append(digest)
        cachedDecodeInputBytes += inputByteCount
        while cachedDecodesByDigest.count > decodeCacheEntryLimit
            || cachedDecodeInputBytes > decodeCacheByteLimit,
            let oldest = decodeOrder.first
        {
            decodeOrder.removeFirst()
            if let evicted = cachedDecodesByDigest.removeValue(forKey: oldest) {
                cachedDecodeInputBytes -= evicted.inputByteCount
            }
        }
    }

    fileprivate func metadataKey(for fileURL: URL) throws -> WorkspaceFileDecodeCacheKey {
        let standardizedURL = fileURL.standardizedFileURL
        let values = try standardizedURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard let fileSize = values.fileSize,
              let modificationDate = values.contentModificationDate
        else {
            throw CocoaError(.fileReadUnknown)
        }
        return WorkspaceFileDecodeCacheKey(
            standardizedPath: standardizedURL.path,
            fileSize: Int64(fileSize),
            modificationDate: modificationDate
        )
    }

    fileprivate func claimNormalizationSave(for key: WorkspaceFileDecodeCacheKey) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !scheduledNormalizationSaveKeys.contains(key) else { return false }
        scheduledNormalizationSaveKeys.insert(key)
        return true
    }

    fileprivate func isNormalizationSaveClaimed(for key: WorkspaceFileDecodeCacheKey) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return scheduledNormalizationSaveKeys.contains(key)
    }

    fileprivate func finishNormalizationSave(for key: WorkspaceFileDecodeCacheKey) {
        lock.lock()
        defer { lock.unlock() }
        scheduledNormalizationSaveKeys.remove(key)
        cachedWorkspacesByKey = cachedWorkspacesByKey.filter { $0.key.standardizedPath != key.standardizedPath }
    }

    func invalidate(url: URL) {
        let standardizedPath = url.standardizedFileURL.path
        lock.lock()
        defer { lock.unlock() }
        cachedWorkspacesByKey = cachedWorkspacesByKey.filter { $0.key.standardizedPath != standardizedPath }
        scheduledNormalizationSaveKeys = scheduledNormalizationSaveKeys.filter { $0.standardizedPath != standardizedPath }
    }

    #if DEBUG
        func removeAllForTesting() {
            lock.lock()
            defer { lock.unlock() }
            cachedWorkspacesByKey.removeAll()
            scheduledNormalizationSaveKeys.removeAll()
            cachedDecodesByDigest.removeAll()
            decodeOrder.removeAll()
            cachedDecodeInputBytes = 0
            decodeCacheHits = 0
            decodeCacheMisses = 0
        }

        func digestDecodeStatsForTesting() -> (
            entries: Int, orderCount: Int, inputBytes: Int, hits: Int, misses: Int
        ) {
            lock.lock()
            defer { lock.unlock() }
            return (
                cachedDecodesByDigest.count,
                decodeOrder.count,
                cachedDecodeInputBytes,
                decodeCacheHits,
                decodeCacheMisses
            )
        }

        func setDecodeCacheLimitsForTesting(maxEntries: Int, maxInputBytes: Int) {
            lock.lock()
            defer { lock.unlock() }
            decodeCacheEntryLimit = maxEntries
            decodeCacheByteLimit = maxInputBytes
        }

        func decodeCacheLimitsForTesting() -> (maxEntries: Int, maxInputBytes: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (decodeCacheEntryLimit, decodeCacheByteLimit)
        }

        /// Exercises the existing-key replacement path in `storeDecoded`
        /// deterministically — concurrent cold misses in production can store
        /// the same digest twice, and the accounting must charge it once.
        func storeDecodedForTesting(
            workspace: WorkspaceModel,
            normalizationRequiresSave: Bool,
            digest: String,
            inputByteCount: Int
        ) {
            storeDecoded(
                workspace,
                normalizationRequiresSave: normalizationRequiresSave,
                digest: digest,
                inputByteCount: inputByteCount
            )
        }
    #endif
}

/// Minimal info we keep in the index for each workspace
/// so we can load their details individually from disk.
struct WorkspaceIndexEntry: Codable {
    let id: UUID
    var name: String
    var customStoragePath: URL?
    var isSystemWorkspace: Bool
    var isHiddenInMenus: Bool
}

enum WorkspaceOpenBehavior {
    case addToActiveOrCreateNew
    case createNewWorkspace
    case addToActiveOnly
}

enum PersistentFolderOpenProvenance: Equatable {
    case reused
    case created
}

/// Captured before resolution can publish metadata without hydrating the active file tree.
struct FolderOpenActivationState {
    let workspaceID: UUID?
    let declaredRoots: WorkspaceRootSetKey
    let loadedRoots: WorkspaceRootSetKey

    func contains(_ expectedRoot: WorkspaceRootSetKey) -> Bool {
        guard !expectedRoot.isEmpty else { return false }
        return declaredRoots.normalizedPaths.contains { WorkspaceRootSetKey(paths: [$0]) == expectedRoot }
            && loadedRoots.normalizedPaths.contains { WorkspaceRootSetKey(paths: [$0]) == expectedRoot }
    }
}

enum FolderOpenActivationPolicy {
    case interactiveReuse
    case interactiveCreate
    case appCommand
}

struct PersistentFolderOpenResolutionDetails {
    let workspace: WorkspaceModel
    let provenance: PersistentFolderOpenProvenance
    let operationID: UUID
    let creationCommitted: Bool
    let activationState: FolderOpenActivationState
}

/// Compatibility shape retained until WindowState adopts `PersistentFolderOpenResolutionDetails`.
enum PersistentFolderOpenResolution {
    case reused(WorkspaceModel)
    case created(WorkspaceModel)

    var workspace: WorkspaceModel {
        switch self {
        case let .reused(workspace), let .created(workspace):
            workspace
        }
    }
}

@MainActor
final class PendingPersistentWorkspaceCreation {
    let workspace: WorkspaceModel
    var workspaceID: UUID {
        workspace.id
    }

    let operationID: UUID
    private let creationTask: Task<DomainCommandOutcome, Error>
    private var joinWaiters: [UUID: CheckedContinuation<DomainCommandOutcome, Error>] = [:]

    fileprivate init(
        workspace: WorkspaceModel,
        operationID: UUID,
        creationTask: Task<DomainCommandOutcome, Error>
    ) {
        self.workspace = workspace
        self.operationID = operationID
        self.creationTask = creationTask
    }

    func join() async throws -> DomainCommandOutcome {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                joinWaiters[waiterID] = continuation
                let task = creationTask
                Task { @MainActor [self, task] in
                    do {
                        try await finishJoin(waiterID, result: .success(task.value))
                    } catch {
                        finishJoin(waiterID, result: .failure(error))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelJoin(waiterID)
            }
        }
    }

    /// The retained task, not a later catalog/local-model lookup, is the creation receipt.
    func publishedWorkspace() async throws -> WorkspaceModel {
        let outcome = try await join()
        guard WorkspaceManagerViewModel.isSuccessfulDomainOutcome(outcome) else {
            throw DomainWorkspaceAuthorityOperationError(outcome: outcome)
        }
        guard outcome.operationID == operationID,
              outcome.workspace?.document.workspaceID == workspaceID
        else {
            throw PersistentWorkspaceCreationError.unexpectedOutcome(workspaceID, operationID)
        }
        try Task.checkCancellation()
        return workspace
    }

    private func finishJoin(
        _ waiterID: UUID,
        result: Result<DomainCommandOutcome, Error>
    ) {
        guard let continuation = joinWaiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(with: result)
    }

    private func cancelJoin(_ waiterID: UUID) {
        guard let continuation = joinWaiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(throwing: CancellationError())
    }
}

@MainActor
final class PendingPersistentWorkspacePublication: Equatable {
    nonisolated let workspaceID: UUID
    let expectedRoot: WorkspaceRootSetKey
    nonisolated let operationID: UUID
    private nonisolated let normalizedExpectedRootPaths: [String]
    private let creation: PendingPersistentWorkspaceCreation

    fileprivate init(
        expectedRoot: WorkspaceRootSetKey,
        creation: PendingPersistentWorkspaceCreation
    ) {
        workspaceID = creation.workspaceID
        self.expectedRoot = expectedRoot
        operationID = creation.operationID
        normalizedExpectedRootPaths = expectedRoot.normalizedPaths
        self.creation = creation
    }

    nonisolated static func == (
        lhs: PendingPersistentWorkspacePublication,
        rhs: PendingPersistentWorkspacePublication
    ) -> Bool {
        lhs.workspaceID == rhs.workspaceID
            && lhs.normalizedExpectedRootPaths == rhs.normalizedExpectedRootPaths
            && lhs.operationID == rhs.operationID
    }

    func join() async throws -> DomainCommandOutcome {
        try await creation.join()
    }
}

private enum PersistentWorkspaceCreationError: LocalizedError {
    case authorityUnavailable
    case missingHandle(UUID)
    case unexpectedOutcome(UUID, UUID)

    var errorDescription: String? {
        switch self {
        case .authorityUnavailable:
            "Persistent workspace creation authority is unavailable."
        case let .missingHandle(workspaceID):
            "Workspace \(workspaceID) has no expected authority creation handle."
        case let .unexpectedOutcome(workspaceID, operationID):
            "Workspace \(workspaceID) creation operation \(operationID) returned an unexpected authority identity."
        }
    }
}

enum PersistentFolderOpenError: LocalizedError {
    case invalidFolder
    case authoritySnapshotUnavailable
    case authorityConflictUnresolved

    var errorDescription: String? {
        switch self {
        case .invalidFolder:
            "The selected folder is unavailable."
        case .authoritySnapshotUnavailable:
            "The workspace authority snapshot could not be decoded."
        case .authorityConflictUnresolved:
            "The workspace catalog changed before the folder could be opened."
        }
    }
}

struct WorkspaceMenuQuery {
    var includeSystem: Bool = false
    var includeHidden: Bool = false
    var includeTemporary: Bool = false
    var sortMostRecentFirst: Bool = true
}

struct DomainWorkspaceAuthorityIssue: Equatable, Identifiable {
    enum Kind: String, Equatable {
        case externalConflict
        case degradedReadOnly
        case removed
        case commandFailure
        case projectionFailure
    }

    let id: UUID
    let workspaceID: UUID?
    let operation: String
    let kind: Kind
    let reason: String?
    let diagnostic: String?

    init(
        id: UUID = UUID(),
        workspaceID: UUID?,
        operation: String,
        kind: Kind,
        reason: String? = nil,
        diagnostic: String? = nil
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.operation = operation
        self.kind = kind
        self.reason = reason
        self.diagnostic = diagnostic
    }

    var stableCode: String {
        switch kind {
        case .externalConflict: "workspace_external_conflict"
        case .degradedReadOnly: "workspace_read_only_degraded"
        case .removed: "workspace_unavailable"
        case .commandFailure: "workspace_authority_command_failed"
        case .projectionFailure: "workspace_authority_projection_failed"
        }
    }

    var message: String {
        switch kind {
        case .externalConflict:
            "Workspace authority reconciliation did not complete."
        case .degradedReadOnly:
            "This workspace is read-only until its persistence problem is resolved."
        case .removed:
            "This workspace is no longer available."
        case .commandFailure, .projectionFailure:
            diagnostic ?? reason ?? "The workspace authority operation failed."
        }
    }

    var recoveryInstruction: String {
        switch kind {
        case .externalConflict:
            "Refresh workspace authority and retry."
        case .degradedReadOnly:
            "Retry the workspace authority refresh after correcting the persistence problem."
        case .removed:
            "Select or open another workspace, then retry."
        case .commandFailure, .projectionFailure:
            "Retry after the workspace authority error is resolved."
        }
    }

    var agentAdmissionMessage: String {
        let preciseReason = reason ?? diagnostic ?? kind.rawValue
        return "[\(stableCode)] agent_run.start blocked: \(preciseReason). \(recoveryInstruction)"
    }
}

struct DomainWorkspaceAuthorityOperationError: LocalizedError {
    let outcome: DomainCommandOutcome
    let workingCommitted: Bool

    init(outcome: DomainCommandOutcome, workingCommitted: Bool = false) {
        self.outcome = outcome
        self.workingCommitted = workingCommitted
    }

    var errorDescription: String? {
        let code = outcome.errorCode?.rawValue ?? "workspace_authority_command_failed"
        let diagnostic = outcome.diagnostic ?? outcome.disposition.rawValue
        return "[\(code)] \(diagnostic)."
    }
}

/// Resumes one continuation exactly once with whichever of completion or cancellation comes first,
/// including a cancellation that arrives before the continuation is installed.
private final class OwnSaveWaitGate: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Void, Error>?
        var pending: Result<Void, Error>?
        var finished = false
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func install(_ continuation: CheckedContinuation<Void, Error>) {
        let pending: Result<Void, Error>? = state.withLockUnchecked { state in
            guard !state.finished else { return nil }
            guard let pending = state.pending else {
                state.continuation = continuation
                return nil
            }
            state.finished = true
            return pending
        }
        if let pending {
            continuation.resume(with: pending)
        }
    }

    func resume(with result: Result<Void, Error>) {
        let continuation: CheckedContinuation<Void, Error>? = state.withLockUnchecked { state in
            guard !state.finished else { return nil }
            guard let continuation = state.continuation else {
                if state.pending == nil {
                    state.pending = result
                }
                return nil
            }
            state.finished = true
            state.continuation = nil
            return continuation
        }
        continuation?.resume(with: result)
    }
}

private enum WorkspaceDirectWriteError: LocalizedError {
    case domainAuthorityRequired
    case ephemeralWorkspace
    case workspaceUnavailable

    var errorDescription: String? {
        switch self {
        case .domainAuthorityRequired:
            "Runtime-owned workspaces must be written through the domain workspace authority."
        case .ephemeralWorkspace:
            "Ephemeral workspaces cannot be persisted."
        case .workspaceUnavailable:
            "The workspace is no longer available for persistence."
        }
    }
}

enum WorkspaceOpenError: LocalizedError {
    case noActiveWorkspace
    case activationCancelled(
        workspaceID: UUID,
        creationCommitted: Bool,
        reason: String
    )
    case activationBlocked(
        workspaceID: UUID,
        creationCommitted: Bool,
        reason: String
    )

    var creationCommitted: Bool {
        switch self {
        case .noActiveWorkspace:
            false
        case let .activationCancelled(_, creationCommitted, _),
             let .activationBlocked(_, creationCommitted, _):
            creationCommitted
        }
    }

    var errorDescription: String? {
        switch self {
        case .noActiveWorkspace:
            "No active workspace. Open or create a workspace first."
        case let .activationCancelled(_, creationCommitted, reason):
            creationCommitted
                ? "The workspace was created, but activation was cancelled: \(reason)"
                : "Workspace activation was cancelled: \(reason)"
        case let .activationBlocked(_, creationCommitted, reason):
            creationCommitted
                ? "The workspace was created, but activation was blocked: \(reason)"
                : "Workspace activation was blocked: \(reason)"
        }
    }
}

struct WorkspacePersistenceRejection: Equatable {
    let reason: String
    let category: WorkspacePersistenceFailureCategory
    let domainDiagnostic: String?
    let domainErrorCode: DomainCommandErrorCode?
    let workingCommitted: Bool

    init(
        reason: String,
        category: WorkspacePersistenceFailureCategory,
        domainDiagnostic: String? = nil,
        domainErrorCode: DomainCommandErrorCode? = nil,
        workingCommitted: Bool = false
    ) {
        self.reason = reason
        self.category = category
        self.domainDiagnostic = domainDiagnostic
        self.domainErrorCode = domainErrorCode
        self.workingCommitted = workingCommitted
    }
}

enum WorkspacePersistenceOutcome: Equatable {
    case persisted(workspaceID: UUID, stateVersion: Int)
    case notRequired(workspaceID: UUID)
    case rejected(WorkspacePersistenceRejection)

    static func rejected(reason: String) -> Self {
        .rejected(WorkspacePersistenceRejection(
            reason: reason,
            category: WorkspacePersistenceFailureCategory.classify(reason: reason)
        ))
    }

    static func rejected(
        reason: String,
        category: WorkspacePersistenceFailureCategory,
        domainDiagnostic: String? = nil,
        domainErrorCode: DomainCommandErrorCode? = nil,
        workingCommitted: Bool = false
    ) -> Self {
        .rejected(WorkspacePersistenceRejection(
            reason: reason,
            category: category,
            domainDiagnostic: domainDiagnostic,
            domainErrorCode: domainErrorCode,
            workingCommitted: workingCommitted
        ))
    }

    var workspaceID: UUID? {
        switch self {
        case let .persisted(workspaceID, _), let .notRequired(workspaceID):
            workspaceID
        case .rejected:
            nil
        }
    }

    var acceptedForLifecycleAdmission: Bool {
        switch self {
        case .persisted, .notRequired:
            true
        case .rejected:
            false
        }
    }

    var diagnosticCategory: String {
        switch self {
        case .persisted:
            "persisted"
        case .notRequired:
            "not_required"
        case let .rejected(rejection):
            rejection.reason
        }
    }

    var normalizedFailureCategory: WorkspacePersistenceFailureCategory? {
        guard case let .rejected(rejection) = self else { return nil }
        return rejection.category
    }

    var domainDiagnostic: String? {
        guard case let .rejected(rejection) = self else { return nil }
        return rejection.domainDiagnostic
    }

    var domainErrorCode: DomainCommandErrorCode? {
        guard case let .rejected(rejection) = self else { return nil }
        return rejection.domainErrorCode
    }

    var workingCommitted: Bool {
        guard case let .rejected(rejection) = self else { return false }
        return rejection.workingCommitted
    }
}

enum AgentAdmissionCanonicalRefreshError: LocalizedError, Equatable {
    case duplicateTabID(UUID)

    var errorDescription: String? {
        switch self {
        case let .duplicateTabID(tabID):
            "Canonical workspace state contains duplicate tab ID '\(tabID.uuidString)'."
        }
    }
}

private struct WorkspaceTabIdentityEnvelope: Decodable {
    let composeTabs: [ComposeTabState]
    let stashedTabs: [StashedTab]

    private enum CodingKeys: String, CodingKey {
        case composeTabs
        case stashedTabs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        composeTabs = try container.decodeIfPresent([ComposeTabState].self, forKey: .composeTabs) ?? []
        stashedTabs = try container.decodeIfPresent([StashedTab].self, forKey: .stashedTabs) ?? []
    }
}

#if DEBUG
    private struct DomainWorkspaceSnapshotEncoding: Encodable {
        let document: DomainWorkspaceDocument
        let revisions: DomainRevisionState
        let health: DomainAuthorityHealth
        let contexts: [DomainContextSnapshot]
    }
#endif

enum WorkspacePersistenceFailureCategory: String, CaseIterable, Equatable {
    case localSavePreparationRetryExhausted = "local_save_retry_exhausted"
    case authorityRevisionConflict = "authority_revision_conflict"
    case authorityExternalConflict = "authority_external_conflict"
    case authorityReadOnly = "workspace_not_writable"
    case lockTimedOut = "lock_timed_out"
    case cancelled
    case persistenceFailure = "persistence_failure"
    case workspaceChanged = "workspace_changed"
    case durabilityUncertain = "durability_uncertain"
    case unrecoverableDocument = "unrecoverable_document"
    /// The save would discard workspace bytes whose recovery backup could not be made durable
    /// (#335). Never retried automatically; a later save or the user's Retry tries again.
    case recoveryBackupBlocked = "recovery_backup_blocked"

    var isRetryableAgentAdmissionRecoveryFailure: Bool {
        switch self {
        case .localSavePreparationRetryExhausted, .authorityRevisionConflict,
             .lockTimedOut, .cancelled, .persistenceFailure, .durabilityUncertain:
            true
        case .authorityExternalConflict, .authorityReadOnly, .workspaceChanged,
             .unrecoverableDocument, .recoveryBackupBlocked:
            false
        }
    }

    static func classify(reason: String) -> Self {
        if let exact = Self(rawValue: reason) {
            return exact
        }
        return switch reason {
        case "active_workspace_unavailable",
             "workspace_changed_before_capture",
             "workspace_changed_after_capture",
             "workspace_changed_after_save",
             "workspace_unavailable":
            .workspaceChanged
        case "workspace_save_failed":
            .persistenceFailure
        default:
            .persistenceFailure
        }
    }

    static func classify(domainErrorCode: DomainCommandErrorCode?) -> Self {
        switch domainErrorCode {
        case .stateConflict:
            .authorityRevisionConflict
        case .workspaceExternalConflict:
            .authorityExternalConflict
        case .runtimeReadOnlyDegraded, .workspaceReadOnlyDegraded:
            .authorityReadOnly
        case .lockTimedOut:
            .lockTimedOut
        case .cancelled:
            .cancelled
        case .workspaceUnavailable:
            .workspaceChanged
        case .recoveryBackupRequired:
            .recoveryBackupBlocked
        case .invalidDocument, .operationIDCollision, .persistenceFailure,
             .protectedAgentIdentityConflict, nil:
            .persistenceFailure
        }
    }
}

private struct WorkspacePersistenceFailure: Error, Equatable {
    let category: WorkspacePersistenceFailureCategory
    let domainErrorCode: DomainCommandErrorCode?
    let domainDiagnostic: String?
    let authorityStarted: Bool
    let acceptedOutcomeApplied: Bool

    init(
        category: WorkspacePersistenceFailureCategory,
        domainErrorCode: DomainCommandErrorCode? = nil,
        domainDiagnostic: String? = nil,
        authorityStarted: Bool = false,
        acceptedOutcomeApplied: Bool = false
    ) {
        self.category = category
        self.domainErrorCode = domainErrorCode
        self.domainDiagnostic = domainDiagnostic
        self.authorityStarted = authorityStarted
        self.acceptedOutcomeApplied = acceptedOutcomeApplied
    }

    init(outcome: DomainCommandOutcome, workingCommitted: Bool = false) {
        category = WorkspacePersistenceFailureCategory.classify(
            domainErrorCode: outcome.errorCode
        )
        domainErrorCode = outcome.errorCode
        domainDiagnostic = outcome.diagnostic
        authorityStarted = true
        acceptedOutcomeApplied = workingCommitted
    }

    var publicReason: String {
        switch category {
        case .authorityReadOnly:
            WorkspacePersistenceFailureCategory.authorityReadOnly.rawValue
        default:
            "workspace_save_failed"
        }
    }
}

private enum InitialDefaultSelectionError: LocalizedError {
    case nonSystemCandidate(workspaceID: UUID)

    var errorDescription: String? {
        switch self {
        case .nonSystemCandidate:
            "The workspace named \"Default\" is not a System workspace, so it was not activated automatically."
        }
    }
}

private enum WorkspaceSavePreparationDecision: Equatable {
    case current
    case retry(nextRemainingCount: Int)
    case exhausted
}

private func workspaceSavePreparationDecision(
    capturedStateVersion: Int,
    latestStateVersion: Int,
    remainingRetryCount: Int
) -> WorkspaceSavePreparationDecision {
    guard latestStateVersion != capturedStateVersion else { return .current }
    guard remainingRetryCount > 0 else { return .exhausted }
    return .retry(nextRemainingCount: remainingRetryCount - 1)
}

struct WorkspaceChooserFailure: Equatable {
    enum Kind: Equatable {
        case notBootstrapped
        case authorityUnavailable(DomainAuthorityHealth)
        case unavailableMembers(Set<UUID>)
        /// Diagnostic for logs/tests only; never rendered.
        case modelProjection(String)
        case catalogChangedDuringRefresh
    }

    /// Stable across equivalent reports so identity churn does not republish equal content.
    let id: UUID
    let kind: Kind
    let publicationSequence: UInt64
    let catalogRevision: UInt64
    /// Report version of the latest equivalent report; clearance must match the version.
    var reportVersion: UInt64 = 0
    /// Actual (possibly deduplicated) legacy projection issue published for this report.
    var legacyIssue: DomainProjectionIssueWitness?
    var recovery: WorkspaceChooserRecovery = .idle
}

/// A `.projectionFailure` issue as it stood: ID plus the report generation, which advances on every
/// report even when the issue publisher deduplicates content and keeps the existing ID.
struct DomainProjectionIssueWitness: Equatable {
    let issueID: UUID
    let reportGeneration: UInt64
}

/// Captured before an attempt's first await. Orders its success/failure (sequence, then generation)
/// and scopes what it may clear to the failure and projection issue that existed when it began.
struct DomainCatalogAttempt: Equatable {
    struct FailureWitness: Equatable {
        let id: UUID
        let reportVersion: UInt64
    }

    let generation: UInt64
    let failureWitness: FailureWitness?
    let projectionIssueWitness: DomainProjectionIssueWitness?
    /// Health observations are ordered independently of document/catalog revisions. Captured
    /// before the authority read, so every full/metadata application shares the same fence.
    let authorityHealthGeneration: UInt64
}

enum WorkspaceChooserRecovery: Equatable {
    case idle
    case retrying(UUID)

    var isRetrying: Bool {
        if case .retrying = self { return true }
        return false
    }
}

/// Chooser completeness of an accepted reconciliation. Only `.complete` certifies ordinary readiness.
enum DomainCatalogCompleteness: Equatable {
    case complete
    case incomplete(WorkspaceChooserFailure)

    var failure: WorkspaceChooserFailure? {
        if case let .incomplete(failure) = self { failure } else { nil }
    }
}

enum DomainCatalogProjection {
    case full([WorkspaceModel])
    /// Valid only against the manager's current accepted reconciliation generation.
    case metadata(baselineGeneration: UInt64)
}

/// Bridge callers take canonical roots from snapshot metadata; manager reload/cleanup callers keep
/// their freshly decoded models' roots, matching their pre-#1142 behavior.
enum DomainCatalogRootMapPolicy {
    case snapshotMetadata
    case decodedModels
}

/// Proof that the manager accepted a reconciliation; completeness is a separate fact.
struct DomainCatalogApplicationReceipt: Equatable {
    enum Kind: Equatable {
        case full
        case metadata
    }

    let kind: Kind
    let publicationSequence: UInt64
    let catalogRevision: UInt64
    let reconciliationGeneration: UInt64
    let completeness: DomainCatalogCompleteness
}

enum DomainCatalogRejection: Equatable {
    case closing
    case cancelled
    case stalePublication
    case staleCatalogRevision
    case reentrant
    /// An older attempt resolving after a newer one at the same (or a later) sequence.
    case superseded
    case fullProjectionRequired
    case invalidCatalog(String)
}

enum DomainCatalogApplicationResult: Equatable {
    case accepted(DomainCatalogApplicationReceipt)
    case rejected(DomainCatalogRejection)

    var receipt: DomainCatalogApplicationReceipt? {
        if case let .accepted(receipt) = self { receipt } else { nil }
    }

    var rejection: DomainCatalogRejection? {
        if case let .rejected(reason) = self { reason } else { nil }
    }
}

/// The main WorkspaceManager, refactored to store each WorkspaceModel
/// in its own folder + workspace.json, and maintain an index file for all known workspaces.
@MainActor
class WorkspaceManagerViewModel: ObservableObject {
    let restorePerfRecorder: any WorkspaceRestorePerfRecording
    private let workspaceSaveTracer: WorkspaceSaveTracer

    private static let logger = Logger(subsystem: "com.repoprompt.workspace", category: "WorkspaceSwitch")
    private static let agentAdmissionLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "RepoPrompt",
        category: "AgentAdmissionPersistence"
    )

    @Published var workspaces: [WorkspaceModel] = [] {
        willSet {
            beginWorkspacePublication(newValue)
        }
        didSet {
            finishWorkspacePublication(previous: oldValue)
        }
    }

    private func rebuildSessionCarrierIndexes() {
        // Workspace IDs should be unique, but a corrupted index or
        // migration bug must not SIGTRAP every workspace assignment.
        // Last-wins matches the array-order lookup semantics below.
        workspaceIndexMap = Dictionary(
            workspaces.enumerated().map { ($1.id, $0) },
            uniquingKeysWith: { _, last in last }
        )
        // Derived only on mutation; exact model-routing reads never sweep or repair state.
        // An ambiguous workspace or tab is deliberately unresolvable, not last-wins.
        modelRoutingTabIndexes = Dictionary(
            workspaces.map { workspace in
                (workspace.id, Dictionary(
                    workspace.composeTabs.enumerated().map { index, tab in
                        #if DEBUG
                            test_sessionCarrierIndexMaintenanceRowsVisited += 1
                        #endif
                        return (tab.id, index)
                    },
                    uniquingKeysWith: { _, _ in -1 }
                ))
            },
            uniquingKeysWith: { _, _ in [:] }
        )
        // Lifecycle lookup has different duplicate semantics from model routing: preserve the
        // first exact tab/session match in array order, including across duplicate workspace IDs.
        // These positions are derived alongside the routing indexes, never a second authority.
        lifecycleBindingPositions.removeAll(keepingCapacity: true)
        lifecycleSessionPositions.removeAll(keepingCapacity: true)
        for (workspaceIndex, workspace) in workspaces.enumerated() where workspace.consolidatedIntoWorkspaceID == nil {
            for (tabIndex, tab) in workspace.composeTabs.enumerated() {
                #if DEBUG
                    test_sessionCarrierIndexMaintenanceRowsVisited += 1
                #endif
                guard let sessionID = tab.activeAgentSessionID else { continue }
                lifecycleSessionPositions[workspace.id, default: [:]][sessionID, default: []].append((workspaceIndex, tabIndex))
                let key = LifecycleBindingKey(tabID: tab.id, sessionID: sessionID)
                if lifecycleBindingPositions[key] == nil {
                    lifecycleBindingPositions[key] = (workspaceIndex, tabIndex)
                }
            }
        }
        sessionCarrierPositionsByTabID.removeAll(keepingCapacity: true)
        sessionCarrierPositionsBySessionID.removeAll(keepingCapacity: true)
        for (workspaceIndex, workspace) in workspaces.enumerated() where workspace.consolidatedIntoWorkspaceID == nil {
            for (tabIndex, tab) in workspace.composeTabs.enumerated() {
                indexSessionCarrier(tab, position: .init(workspace: workspaceIndex, tab: tabIndex, isStashed: false))
            }
            for (tabIndex, stash) in workspace.stashedTabs.enumerated() {
                indexSessionCarrier(stash.tab, position: .init(workspace: workspaceIndex, tab: tabIndex, isStashed: true))
            }
        }
        #if DEBUG
            test_sessionCarrierIndexRebuildCount += 1
        #endif
    }

    /// The chooser's coherent rows (#1142). Authority-backed managers start loading; constructor
    /// rows are internal only until an accepted catalog reconciliation publishes.
    @WorkspaceChooserPublication private(set) var workspaceChooserPresentation: WorkspaceChooserPresentation = .loading

    /// Installed by composition with weak Bridge captures; the manager owns no refresh task.
    private var domainCatalogRefreshRequest: ((_ isRetry: Bool) -> Void)?
    private var domainCatalogRefreshCancellation: (() -> Void)?
    private var domainCatalogRefreshAwaiter: (() async -> Bool)?

    func installDomainCatalogRefresh(
        request: @escaping (_ isRetry: Bool) -> Void,
        cancel: @escaping () -> Void,
        awaitRefresh: (() async -> Bool)? = nil
    ) {
        domainCatalogRefreshRequest = request
        domainCatalogRefreshCancellation = cancel
        domainCatalogRefreshAwaiter = awaitRefresh
    }

    /// The chooser's Retry: delegates to the Bridge's sole refresh task (`reloadExternalChanges`).
    func retryWorkspaceChooser() {
        guard !isPreparingForWindowClose, workspaceChooserPresentation.failure != nil else { return }
        refreshWorkspaceOpeningAvailability()
        domainCatalogRefreshRequest?(true)
    }

    #if DEBUG
        private var workspaceChooserConsumptionHandlerForTesting: ((WorkspaceChooserConsumption) -> Void)?

        func setWorkspaceChooserConsumptionHandlerForTesting(_ handler: ((WorkspaceChooserConsumption) -> Void)?) {
            precondition(
                workspaceChooserConsumptionHandlerForTesting == nil || handler == nil,
                "Workspace chooser consumption supports only one test recorder"
            )
            workspaceChooserConsumptionHandlerForTesting = handler
        }

        func didConsumeWorkspaceChooserForTesting(_ value: WorkspaceChooserConsumption) {
            workspaceChooserConsumptionHandlerForTesting?(value)
        }
    #endif

    private var agentCreatorNameSource: [UUID: AgentSessionCreatorNames.Source] = [:]

    private func refreshAgentCreatorNameSource() {
        let sources = Dictionary(
            (activeWorkspace?.composeTabs ?? []).compactMap { tab -> (UUID, AgentSessionCreatorNames.Source)? in
                guard let workspaceID = activeWorkspaceID, let sessionID = tab.activeAgentSessionID else { return nil }
                return (tab.id, .init(workspaceID: workspaceID, sessionID: sessionID, name: tab.name))
            },
            uniquingKeysWith: { first, _ in first }
        )
        guard sources != agentCreatorNameSource else { return }
        let oldIdentities = agentCreatorNameSource.mapValues { [$0.workspaceID, $0.sessionID] }
        let newIdentities = sources.mapValues { [$0.workspaceID, $0.sessionID] }
        agentCreatorNameSource = sources
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.noteCreatorNameSourceChanged(windowID: promptViewModel.windowID, sources: sources)
        if oldIdentities != newIdentities {
            bridge.noteTopologyMayHaveChanged()
        }
    }

    private func refreshAgentCreatorNames(workspaceID: UUID, tabIDs: Set<UUID>) {
        guard activeWorkspaceID == workspaceID else { return }
        var changed = false
        for tabID in tabIDs {
            guard let tab = modelRoutingTab(workspaceID: workspaceID, tabID: tabID),
                  let sessionID = tab.activeAgentSessionID else { continue }
            let source = AgentSessionCreatorNames.Source(workspaceID: workspaceID, sessionID: sessionID, name: tab.name)
            if agentCreatorNameSource[tabID] != source {
                agentCreatorNameSource[tabID] = source
                changed = true
            }
        }
        if changed {
            AgentSessionLinkRuntimeBridge.shared.noteCreatorNameSourceChanged(
                windowID: promptViewModel.windowID, sources: agentCreatorNameSource
            )
        }
    }

    private struct SessionCarrierPosition: Hashable {
        let workspace: Int
        let tab: Int
        let isStashed: Bool
    }

    struct SessionCarrier {
        let workspaceID: UUID
        let tab: ComposeTabState
        let stashedTabID: UUID?
    }

    private var sessionCarrierPositionsByTabID: [UUID: [SessionCarrierPosition]] = [:]
    private var sessionCarrierPositionsBySessionID: [UUID: [SessionCarrierPosition]] = [:]
    private var composeTabPresentationPublication: (workspaceID: UUID, tabIDs: Set<UUID>)?

    private enum WorkspacePublicationKind {
        case presentation(tabIDs: Set<UUID>)
        case carriers
    }

    private struct WorkspacePublication {
        let kind: WorkspacePublicationKind
        let index: Int
        let count: Int
        let previous: WorkspaceModel
        let replacement: WorkspaceModel
    }

    private struct WorkspacePublicationFrame {
        let serial: UInt64
        let publication: WorkspacePublication?
    }

    private var composeTabCarrierPublication: WorkspacePublication?
    private var workspacePublicationSerial: UInt64 = 0
    private var workspacePublicationFrames: [WorkspacePublicationFrame] = []

    #if DEBUG
        var test_sessionCarrierRowsVisited = 0
        var test_sessionCarrierIndexRebuildCount = 0
        /// Actual carrier/position visits in each pass of full rebuilds and structural delta updates.
        var test_sessionCarrierIndexMaintenanceRowsVisited = 0
    #endif

    private func beginWorkspacePublication(_ next: [WorkspaceModel]) {
        workspacePublicationSerial &+= 1
        let presentation = composeTabPresentationPublication
        let carriers = composeTabCarrierPublication
        // willSet runs before the Published setter can notify synchronous subscribers. A nested
        // generic assignment must get its own empty frame, never borrow the outer owner's marker.
        composeTabPresentationPublication = nil
        composeTabCarrierPublication = nil
        let publication: WorkspacePublication? = if let carriers, presentation == nil {
            carriers
        } else if let presentation, carriers == nil,
                  let index = workspaceIndexMap[presentation.workspaceID],
                  workspaces.indices.contains(index), next.indices.contains(index),
                  workspaces.count == next.count,
                  workspaces[index].id == presentation.workspaceID,
                  next[index].id == presentation.workspaceID
        {
            WorkspacePublication(
                kind: .presentation(tabIDs: presentation.tabIDs), index: index, count: next.count,
                previous: workspaces[index], replacement: next[index]
            )
        } else {
            nil
        }
        workspacePublicationFrames.append(.init(serial: workspacePublicationSerial, publication: publication))
    }

    private func finishWorkspacePublication(previous: [WorkspaceModel]) {
        // Pop before any manual observer can re-enter. A newer serial also invalidates an outer
        // owner's proof after an inner setter completed, even when the workspace ID stayed equal.
        let frame = workspacePublicationFrames.popLast()
        guard let frame, frame.serial == workspacePublicationSerial,
              let publication = frame.publication,
              previous.count == publication.count, workspaces.count == publication.count,
              previous.indices.contains(publication.index), workspaces.indices.contains(publication.index),
              previous[publication.index] == publication.previous,
              workspaces[publication.index] == publication.replacement
        else {
            rebuildSessionCarrierIndexes()
            pruneUnpublishedComposeTabEdits()
            refreshSelectionMirrorContextRevision()
            refreshChooserRowsAfterLocalMutation(from: previous)
            refreshAgentCreatorNameSource()
            return
        }
        switch publication.kind {
        case let .presentation(tabIDs):
            if publication.previous.activeComposeTabID != publication.replacement.activeComposeTabID {
                refreshSelectionMirrorContextRevision()
            }
            refreshChooserRowsAfterLocalMutation(from: previous)
            refreshAgentCreatorNames(workspaceID: publication.replacement.id, tabIDs: tabIDs)
        case .carriers:
            replaceSessionCarrierIndexes(publication)
            pruneUnpublishedComposeTabEdits()
            refreshSelectionMirrorContextRevision()
            refreshChooserRowsAfterLocalMutation(from: previous)
            refreshAgentCreatorNameSource()
        }
    }

    /// A nonempty routing map proves workspace-ID uniqueness: generic rebuilds collapse duplicate
    /// workspace IDs to an empty map. Empty workspaces use an ID-only scan, never other tab arrays.
    private func uniqueWorkspaceIndexForCarrierPublication(_ workspaceID: UUID) -> Int? {
        guard let index = workspaceIndexMap[workspaceID], workspaces.indices.contains(index),
              workspaces[index].id == workspaceID else { return nil }
        if let tabs = modelRoutingTabIndexes[workspaceID], !tabs.isEmpty { return index }
        var found = false
        for workspace in workspaces where workspace.id == workspaceID {
            guard !found else { return nil }
            found = true
        }
        return found ? index : nil
    }

    /// Point-in-time current unique carrier workspace. Reacquire after callbacks or awaits;
    /// this model/index pair proves neither operation authority nor durable persistence.
    func composeTabCarrierWorkspace(workspaceID: UUID) -> (index: Int, workspace: WorkspaceModel)? {
        guard let index = uniqueWorkspaceIndexForCarrierPublication(workspaceID) else { return nil }
        return (index, workspaces[index])
    }

    /// Commits one owner's carrier arrays synchronously. Authorization and draft capture remain
    /// with the caller. True means publication was admitted, even if a synchronous observer then
    /// superseded it; durable completion still requires the caller's fresh owner readback.
    @discardableResult
    func replaceComposeTabCarriers(
        workspaceID: UUID, composeTabs: [ComposeTabState], stashedTabs: [StashedTab],
        dateModified: Date? = nil
    ) -> Bool {
        guard let index = uniqueWorkspaceIndexForCarrierPublication(workspaceID) else { return false }
        let previous = workspaces[index]
        var replacement = previous
        replacement.composeTabs = composeTabs
        replacement.stashedTabs = stashedTabs
        if let dateModified { replacement.dateModified = dateModified }
        if replacement == previous { return true }
        composeTabCarrierPublication = WorkspacePublication(
            kind: .carriers, index: index, count: workspaces.count,
            previous: previous, replacement: replacement
        )
        workspaces[index] = replacement
        return true
    }

    /// Selection changes no physical carrier. Preserve the caller's existing optional-ID policy.
    /// As with carrier publication, true acknowledges admission rather than a durable postcondition.
    @discardableResult
    func updateActiveComposeTabSelection(
        workspaceID: UUID, activeComposeTabID: UUID?, dateModified: Date? = nil
    ) -> Bool {
        guard canPresentComposeTab(workspaceID: workspaceID, tabID: activeComposeTabID),
              let index = uniqueWorkspaceIndexForCarrierPublication(workspaceID)
        else { return false }
        if workspaces[index].activeComposeTabID == activeComposeTabID,
           dateModified == nil || workspaces[index].dateModified == dateModified { return true }
        var replacement = workspaces[index]
        replacement.activeComposeTabID = activeComposeTabID
        if let dateModified { replacement.dateModified = dateModified }
        composeTabPresentationPublication = (workspaceID, [])
        workspaces[index] = replacement
        return true
    }

    private func replaceSessionCarrierIndexes(_ publication: WorkspacePublication) {
        let workspaceIndex = publication.index
        let workspaceID = publication.replacement.id
        var tabIDs: Set<UUID> = []
        var sessionIDs: Set<UUID> = []
        var lifecycleKeys: Set<LifecycleBindingKey> = []
        var nextTabPositions: [UUID: [SessionCarrierPosition]] = [:]
        var nextSessionPositions: [UUID: [SessionCarrierPosition]] = [:]
        var nextLifecyclePositions: [UUID: [(workspace: Int, tab: Int)]] = [:]
        var nextRouting: [UUID: Int] = [:]

        for tab in publication.previous.composeTabs {
            #if DEBUG
                test_sessionCarrierIndexMaintenanceRowsVisited += 1
            #endif
            tabIDs.insert(tab.id)
            if let sessionID = tab.activeAgentSessionID {
                sessionIDs.insert(sessionID)
                lifecycleKeys.insert(.init(tabID: tab.id, sessionID: sessionID))
            }
        }
        for stash in publication.previous.stashedTabs {
            #if DEBUG
                test_sessionCarrierIndexMaintenanceRowsVisited += 1
            #endif
            tabIDs.insert(stash.tab.id)
            if let sessionID = stash.tab.activeAgentSessionID { sessionIDs.insert(sessionID) }
        }
        for (tabIndex, tab) in publication.replacement.composeTabs.enumerated() {
            #if DEBUG
                test_sessionCarrierIndexMaintenanceRowsVisited += 1
            #endif
            tabIDs.insert(tab.id)
            let position = SessionCarrierPosition(workspace: workspaceIndex, tab: tabIndex, isStashed: false)
            if publication.replacement.consolidatedIntoWorkspaceID == nil {
                nextTabPositions[tab.id, default: []].append(position)
            }
            nextRouting[tab.id] = nextRouting[tab.id] == nil ? tabIndex : -1
            if let sessionID = tab.activeAgentSessionID {
                sessionIDs.insert(sessionID)
                lifecycleKeys.insert(.init(tabID: tab.id, sessionID: sessionID))
                if publication.replacement.consolidatedIntoWorkspaceID == nil {
                    nextSessionPositions[sessionID, default: []].append(position)
                    nextLifecyclePositions[sessionID, default: []].append((workspaceIndex, tabIndex))
                }
            }
        }
        for (tabIndex, stash) in publication.replacement.stashedTabs.enumerated() {
            #if DEBUG
                test_sessionCarrierIndexMaintenanceRowsVisited += 1
            #endif
            tabIDs.insert(stash.tab.id)
            let position = SessionCarrierPosition(workspace: workspaceIndex, tab: tabIndex, isStashed: true)
            if publication.replacement.consolidatedIntoWorkspaceID == nil {
                nextTabPositions[stash.tab.id, default: []].append(position)
            }
            if let sessionID = stash.tab.activeAgentSessionID {
                sessionIDs.insert(sessionID)
                if publication.replacement.consolidatedIntoWorkspaceID == nil {
                    nextSessionPositions[sessionID, default: []].append(position)
                }
            }
        }
        for tabID in tabIDs {
            var positions = (sessionCarrierPositionsByTabID[tabID] ?? []).filter { position in
                #if DEBUG
                    test_sessionCarrierIndexMaintenanceRowsVisited += 1
                #endif
                return position.workspace != workspaceIndex
            }
            positions.append(contentsOf: nextTabPositions[tabID] ?? [])
            sessionCarrierPositionsByTabID[tabID] = positions.isEmpty ? nil : positions
        }
        for sessionID in sessionIDs {
            var positions = (sessionCarrierPositionsBySessionID[sessionID] ?? []).filter { position in
                #if DEBUG
                    test_sessionCarrierIndexMaintenanceRowsVisited += 1
                #endif
                return position.workspace != workspaceIndex
            }
            positions.append(contentsOf: nextSessionPositions[sessionID] ?? [])
            sessionCarrierPositionsBySessionID[sessionID] = positions.isEmpty ? nil : positions
        }
        modelRoutingTabIndexes[workspaceID] = nextRouting
        lifecycleSessionPositions[workspaceID] = nextLifecyclePositions

        // Updated buckets need not be in physical order. Reduce each touched tab bucket once;
        // reducing separately for each tab/session pair would multiply duplicate-claim work.
        var firstLifecyclePositions: [LifecycleBindingKey: (workspace: Int, tab: Int)] = [:]
        for tabID in Set(lifecycleKeys.map(\.tabID)) {
            for position in sessionCarrierPositionsByTabID[tabID] ?? [] {
                #if DEBUG
                    test_sessionCarrierIndexMaintenanceRowsVisited += 1
                #endif
                guard !position.isStashed, workspaces.indices.contains(position.workspace),
                      workspaces[position.workspace].composeTabs.indices.contains(position.tab)
                else { continue }
                let tab = workspaces[position.workspace].composeTabs[position.tab]
                guard tab.id == tabID, let sessionID = tab.activeAgentSessionID else { continue }
                let key = LifecycleBindingKey(tabID: tabID, sessionID: sessionID)
                guard lifecycleKeys.contains(key) else { continue }
                if let first = firstLifecyclePositions[key],
                   first.workspace < position.workspace
                   || first.workspace == position.workspace && first.tab < position.tab
                {
                    continue
                }
                firstLifecyclePositions[key] = (position.workspace, position.tab)
            }
        }
        for key in lifecycleKeys {
            lifecycleBindingPositions[key] = firstLifecyclePositions[key]
        }
    }

    private func indexSessionCarrier(_ tab: ComposeTabState, position: SessionCarrierPosition) {
        #if DEBUG
            test_sessionCarrierIndexMaintenanceRowsVisited += 1
        #endif
        sessionCarrierPositionsByTabID[tab.id, default: []].append(position)
        if let sessionID = tab.activeAgentSessionID {
            sessionCarrierPositionsBySessionID[sessionID, default: []].append(position)
        }
    }

    private func sessionCarrier(at position: SessionCarrierPosition) -> SessionCarrier? {
        guard workspaces.indices.contains(position.workspace) else { return nil }
        let workspace = workspaces[position.workspace]
        // Consolidation keeps these tabs for recovery, not as a second live binding owner.
        guard workspace.consolidatedIntoWorkspaceID == nil else { return nil }
        #if DEBUG
            test_sessionCarrierRowsVisited += 1
        #endif
        if position.isStashed {
            guard workspace.stashedTabs.indices.contains(position.tab) else { return nil }
            let stash = workspace.stashedTabs[position.tab]
            return SessionCarrier(workspaceID: workspace.id, tab: stash.tab, stashedTabID: stash.id)
        }
        guard workspace.composeTabs.indices.contains(position.tab) else { return nil }
        return SessionCarrier(workspaceID: workspace.id, tab: workspace.composeTabs[position.tab], stashedTabID: nil)
    }

    /// Physical claims from unconsolidated workspaces, preserving duplicates and conflicting
    /// identities. Recovery copies retain their data but confer no binding ownership.
    /// Reads never rebuild the
    /// index; generic model replacement and the identity mutation owner maintain it synchronously.
    func sessionCarriers(
        sessionIDs: Set<UUID>, tabIDs: Set<UUID> = [], excludingSessionIDs: Set<UUID> = []
    ) -> [SessionCarrier] {
        var positions: Set<SessionCarrierPosition> = []
        for id in sessionIDs {
            positions.formUnion(sessionCarrierPositionsBySessionID[id] ?? [])
        }
        for id in tabIDs {
            positions.formUnion(sessionCarrierPositionsByTabID[id] ?? [])
        }
        // A synchronous caller retaining the direct rows can expand their address closure
        // without materializing those same positions again. Competing positions remain included.
        for id in excludingSessionIDs {
            positions.subtract(sessionCarrierPositionsBySessionID[id] ?? [])
        }
        return positions.sorted {
            if $0.workspace != $1.workspace { return $0.workspace < $1.workspace }
            if $0.isStashed != $1.isStashed { return !$0.isStashed }
            return $0.tab < $1.tab
        }.compactMap { sessionCarrier(at: $0) }
    }

    /// Reads every persisted claim touching the requested identities and all competing claims on
    /// their tab IDs. This is the same conflict closure as a full binding census, bounded by targets.
    func sessionBindingCarrierSnapshot(
        sessionIDs: Set<UUID>, additionalTabIDs: Set<UUID>
    ) -> (claims: [UUID: Set<UUID>], composeTabIDs: Set<UUID>) {
        let direct = sessionCarriers(sessionIDs: sessionIDs)
        let tabIDs = additionalTabIDs.union(direct.map(\.tab.id))
        var claims: [UUID: Set<UUID>] = [:]
        var composeTabIDs: Set<UUID> = []
        for carrier in sessionCarriers(sessionIDs: [], tabIDs: tabIDs) {
            if carrier.stashedTabID == nil { composeTabIDs.insert(carrier.tab.id) }
            if let id = carrier.tab.activeAgentSessionID { claims[carrier.tab.id, default: []].insert(id) }
        }
        return (claims, composeTabIDs)
    }

    /// Presentation-only values. The API cannot edit a carrier identity or array membership, so
    /// routing/binding indexes remain valid without an unrelated-carrier traversal.
    struct ComposeTabPresentation: Equatable {
        let id: UUID
        var name: String
        var lastModified: Date
        var isPinned: Bool
        var pinnedOrder: Int?
        var sidebarGroup: String?
        var sidebarGroupOrder: Int?

        init(_ tab: ComposeTabState) {
            id = tab.id
            name = tab.name
            lastModified = tab.lastModified
            isPinned = tab.isPinned
            pinnedOrder = tab.pinnedOrder
            sidebarGroup = tab.sidebarGroup
            sidebarGroupOrder = tab.sidebarGroupOrder
        }

        func apply(to tab: inout ComposeTabState) {
            tab.name = name
            tab.lastModified = lastModified
            tab.isPinned = isPinned
            tab.pinnedOrder = pinnedOrder
            tab.sidebarGroup = sidebarGroup
            tab.sidebarGroupOrder = sidebarGroupOrder
        }
    }

    @discardableResult
    func updateComposeTabPresentation(
        workspaceID: UUID, tabIDs: Set<UUID>,
        _ update: (UUID, inout ComposeTabPresentation) -> Void
    ) -> Set<UUID> {
        guard let index = workspaceIndexMap[workspaceID], workspaces.indices.contains(index),
              workspaces[index].id == workspaceID else { return [] }
        var updates: [(Int, ComposeTabPresentation)] = []
        var changed: Set<UUID> = []
        for id in tabIDs {
            guard canPresentComposeTab(workspaceID: workspaceID, tabID: id),
                  let tabIndex = modelRoutingTabIndexes[workspaceID]?[id],
                  workspaces[index].composeTabs.indices.contains(tabIndex) else { continue }
            let tab = workspaces[index].composeTabs[tabIndex]
            guard tab.id == id else { continue }
            var value = ComposeTabPresentation(tab)
            update(id, &value)
            guard value != ComposeTabPresentation(tab) else { continue }
            updates.append((tabIndex, value))
            changed.insert(id)
        }
        guard !updates.isEmpty else { return [] }
        var workspace = workspaces[index]
        for (tabIndex, value) in updates {
            let previous = workspace.composeTabs[tabIndex]
            value.apply(to: &workspace.composeTabs[tabIndex])
            recordUnpublishedComposeTabEdit(workspace.composeTabs[tabIndex], replacing: previous, workspaceID: workspaceID)
        }
        composeTabPresentationPublication = (workspaceID, changed)
        workspaces[index] = workspace
        return changed
    }

    /// Active-editor snapshots may change arbitrary tab content, but an unchanged persistent
    /// identity cannot invalidate any routing/carrier index. Identity edits still take the full path.
    @discardableResult
    func updateStoredComposeTabSnapshot(_ tab: ComposeTabState, workspaceID: UUID) -> Bool {
        guard canPresentComposeTab(workspaceID: workspaceID, tabID: tab.id),
              let index = workspaceIndexMap[workspaceID], workspaces.indices.contains(index),
              let tabIndex = modelRoutingTabIndexes[workspaceID]?[tab.id],
              workspaces[index].composeTabs.indices.contains(tabIndex) else { return false }
        let previous = workspaces[index].composeTabs[tabIndex]
        guard previous.id == tab.id else { return false }
        if previous == tab { return true }
        if previous.activeAgentSessionID == tab.activeAgentSessionID {
            composeTabPresentationPublication = (workspaceID, [tab.id])
        }
        recordUnpublishedComposeTabEdit(tab, replacing: previous, workspaceID: workspaceID)
        workspaces[index].composeTabs[tabIndex] = tab
        return true
    }

    private struct LifecycleBindingKey: Hashable {
        let tabID: UUID
        let sessionID: UUID
    }

    private var lifecycleBindingPositions: [LifecycleBindingKey: (workspace: Int, tab: Int)] = [:]

    #if DEBUG
        /// Counts actual model-tab validations inside lifecycle reads, not outer candidate calls.
        var test_lifecycleBindingTabValidationCount = 0
    #endif

    /// O(1) first exact model binding. Nested tab edits and projection replacement rebuild the
    /// positions synchronously in `workspaces.didSet`; reads validate the current model and never
    /// repair or sweep. Live session generations remain the Agent Mode lifecycle adapter's concern.
    func agentSessionLifecycleWorkspaceID(tabID: UUID, sessionID: UUID) -> UUID? {
        let key = LifecycleBindingKey(tabID: tabID, sessionID: sessionID)
        guard let position = lifecycleBindingPositions[key],
              workspaces.indices.contains(position.workspace),
              workspaces[position.workspace].composeTabs.indices.contains(position.tab)
        else { return nil }
        #if DEBUG
            test_lifecycleBindingTabValidationCount += 1
        #endif
        let tab = workspaces[position.workspace].composeTabs[position.tab]
        guard tab.id == tabID, tab.activeAgentSessionID == sessionID else { return nil }
        return workspaces[position.workspace].id
    }

    /// Complementary UUID addresses in the lifecycle index. Preserve every metadata occurrence,
    /// including duplicate workspace/tab IDs: the full lifecycle census retains that multiplicity.
    /// Generations and runtime eligibility are still read live by the lifecycle adapter.
    private var lifecycleSessionPositions: [UUID: [UUID: [(workspace: Int, tab: Int)]]] = [:]

    func agentSessionLifecycleTabs(workspaceID: UUID, sessionID: UUID) -> [ComposeTabState] {
        guard activeWorkspaceID == workspaceID else { return [] }
        return (lifecycleSessionPositions[workspaceID]?[sessionID] ?? []).compactMap { position in
            guard workspaces.indices.contains(position.workspace),
                  workspaces[position.workspace].id == workspaceID,
                  workspaces[position.workspace].composeTabs.indices.contains(position.tab)
            else { return nil }
            let tab = workspaces[position.workspace].composeTabs[position.tab]
            return tab.activeAgentSessionID == sessionID ? tab : nil
        }
    }

    private var modelRoutingTabIndexes: [UUID: [UUID: Int]] = [:]

    /// Exact active-workspace binding. Missing, ambiguous, or stale indexes fail closed.
    func modelRoutingTab(workspaceID: UUID, tabID: UUID) -> ComposeTabState? {
        guard activeWorkspaceID == workspaceID,
              let workspaceIndex = workspaceIndexMap[workspaceID],
              workspaces.indices.contains(workspaceIndex),
              workspaces[workspaceIndex].id == workspaceID,
              let tabIndex = modelRoutingTabIndexes[workspaceID]?[tabID],
              workspaces[workspaceIndex].composeTabs.indices.contains(tabIndex),
              workspaces[workspaceIndex].composeTabs[tabIndex].id == tabID
        else { return nil }
        return workspaces[workspaceIndex].composeTabs[tabIndex]
    }

    @Published private(set) var domainWorkspaceAuthorityIssue: DomainWorkspaceAuthorityIssue?
    /// Workspaces whose saves are refused until a recovery backup of unreadable tabs succeeds
    /// (#335), keyed by workspace. Each keeps its latest local draft in this window.
    @Published private(set) var recoveryBackupBlocks: [UUID: WorkspaceRecoveryBackupBlock] = [:]
    /// Presentation union of restores owned by this manager and incomplete two-phase restores
    /// recovered from the runtime authority. The component sets remain separate so a projection
    /// can never clear an operation that this manager still owns.
    @Published private(set) var pendingConsolidatedRestoreIDs: Set<UUID> = []
    private var activeConsolidatedRestoreIDs: Set<UUID> = []
    private var authorityIncompleteConsolidatedRestoreIDs: Set<UUID> = []
    private enum AuthorityRestoreClassificationResult {
        case completed(attemptID: UUID, publicationSequence: UInt64)
        case superseded
    }

    private var authorityIncompleteRestoreClassificationTask: Task<AuthorityRestoreClassificationResult, Never>?
    /// Sequence equality is valid, but a superseded local classification may not publish.
    private var authorityRestoreClassificationAttemptID: UUID?
    private var authorityRestoreClassificationCoverage: (protectedIDs: Set<UUID>, pendingScopedAttemptID: UUID?) = ([], nil)
    private var lastAuthorityRecoveryClassificationSequence: UInt64 = 0

    @Published private(set) var activeWorkspaceID: UUID? = nil {
        didSet {
            // Latched before the unchanged-ID return so a previously dangling ID that now
            // resolves still establishes history. Clearing never resets it.
            latchEstablishedWorkspaceSelectionIfValid()
            guard oldValue != activeWorkspaceID else { return }
            if startupDefaultDeparture?.model.id != activeWorkspaceID { startupDefaultDeparture = nil }
            rootActivationDidChange()
            workspaceSearchReadinessFence.publish(nil)
            refreshSelectionMirrorContextRevision()
            synchronizeDomainAuthorityIssueForActiveWorkspace(operation: "workspace_selection")
            refreshAgentCreatorNameSource()
        }
    }

    #if DEBUG
        private var restoreTokenRecountWatchdogIDs: Set<UUID> = []
    #endif

    /// Per-tab suspension of snapshot commits during UI apply to prevent transient overwrites
    @Published private var suspendedSnapshotCommitTabIDs: Set<UUID> = []
    private var activationSnapshotSuspendedTabIDs: Set<UUID> = []

    // Guard to suppress cross-tab snapshot emissions during MCP tab-context apply
    @Published private var applyingTabContextID: UUID? = nil
    private var applyingTabContextDepthByTabID: [UUID: Int] = [:]

    // MARK: - Versioned dirty-tracking (no equality needed)

    private var stateVersionByWorkspaceID: [UUID: Int] = [:]
    private var lastSavedVersionByWorkspaceID: [UUID: Int] = [:]
    private var domainWorkingCommitTasks: [UUID: Task<Void, Never>] = [:]
    private var domainWorkingCommitGeneration: [UUID: UInt64] = [:]
    /// Save captures publish working documents without bumping `stateVersionByWorkspaceID`, so a
    /// publication whose save is cancelled (or never scheduled) would otherwise look clean locally
    /// while canonical authority stays dirty with no live save (#1089). These generations track
    /// this presentation's own publications so the next save converges them.
    private var workingPublicationGenerationByWorkspaceID: [UUID: UInt64] = [:]
    private var savedWorkingPublicationGenerationByWorkspaceID: [UUID: UInt64] = [:]
    /// The exact canonical working state produced by this presentation's latest successful working
    /// commit. Dirty canonical state is "owned" by this window only while revision and digest both
    /// still match; anything else (another window, a tool, an earlier app session) stays foreign.
    private struct OwnWorkingCommitProvenance: Equatable {
        let workingRevision: UInt64
        let contentDigest: String
        /// Highest publication generation included in the committed bytes, when known.
        let publicationGeneration: UInt64?
    }

    private var ownWorkingCommitProvenanceByWorkspaceID: [UUID: OwnWorkingCommitProvenance] = [:]
    private var scheduledWorkspaceSaveTasks: [UUID: [UUID: Task<Void, Never>]] = [:]
    /// This presentation's own background saves are never Task-cancelled by recovery or window
    /// close (#1089): cancelling an authority save after its working commit leaves canonical dirty
    /// with no live save. A superseding owner bumps a fence instead. A fenced save that has not yet
    /// reached its authority write bails before writing (what cancellation achieved); one already
    /// inside the authority runs to completion and is awaited by the superseding owner.
    private struct OwnSaveFence: Equatable {
        let global: UInt64
        let workspace: UInt64
    }

    private var ownSaveFenceGeneration: UInt64 = 0
    private var ownSaveFenceByWorkspaceID: [UUID: UInt64] = [:]
    /// Poll-timer stops (switch, refresh, close) supersede a poll save that has not captured yet.
    private var pollTimerSaveGeneration: UInt64 = 0
    private var pollTimerSaveTaskID: UUID?
    /// The workspace the running poll save was scheduled for (it may no longer be active).
    private var pollTimerSaveWorkspaceID: UUID?
    private typealias AgentAdmissionRecoveryMutation = WorkspaceAgentAdmissionDocument.RecoveryMutation

    private struct AgentAdmissionRecoveryKey: Hashable {
        let identity: AgentProvisionalAdmissionIdentity
        let mutation: AgentAdmissionRecoveryMutation
    }

    private var agentAdmissionRecoveryTasks: [AgentAdmissionRecoveryKey: (
        token: UUID,
        task: Task<AgentAdmissionRecoveryOutcome, Never>
    )] = [:]
    private var agentAdmissionRecoveryWorkingCommits: [
        AgentAdmissionRecoveryKey: AgentAdmissionRecoveryWorkingCommit
    ] = [:]
    private var agentAdmissionRecoveryOwners: Set<AgentProvisionalAdmissionIdentity> = []

    private struct PendingPersistentWorkspacePublicationKey: Hashable {
        let workspaceID: UUID
        let exactRoot: WorkspaceRootSetKey
    }

    private var pendingPersistentWorkspacePublications:
        [PendingPersistentWorkspacePublicationKey: PendingPersistentWorkspacePublication] = [:]
    private var pendingPersistentWorkspaceCreationsByWorkspaceID:
        [UUID: PendingPersistentWorkspaceCreation] = [:]
    // An entry exists from placeholder insertion until the authority writer finishes.
    // Each activation owns only its continuation and can withdraw independently.
    private var systemWorkspaceCreationWaiters: [UUID: [UUID: CheckedContinuation<Void, Never>]] = [:]
    private var domainWorkspaceFileURLsByID: [UUID: URL] = [:]
    private var domainWorkspaceRevisionsByID: [UUID: DomainRevisionState] = [:]
    private var domainWorkspaceDigestsByID: [UUID: String] = [:]
    private var domainWorkspaceHealthByID: [UUID: DomainAuthorityHealth] = [:]
    private(set) var domainAuthorityHealthGeneration: UInt64 = 0
    private var domainWorkspaceHealthGenerations: [UUID: UInt64] = [:]
    /// Observed authority metadata also comes from health, conflict and root-only reads. Only
    /// this derived witness proves the ancestry from which a whole local document may be written.
    private struct FullDocumentWriteBaseline: Equatable {
        let workingRevision: UInt64
        let contentDigest: String
        let adoptionGeneration: UInt64
        let fileURL: URL
    }

    private struct PendingFullDocumentWrite {
        let workspaceID: UUID
        let baseline: FullDocumentWriteBaseline
        let resultingRevision: UInt64
        let contentDigest: String
        /// An unpublished explicit proposal is not an ancestor of unrelated local edits.
        let requiredLocalProposal: WorkspaceModel?
        let acknowledgedComposeTabEdits: [UUID: ComposeTabState]
    }

    private var fullDocumentWriteBaselines: [UUID: FullDocumentWriteBaseline] = [:]
    private var fullDocumentAdoptionGenerations: [UUID: UInt64] = [:]
    private var pendingFullDocumentWrites: [UUID: PendingFullDocumentWrite] = [:]
    private var unpublishedComposeTabEdits: [WorkspaceSelectionIdentity: ComposeTabState] = [:]
    private var workspaceRenameIntentByID: [UUID: UUID] = [:]
    private var workspaceHiddenIntentByID: [UUID: UUID] = [:]
    /// For each field with a pending choice in this window: the values observed before each of
    /// those choices, plus every choice's requested value. A newer choice re-applies only over one
    /// of these values, so an earlier choice of this window, even one already sent to the authority
    /// that commits later, does not stop it. These are values, not authorship: another window that
    /// saves one of them is treated the same way.
    private var workspaceRenamePriorNamesByID: [UUID: Set<String>] = [:]
    private struct WorkspaceColorRetryWitness {
        let colorID: String?
        let compatibleColorIDs: Set<String?>
        let fileURL: URL
        let workspaceFence: UInt64
    }

    private var failedWorkspaceColorByID: [UUID: WorkspaceColorRetryWitness] = [:]
    private var workspaceColorIntentByID: [UUID: UUID] = [:]
    private var workspaceColorPriorIDsByID: [UUID: Set<String?>] = [:]
    private var workspaceCreationTasksByID: [UUID: Task<Void, Never>] = [:]
    private var domainWorkspaceCatalogRevision: UInt64 = 0
    #if DEBUG
        /// Joins scheduled saves before an isolated fixture tears down its authority/storage.
        func debugDrainScheduledSaves() async {
            while !scheduledWorkspaceSaveTasks.isEmpty {
                let tasks = scheduledWorkspaceSaveTasks.values.flatMap(\.values)
                for task in tasks {
                    await task.value
                }
            }
        }

        /// Cancels a workspace's scheduled saves the way window close and recovery drains do,
        /// leaving any already-published working document without a successor save. With
        /// `join: false` the tasks stay tracked so `debugDrainScheduledSaves` can join them after a
        /// test releases a gate the cancelled save is suspended on.
        @discardableResult
        func debugCancelScheduledSaves(workspaceID: UUID, join: Bool = true) async -> Int {
            guard let scheduled = scheduledWorkspaceSaveTasks[workspaceID] else { return 0 }
            scheduled.values.forEach { $0.cancel() }
            guard join else { return scheduled.count }
            scheduledWorkspaceSaveTasks.removeValue(forKey: workspaceID)
            for task in scheduled.values {
                await task.value
            }
            return scheduled.count
        }

        /// Runs after ownership is proven and immediately before the pinned convergence save.
        var ownedWorkingConvergenceWillSaveHandlerForTesting: (@MainActor (UUID) async -> Void)?
        /// Observes recovery draining this window's own saves (workspace, own save task count).
        var agentAdmissionRecoveryWillDrainOwnSavesHandlerForTesting: (@MainActor (UUID, Int) -> Void)?
        /// Observes admission awaiting this window's own saves (workspace, own save task count).
        var agentAdmissionWillAwaitOwnSavesHandlerForTesting: (@MainActor (UUID, Int) -> Void)?
        /// Supplies the clock/report sink at the real fresh/existing admission entry points.
        var agentAdmissionTimingFactoryForTesting: (@MainActor () -> WorkspaceAgentAdmissionTiming)?
        /// Observes actual scheduled/awaited save registration and captured predecessor count.
        var ownSaveDidRegisterHandlerForTesting: (@MainActor (UUID, Int) -> Void)?
        /// Replaces `WindowStatesManager`'s count of windows showing the active workspace.
        var pollTimerWindowCountOverrideForTesting: Int?

        func debugPerformPollTimerSave() async {
            await performPollTimerSave()
        }

        func debugOwnWorkingCommitRevision(_ workspaceID: UUID) -> UInt64? {
            ownWorkingCommitProvenanceByWorkspaceID[workspaceID]?.workingRevision
        }

        /// Observes explicit root assignment before persistence or lifecycle work can suspend.
        var rootEditDidApplyHandlerForTesting: (@MainActor (UUID, WorkspaceSaveSource) async -> Void)?

        /// Per-instance creation fault/suspension seam; never replaces a successful authority outcome.
        var persistentWorkspaceCreationWillExecuteHandlerForTesting:
            (@MainActor (UUID, UUID) async throws -> Void)?
        private var workspaceSavePreparationDidFinishHandlerForTesting:
            (@Sendable (UUID, URL, Int) async -> Void)?
        private var workspaceSaveAfterAuthoritySnapshotHandlerForTesting:
            (@Sendable (UUID) async -> Void)?
        private var systemWorkspaceCreationWillPublishHandlerForTesting:
            (@Sendable (UUID) async -> Void)?
        private var workspaceSaveAttemptCountByWorkspaceIDForTesting: [UUID: Int] = [:]
        private var workspaceSaveCapturePublicationCountByWorkspaceIDForTesting: [UUID: Int] = [:]
        /// Passive completion of the real debounced prompt observation, including no-op observations.
        var deferredPromptObservationDidFinishForTesting: ((String) -> Void)?
        private var cancelWorkingCommitAfterOutcomeWorkspaceIDsForTesting: Set<UUID> = []
        private var savePathComposeTabReloadCountForTesting = 0
        private var workspaceDeleteWillExecuteHandlerForTesting:
            (@MainActor (UUID) async -> Void)?
        private var workspaceActivationLeaseDidAcquireHandlerForTesting:
            (@MainActor (UUID) async -> Void)?
        private var composeTabFastStateDidApplyHandlerForTesting:
            (@MainActor (UUID) async -> Void)?
        private var agentAdmissionRecoveryWorkingCommitHandlerForTesting:
            (@MainActor (UUID, AgentAdmissionRecoveryWorkingCommit) async -> Bool)?
        private var agentAdmissionRecoverySaveResponseHandlerForTesting:
            (@MainActor (UUID, DomainCommandOutcome) async -> Bool)?
        private var agentAdmissionRecoveryDidCoalesceHandlerForTesting:
            (@MainActor (AgentProvisionalAdmissionIdentity) async -> Void)?
        private var agentAdmissionRecoveryReplacementPreparationHandlerForTesting:
            (@MainActor (UUID) -> Bool)?
        private var agentAdmissionRecoveryReplacementResponseHandlerForTesting:
            (@MainActor (UUID, DomainCommandOutcome) async -> Bool)?
        private var agentAdmissionRecoveryReplacementDispatchHandlerForTesting:
            (@MainActor (UUID, UInt64) async -> DomainCommandOutcome?)?
        private var agentAdmissionRecoveryPostReplacementCanonicalReadHandlerForTesting:
            (@MainActor (UUID) async -> Bool)?
        private var agentAdmissionRecoveryFailureCategoryHandlerForTesting:
            (@MainActor (UUID) -> WorkspacePersistenceFailureCategory?)?
        private var agentAdmissionPersistenceVerificationHandlerForTesting:
            (@MainActor (UUID) async -> Bool)?
        private var agentAdmissionCanonicalSnapshotHandlerForTesting:
            (@MainActor (UUID) async -> DomainWorkspaceSnapshot?)?
        private var workspaceRoutingAuthorityDidSnapshotHandlerForTesting:
            (@MainActor () async -> Void)?
        private var persistentFolderOpenDidSnapshotHandlerForTesting:
            (@MainActor () async -> Void)?
    #endif

    @MainActor
    private static var nextWorkspaceSelectionRevision: UInt64 = 1
    @MainActor
    private static var nextMCPSelectionPropagationRevision: UInt64 = 1
    let mcpSelectionPropagationHostID = UUID()
    private var selectionRevisionByWorkspaceTab: [WorkspaceTabSelectionKey: UInt64] = [:]
    private var revisedSelectionByWorkspaceTab: [WorkspaceTabSelectionKey: StoredSelection] = [:]
    private var latestMCPSelectionRevisionByWorkspaceTab: [WorkspaceTabSelectionKey: UInt64] = [:]

    private struct SelectionMirrorContext: Equatable {
        let workspaceID: UUID
        let tabID: UUID
    }

    private struct DeferredWorkspaceObservation<Value> {
        let value: Value
        let workspaceID: UUID?
        let wasSwitchingWorkspace: Bool
    }

    private var lastSelectionMirrorContext: SelectionMirrorContext?
    private(set) var selectionMirrorContextRevision: UInt64 = 0

    private func refreshSelectionMirrorContextRevision() {
        let context: SelectionMirrorContext? = if let activeWorkspaceID,
                                                  let workspace = workspaces.first(where: { $0.id == activeWorkspaceID }),
                                                  let tabID = workspace.activeComposeTabID ?? workspace.composeTabs.first?.id
        {
            SelectionMirrorContext(workspaceID: activeWorkspaceID, tabID: tabID)
        } else {
            nil
        }
        guard context != lastSelectionMirrorContext else { return }
        lastSelectionMirrorContext = context
        selectionMirrorContextRevision &+= 1
    }

    private func bumpStateVersion(for id: UUID?, source: StaticString = #function) {
        guard let id else { return }
        stateVersionByWorkspaceID[id, default: 0] &+= 1 // wraparound-safe
        #if DEBUG
            lastStateVersionWriterForTesting[id] = String(describing: source)
        #endif
    }

    #if DEBUG
        private var lastStateVersionWriterForTesting: [UUID: String] = [:]
        private var workspaceSaveConflictHandlerForTesting: (([String: String]) -> Void)?

        func setWorkspaceSaveConflictHandlerForTesting(_ handler: (([String: String]) -> Void)?) {
            workspaceSaveConflictHandlerForTesting = handler
        }
    #endif

    // MARK: - Domain read-registration cache (M3 scoped reads)

    /// Identity of one awaited read-registration attempt for a workspace. Scoped MCP reads
    /// re-register only when the dirty-tracking state version or the target file URL moved, so
    /// consecutive reads skip the O(document-size) encode/decode/digest on the MainActor.
    struct DomainReadRegistrationToken: Equatable {
        let workspaceID: UUID
        let stateVersion: Int
        let attemptID: UInt64
        let fileURL: URL
    }

    private var confirmedDomainReadRegistrationsByWorkspaceID: [UUID: DomainReadRegistrationToken] = [:]
    /// Pending attempts exist only while an awaited `registerForRead` is outstanding for a
    /// workspace. Projection invalidation removes the pending entry, so a token issued before the
    /// projection can never be confirmed after it — without any per-workspace tombstone state:
    /// an invalidated or removed workspace leaves no residue in either dictionary.
    private var pendingDomainReadRegistrationsByWorkspaceID: [UUID: DomainReadRegistrationToken] = [:]
    /// Wrapping scalar minting attempt identities; uniqueness only matters within the bounded
    /// pending window, so wraparound is harmless.
    private var nextDomainReadRegistrationAttemptID: UInt64 = 0

    /// Returns the registration token a scoped read must register with, or `nil` when the last
    /// confirmed registration already covers the workspace's current dirty-tracking state version
    /// and file URL (the common case for consecutive reads). An outstanding attempt for the same
    /// state is reused so retries after a failed registration stay idempotent.
    func domainReadRegistrationToken(
        for workspace: WorkspaceModel,
        fileURL: URL
    ) -> DomainReadRegistrationToken? {
        let stateVersion = stateVersionByWorkspaceID[workspace.id, default: 0]
        if let confirmed = confirmedDomainReadRegistrationsByWorkspaceID[workspace.id],
           confirmed.stateVersion == stateVersion,
           confirmed.fileURL == fileURL
        {
            return nil
        }
        if let pending = pendingDomainReadRegistrationsByWorkspaceID[workspace.id],
           pending.stateVersion == stateVersion,
           pending.fileURL == fileURL
        {
            return pending
        }
        nextDomainReadRegistrationAttemptID &+= 1
        let token = DomainReadRegistrationToken(
            workspaceID: workspace.id,
            stateVersion: stateVersion,
            attemptID: nextDomainReadRegistrationAttemptID,
            fileURL: fileURL
        )
        pendingDomainReadRegistrationsByWorkspaceID[workspace.id] = token
        return token
    }

    /// Confirms a successful awaited `registerForRead` for `token`. Confirmation requires the
    /// workspace's current dirty-tracking state version, current file URL, and exact pending
    /// attempt to still match: a state-version bump or a projection-driven invalidation that raced
    /// the awaited registration keeps the cache unconfirmed so the next scoped read re-registers.
    func confirmDomainReadRegistration(_ token: DomainReadRegistrationToken) {
        guard stateVersionByWorkspaceID[token.workspaceID, default: 0] == token.stateVersion,
              let workspace = workspace(withID: token.workspaceID),
              workspaceFileURL(for: workspace) == token.fileURL,
              pendingDomainReadRegistrationsByWorkspaceID[token.workspaceID] == token
        else { return }
        pendingDomainReadRegistrationsByWorkspaceID.removeValue(forKey: token.workspaceID)
        confirmedDomainReadRegistrationsByWorkspaceID[token.workspaceID] = token
    }

    /// Drops confirmed and pending read registrations whose workspace was removed, became
    /// unavailable, or whose projected digest moved. Retained presentation metadata is not proof
    /// that the authority still holds a read overlay for the window's last-known model.
    func invalidateConfirmedDomainReadRegistrations(
        previousDigestsByWorkspaceID: [UUID: String],
        projectedDigestsByWorkspaceID: [UUID: String]
    ) {
        for workspaceID in previousDigestsByWorkspaceID.keys
            where projectedDigestsByWorkspaceID[workspaceID] == nil
        {
            invalidateDomainReadRegistration(for: workspaceID)
        }
        for (workspaceID, projected) in projectedDigestsByWorkspaceID
            where previousDigestsByWorkspaceID[workspaceID] != projected
        {
            invalidateDomainReadRegistration(for: workspaceID)
        }
        // Defensive: tracked workspaces absent from the projected digest map cannot be validated.
        for workspaceID in Array(confirmedDomainReadRegistrationsByWorkspaceID.keys)
            where projectedDigestsByWorkspaceID[workspaceID] == nil
        {
            invalidateDomainReadRegistration(for: workspaceID)
        }
        for workspaceID in Array(pendingDomainReadRegistrationsByWorkspaceID.keys)
            where projectedDigestsByWorkspaceID[workspaceID] == nil
        {
            invalidateDomainReadRegistration(for: workspaceID)
        }
    }

    /// Removes one workspace's confirmed registration and outstanding pending attempt so an
    /// in-flight registration token issued before this point cannot be confirmed afterward.
    /// Both removals are complete: an invalidated or removed workspace retains no registration
    /// state at all.
    func invalidateDomainReadRegistration(for workspaceID: UUID) {
        confirmedDomainReadRegistrationsByWorkspaceID.removeValue(forKey: workspaceID)
        pendingDomainReadRegistrationsByWorkspaceID.removeValue(forKey: workspaceID)
    }

    #if DEBUG
        func debugDomainReadRegistrationStateExistsForWorkspace(_ workspaceID: UUID) -> Bool {
            confirmedDomainReadRegistrationsByWorkspaceID[workspaceID] != nil
                || pendingDomainReadRegistrationsByWorkspaceID[workspaceID] != nil
        }
    #endif

    private func captureDeferredWorkspaceObservation<Value>(_ value: Value) -> DeferredWorkspaceObservation<Value> {
        DeferredWorkspaceObservation(
            value: value,
            workspaceID: activeWorkspaceID,
            wasSwitchingWorkspace: isSwitchingWorkspace
        )
    }

    private func acceptsDeferredWorkspaceObservation(
        _ observation: DeferredWorkspaceObservation<some Any>
    ) -> Bool {
        guard let observedWorkspaceID = observation.workspaceID else { return false }
        return !observation.wasSwitchingWorkspace
            && !isSwitchingWorkspace
            && observedWorkspaceID == activeWorkspaceID
    }

    private static func allocateWorkspaceSelectionRevision() -> UInt64 {
        let revision = nextWorkspaceSelectionRevision
        nextWorkspaceSelectionRevision &+= 1
        return revision
    }

    func registerMCPSelectionSourceMutation(
        for identity: WorkspaceSelectionIdentity
    ) -> MCPSelectionPropagationRegistration {
        let revision = Self.nextMCPSelectionPropagationRevision
        Self.nextMCPSelectionPropagationRevision &+= 1

        let key = WorkspaceTabSelectionKey(workspaceID: identity.workspaceID, tabID: identity.tabID)
        latestMCPSelectionRevisionByWorkspaceTab[key] = revision

        let peerHostIDs = Set(WindowStatesManager.shared.allWindows.compactMap { window -> UUID? in
            guard !window.isClosing else { return nil }
            let peer = window.workspaceManager
            guard peer !== self,
                  peer.composeTab(for: identity) != nil
            else { return nil }
            return peer.mcpSelectionPropagationHostID
        })
        return MCPSelectionPropagationRegistration(
            sourceRevision: revision,
            peerHostIDs: peerHostIDs
        )
    }

    func acceptMCPPeerSelectionRevision(_ revision: UInt64, for identity: WorkspaceSelectionIdentity) -> Bool {
        let key = WorkspaceTabSelectionKey(workspaceID: identity.workspaceID, tabID: identity.tabID)
        guard revision > latestMCPSelectionRevisionByWorkspaceTab[key, default: 0] else { return false }
        latestMCPSelectionRevisionByWorkspaceTab[key] = revision
        return true
    }

    func canCommitMCPSelectionPeerMutation(_ fence: MCPSelectionPeerMutationFence) -> Bool {
        guard fence.hostID == mcpSelectionPropagationHostID else { return false }
        return WindowStatesManager.shared.allWindows.contains { window in
            !window.isClosing && window.workspaceManager === self
        }
    }

    #if DEBUG
        struct ApplyEditsRebaseProbeSelectionSnapshot: Equatable {
            let workspaceID: UUID
            let tabID: UUID
            let selectionRevision: UInt64
            let ranges: [LineRange]
        }

        func debugStateVersionForWorkspace(_ workspaceID: UUID) -> Int {
            stateVersionByWorkspaceID[workspaceID, default: 0]
        }

        func debugLastSavedVersionForWorkspace(_ workspaceID: UUID) -> Int? {
            lastSavedVersionByWorkspaceID[workspaceID]
        }

        /// True while an own capture or own working commit is not known to be covered by a save.
        func debugHasUnsavedWorkingPublication(_ workspaceID: UUID) -> Bool {
            needsOwnWorkingPublicationResolution(workspaceID: workspaceID)
        }

        /// Reproduces a save capture whose save never completes (cancelled scheduled save or an
        /// early-returning refresh): capture/publish the working document, settle it, no save.
        func debugCaptureActiveWorkspaceWithoutSave(_ workspaceID: UUID) async {
            guard let index = workspaceIndex(for: workspaceID) else { return }
            captureActiveTabSnapshotForWorkspaceIndex(index)
            await debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspaceID)
        }

        func debugRepoPathBaselineForWorkspace(_ workspaceID: UUID) -> [String]? {
            lastSyncedRepoPathsByWorkspaceID[workspaceID]
        }

        func debugDomainAuthorityBaseline(
            for workspaceID: UUID
        ) -> (revisions: DomainRevisionState?, digest: String?, health: DomainAuthorityHealth?) {
            (
                domainWorkspaceRevisionsByID[workspaceID],
                domainWorkspaceDigestsByID[workspaceID],
                domainWorkspaceHealthByID[workspaceID]
            )
        }

        func debugAgentAdmissionRecoveryOwns(
            _ identity: AgentProvisionalAdmissionIdentity
        ) -> Bool {
            agentAdmissionRecoveryOwners.contains(identity)
        }

        /// Pauses a real captured coalesced publication before its debounce and admission.
        var workingPublicationDidCaptureForTesting: (@MainActor (UUID) async -> Void)?

        func debugPublishWorkingDocumentToDomainAuthority(_ workspace: WorkspaceModel) async {
            publishWorkingDocumentToDomainAuthority(workspace)
            await debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspace.id)
        }

        func debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: UUID) async {
            await domainWorkingCommitTasks[workspaceID]?.value
        }

        func cancelNextWorkingCommitAfterAuthorityOutcomeForTesting(workspaceID: UUID) {
            cancelWorkingCommitAfterOutcomeWorkspaceIDsForTesting.insert(workspaceID)
        }

        func setWorkspaceSavePreparationDidFinishHandlerForTesting(
            _ handler: (@Sendable (UUID, URL, Int) async -> Void)?
        ) {
            workspaceSavePreparationDidFinishHandlerForTesting = handler
        }

        func setComposeTabFastStateDidApplyHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Void)?
        ) {
            composeTabFastStateDidApplyHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryWorkingCommitHandlerForTesting(
            _ handler: (@MainActor (UUID, AgentAdmissionRecoveryWorkingCommit) async -> Bool)?
        ) {
            agentAdmissionRecoveryWorkingCommitHandlerForTesting = handler
        }

        func setAgentAdmissionRecoverySaveResponseHandlerForTesting(
            _ handler: (@MainActor (UUID, DomainCommandOutcome) async -> Bool)?
        ) {
            agentAdmissionRecoverySaveResponseHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryDidCoalesceHandlerForTesting(
            _ handler: (@MainActor (AgentProvisionalAdmissionIdentity) async -> Void)?
        ) {
            agentAdmissionRecoveryDidCoalesceHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryReplacementPreparationHandlerForTesting(
            _ handler: (@MainActor (UUID) -> Bool)?
        ) {
            agentAdmissionRecoveryReplacementPreparationHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryReplacementResponseHandlerForTesting(
            _ handler: (@MainActor (UUID, DomainCommandOutcome) async -> Bool)?
        ) {
            agentAdmissionRecoveryReplacementResponseHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryReplacementDispatchHandlerForTesting(
            _ handler: (@MainActor (UUID, UInt64) async -> DomainCommandOutcome?)?
        ) {
            agentAdmissionRecoveryReplacementDispatchHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryPostReplacementCanonicalReadHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Bool)?
        ) {
            agentAdmissionRecoveryPostReplacementCanonicalReadHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryFailureCategoryHandlerForTesting(
            _ handler: (@MainActor (UUID) -> WorkspacePersistenceFailureCategory?)?
        ) {
            agentAdmissionRecoveryFailureCategoryHandlerForTesting = handler
        }

        func setAgentAdmissionPersistenceVerificationHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Bool)?
        ) {
            agentAdmissionPersistenceVerificationHandlerForTesting = handler
        }

        func setAgentAdmissionCanonicalSnapshotHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> DomainWorkspaceSnapshot?)?
        ) {
            agentAdmissionCanonicalSnapshotHandlerForTesting = handler
        }

        static func replacingWorkspaceProjectionForTesting(
            _ workspace: WorkspaceModel,
            in snapshot: DomainWorkspaceSnapshot
        ) throws -> DomainWorkspaceSnapshot {
            let documentBytes = try JSONEncoder().encode(workspace)
            let replacement = try DomainWorkspaceSnapshotEncoding(
                document: DomainWorkspaceDocument.decode(
                    documentBytes: documentBytes,
                    fileURL: snapshot.document.fileURL
                ),
                revisions: snapshot.revisions,
                health: snapshot.health,
                contexts: snapshot.contexts
            )
            return try JSONDecoder().decode(
                DomainWorkspaceSnapshot.self,
                from: JSONEncoder().encode(replacement)
            )
        }

        func setWorkspaceSaveAfterAuthoritySnapshotHandlerForTesting(
            _ handler: (@Sendable (UUID) async -> Void)?
        ) {
            workspaceSaveAfterAuthoritySnapshotHandlerForTesting = handler
        }

        func setSystemWorkspaceCreationWillPublishHandlerForTesting(
            _ handler: (@Sendable (UUID) async -> Void)?
        ) {
            systemWorkspaceCreationWillPublishHandlerForTesting = handler
        }

        func resetWorkspaceSaveDiagnosticsForTesting() {
            workspaceSaveAttemptCountByWorkspaceIDForTesting.removeAll()
            workspaceSaveCapturePublicationCountByWorkspaceIDForTesting.removeAll()
            savePathComposeTabReloadCountForTesting = 0
        }

        func hasPendingWorkspaceRenameIntentForTesting(workspaceID: UUID) -> Bool {
            workspaceRenameIntentByID[workspaceID] != nil
        }

        func hasPendingWorkspaceHiddenIntentForTesting(workspaceID: UUID) -> Bool {
            workspaceHiddenIntentByID[workspaceID] != nil
        }

        func hasPendingWorkspaceColorIntentForTesting(workspaceID: UUID) -> Bool {
            workspaceColorIntentByID[workspaceID] != nil
        }

        func workspaceSaveDiagnosticsForTesting(workspaceID: UUID) -> (
            attemptCount: Int,
            capturePublicationCount: Int,
            composeTabReloadCount: Int
        ) {
            (
                attemptCount: workspaceSaveAttemptCountByWorkspaceIDForTesting[workspaceID, default: 0],
                capturePublicationCount: workspaceSaveCapturePublicationCountByWorkspaceIDForTesting[
                    workspaceID,
                    default: 0
                ],
                composeTabReloadCount: savePathComposeTabReloadCountForTesting
            )
        }

        @MainActor
        func debugApplyEditsRebaseProbeSelectionSnapshot(
            workspaceID: UUID?,
            tabID: UUID,
            candidatePaths: [String]
        ) -> ApplyEditsRebaseProbeSelectionSnapshot? {
            guard let workspaceID,
                  let tab = composeTab(for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID))
            else { return nil }
            let slices = StoredSelectionPathNormalization.standardizedSlices(tab.selection.slices)
            let candidates = candidatePaths.compactMap(StoredSelectionPathNormalization.standardizedPath)
            let ranges = candidates.lazy.compactMap { slices[$0] }.first ?? []
            return ApplyEditsRebaseProbeSelectionSnapshot(
                workspaceID: workspaceID,
                tabID: tabID,
                selectionRevision: selectionRevisionForMCP(workspaceID: workspaceID, tabID: tabID),
                ranges: ranges
            )
        }
    #endif

    func debugActiveSelectionRevisionForCurrentTab() -> UInt64 {
        let tabID = activeWorkspace?.activeComposeTabID ?? activeWorkspace?.composeTabs.first?.id
        guard let workspaceID = activeWorkspace?.id else { return 0 }
        return selectionRevision(workspaceID: workspaceID, tabID: tabID)
    }

    func selectionRevisionForMCP(workspaceID: UUID, tabID: UUID) -> UInt64 {
        selectionRevision(workspaceID: workspaceID, tabID: tabID)
    }

    private func selectionRevision(workspaceID: UUID, tabID: UUID?) -> UInt64 {
        guard let tabID else { return 0 }
        return selectionRevisionByWorkspaceTab[WorkspaceTabSelectionKey(workspaceID: workspaceID, tabID: tabID), default: 0]
    }

    private func recordSelectionRevisionIfChanged(
        workspaceIndex: Int,
        tabIndex: Int,
        oldSelection: StoredSelection,
        newSelection: StoredSelection,
        reason: String
    ) {
        guard oldSelection != newSelection,
              workspaces.indices.contains(workspaceIndex),
              workspaces[workspaceIndex].composeTabs.indices.contains(tabIndex)
        else { return }
        let workspace = workspaces[workspaceIndex]
        let tabID = workspaces[workspaceIndex].composeTabs[tabIndex].id
        let key = WorkspaceTabSelectionKey(workspaceID: workspace.id, tabID: tabID)
        let revision = Self.allocateWorkspaceSelectionRevision()
        selectionRevisionByWorkspaceTab[key] = revision
        revisedSelectionByWorkspaceTab[key] = newSelection
        #if DEBUG
            var fields: [String: String] = [
                "workspaceID": restorePerfRecorder.shortID(workspace.id),
                "workspaceName": workspace.name,
                "tabID": restorePerfRecorder.shortID(tabID),
                "revision": "\(revision)",
                "reason": reason
            ]
            fields.merge(WorkspaceSaveSelectionSummary(tabID: tabID, selection: oldSelection).fields(prefix: "old")) { current, _ in current }
            fields.merge(WorkspaceSaveSelectionSummary(tabID: tabID, selection: newSelection).fields(prefix: "new")) { current, _ in current }
            restorePerfRecorder.event("workspaceSave.selectionRevision.recorded", fields: fields)
        #endif
    }

    func markWorkspaceDirty() {
        bumpStateVersion(for: activeWorkspaceID)
    }

    func markWorkspaceDirty(workspaceID: UUID) {
        bumpStateVersion(for: workspaceID)
    }

    /// Quick lookup cache replaced with index-based lookup
    private var workspaceIndexMap: [UUID: Int] = [:]
    /// Last accepted root order: canonical working roots with runtime authority, disk roots in legacy managers.
    /// Never an unresolved optimistic proposal; ordinary saves use it to identify local root edits.
    private var lastSyncedRepoPathsByWorkspaceID: [UUID: [String]] = [:]
    private var pendingRepoPathSyncWorkspaceIDs: Set<UUID> = []
    private var rootNotificationTasks: [UUID: Task<Void, Never>] = [:]

    private struct CanonicalRootState {
        let repoPaths: [String]
        let manifest: WorkspacePrimaryRootManifest
        let revisions: DomainRevisionState
    }

    /// Runtime observation, never an optimistic window proposal.
    private var canonicalRootStateByWorkspaceID: [UUID: CanonicalRootState] = [:]

    struct RootEditSaveContext {
        let operationID: UUID
        let workspaceID: UUID
        let generation: UInt64
        let previousPaths: [String]
        let proposedPaths: [String]
        let activationGeneration: UInt64?
        let issueIDAtStart: UUID?
    }

    private struct PendingRootProposal {
        let context: RootEditSaveContext
        var superseded = false
    }

    private var rootEditGenerationByWorkspaceID: [UUID: UInt64] = [:]
    private var pendingRootProposals: [UUID: [UUID: PendingRootProposal]] = [:]

    private func rootManifest(_ paths: [String]) -> WorkspacePrimaryRootManifest {
        WorkspacePrimaryRootManifest(normalizedPaths: paths.map { fileManager.workspaceRootIdentity(for: $0) })
    }

    private func newestRootProposal(workspaceID: UUID) -> RootEditSaveContext? {
        // Older unresolved proposals remain acknowledgement candidates and own their blockers,
        // but must never become a visible overlay again after a newer edit has finished.
        pendingRootProposals[workspaceID]?.values.first {
            !$0.superseded && $0.context.generation == rootEditGenerationByWorkspaceID[workspaceID]
        }?.context
    }

    private func beginExplicitRootEdit(_ workspace: WorkspaceModel, proposedPaths: [String]) -> RootEditSaveContext {
        // Initialize the accepted target before assigning any optimistic roots (legacy included).
        if rootTargets[workspace.id] == nil {
            if let accepted = canonicalRootStateByWorkspaceID[workspace.id]?.repoPaths ?? (domainWorkspaceAuthorityClient == nil ? workspace.repoPaths : nil) {
                acceptRootReconciliationTarget(workspaceID: workspace.id, repoPaths: accepted)
            }
        }
        rootEditGenerationByWorkspaceID[workspace.id, default: 0] += 1
        let context = RootEditSaveContext(
            operationID: UUID(),
            workspaceID: workspace.id,
            generation: rootEditGenerationByWorkspaceID[workspace.id, default: 0],
            previousPaths: workspace.repoPaths,
            proposedPaths: proposedPaths,
            activationGeneration: activeWorkspaceID == workspace.id ? rootActivationGeneration : nil,
            issueIDAtStart: domainWorkspaceAuthorityIssue?.id
        )
        pendingRootProposals[workspace.id, default: [:]][context.operationID] = PendingRootProposal(context: context)
        beginRootReconciliationEdit(workspaceID: workspace.id, operationID: context.operationID)
        return context
    }

    private func rootEditIsCurrent(_ context: RootEditSaveContext) -> Bool {
        workspace(withID: context.workspaceID) != nil &&
            rootEditGenerationByWorkspaceID[context.workspaceID] == context.generation &&
            pendingRootProposals[context.workspaceID]?[context.operationID]?.superseded == false
    }

    private func supersedeExplicitRootEdits(workspaceID: UUID) {
        rootEditGenerationByWorkspaceID[workspaceID, default: 0] += 1
        for id in pendingRootProposals[workspaceID]?.keys.map(\.self) ?? [] {
            pendingRootProposals[workspaceID]?[id]?.superseded = true
        }
    }

    private func endExplicitRootEdit(_ context: RootEditSaveContext) {
        guard pendingRootProposals[context.workspaceID]?.removeValue(forKey: context.operationID) != nil else { return }
        if pendingRootProposals[context.workspaceID]?.isEmpty == true {
            pendingRootProposals.removeValue(forKey: context.workspaceID)
        }
        if let index = workspaceIndex(for: context.workspaceID),
           let paths = newestRootProposal(workspaceID: context.workspaceID)?.proposedPaths ?? canonicalRootStateByWorkspaceID[context.workspaceID]?.repoPaths,
           workspaces[index].repoPaths != paths
        {
            workspaces[index].repoPaths = paths
            bumpStateVersion(for: context.workspaceID)
        }
        endRootReconciliationEdit(workspaceID: context.workspaceID, operationID: context.operationID)
    }

    @discardableResult
    private func observeCanonicalRoots(_ workspace: WorkspaceModel, revisions: DomainRevisionState, publishesRoots: Bool = true) -> [String] {
        let manifest = WorkspacePrimaryRootManifest(normalizedPaths: workspace.repoPaths.map { fileManager.workspaceRootIdentity(for: $0) })
        let previous = canonicalRootStateByWorkspaceID[workspace.id]
        guard revisions.workingRevision >= (previous?.revisions.workingRevision ?? 0),
              revisions.savedRevision >= (previous?.revisions.savedRevision ?? 0)
        else {
            return newestRootProposal(workspaceID: workspace.id)?.proposedPaths ?? previous?.repoPaths ?? workspace.repoPaths
        }
        canonicalRootStateByWorkspaceID[workspace.id] = CanonicalRootState(repoPaths: workspace.repoPaths, manifest: manifest, revisions: revisions)
        if let previous, previous.manifest != manifest,
           pendingRootProposals[workspace.id]?.values.contains(where: { !$0.superseded && rootManifest($0.context.proposedPaths) == manifest }) != true
        {
            // This is a genuine external root transition, not a metadata publication or an ack.
            supersedeExplicitRootEdits(workspaceID: workspace.id)
            bumpStateVersion(for: workspace.id)
        }
        recordRepoPathBaseline(for: workspace)
        let projectedPaths = newestRootProposal(workspaceID: workspace.id)?.proposedPaths ?? workspace.repoPaths
        if publishesRoots {
            if let index = workspaceIndex(for: workspace.id), workspaces[index].repoPaths != projectedPaths {
                workspaces[index].repoPaths = projectedPaths
            }
            acceptRootReconciliationTarget(workspaceID: workspace.id, repoPaths: workspace.repoPaths)
            if previous?.manifest != manifest {
                requestRootReconciliation(workspaceID: workspace.id)
            }
        }
        return projectedPaths
    }

    private func refreshCanonicalRootState(workspaceID: UUID) async {
        guard let client = domainWorkspaceAuthorityClient else { return }
        let snapshot = await client.canonicalWorkspaceSnapshot(workspaceID)
        guard !rootReconciliationClosing, workspaceIndex(for: workspaceID) != nil else { return }
        guard let snapshot else {
            canonicalRootStateByWorkspaceID.removeValue(forKey: workspaceID)
            supersedeExplicitRootEdits(workspaceID: workspaceID)
            removeRootReconciliationTarget(workspaceID: workspaceID)
            return
        }
        guard snapshot.revisions.workingRevision >= (domainWorkspaceRevisionsByID[workspaceID]?.workingRevision ?? 0),
              snapshot.revisions.savedRevision >= (domainWorkspaceRevisionsByID[workspaceID]?.savedRevision ?? 0) else { return }
        do {
            let canonical = try Self.decodeDomainWorkspaceProjection(documentBytes: snapshot.document.documentBytes, fileURL: snapshot.document.fileURL)
            applyDomainAuthorityBaseline(workspaceID: workspaceID, revisions: snapshot.revisions, digest: snapshot.document.contentDigest, health: snapshot.health, catalogRevision: domainWorkspaceCatalogRevision)
            observeCanonicalRoots(canonical, revisions: snapshot.revisions)
        } catch { reportDomainProjectionFailure(error) }
    }

    // MARK: - Accepted primary-root reconciliation

    private struct RootTarget {
        let manifest: WorkspacePrimaryRootManifest
        let generation: UInt64
    }

    private struct RootRequest {
        let ticket: WorkspaceRootReconciliationTicket
        let manifest: WorkspacePrimaryRootManifest
        let reconcile: Bool
        var capturedRoots: [WorkspaceRootRef]?
        var additionalDirectoryPaths: [String] = []
        var allowsRefresh = false
        var attemptID = UUID()
    }

    private struct RootFlight {
        let id: UUID
        let request: RootRequest
        let task: Task<Void, Never>
        var retiring = false
    }

    private struct RootWaiter {
        var attemptID: UUID
        let ticket: WorkspaceRootReconciliationTicket
        let continuation: CheckedContinuation<WorkspacePrimaryRootSnapshot, Error>
        let timer: Task<Void, Never>?
    }

    private var rootTargets: [UUID: RootTarget] = [:]
    private var rootIntentSequence: UInt64 = 0
    private var rootEditBlocks: [UUID: Set<UUID>] = [:]
    private var rootActivationGeneration: UInt64 = 0
    private var rootReconciliationClosing = false
    private let rootDirectoryProbe = WorkspaceRootDirectoryProbe()
    private var rootFlight: RootFlight?
    private var pendingRootRequests: [RootRequest] = []
    private var rootCompleted: (attemptID: UUID, ticket: WorkspaceRootReconciliationTicket, result: Result<WorkspacePrimaryRootSnapshot, Error>)?
    private var rootWaiters: [UUID: RootWaiter] = [:]
    private var rootOperationAttempt: (ticket: WorkspaceRootReconciliationTicket, id: UUID)?

    #if DEBUG
        struct RootReconciliationTestEvent {
            enum Phase { case observationResponse, probeResponse, beforeUnload, beforeLoad, beforeReorder, beforeCompletion }
            let attemptID: UUID
            let ticket: WorkspaceRootReconciliationTicket
            let phase: Phase
            let rootIndex: Int?
        }

        enum RootCheckpointFailureForTesting: Error { case scopeMismatch, unstable, savedBytesUnverified }

        /// Safe to export: paths/documents/digests are compared in memory, never stored here.
        struct RootCheckpointForTesting {
            let ticket: WorkspaceRootReconciliationTicket
            let publicationSequence: UInt64
            let workingRevision: UInt64
            let savedRevision: UInt64
            let rootIDs: [UUID]
            let expectedCount: Int
            let workingMatchesExpected: Bool
            let savedMatchesExpected: Bool
            let managerMatchesExpected: Bool
            let storeMatchesExpected: Bool
            let shellsMatchExpected: Bool
            let exactIDsMatch: Bool
            let diskMatchesSaved: Bool
            var converged: Bool {
                workingMatchesExpected && savedMatchesExpected && managerMatchesExpected &&
                    storeMatchesExpected && shellsMatchExpected && exactIDsMatch && diskMatchesSaved
            }
        }

        @MainActor
        final class RootPreloadGateForTesting {
            let windowID: Int
            let workspaceID: UUID
            let activationGeneration: UInt64
            let rootIndex: Int
            fileprivate let expectedPath: String
            private(set) var event: RootReconciliationTestEvent?
            var didHold: (@MainActor () -> Void)?
            private var continuation: CheckedContinuation<Void, Never>?
            private var released = false

            fileprivate init(windowID: Int, workspaceID: UUID, activationGeneration: UInt64, rootIndex: Int, expectedPath: String) {
                self.windowID = windowID
                self.workspaceID = workspaceID
                self.activationGeneration = activationGeneration
                self.rootIndex = rootIndex
                self.expectedPath = expectedPath
            }

            fileprivate func hold(_ event: RootReconciliationTestEvent, path: String?) async {
                guard !released, self.event == nil, event.phase == .beforeLoad,
                      event.ticket.workspaceID == workspaceID,
                      event.ticket.activationGeneration == activationGeneration,
                      event.rootIndex == rootIndex, path == expectedPath else { return }
                // Bind once to the actual attempt; subsequent attempts cannot consume this gate.
                self.event = event
                didHold?()
                guard !released else { return }
                await withCheckedContinuation { continuation = $0 }
            }

            func release() {
                released = true
                didHold = nil
                let pending = continuation
                continuation = nil
                pending?.resume()
            }
        }

        private var rootPreloadGateForTesting: RootPreloadGateForTesting?
        var currentRootReconciliationTicketForTesting: WorkspaceRootReconciliationTicket? {
            rootOperationAttempt?.ticket
        }

        func armRootPreloadGateForTesting(windowID: Int, workspaceID: UUID, rootIndex: Int, expectedPath: String) throws -> RootPreloadGateForTesting {
            guard !rootReconciliationClosing, rootPreloadGateForTesting == nil,
                  domainWorkspaceAuthorityClient?.windowID == windowID, activeWorkspaceID == workspaceID,
                  rootIndex >= 0, let path = fileManager.workspaceRootIdentity(for: expectedPath)
            else {
                throw RootCheckpointFailureForTesting.scopeMismatch
            }
            let gate = RootPreloadGateForTesting(
                windowID: windowID,
                workspaceID: workspaceID,
                activationGeneration: rootActivationGeneration,
                rootIndex: rootIndex,
                expectedPath: path
            )
            rootPreloadGateForTesting = gate
            return gate
        }

        func clearRootPreloadGateForTesting() {
            rootPreloadGateForTesting?.release()
            rootPreloadGateForTesting = nil
        }

        /// Call with the action's ticket, without manufacturing a second reconciliation request.
        /// An unstable bracket is inconclusive. Saved-document assertions require verified file bytes.
        func captureRootCheckpointForTesting(windowID: Int, ticket: WorkspaceRootReconciliationTicket, expectedRepoPaths: [String]) async throws -> RootCheckpointForTesting {
            guard let client = domainWorkspaceAuthorityClient, client.windowID == windowID else { throw RootCheckpointFailureForTesting.scopeMismatch }
            let ready = try await awaitRootReconciliationCompletion(ticket: ticket)
            let expected = rootManifest(expectedRepoPaths)
            guard expected.invalidEntryCount == 0, !expected.orderedPaths.isEmpty else { throw RootCheckpointFailureForTesting.scopeMismatch }
            let catalogBefore = await client.snapshot()
            guard let canonical = await client.canonicalWorkspaceSnapshot(ticket.workspaceID),
                  let saved = await client.store.savedStateForTesting(ticket.workspaceID),
                  let model = workspace(withID: ticket.workspaceID) else { throw RootCheckpointFailureForTesting.unstable }
            let version = stateVersionByWorkspaceID[ticket.workspaceID, default: 0]
            let shells = fileManager.visibleRootShellProjections
            let url = canonical.document.fileURL
            let diskBytes = try await Task.detached(priority: .utility) { try Data(contentsOf: url) }.value
            let observation = await fileManager.workspaceFileContextStore.primaryRootReadinessObservation(orderedPaths: expected.orderedPaths)
            let diskAfter = try await Task.detached(priority: .utility) { try Data(contentsOf: url) }.value
            let observationAfter = await fileManager.workspaceFileContextStore.primaryRootReadinessObservation(orderedPaths: expected.orderedPaths)
            let savedAfter = await client.store.savedStateForTesting(ticket.workspaceID)
            let canonicalAfter = await client.canonicalWorkspaceSnapshot(ticket.workspaceID)
            let catalogAfter = await client.snapshot()
            try checkRootReadinessConsumer(ticket)
            guard catalogBefore.publicationSequence == catalogAfter.publicationSequence,
                  canonical == canonicalAfter, saved == savedAfter, diskBytes == diskAfter,
                  observation == observationAfter, workspace(withID: ticket.workspaceID) == model,
                  stateVersionByWorkspaceID[ticket.workspaceID, default: 0] == version,
                  fileManager.visibleRootShellProjections == shells else { throw RootCheckpointFailureForTesting.unstable }
            guard saved.revision == canonical.revisions.savedRevision,
                  DomainContentDigest.sha256(diskBytes) == saved.digest else { throw RootCheckpointFailureForTesting.savedBytesUnverified }
            let disk = try JSONDecoder().decode(WorkspaceModel.self, from: diskBytes)
            let expectedPaths = expected.orderedPaths
            return RootCheckpointForTesting(
                ticket: ticket,
                publicationSequence: catalogAfter.publicationSequence,
                workingRevision: canonical.revisions.workingRevision,
                savedRevision: saved.revision,
                rootIDs: ready.roots.map(\.id),
                expectedCount: expectedPaths.count,
                workingMatchesExpected: rootManifest(canonical.document.metadata.repoPaths) == expected,
                savedMatchesExpected: rootManifest(disk.repoPaths) == expected,
                managerMatchesExpected: rootManifest(model.repoPaths) == expected,
                storeMatchesExpected: observation.requestedRoots.map(\.standardizedFullPath) == expectedPaths &&
                    Set(observation.primaryRoots.map(\.standardizedFullPath)) == Set(expectedPaths) &&
                    observation.missingPaths.isEmpty && observation.wrongKindPaths.isEmpty && observation.nonqueryablePaths.isEmpty,
                shellsMatchExpected: shells.map(\.standardizedFullPath) == expectedPaths,
                exactIDsMatch: observation.requestedRoots == ready.roots && shells.map(\.id) == ready.roots.map(\.id),
                diskMatchesSaved: true
            )
        }

        var rootNotificationDidFinishForTesting: (@MainActor (UUID) -> Void)?
        var rootReconciliationGateForTesting: (@MainActor (RootReconciliationTestEvent) async -> Void)?
        var rootDirectoryProbeCheckpointForTesting: WorkspaceRootDirectoryProbe.Checkpoint?
        var rootReconciliationWaiterCountDidChangeForTesting: (@MainActor (Int) -> Void)?
        var rootProbeFailureForTesting: WorkspaceRootReadinessFailure.Availability?
        private var rootAttemptStartsForTesting = 0
        private var rootProbeBatchesForTesting = 0
        var rootReconciliationStateForTesting: (attemptID: UUID?, waiterCount: Int, attemptStarts: Int, probeBatches: Int, hasPending: Bool, hasCompleted: Bool, outstandingProbes: Int) {
            (rootFlight?.id, rootWaiters.count, rootAttemptStartsForTesting, rootProbeBatchesForTesting, !pendingRootRequests.isEmpty, rootCompleted != nil, rootDirectoryProbe.outstandingCount)
        }
    #endif

    /// W4 feeds only accepted canonical intent here, not optimistic model overlays.
    func acceptRootReconciliationTarget(workspaceID: UUID, repoPaths: [String]) {
        guard !rootReconciliationClosing, workspace(withID: workspaceID) != nil else { return }
        let manifest = WorkspacePrimaryRootManifest(normalizedPaths: repoPaths.map { fileManager.workspaceRootIdentity(for: $0) })
        guard rootTargets[workspaceID]?.manifest != manifest else { return }
        // One monotonic scalar avoids tombstone history and prevents a removed/recreated
        // target with the same workspace ID from reviving an earlier ticket.
        rootIntentSequence += 1
        rootTargets[workspaceID] = RootTarget(manifest: manifest, generation: rootIntentSequence)
        invalidateRootReconciliation(workspaceID: workspaceID, reason: .staleInvocation)
        pendingRepoPathSyncWorkspaceIDs.insert(workspaceID)
    }

    /// Registration is synchronous and precedes the explicit edit's first suspension.
    func beginRootReconciliationEdit(workspaceID: UUID, operationID: UUID) {
        guard !rootReconciliationClosing else { return }
        rootEditBlocks[workspaceID, default: []].insert(operationID)
        if let flight = rootFlight, !flight.retiring, flight.request.ticket.workspaceID == workspaceID {
            var retry = flight.request
            retry.attemptID = UUID()
            for id in rootWaiters.keys where rootWaiters[id]?.attemptID == flight.id {
                rootWaiters[id]?.attemptID = retry.attemptID
            }
            if rootOperationAttempt?.id == flight.id {
                rootOperationAttempt = (retry.ticket, retry.attemptID)
            }
            retireRootFlight()
            // An edit block is not a root-intent change. Preserve queued operations
            // and their consumers until canonical acceptance invalidates the ticket.
            pendingRootRequests.insert(retry, at: 0)
            rootCompleted = nil
        }
    }

    func endRootReconciliationEdit(workspaceID: UUID, operationID: UUID) {
        rootEditBlocks[workspaceID]?.remove(operationID)
        if rootEditBlocks[workspaceID]?.isEmpty == true {
            rootEditBlocks.removeValue(forKey: workspaceID)
        }
        startPendingRootReconciliation()
    }

    /// Deletion settles consumers now; lifecycle cleanup is joined independently.
    func removeRootReconciliationTarget(workspaceID: UUID) {
        rootTargets.removeValue(forKey: workspaceID)
        rootEditBlocks.removeValue(forKey: workspaceID)
        pendingRepoPathSyncWorkspaceIDs.remove(workspaceID)
        invalidateRootReconciliation(workspaceID: workspaceID, reason: .workspaceUnavailable)
    }

    private func rootActivationDidChange() {
        rootActivationGeneration += 1
        invalidateRootReconciliation(workspaceID: nil, reason: .staleInvocation)
        if let activeWorkspaceID {
            requestRootReconciliation(workspaceID: activeWorkspaceID)
        }
    }

    @discardableResult
    func requestRootReconciliation(workspaceID: UUID, allowsRefresh: Bool = false) -> WorkspaceRootReconciliationTicket? {
        guard !rootReconciliationClosing, let workspace = workspace(withID: workspaceID) else { return nil }
        if rootTargets[workspaceID] == nil {
            guard let accepted = canonicalRootStateByWorkspaceID[workspaceID]?.repoPaths
                ?? (domainWorkspaceAuthorityClient == nil || workspace.isEphemeral ? workspace.repoPaths : nil) else { return nil }
            acceptRootReconciliationTarget(workspaceID: workspaceID, repoPaths: accepted)
        }
        guard let target = rootTargets[workspaceID] else { return nil }
        let ticket = rootTicket(workspaceID: workspaceID, target: target)
        guard activeWorkspaceID == workspaceID else {
            pendingRepoPathSyncWorkspaceIDs.insert(workspaceID)
            return ticket
        }
        let attemptID = enqueueRootRequest(RootRequest(ticket: ticket, manifest: target.manifest, reconcile: true, allowsRefresh: allowsRefresh))
        rootOperationAttempt = (ticket, attemptID)
        return ticket
    }

    private func rootTicket(workspaceID: UUID, target: RootTarget) -> WorkspaceRootReconciliationTicket {
        WorkspaceRootReconciliationTicket(workspaceID: workspaceID, activationGeneration: rootActivationGeneration, rootIntentGeneration: target.generation)
    }

    private func rootRequestsCanShare(_ owned: RootRequest, _ requested: RootRequest) -> Bool {
        owned.ticket == requested.ticket &&
            owned.additionalDirectoryPaths == requested.additionalDirectoryPaths &&
            (owned.reconcile || !requested.reconcile) &&
            (!requested.allowsRefresh || owned.allowsRefresh) &&
            (owned.reconcile || owned.capturedRoots == requested.capturedRoots)
    }

    private func rootRequestsHaveSameOwnership(_ owned: RootRequest, _ requested: RootRequest) -> Bool {
        owned.ticket == requested.ticket && owned.manifest == requested.manifest
    }

    @discardableResult
    private func enqueueRootRequest(_ request: RootRequest) -> UUID {
        if let flight = rootFlight, !flight.retiring, rootRequestsCanShare(flight.request, request) {
            return flight.id
        }
        if let pending = pendingRootRequests.first(where: { rootRequestsCanShare($0, request) }) {
            return pending.attemptID
        }

        // Same-ticket observers are independent consumers. When their captured IDs,
        // provider directories, or reconcile requirements differ, preserve each request
        // in FIFO order rather than making interleaving act like a root change.
        let activeFlightRequest = rootFlight.flatMap { $0.retiring ? nil : $0.request }
        let existingRequests = pendingRootRequests + (activeFlightRequest.map { [$0] } ?? [])
        if let incompatibleOwner = existingRequests.first(where: { !rootRequestsHaveSameOwnership($0, request) }) {
            for pending in pendingRootRequests {
                settleRootWaiters(attemptID: pending.attemptID, result: .failure(rootFailure(.rootsChanging, manifest: pending.manifest)))
            }
            pendingRootRequests.removeAll()
            if let flight = rootFlight, !flight.retiring {
                settleRootWaiters(attemptID: flight.id, result: .failure(rootFailure(.rootsChanging, manifest: incompatibleOwner.manifest)))
                retireRootFlight()
            }
        }
        rootCompleted = nil
        pendingRootRequests.append(request)
        pendingRepoPathSyncWorkspaceIDs.insert(request.ticket.workspaceID)
        startPendingRootReconciliation()
        return request.attemptID
    }

    /// W4 calls after switch/refresh deferral, before removing pending membership.
    func resumePendingRootReconciliation() {
        startPendingRootReconciliation()
    }

    private func startPendingRootReconciliation() {
        guard !rootReconciliationClosing, rootFlight == nil, !isSwitchingWorkspace else { return }
        let requestIndex = isRefreshing
            ? pendingRootRequests.firstIndex(where: { $0.allowsRefresh })
            : pendingRootRequests.indices.first
        guard let requestIndex else { return }
        let request = pendingRootRequests[requestIndex]
        guard activeWorkspaceID == request.ticket.workspaceID,
              rootEditBlocks[request.ticket.workspaceID]?.isEmpty != false else { return }
        pendingRootRequests.remove(at: requestIndex)
        if !pendingRootRequests.contains(where: { $0.ticket.workspaceID == request.ticket.workspaceID }) {
            pendingRepoPathSyncWorkspaceIDs.remove(request.ticket.workspaceID)
        }
        let id = request.attemptID
        #if DEBUG
            rootAttemptStartsForTesting += 1
        #endif
        let task = Task { @MainActor [weak self] in
            // No strong manager local survives an awaited store, gate, probe or lifecycle step.
            let result: Result<WorkspacePrimaryRootSnapshot, Error>
            do {
                result = try await .success(Self.runRootAttempt(id: id, request: request, owner: { [weak self] in self }))
            } catch { result = .failure(error) }
            self?.finishRootAttempt(id: id, request: request, result: result)
        }
        rootFlight = RootFlight(id: id, request: request, task: task)
    }

    private func rootFailure(_ reason: WorkspaceRootReadinessFailure.Reason, manifest: WorkspacePrimaryRootManifest? = nil, loaded: Int = 0, missing: Int? = nil) -> WorkspaceRootReadinessFailure {
        let count = manifest?.orderedPaths.count ?? 0
        return WorkspaceRootReadinessFailure(reason: reason, expectedCount: count, loadedCount: loaded, missingCount: missing ?? max(0, count - loaded))
    }

    private func checkRootTicket(_ ticket: WorkspaceRootReconciliationTicket) throws {
        guard !rootReconciliationClosing else { throw CancellationError() }
        guard workspace(withID: ticket.workspaceID) != nil, let target = rootTargets[ticket.workspaceID] else {
            throw rootFailure(.workspaceUnavailable)
        }
        if target.manifest.orderedPaths.isEmpty, target.manifest.invalidEntryCount == 0 {
            throw rootFailure(.emptyConfiguration, manifest: target.manifest)
        }
        guard target.manifest.invalidEntryCount == 0 else { throw rootFailure(.invalidConfiguration, manifest: target.manifest) }
        guard activeWorkspaceID == ticket.workspaceID else { throw rootFailure(.workspaceInactive, manifest: target.manifest) }
        guard rootTicket(workspaceID: ticket.workspaceID, target: target) == ticket else {
            throw rootFailure(.staleInvocation, manifest: target.manifest)
        }
    }

    private func checkRootReadinessConsumer(_ ticket: WorkspaceRootReconciliationTicket) throws {
        try Task.checkCancellation()
        try checkRootTicket(ticket)
        guard rootEditBlocks[ticket.workspaceID]?.isEmpty != false else {
            throw rootFailure(.rootsChanging, manifest: rootTargets[ticket.workspaceID]?.manifest)
        }
    }

    private func rootStepDependencies(id: UUID, request: RootRequest) throws -> (WorkspaceFilesViewModel, WorkspaceModel) {
        try checkRootTicket(request.ticket)
        try Task.checkCancellation()
        guard rootFlight?.id == id, rootFlight?.retiring == false,
              rootEditBlocks[request.ticket.workspaceID]?.isEmpty != false else { throw CancellationError() }
        return (fileManager, workspace(withID: request.ticket.workspaceID)!)
    }

    private static func runRootAttempt(
        id: UUID, request: RootRequest, owner: @MainActor () -> WorkspaceManagerViewModel?
    ) async throws -> WorkspacePrimaryRootSnapshot {
        func dependencies() throws -> (WorkspaceFilesViewModel, WorkspaceModel) {
            guard let manager = owner() else { throw CancellationError() }
            return try manager.rootStepDependencies(id: id, request: request)
        }
        #if DEBUG
            func gate(_ phase: RootReconciliationTestEvent.Phase, rootIndex: Int? = nil) async throws {
                _ = try dependencies()
                if let scopedGate = owner()?.rootPreloadGateForTesting {
                    let path = rootIndex.flatMap { request.manifest.orderedPaths.indices.contains($0) ? request.manifest.orderedPaths[$0] : nil }
                    await scopedGate.hold(RootReconciliationTestEvent(attemptID: id, ticket: request.ticket, phase: phase, rootIndex: rootIndex), path: path)
                    _ = try dependencies()
                }
                let hook = owner()?.rootReconciliationGateForTesting
                await hook?(RootReconciliationTestEvent(attemptID: id, ticket: request.ticket, phase: phase, rootIndex: rootIndex))
                _ = try dependencies()
            }
        #endif
        func probe(_ paths: [String]) async throws -> WorkspaceRootReadinessFailure.Availability? {
            _ = try dependencies()
            #if DEBUG
                owner()?.rootProbeBatchesForTesting += 1
                let injected = owner()?.rootProbeFailureForTesting
                let checkpoint = owner()?.rootDirectoryProbeCheckpointForTesting
            #else
                let checkpoint: WorkspaceRootDirectoryProbe.Checkpoint? = nil
            #endif
            guard let directoryProbe = owner()?.rootDirectoryProbe else { throw CancellationError() }
            let result: WorkspaceRootReadinessFailure.Availability?
            do {
                result = try await directoryProbe.run(
                    paths: paths,
                    attemptID: id,
                    checkpoint: checkpoint
                )
            } catch is WorkspaceRootDirectoryProbe.CapacityExceeded {
                throw WorkspaceRootReadinessFailure(
                    reason: .rootsChanging,
                    expectedCount: request.manifest.orderedPaths.count,
                    loadedCount: 0,
                    missingCount: request.manifest.orderedPaths.count
                )
            }
            _ = try dependencies()
            #if DEBUG
                try await gate(.probeResponse)
                return injected ?? result
            #else
                return result
            #endif
        }
        let (files, _) = try dependencies()
        let store = files.workspaceFileContextStore
        let paths = request.manifest.orderedPaths
        var observation = await store.primaryRootReadinessObservation(orderedPaths: paths)
        _ = try dependencies()
        #if DEBUG
            try await gate(.observationResponse)
        #endif
        func failure(_ reason: WorkspaceRootReadinessFailure.Reason) -> WorkspaceRootReadinessFailure {
            WorkspaceRootReadinessFailure(
                reason: reason,
                expectedCount: paths.count,
                loadedCount: observation.primaryRoots.count,
                missingCount: observation.missingPaths.count
            )
        }
        if let captured = request.capturedRoots, captured != observation.requestedRoots {
            throw failure(.staleInvocation)
        }
        guard observation.wrongKindPaths.isEmpty else { throw failure(.wrongRootKind) }
        if request.reconcile {
            let desired = Set(paths)
            for root in observation.primaryRoots where !desired.contains(root.standardizedFullPath) {
                _ = try dependencies()
                #if DEBUG
                    try await gate(.beforeUnload)
                #endif
                // Pin the observed lifetime: a shell-less actor root still unloads, and a
                // same-path replacement is left alone and reported as a stale invocation.
                let unload = await files.unloadRootFolder(root, kind: .primaryWorkspace)
                _ = try dependencies()
                if unload == .superseded { throw failure(.staleInvocation) }
            }
            let loaded = Set(observation.requestedRoots.map(\.standardizedFullPath))
            let shells = Set(files.visibleRootShellProjections.map(\.fullPath))
            for (index, path) in paths.enumerated() where !loaded.contains(path) || !shells.contains(path) {
                _ = try dependencies()
                #if DEBUG
                    try await gate(.beforeLoad, rootIndex: index)
                #endif
                let (_, currentWorkspace) = try dependencies()
                do {
                    try await files.loadFolder(at: URL(fileURLWithPath: path, isDirectory: true), for: currentWorkspace, freshStart: false)
                } catch {
                    _ = try dependencies()
                    let unavailable = try await probe([path])
                    _ = try dependencies()
                    throw failure(.rootsUnavailable(unavailable ?? .loadFailed))
                }
                _ = try dependencies()
            }
            _ = try dependencies()
            #if DEBUG
                try await gate(.beforeReorder)
            #endif
            files.reorderRootFolders(to: paths)
            observation = await store.primaryRootReadinessObservation(orderedPaths: paths)
            _ = try dependencies()
        }
        guard observation.wrongKindPaths.isEmpty else { throw failure(.wrongRootKind) }
        var seenProbePaths = Set<String>()
        let probePaths = (paths + request.additionalDirectoryPaths).filter { seenProbePaths.insert($0).inserted }
        let unavailable = try await probe(probePaths)
        _ = try dependencies()
        #if DEBUG
            try await gate(.beforeCompletion)
        #endif
        let finalObservation = await store.primaryRootReadinessObservation(orderedPaths: paths)
        _ = try dependencies()
        guard finalObservation.requestedRoots == observation.requestedRoots else { throw failure(.staleInvocation) }
        observation = finalObservation
        guard observation.wrongKindPaths.isEmpty else { throw failure(.wrongRootKind) }
        if let unavailable {
            throw failure(.rootsUnavailable(unavailable))
        }
        guard observation.missingPaths.isEmpty, observation.nonqueryablePaths.isEmpty,
              Set(observation.primaryRoots.map(\.standardizedFullPath)) == Set(paths) else { throw failure(.incompleteProjection) }
        return WorkspacePrimaryRootSnapshot(ticket: request.ticket, roots: observation.requestedRoots)
    }

    private func finishRootAttempt(id: UUID, request: RootRequest, result: Result<WorkspacePrimaryRootSnapshot, Error>) {
        guard let flight = rootFlight, flight.id == id else { return }
        rootFlight = nil
        #if DEBUG
            let outcome = switch result {
            case .success: "ready"
            case let .failure(failure as WorkspaceRootReadinessFailure): String(describing: failure.reason)
            case .failure: "cancelled"
            }
            print("ISSUE944 W3 attempt=\(id) workspace=\(request.ticket.workspaceID) activation=\(request.ticket.activationGeneration) intent=\(request.ticket.rootIntentGeneration) retired=\(flight.retiring) outcome=\(outcome)")
        #endif
        if !flight.retiring, !rootReconciliationClosing {
            rootCompleted = (id, request.ticket, result)
            settleRootWaiters(attemptID: id, result: result)
        }
        startPendingRootReconciliation()
    }

    private func retireRootFlight() {
        rootFlight?.retiring = true
        rootFlight?.task.cancel()
    }

    private func invalidateRootReconciliation(workspaceID: UUID?, reason: WorkspaceRootReadinessFailure.Reason) {
        if workspaceID == nil || rootFlight?.request.ticket.workspaceID == workspaceID {
            retireRootFlight()
        }
        pendingRootRequests.removeAll { request in
            workspaceID == nil || request.ticket.workspaceID == workspaceID
        }
        if workspaceID == nil || rootCompleted?.ticket.workspaceID == workspaceID {
            rootCompleted = nil
        }
        if workspaceID == nil || rootOperationAttempt?.ticket.workspaceID == workspaceID {
            rootOperationAttempt = nil
        }
        for (id, waiter) in rootWaiters where workspaceID == nil || waiter.ticket.workspaceID == workspaceID {
            settleRootWaiter(id: id, result: .failure(rootFailure(reason)))
        }
    }

    /// Independent bounded admission. Timer/cancellation removes a continuation, never joins the worker.
    func awaitRootReconciliation(ticket: WorkspaceRootReconciliationTicket, deadline: ContinuousClock.Instant) async throws -> WorkspacePrimaryRootSnapshot {
        let snapshot = try await waitForRootReconciliation(ticket: ticket, deadline: deadline)
        try checkRootReadinessConsumer(ticket)
        return snapshot
    }

    /// Operation-owned lifecycle completion has no admission timeout; cancellation detaches only this consumer.
    func awaitRootReconciliationCompletion(ticket: WorkspaceRootReconciliationTicket) async throws -> WorkspacePrimaryRootSnapshot {
        let snapshot = try await waitForRootReconciliation(ticket: ticket, deadline: nil)
        try checkRootReadinessConsumer(ticket)
        return snapshot
    }

    private func waitForRootReconciliation(ticket: WorkspaceRootReconciliationTicket, attemptID requestedAttemptID: UUID? = nil, deadline: ContinuousClock.Instant?) async throws -> WorkspacePrimaryRootSnapshot {
        try Task.checkCancellation()
        try checkRootTicket(ticket)
        if let deadline, deadline <= .now {
            throw rootFailure(.rootsChanging, manifest: rootTargets[ticket.workspaceID]?.manifest)
        }
        guard let attemptID = requestedAttemptID ?? (rootOperationAttempt?.ticket == ticket ? rootOperationAttempt?.id : nil) else { throw rootFailure(.staleInvocation) }
        if let completed = rootCompleted, completed.attemptID == attemptID {
            return try completed.result.get()
        }
        guard rootFlight?.id == attemptID || pendingRootRequests.contains(where: { $0.attemptID == attemptID }) else {
            throw rootFailure(.staleInvocation)
        }
        let id = UUID()
        let snapshot: WorkspacePrimaryRootSnapshot = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = deadline.map { deadline in
                    Task { @MainActor [weak self] in
                        do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                        guard let self else { return }
                        settleRootWaiter(id: id, result: .failure(rootFailure(.rootsChanging, manifest: rootTargets[ticket.workspaceID]?.manifest)))
                    }
                }
                rootWaiters[id] = RootWaiter(attemptID: attemptID, ticket: ticket, continuation: continuation, timer: timer)
                #if DEBUG
                    rootReconciliationWaiterCountDidChangeForTesting?(rootWaiters.count)
                #endif
                if Task.isCancelled {
                    settleRootWaiter(id: id, result: .failure(CancellationError()))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.settleRootWaiter(id: id, result: .failure(CancellationError())) }
        }
        // Completion delivery and consumer resumption are distinct actor turns.
        try checkRootReadinessConsumer(ticket)
        return snapshot
    }

    private func settleRootWaiter(id: UUID, result: Result<WorkspacePrimaryRootSnapshot, Error>) {
        guard let waiter = rootWaiters.removeValue(forKey: id) else { return }
        waiter.timer?.cancel()
        removePendingValidationIfUnobserved(attemptID: waiter.attemptID)
        #if DEBUG
            rootReconciliationWaiterCountDidChangeForTesting?(rootWaiters.count)
        #endif
        waiter.continuation.resume(with: result)
    }

    private func removePendingValidationIfUnobserved(attemptID: UUID) {
        guard !rootWaiters.values.contains(where: { $0.attemptID == attemptID }),
              let index = pendingRootRequests.firstIndex(where: { $0.attemptID == attemptID && !$0.reconcile })
        else { return }
        let removed = pendingRootRequests.remove(at: index)
        if !pendingRootRequests.contains(where: { $0.ticket.workspaceID == removed.ticket.workspaceID }) {
            pendingRepoPathSyncWorkspaceIDs.remove(removed.ticket.workspaceID)
        }
        startPendingRootReconciliation()
    }

    private func settleRootWaiters(attemptID: UUID, result: Result<WorkspacePrimaryRootSnapshot, Error>) {
        for (id, waiter) in rootWaiters where waiter.attemptID == attemptID {
            settleRootWaiter(id: id, result: result)
        }
    }

    func readyPrimaryRootSnapshot(workspaceID: UUID, expectedRepoPaths: [String], deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(2))) async throws -> WorkspacePrimaryRootSnapshot {
        try Task.checkCancellation()
        guard !rootReconciliationClosing else { throw CancellationError() }
        guard let workspace = workspace(withID: workspaceID) else { throw rootFailure(.workspaceUnavailable) }
        // Presentation may outlive canonical deletion while its bridge publication is pending.
        // Only legacy/ephemeral workspaces may initialize authority from that presentation.
        if rootTargets[workspaceID] == nil, domainWorkspaceAuthorityClient != nil, !workspace.isEphemeral {
            throw rootFailure(.workspaceUnavailable)
        }
        let expected = WorkspacePrimaryRootManifest(normalizedPaths: expectedRepoPaths.map { fileManager.workspaceRootIdentity(for: $0) })
        if expected.orderedPaths.isEmpty, expected.invalidEntryCount == 0 {
            throw rootFailure(.emptyConfiguration, manifest: expected)
        }
        guard expected.invalidEntryCount == 0 else { throw rootFailure(.invalidConfiguration, manifest: expected) }
        if rootTargets[workspaceID] == nil {
            acceptRootReconciliationTarget(workspaceID: workspaceID, repoPaths: workspace.repoPaths)
        }
        guard let target = rootTargets[workspaceID] else { throw rootFailure(.workspaceUnavailable) }
        let ticket = rootTicket(workspaceID: workspaceID, target: target)
        try checkRootTicket(ticket)
        guard expected == target.manifest else { throw rootFailure(.staleInvocation, manifest: expected) }
        let attemptID = enqueueRootRequest(RootRequest(ticket: ticket, manifest: target.manifest, reconcile: true))
        rootOperationAttempt = (ticket, attemptID)
        let snapshot = try await waitForRootReconciliation(ticket: ticket, attemptID: attemptID, deadline: deadline)
        try checkRootReadinessConsumer(ticket)
        return snapshot
    }

    func validatePrimaryRootSnapshot(_ snapshot: WorkspacePrimaryRootSnapshot, additionalDirectoryPaths: [String] = []) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        try checkRootTicket(snapshot.ticket)
        guard let target = rootTargets[snapshot.ticket.workspaceID],
              snapshot.roots.map(\.standardizedFullPath) == target.manifest.orderedPaths else { throw rootFailure(.staleInvocation) }
        let directories = WorkspacePrimaryRootManifest(normalizedPaths: additionalDirectoryPaths.map { fileManager.workspaceRootIdentity(for: $0) })
        guard directories.invalidEntryCount == 0 else { throw rootFailure(.invalidConfiguration, manifest: target.manifest) }
        let attemptID = enqueueRootRequest(RootRequest(
            ticket: snapshot.ticket,
            manifest: target.manifest,
            reconcile: false,
            capturedRoots: snapshot.roots,
            additionalDirectoryPaths: directories.orderedPaths
        ))
        defer { removePendingValidationIfUnobserved(attemptID: attemptID) }
        let current = try await waitForRootReconciliation(ticket: snapshot.ticket, attemptID: attemptID, deadline: deadline)
        guard current.roots == snapshot.roots else { throw rootFailure(.staleInvocation, manifest: target.manifest) }
        try checkRootReadinessConsumer(snapshot.ticket)
    }

    func beginRootReconciliationShutdown() {
        #if DEBUG
            clearRootPreloadGateForTesting()
        #endif
        rootReconciliationClosing = true
        rootNotificationTasks.values.forEach { $0.cancel() }
        rootOperationAttempt = nil
        rootActivationGeneration += 1
        retireRootFlight()
        pendingRootRequests.removeAll()
        rootCompleted = nil
        pendingRepoPathSyncWorkspaceIDs.removeAll()
        rootTargets.removeAll()
        rootEditBlocks.removeAll()
        for id in rootWaiters.keys {
            settleRootWaiter(id: id, result: .failure(CancellationError()))
        }
    }

    func cancelRootReconciliationForLifecycleTransition() {
        // Claiming teardown changes ownership before activeWorkspaceID's later didSet.
        rootActivationGeneration += 1
        invalidateRootReconciliation(workspaceID: nil, reason: .staleInvocation)
    }

    /// Also used by W4's pre-teardown switch/refresh fence after invalidating old ownership.
    func awaitRootReconciliationShutdown() async {
        while let task = rootFlight?.task {
            await task.value
        }
        if rootReconciliationClosing {
            for task in rootNotificationTasks.values {
                await task.value
            }
        }
    }

    /// Track if the active preset has diverged from its stored file selection
    @Published var activePresetIsDirty: Bool = false

    /// When true, the app will attempt to restore from ~/Downloads/RepoPrompt-Backup folder
    /// Gets set to false after successful restore to prevent future restores
    @AppStorage("shouldAutoRestoreFromDownloadsV2") var shouldAutoRestoreFromDownloads: Bool = true

    // Tracks whether initialization is complete
    private(set) var isInitialized = false
    private var initializationCallbacks: [() -> Void] = []
    private var switchingCompletionCallbacks: [() -> Void] = []

    /// Monotonic, per-manager history: true once any valid selection was assigned. It is not a
    /// second selection authority and never resets, so a later loss of selection is recoverable
    /// while an untouched window never has a first selection invented by catalog projection.
    private var hasEstablishedWorkspaceSelection = false
    /// One-shot ownership of the constructor's initial System Default activation. Retained until
    /// its task finishes cleanup, even after supersession.
    private var initialDefaultActivationAttempt: InitialDefaultActivationAttempt?
    private var initialDefaultActivationTask: Task<Void, Never>?
    /// The clean authority-backed model at the first Default publication, retired on departure.
    private var startupDefaultDeparture: (model: WorkspaceModel, digest: String)?
    var isUnusedAutomaticChat: (@MainActor (UUID) -> Bool)?
    static let agentDeepLinkSwitchReason = "agentDeepLink"
    /// Set as the first statement of `prepareForWindowClose`; never reset.
    private(set) var isPreparingForWindowClose = false
    /// Synchronous Window hook fired when a non-startup activation is requested, before any
    /// await, so a not-yet-dispatched restore can be retired in favor of explicit intent.
    var onNonStartupWorkspaceActivationRequested: (@MainActor () -> Void)?

    /// Computed property to get/set the active workspace using the cache
    var activeWorkspace: WorkspaceModel? {
        get { workspace(withID: activeWorkspaceID) }
        set {
            noteNonStartupWorkspaceActivationRequested()
            // The notification may reentrantly close the window; never publish after close.
            guard !isPreparingForWindowClose else { return }
            activeWorkspaceID = newValue?.id
        }
    }

    private func latchEstablishedWorkspaceSelectionIfValid() {
        guard !hasEstablishedWorkspaceSelection,
              let activeWorkspaceID,
              let workspace = workspace(withID: activeWorkspaceID),
              workspace.consolidatedIntoWorkspaceID == nil,
              !pendingConsolidatedRestoreIDs.contains(activeWorkspaceID)
        else { return }
        hasEstablishedWorkspaceSelection = true
    }

    // MARK: - Initial Default activation ownership

    @MainActor
    private final class InitialDefaultActivationAttempt {
        /// Monotonic: explicit intent or close revokes startup permission for good.
        var isSuperseded = false
        /// Linked only after actual switch admission.
        var switchOperationID: UUID?
        /// Set in the same MainActor turn as the startup-owned active-ID assignment.
        var didPublishSelection = false
    }

    private func initialDefaultActivationMayProceed(_ attempt: InitialDefaultActivationAttempt) -> Bool {
        !attempt.isSuperseded
            && !Task.isCancelled
            && !isPreparingForWindowClose
            && !hasEstablishedWorkspaceSelection
    }

    private func initialDefaultAttempt(owning operationID: UUID) -> InitialDefaultActivationAttempt? {
        guard let attempt = initialDefaultActivationAttempt,
              attempt.switchOperationID == operationID
        else { return nil }
        return attempt
    }

    private func markInitialDefaultActivationSuperseded() {
        guard let attempt = initialDefaultActivationAttempt, !attempt.isSuperseded else { return }
        attempt.isSuperseded = true
        #if DEBUG
            initialDefaultActivationDidSupersedeHandlerForTesting?()
        #endif
    }

    /// Explicit (non-startup) activation entry: revoke startup first, then let Window retire any
    /// not-yet-dispatched restore. Harmless when repeated by wrapper entry points.
    private func noteNonStartupWorkspaceActivationRequested() {
        markInitialDefaultActivationSuperseded()
        onNonStartupWorkspaceActivationRequested?()
    }

    /// Joins startup only when its recorded operation currently owns the switch. An unresolved
    /// Default lookup never delays explicit activation.
    private func joinAdmittedInitialDefaultActivationIfNeeded() async {
        guard let attempt = initialDefaultActivationAttempt,
              let task = initialDefaultActivationTask,
              let operationID = attempt.switchOperationID,
              activeWorkspaceSwitch?.operationID == operationID
        else { return }
        await task.value
    }

    private func explicitActivationCancellation(for workspace: WorkspaceModel) -> WorkspaceSwitchResult? {
        if isPreparingForWindowClose {
            return .cancelled("Workspace switch to \"\(workspace.name)\" was cancelled because the window is closing.")
        }
        guard Task.isCancelled else { return nil }
        return .cancelled("Workspace switch to \"\(workspace.name)\" was cancelled before admission.")
    }

    private func preAdmissionInterruption(
        for workspace: WorkspaceModel,
        initialDefaultAttempt: InitialDefaultActivationAttempt?
    ) -> WorkspaceSwitchResult? {
        if let initialDefaultAttempt {
            guard initialDefaultActivationMayProceed(initialDefaultAttempt) else {
                return .cancelled("Initial workspace activation was superseded before admission.")
            }
            return nil
        }
        return explicitActivationCancellation(for: workspace)
    }

    private func runInitialDefaultActivation(attempt: InitialDefaultActivationAttempt) async {
        let initialSwitchSpan = StartupPhaseLog.begin(.initialDefaultSwitch, window: promptViewModel.windowID)
        defer {
            initialSwitchSpan.end()
            finishInitialDefaultActivation()
        }
        guard initialDefaultActivationMayProceed(attempt) else { return }
        #if DEBUG
            if let initialDefaultResolutionHandlerForTesting {
                guard await initialDefaultResolutionHandlerForTesting() == .proceed else { return }
                guard initialDefaultActivationMayProceed(attempt) else { return }
            }
        #endif
        guard let candidate = await findOrCreatePublishedDefaultWorkspace(),
              initialDefaultActivationMayProceed(attempt)
        else { return }
        // Recheck System identity after the awaited authority lookup before activation.
        guard candidate.isSystemWorkspace,
              workspace(withID: candidate.id)?.isSystemWorkspace == true
        else {
            reportInitialDefaultNonSystemCandidate(workspaceID: candidate.id)
            return
        }
        _ = await performDirectWorkspaceSwitch(
            to: candidate,
            saveState: false,
            reason: "internal",
            deletionToken: nil,
            initialDefaultAttempt: attempt
        )
    }

    /// Clears one-shot startup ownership before initialization callbacks, with no suspension between,
    /// so a queued restore released here never mistakes finished startup for an admitted switch.
    private func finishInitialDefaultActivation() {
        initialDefaultActivationAttempt = nil
        initialDefaultActivationTask = nil
        completeInitialization()
    }

    private func reportInitialDefaultNonSystemCandidate(workspaceID: UUID) {
        reportDomainAuthorityFailure(
            InitialDefaultSelectionError.nonSystemCandidate(workspaceID: workspaceID),
            workspaceID: workspaceID,
            operation: "initial_default_selection"
        )
    }

    /// Startup-only publication fence, evaluated after the existing authority checks and DEBUG
    /// gate. Marks publication in the same MainActor turn as the caller's assignment.
    private func initialDefaultPublicationRejection(
        operationID: UUID,
        workspaceID: UUID
    ) -> WorkspaceSwitchResult? {
        guard let attempt = initialDefaultAttempt(owning: operationID) else { return nil }
        // Closing fences startup recovery too; supersession does not (recovery is not a new
        // startup publication).
        if isPreparingForWindowClose {
            return .cancelled("Initial workspace activation was cancelled because the window is closing.")
        }
        guard recoveringWorkspaceSwitchOperationID != operationID else { return nil }
        guard ownsWorkspaceSwitchOperation(operationID),
              initialDefaultActivationMayProceed(attempt)
        else {
            return .cancelled("Initial workspace activation was superseded before publication.")
        }
        guard workspace(withID: workspaceID)?.isSystemWorkspace == true else {
            reportInitialDefaultNonSystemCandidate(workspaceID: workspaceID)
            return .cancelled("Initial workspace activation rejected a non-System candidate.")
        }
        attempt.didPublishSelection = true
        if let model = workspace(withID: workspaceID), Self.isSyntheticFallbackWorkspace(model),
           !model.normalizationRequiresSave, !model.composeTabsDecodeWasLossy,
           model.composeTabs.count == 1, model.stashedTabs.isEmpty,
           let tab = model.composeTabs.first, tab.id == model.activeComposeTabID,
           tab.activeAgentSessionID == nil, tab.activeChatSessionID == nil,
           model.currentPromptText?.isEmpty != false, tab.promptText.isEmpty,
           tab.selection == .init(), tab.expandedFolders.isEmpty, tab.selectedMetaPromptIDs.isEmpty,
           stateVersionByWorkspaceID[workspaceID, default: 0] == 0,
           !hasUnsavedWorkingPublication(workspaceID: workspaceID),
           let revisions = domainWorkspaceRevisionsByID[workspaceID], revisions.dirtyRevision == nil,
           let digest = domainWorkspaceDigestsByID[workspaceID]
        {
            startupDefaultDeparture = (model, digest)
        }
        return nil
    }

    /// Lifecycle join of owned startup work; never mutates selection or retries.
    func awaitInitialWorkspaceActivationCompletion() async {
        if let initialDefaultActivationTask {
            await initialDefaultActivationTask.value
        }
    }

    /// Returns the workspace with the given identifier, if loaded.
    /// Uses index-based lookup for O(1) performance without duplication.
    func workspace(withID id: UUID?) -> WorkspaceModel? {
        guard let id, let idx = workspaceIndexMap[id], workspaces.indices.contains(idx) else { return nil }
        return workspaces[idx]
    }

    /// Returns one canonical routing snapshot. Production callers read the runtime authority;
    /// isolated legacy owners use their local catalog. A nil result means authoritative decoding
    /// failed, so routing must stop rather than infer ownership from a stale projection.
    func workspaceRoutingCatalogSnapshot() async -> [WorkspaceModel]? {
        guard let domainWorkspaceAuthorityClient else {
            return workspaces
        }
        let snapshot = await domainWorkspaceAuthorityClient.snapshot()
        #if DEBUG
            await workspaceRoutingAuthorityDidSnapshotHandlerForTesting?()
        #endif
        return decodeDomainWorkspaceRoutingSnapshot(snapshot)
    }

    enum PersistentFolderOpenSelection {
        case matched(WorkspaceModel)
        case noMatch
        case recoveryBlocked
        case changed
    }

    /// Read-only persistent command admission uses the same saved recovery checks as resolution.
    func persistentFolderOpenSelection(forFolderPath path: String) async throws -> PersistentFolderOpenSelection {
        guard let canonicalRootPath = WorkspaceRootSetKey(paths: [path]).normalizedPaths.first?.lowercased() else {
            throw PersistentFolderOpenError.invalidFolder
        }
        guard let domainWorkspaceAuthorityClient else {
            return WorkspaceFolderOpenResolver.bestEligibleMatch(forFolderPath: path, in: workspaces)
                .map(PersistentFolderOpenSelection.matched) ?? .noMatch
        }
        let selection = try await domainWorkspaceAuthorityClient.exactRootSelection(canonicalRootPath: canonicalRootPath)
        #if DEBUG
            await workspaceRoutingAuthorityDidSnapshotHandlerForTesting?()
        #endif
        switch selection {
        case let .matched(snapshot):
            do {
                return try .matched(Self.decodeDomainWorkspaceProjection(
                    documentBytes: snapshot.document.documentBytes,
                    fileURL: snapshot.document.fileURL
                ))
            } catch {
                reportDomainProjectionFailure(error)
                throw error
            }
        case .noMatch:
            return .noMatch
        case .recoveryBlocked:
            return .recoveryBlocked
        case .changed:
            return .changed
        }
    }

    private func decodeDomainWorkspaceRoutingSnapshot(
        _ snapshot: DomainWorkspaceCatalogSnapshot
    ) -> [WorkspaceModel]? {
        do {
            return try snapshot.workspaces.map {
                try Self.decodeDomainWorkspaceProjection(
                    documentBytes: $0.document.documentBytes,
                    fileURL: $0.document.fileURL
                )
            }
        } catch {
            Self.logger.error("Domain workspace routing snapshot decode failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Returns the current index for a workspace ID, validating the cached map.
    /// Safe to call after `await` points where `workspaces` may have been mutated.
    private func workspaceIndex(for id: UUID) -> Int? {
        if let idx = workspaceIndexMap[id],
           workspaces.indices.contains(idx),
           workspaces[idx].id == id
        {
            return idx
        }
        // Fallback in case the map is temporarily stale
        return workspaces.firstIndex(where: { $0.id == id })
    }

    nonisolated static func normalizedRepoPathsForComparison(_ paths: [String]) -> [String] {
        paths.map { (($0 as NSString).standardizingPath).lowercased() }
    }

    nonisolated static func repoPathsEquivalent(_ lhs: [String], _ rhs: [String]) -> Bool {
        normalizedRepoPathsForComparison(lhs) == normalizedRepoPathsForComparison(rhs)
    }

    private func recordRepoPathBaseline(for workspace: WorkspaceModel) {
        lastSyncedRepoPathsByWorkspaceID[workspace.id] = workspace.repoPaths
    }

    private func recordRepoPathBaselines(for workspaces: [WorkspaceModel]) {
        for workspace in workspaces {
            recordRepoPathBaseline(for: workspace)
        }
    }

    private func hasLocalRepoPathEdit(for workspace: WorkspaceModel) -> Bool {
        guard let baseline = lastSyncedRepoPathsByWorkspaceID[workspace.id] else { return true }
        return !Self.repoPathsEquivalent(workspace.repoPaths, baseline)
    }

    private func drainPendingRepoPathSyncIfNeeded() {
        guard !isRefreshing, !isSwitchingWorkspace,
              let activeWorkspaceID, workspaceIndex(for: activeWorkspaceID) != nil,
              pendingRepoPathSyncWorkspaceIDs.contains(activeWorkspaceID)
        else { return }
        // The shared worker removes membership only when it can actually start.
        requestRootReconciliation(workspaceID: activeWorkspaceID)
        resumePendingRootReconciliation()
    }

    nonisolated static func workspaceForSavePreservingDiskRepoPaths(
        current: WorkspaceModel,
        diskWorkspace: WorkspaceModel?,
        lastSyncedRepoPaths: [String]?,
        modificationDate: Date = Date()
    ) -> (workspace: WorkspaceModel, preservedDiskRepoPaths: Bool) {
        var merged = current
        let hasLocalRootPathEdit = lastSyncedRepoPaths.map { !repoPathsEquivalent(current.repoPaths, $0) } ?? true
        let diskRepoPathsDiffer = diskWorkspace.map { !repoPathsEquivalent($0.repoPaths, current.repoPaths) } == true
        let shouldPreserveDiskRepoPaths = !hasLocalRootPathEdit && diskRepoPathsDiffer

        if shouldPreserveDiskRepoPaths, let diskWorkspace {
            merged.repoPaths = diskWorkspace.repoPaths
        }
        merged.dateModified = modificationDate
        return (merged, shouldPreserveDiskRepoPaths)
    }

    /// A small sub-view-model (draft) for capturing "in-progress" workspace creation data
    @Published var creationDraft = WorkspaceCreationDraft()

    @Published var globalCustomStorageURL: URL? {
        didSet {
            if let url = globalCustomStorageURL {
                UserDefaults.standard.set(url.path, forKey: "GlobalCustomStorageURL")
            } else {
                UserDefaults.standard.removeObject(forKey: "GlobalCustomStorageURL")
            }
        }
    }

    private var currentBaseRoot: URL {
        globalCustomStorageURL ?? defaultWorkspaceRoot()
    }

    private var cancellables = Set<AnyCancellable>()
    private let composeTabSnapshotSubject = PassthroughSubject<ComposeTabState, Never>()

    let fileManager: WorkspaceFilesViewModel
    let promptViewModel: PromptViewModel
    let workspaceSearchService: WorkspaceSearchService
    /// Non-nil only in production composition; nil is the isolated legacy test owner.
    private let domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient?

    /// Local storage owns temporary workspaces and standalone managers without a domain client.
    func ownsLocalPersistence(forActiveWorkspace workspaceID: UUID) -> Bool {
        guard activeWorkspaceID == workspaceID, let workspace = activeWorkspace, workspace.id == workspaceID else { return false }
        return workspace.isEphemeral || domainWorkspaceAuthorityClient == nil
    }

    let workspaceActivityCoordinator: WorkspaceActivityCoordinator
    private let workspaceAgentAdmissionCoordinator: WorkspaceAgentAdmissionCoordinator
    private var agentSessionProjectionReconciler: ((
        _ projectedWorkspaces: [WorkspaceModel],
        _ currentWorkspaces: [WorkspaceModel],
        _ repairBaselines: [UUID: AgentSessionLifecycleAuthority.ProjectionRepairBaseline]
    ) -> AgentSessionLifecycleAuthority.ProjectionOutcome)?
    private var lastDomainProjectionSequence: UInt64 = 0
    private lazy var checkoutRefreshService = WorkspaceCheckoutRefreshService(
        store: fileManager.workspaceFileContextStore,
        searchService: workspaceSearchService
    )
    private weak var selectionCoordinator: WorkspaceSelectionCoordinator?

    #if DEBUG
        private var workspacePersistenceOutcomeOverrideForTesting: WorkspacePersistenceOutcome?
        private var duplicateCleanupBackupDirectoryOverrideForTesting: URL?

        func setWorkspacePersistenceOutcomeOverrideForTesting(_ outcome: WorkspacePersistenceOutcome?) {
            workspacePersistenceOutcomeOverrideForTesting = outcome
        }

        func setDuplicateCleanupBackupDirectoryForTesting(_ directoryURL: URL?) {
            duplicateCleanupBackupDirectoryOverrideForTesting = directoryURL
        }
    #endif

    func setAgentSessionProjectionReconciler(
        _ reconciler: @escaping (
            _ projectedWorkspaces: [WorkspaceModel],
            _ currentWorkspaces: [WorkspaceModel],
            _ repairBaselines: [UUID: AgentSessionLifecycleAuthority.ProjectionRepairBaseline]
        ) -> AgentSessionLifecycleAuthority.ProjectionOutcome
    ) {
        agentSessionProjectionReconciler = reconciler
    }

    var liveUISelectionRevision: UInt64 {
        fileManager.selectionStateRevision
    }

    @Published var isChatBusy: Bool = false
    @Published private(set) var tabsWithActiveChat: Set<UUID> = []
    @Published private(set) var pendingSwitchConfirmation: WorkspaceSwitchConfirmation?
    @Published private(set) var workspaceSwitchOverlayState: WorkspaceSwitchOverlayState?
    @Published private(set) var isWorkspaceSwitchOverlayVisible: Bool = false
    @Published private(set) var activeWorkspaceSwitch: WorkspaceSwitchActivity?
    @Published private(set) var lastWorkspaceSwitchBlockageReport: WorkspaceSwitchBlockageReport?
    @Published private(set) var pendingWorkspaceSwitchBlockedNotice: WorkspaceSwitchBlockedNotice?
    private let instanceID = UUID()

    private struct PendingSwitchConfirmationRequest {
        let operationID: UUID
        let confirmationID: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private struct WorkspaceSearchReadinessWaiter {
        let ticket: WorkspaceSearchReadinessTicket
        let admission: WorkspaceReadinessAdmission
        let continuation: CheckedContinuation<WorkspaceSearchReadinessTicket, any Error>
        let timeoutTask: Task<Void, Never>
    }

    private var pendingSwitchConfirmationRequest: PendingSwitchConfirmationRequest?
    private let switchSessionRegistry = WorkspaceSwitchSessionRegistry()
    private(set) weak var agentSwitchSessionProvider: AgentModeWorkspaceSwitchSessionProvider?
    private let switchTimingPolicy: WorkspaceSwitchTimingPolicy
    #if DEBUG
        private var workspaceSwitchPhaseDidChangeHandlerForTesting: ((WorkspaceSwitchPhase) -> Void)?
        private var workspaceSwitchRecoveryWillBeginHandlerForTesting: (@MainActor () async -> Void)?
        private var workspaceSwitchReadinessDidInvalidateHandlerForTesting: (@MainActor () async -> Void)?
        private var workspaceHydrationGenerationDidAdvanceHandlerForTesting: (@MainActor () -> Void)?
        private var workspaceRootHydrationWillSpawnHandlerForTesting: (@MainActor (UUID) async -> Void)?
        private var workspaceRootCatalogDidCaptureRootsHandlerForTesting: (@MainActor () async -> Void)?
        private var workspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting: (@MainActor (UUID) async -> Void)?
        private var workspaceSwitchDidFinishHandlerForTesting: (@MainActor (UUID) -> Void)?
        private var initialDefaultResolutionHandlerForTesting: (@MainActor () async -> InitialDefaultResolutionDecisionForTesting)?
        private var initialDefaultActivationDidSupersedeHandlerForTesting: (@MainActor () -> Void)?

        enum InitialDefaultResolutionDecisionForTesting: Equatable {
            case proceed
            case fail
        }
    #endif

    private struct WorkspaceDidSwitchListener {
        let token: UUID
        let label: String
        let listener: (WorkspaceModel?) -> Void
    }

    private struct BeforeSaveListener {
        let token: UUID
        let listener: (WorkspaceModel) -> Void
    }

    private struct WorkspaceRootHydrationResult {
        let request: WorkspaceRootLoadRequest
        let presentation: WorkspaceFileContextStore.RootPresentationHandoff?
        let failure: WorkspaceRootLoadFailure?
        let wasCancelled: Bool
    }

    #if DEBUG
        private struct WorkspaceOpenTrace {
            let id: UUID
            let managerID: UUID
            let previousWorkspaceID: UUID?
            let previousWorkspaceName: String
            let targetWorkspaceID: UUID
            let targetWorkspaceName: String
            let direction: String
            let operationID: UUID
            let acceptedUptimeNanoseconds: UInt64?
            let switchStartMS: Double
            let expectedPrimaryRootCount: Int

            var overlayShownMS: Double?
            var loadWorkspaceFoldersStartMS: Double?
            var firstRootShellPossibleMS: Double?
            var allRootShellsPossibleMS: Double?
            var firstPrimaryRootVisibleMS: Double?
            var allPrimaryRootsVisibleMS: Double?
            var overlayHiddenMS: Double?
            var rootShellPossibleByRootID: [UUID: Double] = [:]
            var attachedPrimaryRootCount: Int = 0
            var failureCount: Int = 0
            var hideReason: String?
        }

        private var currentWorkspaceOpenTrace: WorkspaceOpenTrace?
        private var lastWorkspaceOpenTrace: WorkspaceOpenTrace?
        private var codemapFullLoadCorrelation: CodemapFullLoadCorrelation?
    #endif

    private var workspaceDidSwitchListeners: [WorkspaceDidSwitchListener] = []

    /// A settled authority selection needs numbering, but is not a completed workspace switch.
    /// Delivered synchronously after installation to the registered window's numbering owner.
    var onSettledProjectedWorkspaceSelection: ((WorkspaceModel?) -> Void)?

    /// Multiple callbacks that will be triggered before saving the active workspace.
    private var beforeSaveListeners: [BeforeSaveListener] = []
    private var composeTabApplyTask: Task<Void, Never>?
    private var composeTabApplyTaskID = UUID()
    private var composeTabApplyTaskTabID: UUID?
    private var inFlightComposeTabPresentations: [UUID: WorkspaceSelectionIdentity] = [:]

    func composeTabSnapshotPublisher() -> AnyPublisher<ComposeTabState, Never> {
        composeTabSnapshotSubject.eraseToAnyPublisher()
    }

    /// Returns a publisher that only emits snapshots for the specified tab ID
    func composeTabSnapshotPublisher(for tabID: UUID) -> AnyPublisher<ComposeTabState, Never> {
        composeTabSnapshotSubject
            .filter { $0.id == tabID }
            .eraseToAnyPublisher()
    }

    // ------------------------------------------------------------------
    // MARK: - Last-search-query Helpers

    // ------------------------------------------------------------------

    /// Returns the persisted last search query for the *active* workspace, or `nil`
    /// if none is present.
    func getLastSearchQuery() -> String? {
        activeWorkspace?.lastSearchQuery
    }

    /// Persists the given query string on the currently active workspace.
    /// No disk I/O is triggered here; the regular polling / save cycle will
    /// flush the change later.
    func setLastSearchQuery(_ query: String) {
        guard let activeId = activeWorkspaceID,
              let idx = workspaces.firstIndex(where: { $0.id == activeId })
        else { return }

        // Avoid needless mutations
        if workspaces[idx].lastSearchQuery != query {
            workspaces[idx].lastSearchQuery = query
            workspaces[idx].dateModified = Date()
            bumpStateVersion(for: activeId)
        }
    }

    @MainActor
    func setActiveChatTabs(_ tabIDs: Set<UUID>) {
        guard tabsWithActiveChat != tabIDs else { return }
        tabsWithActiveChat = tabIDs
    }

    var hasPendingSwitchConfirmation: Bool {
        pendingSwitchConfirmationRequest != nil
    }

    func registerSwitchSessionProvider(_ provider: any WorkspaceSwitchSessionProvider) {
        if let agentProvider = provider as? AgentModeWorkspaceSwitchSessionProvider {
            agentSwitchSessionProvider = agentProvider
        }
        switchSessionRegistry.register(provider)
    }

    @MainActor
    func activeSessionSnapshot() -> WorkspaceSwitchSessionSnapshot {
        switchSessionRegistry.snapshot()
    }

    @MainActor
    func cancelActiveSessions(excluding provider: AgentModeWorkspaceSwitchSessionProvider? = nil) async {
        await switchSessionRegistry.cancelActiveSessions(excluding: provider)
    }

    @MainActor
    func cancelActiveSessions(for deletionToken: WorkspaceDeletionCancellationToken?) async {
        await switchSessionRegistry.cancelActiveSessions(for: deletionToken)
    }

    /// Registers a listener for active-workspace switches.
    ///
    /// This compatibility overload intentionally discards the registration token.
    /// Prefer `addWorkspaceDidSwitchListener(label:_:)` when the owner has a
    /// bounded lifetime and needs to unregister during teardown.
    func addWorkspaceDidSwitchListener(_ listener: @escaping (WorkspaceModel?) -> Void) {
        addWorkspaceDidSwitchListener(label: "unknown", listener)
    }

    /// Registers a listener for active-workspace switches and returns a removal token.
    ///
    /// Call `removeWorkspaceDidSwitchListener(_:)` with the returned token when
    /// the owning object is torn down. This keeps listener arrays from retaining
    /// dead weak-capture closures across repeated window/view-model lifetimes.
    @discardableResult
    func addWorkspaceDidSwitchListener(label: String, _ listener: @escaping (WorkspaceModel?) -> Void) -> UUID {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = UUID()
        workspaceDidSwitchListeners.append(
            WorkspaceDidSwitchListener(
                token: token,
                label: trimmedLabel.isEmpty ? "unknown" : trimmedLabel,
                listener: listener
            )
        )
        return token
    }

    /// Removes a previously registered workspace-switch listener.
    func removeWorkspaceDidSwitchListener(_ token: UUID) {
        workspaceDidSwitchListeners.removeAll { $0.token == token }
    }

    /// Registers a hook that runs immediately before the active workspace is saved.
    ///
    /// The returned token should be removed by owners with finite lifetimes using
    /// `removeBeforeSaveListener(_:)`.
    @discardableResult
    func addBeforeSaveListener(_ listener: @escaping (WorkspaceModel) -> Void) -> UUID {
        let token = UUID()
        beforeSaveListeners.append(BeforeSaveListener(token: token, listener: listener))
        return token
    }

    /// Removes a previously registered before-save listener.
    func removeBeforeSaveListener(_ token: UUID) {
        beforeSaveListeners.removeAll { $0.token == token }
    }

    #if DEBUG
        /// Returns the number of registered workspace-switch listeners for lifecycle tests.
        func test_workspaceDidSwitchListenerCount(label: String? = nil) -> Int {
            guard let label else { return workspaceDidSwitchListeners.count }
            return workspaceDidSwitchListeners.count { $0.label == label }
        }

        /// Returns the number of registered before-save listeners for lifecycle tests.
        func test_beforeSaveListenerCount() -> Int {
            beforeSaveListeners.count
        }
    #endif

    private func notifyWorkspaceDidSwitch(_ workspace: WorkspaceModel?) {
        for (index, listenerRecord) in workspaceDidSwitchListeners.enumerated() {
            #if DEBUG
                let listenerStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            listenerRecord.listener(workspace)
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.listener",
                    fields: [
                        "index": "\(index)",
                        "label": listenerRecord.label,
                        "workspaceID": restorePerfRecorder.shortID(workspace?.id),
                        "hasWorkspace": "\(workspace != nil)",
                        "duration": listenerStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured",
                        "outcome": "completed"
                    ]
                )
            #endif
        }
    }

    /// Method to register a callback for when initialization is complete
    func onceInitialized(_ callback: @escaping () -> Void) {
        if isInitialized {
            // If already initialized, execute immediately
            callback()
        } else {
            // Store callbacks for later execution
            initializationCallbacks.append(callback)
        }
    }

    private func onceSwitchingComplete(_ callback: @escaping () -> Void) {
        if !isSwitchingWorkspace {
            callback()
        } else {
            switchingCompletionCallbacks.append(callback)
        }
    }

    /// Async helper to await initialization completion.
    func awaitInitialized() async {
        if isInitialized, !isSwitchingWorkspace {
            return
        }
        await withCheckedContinuation { continuation in
            onceInitialized { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                if !isSwitchingWorkspace {
                    continuation.resume()
                    return
                }
                onceSwitchingComplete {
                    continuation.resume()
                }
            }
        }
    }

    /// Method to mark initialization as complete and trigger callback
    private func completeInitialization() {
        guard !isInitialized else { return }

        isInitialized = true

        // Execute callbacks if any
        let callbacks = initializationCallbacks
        initializationCallbacks.removeAll()
        StartupPhaseLog.mark(.managerInitialized, window: promptViewModel.windowID, fields: ["callbacks": callbacks.count])
        for callback in callbacks {
            callback()
        }
    }

    private func notifySwitchingComplete() {
        guard !switchingCompletionCallbacks.isEmpty else { return }
        let callbacks = switchingCompletionCallbacks
        switchingCompletionCallbacks.removeAll()
        for callback in callbacks {
            callback()
        }
    }

    private var pollTimer: Timer?
    private var pollTimerSaveTask: Task<Void, Never>?
    private let pollInterval: TimeInterval = 30.0

    enum GitDataRootLoadMode {
        case inline
        case deferredAfterSwitch
    }

    private enum WorkspaceFolderInitialUnloadMode {
        case perform
        case skipPreviouslyCompleted
    }

    @MainActor
    private final class WorkspaceSwitchOverlayVisibilityGate {
        private var restoreStateReady = false
        private var primaryRootsVisible = false
        private var didHide = false
        private let hide: () -> Void

        init(hide: @escaping () -> Void) {
            self.hide = hide
        }

        func markRestoreStateReady() {
            restoreStateReady = true
            hideIfReady()
        }

        func markPrimaryRootsVisible() {
            primaryRootsVisible = true
            hideIfReady()
        }

        private func hideIfReady() {
            guard restoreStateReady, primaryRootsVisible, !didHide else { return }
            didHide = true
            hide()
        }
    }

    private(set) var isSwitchingWorkspace = false
    private nonisolated let workspaceSearchReadinessFence = WorkspaceSearchReadinessFence()
    @Published private(set) var workspaceSearchReadinessState: WorkspaceSearchReadinessState = .idle {
        didSet {
            let ticket = workspaceSearchReadinessState.isSearchAdmissible
                ? workspaceSearchReadinessState.ticket
                : nil
            workspaceSearchReadinessFence.publish(ticket)
            reconcileWorkspaceSearchReadinessWaiters()
        }
    }

    private var workspaceHydrationGeneration: UInt64 = 0
    private var workspaceSearchReadinessWaiters: [UUID: WorkspaceSearchReadinessWaiter] = [:]
    private var postCatalogRootWorkTasks: [UInt64: [Task<WorkspaceRootLoadFailure?, Never>]] = [:]
    private var returnToSystemAfterSwitchCancellationOperationID: UUID?
    private var deletionCancellationTokenByWorkspaceSwitchOperationID: [UUID: WorkspaceDeletionCancellationToken] = [:]
    private var committedWorkspaceSwitchOperationID: UUID?
    private var recoveringWorkspaceSwitchOperationID: UUID?
    private var rootsUnloadedWorkspaceSwitchOperationID: UUID?
    /// Cancelled loads remain owned until their exact root cleanup completes.
    private var postSwitchGitDataLoadTasks: [UUID: Task<Void, Never>] = [:]
    var isRefreshing: Bool = false
    private var rootRefreshOperationID: UUID?
    // Tracked reload tasks and tokens
    private var reloadWorkspacesTask: Task<Void, Never>?
    private var reloadPresetsTask: Task<Void, Never>?
    private var reloadWorkspacesToken: UUID?
    private var reloadPresetsToken: UUID?

    // ------------------------------------------------------------------
    // MARK: - Change tracking / diff helpers

    // ------------------------------------------------------------------

    // MARK: - Files/Directories

    private var workspaceIndexFileURL: URL {
        currentBaseRoot.appendingPathComponent("workspacesIndex.json")
    }

    private func shouldShowWorkspaceSwitchOverlay(for workspace: WorkspaceModel) -> Bool {
        guard isInitialized else { return false }
        return !workspace.isSystemWorkspace
    }

    private func showWorkspaceSwitchOverlay(for workspace: WorkspaceModel) {
        workspaceSwitchOverlayState = WorkspaceSwitchOverlayState(
            targetWorkspaceName: workspace.name,
            startedAt: Date()
        )
        isWorkspaceSwitchOverlayVisible = true
        postWorkspaceSwitchOverlayChangeNotification()
        logWorkspaceSwitch("overlay shown workspace=\"\(workspace.name)\"")
        #if DEBUG
            debugRecordWorkspaceSwitchOverlayShown(for: workspace)
        #endif
    }

    private func hideWorkspaceSwitchOverlay(reason: String) {
        let wasVisible = isWorkspaceSwitchOverlayVisible || workspaceSwitchOverlayState != nil
        workspaceSwitchOverlayState = nil
        isWorkspaceSwitchOverlayVisible = false
        postWorkspaceSwitchOverlayChangeNotification()
        if wasVisible {
            logWorkspaceSwitch("overlay dismissed reason=\(reason)")
            #if DEBUG
                debugRecordWorkspaceSwitchOverlayHidden(reason: reason)
            #endif
        }
    }

    private func postWorkspaceSwitchOverlayChangeNotification() {
        NotificationCenter.default.post(
            name: .workspaceSwitchOverlayDidChange,
            object: self,
            userInfo: ["isVisible": isWorkspaceSwitchOverlayVisible]
        )
    }

    private static var isWorkspaceSwitchLoggingEnabled: Bool {
        UserDefaults.standard.bool(forKey: "enableWorkspaceSwitchLogging")
    }

    private func logWorkspaceSwitch(_ message: String) {
        guard Self.isWorkspaceSwitchLoggingEnabled else { return }
        Self.logger.debug("\(message)")
    }

    #if DEBUG
        func debugArmCodemapFullLoad(
            targetWorkspaceName: String,
            pollIntervalMilliseconds: Int,
            timeoutMilliseconds: Int
        ) -> Result<CodemapFullLoadCorrelation, CodemapFullLoadArmError> {
            let matches = workspaces.filter { $0.name == targetWorkspaceName }
            guard !matches.isEmpty else { return .failure(.targetNotFound) }
            guard matches.count == 1, let target = matches.first else {
                return .failure(.targetAmbiguous)
            }
            guard activeWorkspaceID != target.id else {
                return .failure(.targetAlreadyActive)
            }
            let correlation = CodemapFullLoadCorrelation(
                armID: UUID(),
                targetWorkspaceID: target.id,
                targetWorkspaceName: target.name,
                pollIntervalMilliseconds: pollIntervalMilliseconds,
                timeoutMilliseconds: timeoutMilliseconds,
                armedUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds,
                operationID: nil,
                acceptedUptimeNanoseconds: nil,
                switchResult: .pending,
                invalidReason: nil
            )
            codemapFullLoadCorrelation = correlation
            return .success(correlation)
        }

        @discardableResult
        func debugClearCodemapFullLoad(armID: UUID? = nil) -> Bool {
            guard let correlation = codemapFullLoadCorrelation,
                  armID == nil || correlation.armID == armID
            else { return false }
            codemapFullLoadCorrelation = nil
            return true
        }

        func debugCodemapFullLoadCorrelationSnapshot(
            armID: UUID? = nil
        ) -> CodemapFullLoadCorrelation? {
            guard let correlation = codemapFullLoadCorrelation,
                  armID == nil || correlation.armID == armID
            else { return nil }
            return correlation
        }

        func debugInvalidateCodemapFullLoad(armID: UUID, reason: String) {
            guard var correlation = codemapFullLoadCorrelation,
                  correlation.armID == armID
            else { return }
            correlation.invalidReason = reason
            codemapFullLoadCorrelation = correlation
        }

        private func debugRecordCodemapFullLoadAccepted(
            operationID: UUID,
            targetWorkspaceID: UUID
        ) {
            guard var correlation = codemapFullLoadCorrelation else { return }
            if correlation.operationID != nil || correlation.targetWorkspaceID != targetWorkspaceID {
                correlation.invalidReason = "switch_operation_superseded_or_wrong_target"
            } else {
                _ = correlation.recordAccepted(
                    operationID: operationID,
                    targetWorkspaceID: targetWorkspaceID,
                    uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds
                )
            }
            codemapFullLoadCorrelation = correlation
        }

        private func debugRecordCodemapFullLoadCompletion(
            operationID: UUID,
            result: WorkspaceSwitchResult
        ) {
            guard var correlation = codemapFullLoadCorrelation else { return }
            _ = correlation.recordCompletion(operationID: operationID, result: result)
            codemapFullLoadCorrelation = correlation
        }

        private func debugStartWorkspaceOpenTrace(
            targetWorkspace: WorkspaceModel,
            previousWorkspace: WorkspaceModel?,
            operationID: UUID,
            switchStartMS: Double
        ) {
            let previousName = previousWorkspace?.name ?? "nil"
            let expectedPrimaryRootCount = uniqueWorkspaceRootLoadRequests(
                for: Self.loadableRepoPaths(for: targetWorkspace)
            ).count
            currentWorkspaceOpenTrace = WorkspaceOpenTrace(
                id: UUID(),
                managerID: instanceID,
                previousWorkspaceID: previousWorkspace?.id,
                previousWorkspaceName: previousName,
                targetWorkspaceID: targetWorkspace.id,
                targetWorkspaceName: targetWorkspace.name,
                direction: "\(previousName)->\(targetWorkspace.name)",
                operationID: operationID,
                acceptedUptimeNanoseconds: codemapFullLoadCorrelation.flatMap {
                    $0.operationID == operationID ? $0.acceptedUptimeNanoseconds : nil
                },
                switchStartMS: switchStartMS,
                expectedPrimaryRootCount: expectedPrimaryRootCount
            )
        }

        private func debugFinishWorkspaceOpenTrace() {
            if let trace = currentWorkspaceOpenTrace {
                lastWorkspaceOpenTrace = trace
            }
            currentWorkspaceOpenTrace = nil
        }

        private func debugWorkspaceOpenTraceFields() -> [String: String] {
            guard let trace = currentWorkspaceOpenTrace else { return [:] }
            return [
                "workspaceSwitchID": trace.id.uuidString,
                "workspaceSwitchDirection": trace.direction,
                "managerID": String(trace.managerID.uuidString.prefix(8)),
                "targetWorkspaceID": restorePerfRecorder.shortID(trace.targetWorkspaceID),
                "targetWorkspaceName": trace.targetWorkspaceName,
                "expectedPrimaryRoots": "\(trace.expectedPrimaryRootCount)"
            ]
        }

        private func debugDurationSinceSwitchBegin(_ nowMS: Double, trace: WorkspaceOpenTrace) -> String {
            restorePerfRecorder.formatMS(nowMS - trace.switchStartMS)
        }

        private func debugDurationSinceLoadWorkspaceFoldersBegin(_ nowMS: Double, trace: WorkspaceOpenTrace) -> String {
            trace.loadWorkspaceFoldersStartMS.map { restorePerfRecorder.formatMS(nowMS - $0) } ?? "notMeasured"
        }

        private func debugWorkspaceSearchReadinessStateName() -> String {
            switch workspaceSearchReadinessState {
            case .idle:
                "idle"
            case .activating:
                "activating"
            case .loadingCatalog:
                "loadingCatalog"
            case .buildingIndexes:
                "buildingIndexes"
            case .ready:
                "ready"
            case .degraded:
                "degraded"
            }
        }

        private func debugRecordWorkspaceSwitchOverlayShown(for workspace: WorkspaceModel) {
            guard var trace = currentWorkspaceOpenTrace else { return }
            let nowMS = restorePerfRecorder.timestampMS()
            trace.overlayShownMS = nowMS
            currentWorkspaceOpenTrace = trace
            var fields = debugWorkspaceOpenTraceFields()
            fields["workspaceID"] = restorePerfRecorder.shortID(workspace.id)
            fields["workspaceName"] = workspace.name
            fields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
            restorePerfRecorder.event("workspaceSwitch.overlay.shown", fields: fields)
        }

        private func debugRecordWorkspaceSwitchOverlayHidden(reason: String) {
            guard var trace = currentWorkspaceOpenTrace else { return }
            let nowMS = restorePerfRecorder.timestampMS()
            trace.overlayHiddenMS = nowMS
            trace.hideReason = reason
            currentWorkspaceOpenTrace = trace
            lastWorkspaceOpenTrace = trace
            var fields = debugWorkspaceOpenTraceFields()
            fields["reason"] = reason
            fields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
            fields["visibleDuration"] = trace.overlayShownMS.map { restorePerfRecorder.formatMS(nowMS - $0) } ?? "notMeasured"
            fields["durationAfterAllPrimaryRootsVisible"] = trace.allPrimaryRootsVisibleMS.map { restorePerfRecorder.formatMS(nowMS - $0) } ?? "notAvailable"
            fields["allPrimaryRootsVisible"] = "\(trace.allPrimaryRootsVisibleMS != nil)"
            fields["attachedPrimaryRoots"] = "\(trace.attachedPrimaryRootCount)"
            fields["failureCount"] = "\(trace.failureCount)"
            fields["readinessState"] = debugWorkspaceSearchReadinessStateName()
            restorePerfRecorder.event("workspaceSwitch.overlay.hidden", fields: fields)
        }

        private func debugRecordLoadWorkspaceFoldersStart(for workspace: WorkspaceModel) {
            guard var trace = currentWorkspaceOpenTrace else { return }
            let nowMS = restorePerfRecorder.timestampMS()
            trace.loadWorkspaceFoldersStartMS = nowMS
            currentWorkspaceOpenTrace = trace
            var fields = debugWorkspaceOpenTraceFields()
            fields["workspaceID"] = restorePerfRecorder.shortID(workspace.id)
            fields["workspaceName"] = workspace.name
            fields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
            restorePerfRecorder.event("workspaceSwitch.loadWorkspaceFolders.traceStart", fields: fields)
        }

        private func debugRootLoadContext(
            workspace: WorkspaceModel,
            hydrationGeneration: UInt64,
            request: WorkspaceRootLoadRequest
        ) -> WorkspaceRootLoadDiagnostics.Context? {
            guard let trace = currentWorkspaceOpenTrace else { return nil }
            return WorkspaceRootLoadDiagnostics.Context(
                workspaceSwitchID: trace.id,
                workspaceID: workspace.id,
                generation: hydrationGeneration,
                rootIndex: request.rootIndex,
                rootName: request.rootName,
                switchStartMS: trace.switchStartMS,
                loadWorkspaceFoldersStartMS: trace.loadWorkspaceFoldersStartMS
            )
        }

        private func debugRecordUserRootLoadStart(
            workspace: WorkspaceModel,
            hydrationGeneration: UInt64,
            request: WorkspaceRootLoadRequest
        ) {
            guard let trace = currentWorkspaceOpenTrace else { return }
            let nowMS = restorePerfRecorder.timestampMS()
            var fields = debugWorkspaceOpenTraceFields()
            fields["workspaceID"] = restorePerfRecorder.shortID(workspace.id)
            fields["workspaceName"] = workspace.name
            fields["generation"] = "\(hydrationGeneration)"
            fields["rootIndex"] = "\(request.rootIndex)"
            fields["rootName"] = request.rootName
            fields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
            fields["durationSinceLoadWorkspaceFoldersBegin"] = debugDurationSinceLoadWorkspaceFoldersBegin(nowMS, trace: trace)
            restorePerfRecorder.event("workspaceSwitch.loadWorkspaceFolders.userRootLoad.start", fields: fields)
        }

        private func debugRecordRootShellPossible(
            workspace: WorkspaceModel,
            hydrationGeneration: UInt64,
            request: WorkspaceRootLoadRequest,
            rootRecord: WorkspaceRootRecord
        ) {
            guard var trace = currentWorkspaceOpenTrace else { return }
            let nowMS = restorePerfRecorder.timestampMS()
            if trace.firstRootShellPossibleMS == nil {
                trace.firstRootShellPossibleMS = nowMS
            }
            trace.rootShellPossibleByRootID[rootRecord.id] = nowMS
            if trace.rootShellPossibleByRootID.count >= trace.expectedPrimaryRootCount {
                trace.allRootShellsPossibleMS = nowMS
            }
            currentWorkspaceOpenTrace = trace

            var fields = debugWorkspaceOpenTraceFields()
            fields["workspaceID"] = restorePerfRecorder.shortID(workspace.id)
            fields["workspaceName"] = workspace.name
            fields["generation"] = "\(hydrationGeneration)"
            fields["rootIndex"] = "\(request.rootIndex)"
            fields["rootName"] = request.rootName
            fields["rootID"] = restorePerfRecorder.shortID(rootRecord.id)
            fields["catalogCompleteAtPossible"] = "true"
            fields["possiblePrimaryRoots"] = "\(trace.rootShellPossibleByRootID.count)"
            fields["expectedPrimaryRoots"] = "\(trace.expectedPrimaryRootCount)"
            fields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
            fields["durationSinceLoadWorkspaceFoldersBegin"] = debugDurationSinceLoadWorkspaceFoldersBegin(nowMS, trace: trace)
            restorePerfRecorder.event("workspaceSwitch.loadWorkspaceFolders.rootShellPossible", fields: fields)
        }

        private func debugRecordRootShellAttach(
            workspace: WorkspaceModel,
            rootRecord: WorkspaceRootRecord?,
            request: WorkspaceRootLoadRequest,
            attachedPrimaryRoots: Int,
            failureCount: Int,
            attachDurationMS: Double?,
            outcome: String,
            error: String? = nil
        ) {
            guard var trace = currentWorkspaceOpenTrace else { return }
            let nowMS = restorePerfRecorder.timestampMS()
            trace.attachedPrimaryRootCount = attachedPrimaryRoots
            trace.failureCount = failureCount
            currentWorkspaceOpenTrace = trace

            var fields = debugWorkspaceOpenTraceFields()
            fields["workspaceID"] = restorePerfRecorder.shortID(workspace.id)
            fields["workspaceName"] = workspace.name
            fields["rootIndex"] = "\(request.rootIndex)"
            fields["rootName"] = request.rootName
            fields["rootID"] = restorePerfRecorder.shortID(rootRecord?.id)
            fields["attachedPrimaryRoots"] = "\(attachedPrimaryRoots)"
            fields["visibleRootCount"] = "\(fileManager.visibleRootFolders.count)"
            fields["expectedRootCount"] = "\(trace.expectedPrimaryRootCount)"
            fields["failureCount"] = "\(failureCount)"
            fields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
            fields["durationSinceLoadWorkspaceFoldersBegin"] = debugDurationSinceLoadWorkspaceFoldersBegin(nowMS, trace: trace)
            fields["attachDuration"] = attachDurationMS.map(restorePerfRecorder.formatMS) ?? "notMeasured"
            fields["attachMode"] = "barrier"
            fields["catalogCompleteAtAttach"] = "true"
            fields["rootShellPossibleGap"] = rootRecord.flatMap { trace.rootShellPossibleByRootID[$0.id] }.map { restorePerfRecorder.formatMS(nowMS - $0) } ?? "notMeasured"
            fields["outcome"] = outcome
            if let error {
                fields["error"] = error
            }
            restorePerfRecorder.event("workspaceSwitch.loadWorkspaceFolders.rootShellAttach", fields: fields)

            if outcome == "success", trace.firstPrimaryRootVisibleMS == nil {
                trace.firstPrimaryRootVisibleMS = nowMS
                currentWorkspaceOpenTrace = trace
                var firstFields = fields
                firstFields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
                firstFields["durationSinceLoadWorkspaceFoldersBegin"] = debugDurationSinceLoadWorkspaceFoldersBegin(nowMS, trace: trace)
                restorePerfRecorder.event("workspaceSwitch.loadWorkspaceFolders.firstPrimaryRootVisible", fields: firstFields)
            }
        }

        private func debugRecordAllPrimaryRootsVisible(
            workspace: WorkspaceModel,
            hydrationGeneration: UInt64,
            attachedPrimaryRoots: Int,
            expectedPrimaryRoots: Int,
            failureCount: Int,
            rootAttachLoopDurationMS: Double?,
            reorderChanged: Bool
        ) {
            guard var trace = currentWorkspaceOpenTrace else { return }
            let nowMS = restorePerfRecorder.timestampMS()
            trace.attachedPrimaryRootCount = attachedPrimaryRoots
            trace.failureCount = failureCount
            trace.allPrimaryRootsVisibleMS = nowMS
            currentWorkspaceOpenTrace = trace
            var fields = debugWorkspaceOpenTraceFields()
            fields["workspaceID"] = restorePerfRecorder.shortID(workspace.id)
            fields["workspaceName"] = workspace.name
            fields["generation"] = "\(hydrationGeneration)"
            fields["attachedPrimaryRoots"] = "\(attachedPrimaryRoots)"
            fields["expectedPrimaryRoots"] = "\(expectedPrimaryRoots)"
            fields["failureCount"] = "\(failureCount)"
            fields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
            fields["durationSinceLoadWorkspaceFoldersBegin"] = debugDurationSinceLoadWorkspaceFoldersBegin(nowMS, trace: trace)
            fields["rootAttachLoopDuration"] = rootAttachLoopDurationMS.map(restorePerfRecorder.formatMS) ?? "notMeasured"
            fields["reorderChanged"] = "\(reorderChanged)"
            fields["outcome"] = (attachedPrimaryRoots == expectedPrimaryRoots && failureCount == 0) ? "success" : "incomplete"
            restorePerfRecorder.event("workspaceSwitch.loadWorkspaceFolders.allPrimaryRootsVisible", fields: fields)

            var summaryFields = fields
            summaryFields["firstRootShellPossibleDuration"] = trace.firstRootShellPossibleMS.map { restorePerfRecorder.formatMS($0 - trace.switchStartMS) } ?? "notMeasured"
            summaryFields["allRootShellsPossibleDuration"] = trace.allRootShellsPossibleMS.map { restorePerfRecorder.formatMS($0 - trace.switchStartMS) } ?? "notMeasured"
            summaryFields["firstRootShellVisibleDuration"] = trace.firstPrimaryRootVisibleMS.map { restorePerfRecorder.formatMS($0 - trace.switchStartMS) } ?? "notMeasured"
            summaryFields["allRootShellsVisibleDuration"] = restorePerfRecorder.formatMS(nowMS - trace.switchStartMS)
            let firstPossibleToVisibleGap: String = if let possible = trace.firstRootShellPossibleMS, let visible = trace.firstPrimaryRootVisibleMS {
                restorePerfRecorder.formatMS(visible - possible)
            } else {
                "notMeasured"
            }
            summaryFields["firstRootShellPossibleToVisibleGap"] = firstPossibleToVisibleGap
            summaryFields["allRootShellsPossibleToVisibleGap"] = trace.allRootShellsPossibleMS.map { restorePerfRecorder.formatMS(nowMS - $0) } ?? "notMeasured"
            summaryFields["catalogCompleteAtAllVisible"] = "true"
            summaryFields["attachMode"] = "barrier"
            summaryFields["rootCatalogFailedAfterVisible"] = "false"
            restorePerfRecorder.event("workspaceSwitch.loadWorkspaceFolders.rootVisibilitySummary", fields: summaryFields)
        }

        private func debugRebuildSearchIndex(
            from snapshot: WorkspaceSearchCatalogSnapshot,
            workspace: WorkspaceModel,
            hydrationGeneration: UInt64
        ) async -> (generation: UInt64, durationMS: Double?) {
            let startMS = restorePerfRecorder.timestampMSIfEnabled()
            let indexedGeneration = await workspaceSearchService.rebuildIndex(from: snapshot)
            let durationMS = startMS.map { restorePerfRecorder.elapsedMS(since: $0) }
            restorePerfRecorder.event(
                "workspaceSwitch.searchIndexRebuild.end",
                fields: debugWorkspaceOpenTraceFields().merging([
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "generation": "\(hydrationGeneration)",
                    "catalogGeneration": "\(snapshot.generation)",
                    "indexedGeneration": "\(indexedGeneration)",
                    "indexedPathCount": "\(snapshot.entries.count)",
                    "duration": durationMS.map(restorePerfRecorder.formatMS) ?? "notMeasured"
                ], uniquingKeysWith: { _, new in new })
            )
            return (indexedGeneration, durationMS)
        }

        private func debugWarmPathLookupIndexes(
            workspace: WorkspaceModel,
            hydrationGeneration: UInt64,
            catalogGeneration: UInt64
        ) async -> (generation: UInt64, durationMS: Double?) {
            let startMS = restorePerfRecorder.timestampMSIfEnabled()
            let warmedGeneration = await fileManager.workspaceFileContextStore.warmPathLookupIndexes(rootScope: .visibleWorkspace)
            let durationMS = startMS.map { restorePerfRecorder.elapsedMS(since: $0) }
            restorePerfRecorder.event(
                "workspaceSwitch.pathLookupWarm.end",
                fields: debugWorkspaceOpenTraceFields().merging([
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "generation": "\(hydrationGeneration)",
                    "catalogGeneration": "\(catalogGeneration)",
                    "warmedGeneration": "\(warmedGeneration)",
                    "duration": durationMS.map(restorePerfRecorder.formatMS) ?? "notMeasured"
                ], uniquingKeysWith: { _, new in new })
            )
            return (warmedGeneration, durationMS)
        }

        func debugWorkspaceOpenTraceSnapshot() -> [String: Any] {
            func optionalValue(_ value: (some Any)?) -> Any {
                value.map { $0 as Any } ?? NSNull()
            }

            func payload(_ trace: WorkspaceOpenTrace?) -> Any {
                guard let trace else { return NSNull() }
                let nowMS = restorePerfRecorder.timestampMS()
                let overlayVisibleMS: Any = if let hidden = trace.overlayHiddenMS, let shown = trace.overlayShownMS {
                    restorePerfRecorder.formatMS(hidden - shown)
                } else if let shown = trace.overlayShownMS {
                    restorePerfRecorder.formatMS(nowMS - shown)
                } else {
                    NSNull()
                }
                let overlayClearAfterAllRootsMS: Any = if let hidden = trace.overlayHiddenMS, let allRoots = trace.allPrimaryRootsVisibleMS {
                    restorePerfRecorder.formatMS(hidden - allRoots)
                } else {
                    NSNull()
                }
                return [
                    "workspace_switch_id": trace.id.uuidString,
                    "direction": trace.direction,
                    "operation_id": trace.operationID.uuidString,
                    "accepted_uptime_ns": optionalValue(trace.acceptedUptimeNanoseconds),
                    "previous_workspace_id": optionalValue(trace.previousWorkspaceID?.uuidString),
                    "previous_workspace_name": trace.previousWorkspaceName,
                    "target_workspace_id": trace.targetWorkspaceID.uuidString,
                    "target_workspace_name": trace.targetWorkspaceName,
                    "expected_primary_roots": trace.expectedPrimaryRootCount,
                    "attached_primary_roots": trace.attachedPrimaryRootCount,
                    "failure_count": trace.failureCount,
                    "overlay_visible_ms": overlayVisibleMS,
                    "first_primary_root_visible_ms": optionalValue(trace.firstPrimaryRootVisibleMS.map { restorePerfRecorder.formatMS($0 - trace.switchStartMS) }),
                    "all_primary_roots_visible_ms": optionalValue(trace.allPrimaryRootsVisibleMS.map { restorePerfRecorder.formatMS($0 - trace.switchStartMS) }),
                    "overlay_clear_after_all_roots_ms": overlayClearAfterAllRootsMS,
                    "hide_reason": optionalValue(trace.hideReason)
                ]
            }

            return [
                "current": payload(currentWorkspaceOpenTrace),
                "last_completed": payload(lastWorkspaceOpenTrace)
            ]
        }
    #endif

    // Removed - now using free function defaultWorkspaceRoot()

    nonisolated func directoryName(for workspace: WorkspaceModel) -> String {
        DomainWorkspaceStoragePath.directoryName(name: workspace.name, id: workspace.id)
    }

    func workspaceDirectory(for workspace: WorkspaceModel) -> URL {
        workspaceDirectory(for: workspace, baseRoot: currentBaseRoot)
    }

    nonisolated func workspaceDirectory(for workspace: WorkspaceModel, baseRoot: URL) -> URL {
        WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: baseRoot)
    }

    func workspaceFileURL(for workspace: WorkspaceModel) -> URL {
        if domainWorkspaceAuthorityClient != nil,
           let authoritativeURL = domainWorkspaceFileURLsByID[workspace.id]
        {
            return authoritativeURL
        }
        return workspaceFileURL(for: workspace, baseRoot: currentBaseRoot)
    }

    nonisolated func workspaceFileURL(for workspace: WorkspaceModel, baseRoot: URL) -> URL {
        // Keep document identity separate from transient sidecars, including read-only lookup
        // of legacy ephemeral documents. Save admission still rejects ephemeral workspaces.
        let directory = workspace.customStoragePath ?? baseRoot.appendingPathComponent(directoryName(for: workspace))
        return directory.appendingPathComponent("workspace.json")
    }

    nonisolated func chatsFolder(for workspace: WorkspaceModel, baseRoot: URL) -> URL {
        workspaceDirectory(for: workspace, baseRoot: baseRoot)
            .appendingPathComponent("Chats", isDirectory: true)
    }

    func gitDataDirectory(for workspace: WorkspaceModel) -> URL {
        gitDataDirectory(for: workspace, baseRoot: currentBaseRoot)
    }

    nonisolated func gitDataDirectory(for workspace: WorkspaceModel, baseRoot: URL) -> URL {
        workspaceDirectory(for: workspace, baseRoot: baseRoot)
            .appendingPathComponent("_git_data", isDirectory: true)
    }

    func gitDataTabDirectory(for workspace: WorkspaceModel, tabID: UUID) -> URL {
        gitDataTabDirectory(for: workspace, tabID: tabID, baseRoot: currentBaseRoot)
    }

    nonisolated func gitDataTabDirectory(for workspace: WorkspaceModel, tabID: UUID, baseRoot: URL) -> URL {
        gitDataDirectory(for: workspace, baseRoot: baseRoot)
            .appendingPathComponent(tabID.uuidString, isDirectory: true)
    }

    private nonisolated func ensureBaseRootExists(at baseRoot: URL) throws {
        try AppProfileLocations.current.validateMetadataFile(baseRoot)
        let fm = FileManager.default
        if !fm.fileExists(atPath: baseRoot.path) {
            try fm.createDirectory(at: baseRoot, withIntermediateDirectories: true)
        }
    }

    let workspaceDiskWriter: RepoPromptFileSystem.WorkspaceDiskWriter<WorkspaceAppDiskWritePolicy>

    // MARK: - Init / Deinit

    #if DEBUG
        private(set) static var constructionCountForTesting = 0
    #endif

    init(
        fileManager: WorkspaceFilesViewModel,
        promptViewModel: PromptViewModel,
        workspaceSearchService: WorkspaceSearchService = WorkspaceSearchService(),
        domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient? = nil,
        workspaceActivityCoordinator: WorkspaceActivityCoordinator? = nil,
        workspaceAgentAdmissionCoordinator: WorkspaceAgentAdmissionCoordinator = .shared,
        switchTimingPolicy: WorkspaceSwitchTimingPolicy = .production,
        performInitialWorkspaceActivation: Bool = true,
        restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
        workspaceDiskWriter: RepoPromptFileSystem.WorkspaceDiskWriter<WorkspaceAppDiskWritePolicy> = WorkspaceDiskWriterComposition.processWriter
    ) {
        self.workspaceDiskWriter = workspaceDiskWriter
        self.restorePerfRecorder = restorePerfRecorder
        workspaceSaveTracer = WorkspaceSaveTracer(restorePerfRecorder: restorePerfRecorder)
        workspaceDiskWriter.policy.installRestorePerfRecorder(restorePerfRecorder)
        #if DEBUG
            Self.constructionCountForTesting += 1
            let initStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        self.fileManager = fileManager
        self.promptViewModel = promptViewModel
        self.workspaceSearchService = workspaceSearchService
        self.domainWorkspaceAuthorityClient = domainWorkspaceAuthorityClient
        self.workspaceActivityCoordinator = workspaceActivityCoordinator
            ?? WindowStatesManager.shared.workspaceActivityCoordinator
        self.workspaceAgentAdmissionCoordinator = workspaceAgentAdmissionCoordinator
        self.switchTimingPolicy = switchTimingPolicy
        self.promptViewModel.attachWorkspaceManager(self)
        self.fileManager.setWorkspaceManager(self)

        if let path = WorkspaceStoragePreference.customStoragePath() {
            globalCustomStorageURL = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: URL(fileURLWithPath: path))
        }

        // Track when the file selection changes to detect if active preset is dirty
        fileManager.$selectedFiles
            .compactMap { [weak self] selection in
                self?.captureDeferredWorkspaceObservation(selection)
            }
            // Debounce to avoid rapid consecutive events. Keep the emission-time
            // workspace identity so work queued before/during a switch cannot dirty
            // whichever workspace happens to be active when the debounce fires.
            .debounce(for: .seconds(0.15), scheduler: DispatchQueue.main)
            .sink { [weak self] observation in
                guard let self, acceptsDeferredWorkspaceObservation(observation) else { return }
                checkIfActivePresetIsDirty(with: observation.value)
                bumpStateVersion(for: observation.workspaceID)
                // No disk save here - publish in-memory snapshot for mirroring
                publishActiveComposeTabSnapshot(commitToMemory: true)
            }
            .store(in: &cancellables)

        fileManager.$codemapAutoEnabled
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self, !self.isSwitchingWorkspace else { return }
                bumpStateVersion(for: activeWorkspaceID)
                // No disk save here - publish in-memory snapshot for mirroring
                publishActiveComposeTabSnapshot(commitToMemory: true)
            }
            .store(in: &cancellables)

        promptViewModel.$promptText
            .removeDuplicates()
            .compactMap { [weak self] promptText in
                self?.captureDeferredWorkspaceObservation(promptText)
            }
            .debounce(for: .milliseconds(120), scheduler: DispatchQueue.main)
            .sink { [weak self] observation in
                guard let self, acceptsDeferredWorkspaceObservation(observation) else { return }
                // A before-save capture can materialize this edit before its debounced
                // notification arrives. Do not invalidate prepared bytes for that no-op.
                let (_, storedTab) = activeComposeTabContext()
                let alreadyCaptured = storedTab?.promptText == observation.value
                    && activeWorkspace?.currentPromptText == observation.value
                    && promptViewModel.promptText == observation.value
                if !alreadyCaptured {
                    bumpStateVersion(for: observation.workspaceID)
                }
                // No disk save here - publish in-memory snapshot for mirroring
                publishActiveComposeTabSnapshot(commitToMemory: true)
                #if DEBUG
                    deferredPromptObservationDidFinishForTesting?(observation.value)
                #endif
            }
            .store(in: &cancellables)

        // Track slice changes so run-scoped MCP "get" sees cleared/updated slices.
        // Without this, clearing slices in the UI wouldn't propagate to the compose-tab
        // snapshot, causing stale slices to reappear in mirrored tab contexts.
        fileManager.$selectionSlicesByFileID
            .removeDuplicates()
            .compactMap { [weak self] slices in
                self?.captureDeferredWorkspaceObservation(slices)
            }
            .debounce(for: .milliseconds(60), scheduler: DispatchQueue.main)
            .sink { [weak self] observation in
                guard let self, acceptsDeferredWorkspaceObservation(observation) else { return }
                bumpStateVersion(for: observation.workspaceID)
                // Commit to memory so composeTab(with:) reflects the new slice state immediately.
                publishActiveComposeTabSnapshot(commitToMemory: true)
            }
            .store(in: &cancellables)

        #if DEBUG
            let indexLoadStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let corpusLoadSpan = StartupPhaseLog.begin(
            .workspaceCorpusLoad,
            window: domainWorkspaceAuthorityClient?.windowID
        )
        let indexEntries = loadWorkspaceIndex()
        #if DEBUG
            let indexLoadDurationMS = indexLoadStartMS.map { restorePerfRecorder.elapsedMS(since: $0) }
            let decodeStartMS = restorePerfRecorder.timestampMSIfEnabled()
            var decodedWorkspaceCount = 0
            var workspaceDecodeCacheHitCount = 0
            var missingWorkspaceFileCount = 0
            var failedWorkspaceDecodeCount = 0
            var composeTabNormalizationCount = 0
            var normalizationSaveBackCount = 0
        #endif
        var loaded = [WorkspaceModel]()
        let base = currentBaseRoot

        for entry in indexEntries {
            do {
                let wURL: URL
                if let customURL = entry.customStoragePath {
                    wURL = customURL.appendingPathComponent("workspace.json")
                } else {
                    let folder = base.appendingPathComponent(
                        DomainWorkspaceStoragePath.directoryName(name: entry.name, id: entry.id)
                    )
                    wURL = folder.appendingPathComponent("workspace.json")
                }

                if FileManager.default.fileExists(atPath: wURL.path) {
                    guard let loadResult = try Self.loadPersistedWorkspaceFromFileResult(
                        at: wURL,
                        scheduleNormalizationWriteback: domainWorkspaceAuthorityClient == nil,
                        workspaceDiskWriter: workspaceDiskWriter
                    ) else { continue }
                    let ws = loadResult.workspace
                    #if DEBUG
                        decodedWorkspaceCount += 1
                        if loadResult.cacheHit {
                            workspaceDecodeCacheHitCount += 1
                        }
                        if loadResult.composeTabsNormalized {
                            composeTabNormalizationCount += 1
                        }
                        if loadResult.normalizationRequiresSave {
                            normalizationSaveBackCount += 1
                        }
                    #endif
                    loaded.append(ws)
                } else {
                    #if DEBUG
                        missingWorkspaceFileCount += 1
                    #endif
                    print("No workspace.json found for \(entry.name) at \(wURL.path)")
                }
            } catch {
                #if DEBUG
                    failedWorkspaceDecodeCount += 1
                #endif
                print("Error loading workspace from new scheme: \(error)")
            }
        }
        #if DEBUG
            if let initStartMS {
                let indexDuration = indexLoadDurationMS.map(restorePerfRecorder.formatMS) ?? "notMeasured"
                let decodeDuration = decodeStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                restorePerfRecorder.log(
                    "workspaceManager.init managerID=\(instanceID.uuidString.prefix(8)) indexEntries=\(indexEntries.count) decoded=\(decodedWorkspaceCount) decodeCacheHits=\(workspaceDecodeCacheHitCount) missingFiles=\(missingWorkspaceFileCount) decodeFailures=\(failedWorkspaceDecodeCount) composeTabNormalizations=\(composeTabNormalizationCount) normalizationSaveBacks=\(normalizationSaveBackCount) indexLoad=\(indexDuration) decodeAndMigration=\(decodeDuration) totalBeforeDefaultSwitch=\(restorePerfRecorder.formatElapsedMS(since: initStartMS))"
                )
            }
        #endif
        workspaces = loaded
        if domainWorkspaceAuthorityClient == nil {
            publishChooserRows(.init(workspaces: loaded, source: .local), refresh: .current)
        }
        corpusLoadSpan.end(extraFields: ["entries": indexEntries.count, "loaded": loaded.count])
        recordRepoPathBaselines(for: loaded)

        startPollTimer()

        fileManager.allFoldersUnloadedPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.handleAllFoldersUnloaded()
            }
            .store(in: &cancellables)

        // Listen for workspace list changes from other windows
        NotificationCenter.default.publisher(for: .workspaceListDidChange)
            .sink { [weak self] notification in
                guard
                    let self,
                    let senderID = notification.userInfo?["managerID"] as? UUID,
                    senderID != instanceID
                else { return }
                reloadWorkspacesFromDisk()
            }
            .store(in: &cancellables)

        // Listen for workspace root-path changes from other windows without replacing local unsaved workspace state.
        NotificationCenter.default.publisher(for: .workspaceRepoPathsDidChange)
            .sink { [weak self] notification in
                guard
                    let self,
                    let senderID = notification.userInfo?["managerID"] as? UUID,
                    senderID != instanceID,
                    let workspaceID = notification.userInfo?["workspaceID"] as? UUID
                else { return }
                scheduleRootNotificationRefresh(workspaceID: workspaceID)
            }
            .store(in: &cancellables)

        // Listen for preset changes from other windows
        NotificationCenter.default.publisher(for: .workspacePresetsDidChange)
            .sink { [weak self] notification in
                guard
                    let self,
                    let senderID = notification.userInfo?["managerID"] as? UUID,
                    senderID != instanceID
                else { return }
                reloadPresetsFromDisk()
            }
            .store(in: &cancellables)

        self.workspaceActivityCoordinator.register(ownerID: instanceID, workspaceManager: self)

        self.fileManager.onRequestRefresh = { [weak self] in
            Task {
                guard let self, let activeWS = self.activeWorkspace else { return }
                await self.refreshWorkspace(soft: true, for: activeWS)
            }
        }

        if !performInitialWorkspaceActivation {
            completeInitialization()
        } else if activeWorkspace == nil {
            // Stored synchronously on the MainActor, before the task can advance, so Window and
            // tests can install callbacks/hooks before startup runs.
            let attempt = InitialDefaultActivationAttempt()
            initialDefaultActivationAttempt = attempt
            initialDefaultActivationTask = Task { [weak self] in
                await self?.runInitialDefaultActivation(attempt: attempt)
            }
        } else {
            // Already has an active workspace
            completeInitialization()
        }
    }

    deinit {
        initialDefaultActivationTask?.cancel()
        pollTimer?.invalidate()
        pollTimer = nil
        pollTimerSaveTask?.cancel()
        reloadWorkspacesTask?.cancel()
        reloadPresetsTask?.cancel()
        authorityIncompleteRestoreClassificationTask?.cancel()
        composeTabApplyTask?.cancel()
        domainWorkingCommitTasks.values.forEach { $0.cancel() }
        domainWorkingCommitTasks.removeAll()
        scheduledWorkspaceSaveTasks.values.flatMap(\.values).forEach { $0.cancel() }
        scheduledWorkspaceSaveTasks.removeAll()
        pendingPersistentWorkspacePublications.removeAll()
        pendingPersistentWorkspaceCreationsByWorkspaceID.removeAll()
        systemWorkspaceCreationWaiters.removeAll()
        for tasks in postCatalogRootWorkTasks.values {
            tasks.forEach { $0.cancel() }
        }
        postCatalogRootWorkTasks.removeAll()
        postSwitchGitDataLoadTasks.values.forEach { $0.cancel() }
    }

    func prepareForWindowClose() {
        isPreparingForWindowClose = true
        chooserOpeningCheck?.task.cancel()
        chooserOpeningCheck = nil
        domainCatalogRefreshCancellation?()
        // Revoke and cancel startup; its handle stays retained so teardown can join it.
        markInitialDefaultActivationSuperseded()
        initialDefaultActivationTask?.cancel()
        beginRootReconciliationShutdown()
        stopPollTimer()
        reloadWorkspacesTask?.cancel()
        reloadWorkspacesTask = nil
        reloadPresetsTask?.cancel()
        reloadPresetsTask = nil
        cancelAuthorityRestoreClassification()
        composeTabApplyTask?.cancel()
        composeTabApplyTask = nil
        composeTabApplyTaskTabID = nil
        // A delayed working commit has not been saved by anyone; the close capture that follows in
        // `onDisappear` includes its state and saves it.
        domainWorkingCommitTasks.values.forEach { $0.cancel() }
        domainWorkingCommitTasks.removeAll()
        // Supersede, never cancel, this window's own saves (#1089). Saves that have not reached
        // the authority bail before writing; saves already writing finish and are awaited by
        // `awaitOwnSavesForWindowClose()`. Saves scheduled after this point (the final close
        // capture) carry the new fence and persist normally.
        ownSaveFenceGeneration &+= 1
        pendingPersistentWorkspacePublications.removeAll()
        pendingPersistentWorkspaceCreationsByWorkspaceID.removeAll()
        for waiters in systemWorkspaceCreationWaiters.values {
            waiters.values.forEach { $0.resume() }
        }
        systemWorkspaceCreationWaiters.removeAll()
        postSwitchGitDataLoadTasks.values.forEach { $0.cancel() }
        for tasks in postCatalogRootWorkTasks.values {
            tasks.forEach { $0.cancel() }
        }
        postCatalogRootWorkTasks.removeAll()
        cancellables.removeAll()
    }

    #if DEBUG
        var test_isPollTimerActive: Bool {
            pollTimer?.isValid == true
        }
    #endif

    // MARK: - Private Timer Control

    private func startPollTimer() {
        guard !isPreparingForWindowClose else { return }
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.schedulePollTimerSave()
            }
        }
    }

    private func schedulePollTimerSave() {
        guard pollTimer?.isValid == true else { return }
        if let activeWorkspaceID,
           agentAdmissionRecoveryOwnsWorkspace(activeWorkspaceID)
        {
            return
        }
        // Never interrupt a previous poll save: it may already be inside its authority write.
        guard pollTimerSaveTaskID == nil, let scheduledWorkspaceID = activeWorkspaceID else { return }

        let taskID = UUID()
        let pollGeneration = pollTimerSaveGeneration
        let fence = currentOwnSaveFence(workspaceID: scheduledWorkspaceID)
        let predecessors = ownTrackedSaveTasks(workspaceID: scheduledWorkspaceID)
        pollTimerSaveTaskID = taskID
        pollTimerSaveWorkspaceID = scheduledWorkspaceID
        pollTimerSaveTask = Task { @MainActor [weak self] in
            defer {
                if self?.pollTimerSaveTaskID == taskID {
                    self?.pollTimerSaveTaskID = nil
                    self?.pollTimerSaveWorkspaceID = nil
                }
            }
            // The timer participates in the same owner order as explicit and scheduled saves.
            // Its task is registered before waiting, so later saves cannot pass this tick.
            for predecessor in predecessors {
                await predecessor.value
            }
            guard let self, pollTimerSaveGeneration == pollGeneration else { return }
            await performPollTimerSave(ownSaveFence: fence, scheduledWorkspaceID: scheduledWorkspaceID)
        }
    }

    private func performPollTimerSave(
        ownSaveFence: OwnSaveFence? = nil,
        scheduledWorkspaceID: UUID? = nil
    ) async {
        // Skip while switching workspaces or performing a refresh
        if isSwitchingWorkspace || isRefreshing {
            return
        }
        if ownSaveFence != nil {
            // The fence belongs to the workspace this tick was scheduled for.
            guard let activeWorkspaceID,
                  activeWorkspaceID == scheduledWorkspaceID,
                  isOwnSaveFenceCurrent(ownSaveFence, workspaceID: activeWorkspaceID)
            else { return }
        }

        // Check if multiple windows have the same workspace open
        // Only check if we have a valid activeWorkspaceID
        if let activeWorkspaceID {
            // Safely access WindowStatesManager
            #if DEBUG
                let windowCount = pollTimerWindowCountOverrideForTesting
                    ?? WindowStatesManager.shared.countWindowsShowing(workspaceId: activeWorkspaceID)
            #else
                let windowCount = WindowStatesManager.shared.countWindowsShowing(workspaceId: activeWorkspaceID)
            #endif
            if windowCount > 1 {
                // Skip ordinary auto-save when multiple windows have the same workspace: a window's
                // capture could overwrite a peer. Only finish this window's own interrupted save,
                // which re-persists bytes it already committed and is pinned to that exact revision,
                // so it can never overwrite a peer's newer state (#1089).
                guard !agentAdmissionRecoveryOwnsWorkspace(activeWorkspaceID),
                      needsOwnWorkingPublicationResolution(workspaceID: activeWorkspaceID),
                      workspace(withID: activeWorkspaceID)?.isEphemeral == false
                else { return }
                let resolution = await resolveUnsavedWorkingPublication(
                    workspaceID: activeWorkspaceID,
                    source: .pollTimer
                )
                if case .canonicalClean = resolution {
                    // Nothing of this window's is unsaved in canonical state; captures that never
                    // landed follow the ordinary multi-window policy of not auto-saving.
                    let current = workingPublicationGenerationByWorkspaceID[activeWorkspaceID, default: 0]
                    markWorkingPublicationSaved(workspaceID: activeWorkspaceID, generation: current)
                }
                return
            }
        }

        // Capture current state (expanded folders, selected files, prompt, etc.)
        // and persist it in one atomic call. The timer task is itself drained by recovery,
        // so it must not trigger a recovery that awaits this same task.
        _ = await pollAndSaveStateWithOutcomeAsync(
            source: .pollTimer,
            allowRetainedAgentAdmissionRecoveryRetry: false,
            ownSaveFence: ownSaveFence
        )
    }

    /// Stops future ticks and supersedes a poll save that has not started. A poll save that is
    /// already running is left to finish (see `OwnSaveFence`); recovery and close await it.
    private func stopPollTimer() {
        pollTimer?.invalidate()
        pollTimer = nil
        pollTimerSaveGeneration &+= 1
    }

    private func currentOwnSaveFence(workspaceID: UUID) -> OwnSaveFence {
        OwnSaveFence(
            global: ownSaveFenceGeneration,
            workspace: ownSaveFenceByWorkspaceID[workspaceID, default: 0]
        )
    }

    private func isOwnSaveFenceCurrent(_ fence: OwnSaveFence?, workspaceID: UUID) -> Bool {
        guard let fence else { return true }
        return fence == currentOwnSaveFence(workspaceID: workspaceID)
    }

    /// Waits for an own save to finish without cancelling it. If the waiting caller is cancelled
    /// first, only the wait ends (the save keeps running under its owner) and this throws
    /// `CancellationError`, so a cancelled admission never holds its lease on another task's write.
    private static func awaitOwnSaveCompletion(_ task: Task<Void, Never>) async throws {
        try Task.checkCancellation()
        let gate = OwnSaveWaitGate()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                gate.install(continuation)
                Task {
                    await task.value
                    gate.resume(with: .success(()))
                }
            }
        } onCancel: {
            gate.resume(with: .failure(CancellationError()))
        }
    }

    /// This window's tracked saves for `workspaceID` that may still be running.
    private func ownTrackedSaveTasks(workspaceID: UUID) -> [Task<Void, Never>] {
        var tasks = scheduledWorkspaceSaveTasks[workspaceID].map { Array($0.values) } ?? []
        if let pollSave = runningPollTimerSave(for: workspaceID) {
            tasks.append(pollSave)
        }
        return tasks
    }

    /// The running poll save scheduled for `workspaceID`, by its captured target rather than the
    /// currently active workspace, so a later switch cannot hide it from recovery or ordering.
    private func runningPollTimerSave(for workspaceID: UUID) -> Task<Void, Never>? {
        guard pollTimerSaveTaskID != nil, pollTimerSaveWorkspaceID == workspaceID else { return nil }
        return pollTimerSaveTask
    }

    /// Window close: let this window's own saves (including the final `onDisappear` capture)
    /// finish instead of abandoning them mid-write. Bounded: saves scheduled while awaiting are
    /// picked up for at most a few passes; nothing new is scheduled once teardown runs.
    func awaitOwnSavesForWindowClose() async {
        defer {
            // The final capture can still publish this workspace while the window is closing.
            if isPreparingForWindowClose { workspaceActivityCoordinator.unregister(ownerID: instanceID) }
        }
        for _ in 0 ..< 3 {
            var tasks = scheduledWorkspaceSaveTasks.values.flatMap(\.values)
            if pollTimerSaveTaskID != nil, let pollTimerSaveTask {
                tasks.append(pollTimerSaveTask)
            }
            guard !tasks.isEmpty else { return }
            for task in tasks {
                await task.value
            }
        }
    }

    // MARK: - INDEX LOAD/SAVE

    private func loadWorkspaceIndex() -> [WorkspaceIndexEntry] {
        Self.loadWorkspaceIndex(from: workspaceIndexFileURL)
    }

    private nonisolated static func loadWorkspaceIndex(from indexURL: URL) -> [WorkspaceIndexEntry] {
        guard FileManager.default.fileExists(atPath: indexURL.path) else { return [] }

        do {
            let data = try Data(contentsOf: indexURL)
            return try JSONDecoder().decode([WorkspaceIndexEntry].self, from: data)
        } catch {
            print("Failed to load workspaceIndex.json: \(error)")
            return []
        }
    }

    private func saveWorkspaceIndex(_ entries: [WorkspaceIndexEntry]) throws {
        guard domainWorkspaceAuthorityClient == nil else { return }
        try ensureBaseRootExists(at: currentBaseRoot)
        let data = try JSONEncoder().encode(entries)
        try data.write(to: workspaceIndexFileURL, options: .atomic)
    }

    private func saveWorkspaceIndexAsync(_ entries: [WorkspaceIndexEntry]) async throws {
        guard domainWorkspaceAuthorityClient == nil else { return }
        try ensureBaseRootExists(at: currentBaseRoot)
        let data = try JSONEncoder().encode(entries)
        await workspaceDiskWriter.enqueue(data: data, url: workspaceIndexFileURL)
    }

    /// Reloads the workspace list from disk, preserving the active workspace
    func reloadWorkspacesFromDisk() {
        if let domainWorkspaceAuthorityClient {
            reloadWorkspacesTask?.cancel()
            let token = UUID()
            reloadWorkspacesToken = token
            reloadWorkspacesTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { if reloadWorkspacesToken == token { reloadWorkspacesTask = nil } }
                let attempt = beginDomainCatalogAttempt()
                let snapshot = await domainWorkspaceAuthorityClient.snapshot()
                guard !Task.isCancelled, !isPreparingForWindowClose else { return }
                let loaded: [WorkspaceModel]
                do {
                    loaded = try snapshot.workspaces.map { try decodeDomainWorkspaceCatalogRecord($0) }
                } catch {
                    // All-or-nothing: a partially decoded catalog must never remove membership.
                    reportDomainCatalogFailure(
                        .modelProjection(error.localizedDescription), error: error, snapshot: snapshot, attempt: attempt
                    )
                    return
                }
                applyDomainWorkspaceCatalog(
                    snapshot, projection: .full(loaded), preferredActiveWorkspaceID: activeWorkspaceID,
                    rootMapPolicy: .decodedModels, attempt: attempt
                )
            }
            return
        }
        let currentActiveID = activeWorkspaceID
        let base = currentBaseRoot
        let indexURL = workspaceIndexFileURL

        // Cancel any existing task and start a fresh one
        reloadWorkspacesTask?.cancel()
        let token = UUID()
        reloadWorkspacesToken = token

        let diskWriter = workspaceDiskWriter
        reloadWorkspacesTask = Task.detached(priority: .utility) { [weak self, indexURL, base, currentActiveID, token, diskWriter] in
            let indexEntries = Self.loadWorkspaceIndex(from: indexURL)
            var loadedMutable: [WorkspaceModel] = []

            for entry in indexEntries {
                if Task.isCancelled {
                    return
                }

                let wURL: URL
                if let customURL = entry.customStoragePath {
                    wURL = customURL.appendingPathComponent("workspace.json")
                } else {
                    let folder = base.appendingPathComponent(
                        DomainWorkspaceStoragePath.directoryName(name: entry.name, id: entry.id)
                    )
                    wURL = folder.appendingPathComponent("workspace.json")
                }

                if FileManager.default.fileExists(atPath: wURL.path) {
                    do {
                        if let workspace = try Self.loadPersistedWorkspaceFromFile(
                            at: wURL,
                            scheduleNormalizationWriteback: true,
                            workspaceDiskWriter: diskWriter
                        ) {
                            loadedMutable.append(workspace)
                        }
                    } catch {
                        print("Error loading workspace from new scheme: \(error)")
                    }
                } else {
                    print("No workspace.json found for \(entry.name) at \(wURL.path)")
                }
            }

            // Freeze mutable collection before crossing actor boundary
            let loaded = loadedMutable
            if Task.isCancelled {
                return
            }

            await MainActor.run { [weak self, loaded, token, currentActiveID] in
                guard let self else { return }
                // Only apply if this is the latest issued task
                guard reloadWorkspacesToken == token else { return }

                workspaces = loaded
                recordRepoPathBaselines(for: loaded)
                if let currentActiveID,
                   loaded.contains(where: { $0.id == currentActiveID })
                {
                    activeWorkspaceID = currentActiveID
                }

                // Clear running task reference
                reloadWorkspacesTask = nil
            }
        }
    }

    private func postWorkspaceRepoPathsDidChange(for workspaceID: UUID) {
        NotificationCenter.default.post(
            name: .workspaceRepoPathsDidChange,
            object: nil,
            userInfo: [
                "managerID": instanceID,
                "workspaceID": workspaceID
            ]
        )
    }

    private func scheduleRootNotificationRefresh(workspaceID: UUID) {
        guard !rootReconciliationClosing, rootNotificationTasks[workspaceID] == nil else { return }
        rootNotificationTasks[workspaceID] = Task { @MainActor [weak self] in
            await self?.mergeRepoPathsFromDisk(for: workspaceID)
            self?.rootNotificationTasks.removeValue(forKey: workspaceID)
            #if DEBUG
                self?.rootNotificationDidFinishForTesting?(workspaceID)
            #endif
        }
    }

    private func mergeRepoPathsFromDisk(for workspaceID: UUID) async {
        if domainWorkspaceAuthorityClient != nil {
            await refreshCanonicalRootState(workspaceID: workspaceID)
            guard !rootReconciliationClosing, workspace(withID: workspaceID) != nil else { return }
            if activeWorkspaceID != workspaceID || isRefreshing || isSwitchingWorkspace {
                pendingRepoPathSyncWorkspaceIDs.insert(workspaceID)
                return
            }
            guard let ticket = requestRootReconciliation(workspaceID: workspaceID) else { return }
            do { _ = try await awaitRootReconciliationCompletion(ticket: ticket) }
            catch {
                if !Task.isCancelled, !rootReconciliationClosing, activeWorkspaceID == workspaceID {
                    reportRootEditFailure(error, workspaceID: workspaceID, source: .directUnknown)
                }
            }
            return
        }
        guard let index = workspaceIndex(for: workspaceID) else { return }
        let fileURL = workspaceFileURL(for: workspaces[index])
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }

        do {
            let diskWorkspace = try await Self.loadWorkspaceFromFileAsync(at: fileURL, scheduleNormalizationWriteback: false)
            guard let latestIndex = workspaceIndex(for: workspaceID) else { return }
            guard !hasLocalRepoPathEdit(for: workspaces[latestIndex]) else { return }
            workspaces[latestIndex].repoPaths = diskWorkspace.repoPaths
            workspaces[latestIndex].dateModified = diskWorkspace.dateModified
            recordRepoPathBaseline(for: workspaces[latestIndex])

            acceptRootReconciliationTarget(workspaceID: workspaceID, repoPaths: diskWorkspace.repoPaths)
            if activeWorkspaceID == workspaceID {
                if isRefreshing || isSwitchingWorkspace {
                    pendingRepoPathSyncWorkspaceIDs.insert(workspaceID)
                } else {
                    await syncLoadedRootsWithWorkspace(workspaces[latestIndex])
                }
            }
        } catch {
            print("Failed to merge workspace root paths from disk: \(error)")
        }
    }

    /// Loads a fresh snapshot from the owning persistence authority. Runtime-owned managers use
    /// the bootstrapped domain catalog; the complete legacy index/file loader remains the fallback
    /// while that authority is not yet bootstrapped and for isolated legacy managers.
    func loadWorkspaceSnapshotFromDisk() async -> [WorkspaceModel] {
        if let domainWorkspaceAuthorityClient {
            let snapshot = await domainWorkspaceAuthorityClient.snapshot()
            if snapshot.isBootstrapped {
                var unavailableWorkspaceIDs = snapshot.unavailableWorkspaceIDs
                let loaded = snapshot.workspaces.compactMap { authoritative -> WorkspaceModel? in
                    do {
                        return try decodeDomainWorkspaceCatalogRecord(authoritative)
                    } catch {
                        unavailableWorkspaceIDs.insert(authoritative.document.workspaceID)
                        reportDomainProjectionFailure(error)
                        return nil
                    }
                }
                let fileURLs = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
                    ($0.document.workspaceID, $0.document.fileURL)
                })
                let revisions = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
                    ($0.document.workspaceID, $0.revisions)
                })
                let classification = await refreshAuthorityIncompleteRestoreClassification(
                    workspaces: loaded, fileURLsByWorkspaceID: fileURLs, revisionsByWorkspaceID: revisions,
                    publicationSequence: snapshot.publicationSequence, unavailableWorkspaceIDs: unavailableWorkspaceIDs
                )
                if case .superseded = classification {
                    // One bounded attempt reuses this inventory. Refusal or another supersession
                    // intentionally returns the existing inventory for liveness, without waiting or spinning.
                    await refreshAuthorityIncompleteRestoreClassification(
                        workspaces: loaded, fileURLsByWorkspaceID: fileURLs, revisionsByWorkspaceID: revisions,
                        publicationSequence: snapshot.publicationSequence, unavailableWorkspaceIDs: unavailableWorkspaceIDs,
                        preservingCurrentCoverage: true
                    )
                }
                return loaded
            }
        }

        let base = currentBaseRoot
        let indexURL = workspaceIndexFileURL
        return await Task.detached(priority: .utility) {
            let indexEntries = Self.loadWorkspaceIndex(from: indexURL)
            var loaded: [WorkspaceModel] = []

            for entry in indexEntries {
                let wURL: URL
                if let customURL = entry.customStoragePath {
                    wURL = customURL.appendingPathComponent("workspace.json")
                } else {
                    let folder = base.appendingPathComponent(
                        DomainWorkspaceStoragePath.directoryName(name: entry.name, id: entry.id)
                    )
                    wURL = folder.appendingPathComponent("workspace.json")
                }

                if FileManager.default.fileExists(atPath: wURL.path) {
                    do {
                        if let ws = try Self.loadPersistedWorkspaceFromFile(
                            at: wURL,
                            scheduleNormalizationWriteback: false
                        ) {
                            print("[WorkspaceSnapshot] Loaded \(ws.name): \(ws.repoPaths.count) repoPaths")
                            loaded.append(ws)
                        }
                    } catch {
                        print("[WorkspaceSnapshot] Failed to load from \(wURL.path): \(error)")
                    }
                } else {
                    print("[WorkspaceSnapshot] File not found: \(wURL.path)")
                }
            }

            return loaded
        }.value
    }

    /// Reloads only the presets for all workspaces from disk
    func reloadPresetsFromDisk() {
        let base = currentBaseRoot
        let indexURL = workspaceIndexFileURL

        // Cancel any prior run and install a new token
        reloadPresetsTask?.cancel()
        let token = UUID()
        reloadPresetsToken = token

        reloadPresetsTask = Task.detached(priority: .utility) { [weak self, indexURL, base, token] in
            let indexEntries = Self.loadWorkspaceIndex(from: indexURL)
            var updatesMutable: [(id: UUID, presets: [WorkspacePreset], activePresetID: UUID?)] = []

            for entry in indexEntries {
                if Task.isCancelled {
                    return
                }

                let wURL: URL
                if let customURL = entry.customStoragePath {
                    wURL = customURL.appendingPathComponent("workspace.json")
                } else {
                    let folder = base.appendingPathComponent(
                        DomainWorkspaceStoragePath.directoryName(name: entry.name, id: entry.id)
                    )
                    wURL = folder.appendingPathComponent("workspace.json")
                }

                guard FileManager.default.fileExists(atPath: wURL.path) else {
                    continue
                }

                do {
                    if let ws = try Self.loadPersistedWorkspaceFromFile(
                        at: wURL,
                        scheduleNormalizationWriteback: false
                    ) {
                        updatesMutable.append((entry.id, ws.presets, ws.activePresetID))
                    }
                } catch {
                    print("Error reloading presets for workspace \(entry.name): \(error)")
                }
            }

            // Freeze mutable collection before crossing actor boundary
            let updates = updatesMutable
            if Task.isCancelled {
                return
            }

            await MainActor.run { [weak self, updates, token] in
                guard let self else { return }
                // Ensure this result is from the latest task
                guard reloadPresetsToken == token else { return }

                // Recompute the current index map (state may have changed since task started)
                // Defensive: workspace IDs should be unique, but use a
                // duplicate-tolerant (last-wins) init so a stray duplicate
                // ID never SIGTRAPs during a background reload. Last-wins
                // matches the array order semantics below.
                let indexMap = Dictionary(
                    workspaces.enumerated().map { ($1.id, $0) },
                    uniquingKeysWith: { _, last in last }
                )

                for update in updates {
                    guard let idx = indexMap[update.id],
                          workspaces.indices.contains(idx) else { continue }
                    workspaces[idx].presets = update.presets
                    workspaces[idx].activePresetID = update.activePresetID
                }

                if activeWorkspace != nil {
                    checkIfActivePresetIsDirty(with: fileManager.selectedFiles)
                }

                // Clear running task reference
                reloadPresetsTask = nil
            }
        }
    }

    /// Legacy synchronous version - only used during initialization
    private func rebuildAndSaveIndex() {
        // Exclude ephemeral workspaces from the index
        let entries: [WorkspaceIndexEntry] = workspaces
            .filter { !$0.isEphemeral }
            .map {
                WorkspaceIndexEntry(
                    id: $0.id,
                    name: $0.name,
                    customStoragePath: $0.customStoragePath,
                    isSystemWorkspace: $0.isSystemWorkspace,
                    isHiddenInMenus: $0.isHiddenInMenus
                )
            }
        do {
            try saveWorkspaceIndex(entries)
        } catch {
            print("Error saving index: \(error)")
        }
    }

    private func rebuildAndSaveIndexAsync() async {
        // Exclude ephemeral workspaces from the index
        let entries: [WorkspaceIndexEntry] = workspaces
            .filter { !$0.isEphemeral }
            .map {
                WorkspaceIndexEntry(
                    id: $0.id,
                    name: $0.name,
                    customStoragePath: $0.customStoragePath,
                    isSystemWorkspace: $0.isSystemWorkspace,
                    isHiddenInMenus: $0.isHiddenInMenus
                )
            }
        do {
            try await saveWorkspaceIndexAsync(entries)
        } catch {
            print("Error saving index: \(error)")
        }
    }

    // MARK: - DRAFT

    func createWorkspaceFromDraft() -> WorkspaceModel? {
        let finalName = creationDraft.name.trimmingCharacters(in: .whitespacesAndNewlines)

        // If name is empty but we have paths, generate a name from the paths
        let workspaceName: String
        if finalName.isEmpty {
            if !creationDraft.selectedRepoPaths.isEmpty {
                // Generate name from last components of paths
                let lastComponents = creationDraft.selectedRepoPaths.map { path in
                    URL(fileURLWithPath: path).lastPathComponent
                }
                workspaceName = lastComponents.joined(separator: ", ")
            } else {
                // No name and no paths - can't create workspace
                return nil
            }
        } else {
            workspaceName = finalName
        }

        let newWorkspace = createWorkspace(
            name: workspaceName,
            repoPaths: creationDraft.selectedRepoPaths
        )
        creationDraft = WorkspaceCreationDraft()
        return newWorkspace
    }

    struct WorkspaceCreationDraft {
        var name: String = ""
        var selectedRepoPaths: [String] = []
    }

    // MARK: - CREATE

    func pendingPersistentWorkspacePublication(
        workspaceID: UUID,
        exactRoot: WorkspaceRootSetKey
    ) -> PendingPersistentWorkspacePublication? {
        guard !exactRoot.isEmpty else { return nil }
        let key = PendingPersistentWorkspacePublicationKey(
            workspaceID: workspaceID,
            exactRoot: exactRoot
        )
        guard let publication = pendingPersistentWorkspacePublications[key],
              publication.workspaceID == workspaceID,
              publication.expectedRoot == exactRoot
        else { return nil }
        return publication
    }

    private func registerPendingPersistentWorkspacePublications(
        for workspace: WorkspaceModel,
        operationID: UUID,
        creationTask: Task<DomainCommandOutcome, Error>
    ) -> PendingPersistentWorkspaceCreation? {
        if let existing = pendingPersistentWorkspaceCreationsByWorkspaceID[workspace.id] {
            // A live creation retains ownership of the workspace identity until it completes.
            guard existing.operationID == operationID else { return nil }
            return existing
        }
        let creation = PendingPersistentWorkspaceCreation(
            workspace: workspace,
            operationID: operationID,
            creationTask: creationTask
        )
        pendingPersistentWorkspaceCreationsByWorkspaceID[workspace.id] = creation

        for path in workspace.repoPaths {
            let exactRoot = WorkspaceRootSetKey(paths: [path])
            guard !exactRoot.isEmpty else { continue }
            let key = PendingPersistentWorkspacePublicationKey(
                workspaceID: workspace.id,
                exactRoot: exactRoot
            )
            if let existing = pendingPersistentWorkspacePublications[key] {
                guard existing.operationID == operationID else {
                    // A live creation keeps ownership of this identity/root until it completes.
                    continue
                }
                continue
            }
            pendingPersistentWorkspacePublications[key] = PendingPersistentWorkspacePublication(
                expectedRoot: exactRoot,
                creation: creation
            )
        }
        return creation
    }

    private func removePendingPersistentWorkspacePublications(operationID: UUID) {
        pendingPersistentWorkspacePublications = pendingPersistentWorkspacePublications.filter {
            $0.value.operationID != operationID
        }
        pendingPersistentWorkspaceCreationsByWorkspaceID =
            pendingPersistentWorkspaceCreationsByWorkspaceID.filter {
                $0.value.operationID != operationID
            }
    }

    @discardableResult
    func createWorkspace(name: String, repoPaths: [String], ephemeral: Bool = false, savedInLibrary: Bool = true) -> WorkspaceModel {
        beginWorkspaceCreation(name: name, repoPaths: repoPaths, ephemeral: ephemeral, savedInLibrary: savedInLibrary).workspace
    }

    /// Capture the exact creation in the same actor turn, before notifications or any await.
    /// Legacy/UI callers keep their synchronous model API; authority callers cannot use it as a receipt.
    func createPersistentWorkspace(name: String, repoPaths: [String], savedInLibrary: Bool = true) throws -> PendingPersistentWorkspaceCreation {
        guard domainWorkspaceAuthorityClient != nil else {
            throw PersistentWorkspaceCreationError.authorityUnavailable
        }
        let started = beginWorkspaceCreation(name: name, repoPaths: repoPaths, ephemeral: false, savedInLibrary: savedInLibrary)
        guard let creation = started.creation else {
            throw PersistentWorkspaceCreationError.missingHandle(started.workspace.id)
        }
        return creation
    }

    private func beginWorkspaceCreation(name: String, repoPaths: [String], ephemeral: Bool, savedInLibrary: Bool) -> (workspace: WorkspaceModel, creation: PendingPersistentWorkspaceCreation?) {
        var newWorkspace = WorkspaceModel(name: name, repoPaths: repoPaths, isSavedWorkspace: savedInLibrary)
        var retainedCreation: PendingPersistentWorkspaceCreation?

        // Mark as ephemeral if needed
        newWorkspace.isEphemeral = ephemeral

        if !ephemeral, domainWorkspaceAuthorityClient != nil {
            let fileURL = workspaceFileURL(for: newWorkspace)
            let operationID = UUID()
            let creationTask = Task<DomainCommandOutcome, Error> { @MainActor [self] in
                defer { removePendingPersistentWorkspacePublications(operationID: operationID) }
                do {
                    #if DEBUG
                        try await persistentWorkspaceCreationWillExecuteHandlerForTesting?(newWorkspace.id, operationID)
                    #endif
                    _ = try ensureWorkspaceDirectoryExists(for: newWorkspace)
                    let result = try await persistWorkspaceThroughDomainAuthority(
                        newWorkspace,
                        targetURL: fileURL,
                        preserveDiskRepoPathsIfUnchangedSinceBaseline: false,
                        source: .createWorkspace,
                        remainingRetryCount: 1,
                        creationOperationID: operationID
                    )
                    lastSavedVersionByWorkspaceID[newWorkspace.id] = result.savedStateVersion
                    await workspaceDiskWriter.flush(url: result.fileURL)
                    recordRepoPathBaseline(for: newWorkspace)
                    await rebuildAndSaveIndexAsync()
                    await workspaceDiskWriter.flush(url: workspaceIndexFileURL)
                    NotificationCenter.default.post(
                        name: .workspaceListDidChange,
                        object: nil,
                        userInfo: ["managerID": instanceID]
                    )
                    return result.outcome
                } catch {
                    reportDomainAuthorityFailure(
                        error,
                        workspaceID: newWorkspace.id,
                        operation: "create_workspace"
                    )
                    throw error
                }
            }
            retainedCreation = registerPendingPersistentWorkspacePublications(
                for: newWorkspace,
                operationID: operationID,
                creationTask: creationTask
            )
        }

        workspaces.append(newWorkspace)
        recordRepoPathBaseline(for: newWorkspace)

        // Notify for auto-apply recommendations (non-ephemeral only)
        if !ephemeral {
            NotificationCenter.default.post(
                name: .workspaceDidCreate,
                object: nil,
                userInfo: ["workspaceID": newWorkspace.id]
            )
        }

        // Legacy persistence has no runtime publication to expose or join.
        if !ephemeral, domainWorkspaceAuthorityClient == nil {
            workspaceCreationTasksByID[newWorkspace.id] = Task {
                defer { workspaceCreationTasksByID.removeValue(forKey: newWorkspace.id) }
                do {
                    _ = try ensureWorkspaceDirectoryExists(for: newWorkspace)
                    // Persist this new workspace file and flush before proceeding
                    let finalURL = try await saveWorkspaceToFileAsync(newWorkspace, preserveDiskRepoPathsIfUnchangedSinceBaseline: false, source: .createWorkspace)
                    await self.workspaceDiskWriter.flush(url: finalURL)
                    await MainActor.run { self.recordRepoPathBaseline(for: newWorkspace) }

                    await rebuildAndSaveIndexAsync()
                    await self.workspaceDiskWriter.flush(url: workspaceIndexFileURL)

                    // Notify other windows after disk commits
                    await MainActor.run {
                        NotificationCenter.default.post(
                            name: .workspaceListDidChange,
                            object: nil,
                            userInfo: ["managerID": instanceID]
                        )
                    }
                } catch {
                    Self.logger.error(
                        "Legacy workspace creation failed: \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
        } else if ephemeral {
            // For ephemeral workspaces, notify immediately since there's no disk write
            NotificationCenter.default.post(
                name: .workspaceListDidChange,
                object: nil,
                userInfo: ["managerID": instanceID]
            )
        }

        return (newWorkspace, retainedCreation)
    }

    /// Drain creation for teardown only. This nonthrowing API does not authorize activation.
    func finishWorkspaceCreation(workspaceIDs: Set<UUID>) async {
        for workspaceID in workspaceIDs {
            if let creation = pendingPersistentWorkspaceCreationsByWorkspaceID[workspaceID] {
                _ = try? await creation.join()
            }
            await workspaceCreationTasksByID[workspaceID]?.value
        }
    }

    private func workspaceCreationBarrierResult(workspaceID: UUID) async -> WorkspaceSwitchResult? {
        if let creation = pendingPersistentWorkspaceCreationsByWorkspaceID[workspaceID] {
            do {
                _ = try await creation.publishedWorkspace()
            } catch {
                let message = "Workspace \(creation.workspaceID) creation operation \(creation.operationID) did not complete successfully: \(error.localizedDescription)"
                return error is CancellationError ? .cancelled(message) : .blocked(message)
            }
        }
        await workspaceCreationTasksByID[workspaceID]?.value
        guard !Task.isCancelled else {
            return .cancelled("Workspace switch to \(workspaceID) was cancelled before activation.")
        }
        return nil
    }

    // MARK: - Switch

    private func beginWorkspaceSwitchOperation(
        to newWorkspace: WorkspaceModel,
        reason: String,
        deletionToken: WorkspaceDeletionCancellationToken? = nil
    ) -> UUID? {
        guard activeWorkspaceSwitch == nil,
              deletionToken?.isActive ?? true
        else { return nil }
        let operationID = UUID()
        let now = switchTimingPolicy.now()
        activeWorkspaceSwitch = WorkspaceSwitchActivity(
            operationID: operationID,
            previousWorkspaceID: activeWorkspaceID,
            previousWorkspaceName: activeWorkspace?.name,
            targetWorkspaceID: newWorkspace.id,
            targetWorkspaceName: newWorkspace.name,
            reason: reason,
            phase: .preparing,
            startedAt: now,
            phaseStartedAt: now
        )
        isSwitchingWorkspace = true
        if let deletionToken {
            deletionCancellationTokenByWorkspaceSwitchOperationID[operationID] = deletionToken
        }
        #if DEBUG
            debugRecordCodemapFullLoadAccepted(
                operationID: operationID,
                targetWorkspaceID: newWorkspace.id
            )
        #endif
        return operationID
    }

    private func ownsWorkspaceSwitchOperation(_ operationID: UUID) -> Bool {
        activeWorkspaceSwitch?.operationID == operationID
    }

    private func deletionTokenAllowsSwitchMutation(_ operationID: UUID) -> Bool {
        guard let deletionToken = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID] else {
            return true
        }
        return deletionToken.isActive || recoveringWorkspaceSwitchOperationID == operationID
    }

    private func advanceWorkspaceSwitchOperation(
        _ operationID: UUID,
        to phase: WorkspaceSwitchPhase
    ) {
        guard let activity = activeWorkspaceSwitch,
              activity.operationID == operationID,
              activity.phase != phase
        else { return }
        activeWorkspaceSwitch = WorkspaceSwitchActivity(
            operationID: activity.operationID,
            previousWorkspaceID: activity.previousWorkspaceID,
            previousWorkspaceName: activity.previousWorkspaceName,
            targetWorkspaceID: activity.targetWorkspaceID,
            targetWorkspaceName: activity.targetWorkspaceName,
            reason: activity.reason,
            phase: phase,
            startedAt: activity.startedAt,
            phaseStartedAt: switchTimingPolicy.now()
        )
        #if DEBUG
            workspaceSwitchPhaseDidChangeHandlerForTesting?(phase)
        #endif
    }

    private func finishWorkspaceSwitchOperation(_ operationID: UUID) {
        if let pending = pendingSwitchConfirmationRequest,
           pending.operationID == operationID
        {
            pendingSwitchConfirmationRequest = nil
            pendingSwitchConfirmation = nil
            pending.continuation.resume(returning: false)
        }
        guard ownsWorkspaceSwitchOperation(operationID) else {
            deletionCancellationTokenByWorkspaceSwitchOperationID.removeValue(forKey: operationID)
            return
        }
        let finishedTargetWorkspaceID = activeWorkspaceSwitch?.targetWorkspaceID
        if returnToSystemAfterSwitchCancellationOperationID == operationID {
            returnToSystemAfterSwitchCancellationOperationID = nil
        }
        if committedWorkspaceSwitchOperationID == operationID {
            committedWorkspaceSwitchOperationID = nil
        }
        if recoveringWorkspaceSwitchOperationID == operationID {
            recoveringWorkspaceSwitchOperationID = nil
        }
        if rootsUnloadedWorkspaceSwitchOperationID == operationID {
            rootsUnloadedWorkspaceSwitchOperationID = nil
        }
        activeWorkspaceSwitch = nil
        isSwitchingWorkspace = false
        deletionCancellationTokenByWorkspaceSwitchOperationID.removeValue(forKey: operationID)
        drainPendingRepoPathSyncIfNeeded()
        notifySwitchingComplete()
        #if DEBUG
            if let finishedTargetWorkspaceID {
                workspaceSwitchDidFinishHandlerForTesting?(finishedTargetWorkspaceID)
            }
        #endif
    }

    private func markWorkspaceSwitchCommitted(_ operationID: UUID) {
        guard ownsWorkspaceSwitchOperation(operationID),
              deletionTokenAllowsSwitchMutation(operationID)
        else { return }
        committedWorkspaceSwitchOperationID = operationID
    }

    private func markWorkspaceSwitchRootsUnloaded(_ operationID: UUID) {
        guard ownsWorkspaceSwitchOperation(operationID) else { return }
        rootsUnloadedWorkspaceSwitchOperationID = operationID
    }

    private func clearWorkspaceSwitchBlockedNotice(blockedBy operationID: UUID) {
        guard pendingWorkspaceSwitchBlockedNotice?.isBlocked(by: operationID) == true else { return }
        pendingWorkspaceSwitchBlockedNotice = nil
    }

    private func retargetWorkspaceSwitchOperation(
        _ operationID: UUID,
        to workspace: WorkspaceModel,
        reason: String
    ) {
        guard let activity = activeWorkspaceSwitch,
              activity.operationID == operationID,
              deletionTokenAllowsSwitchMutation(operationID)
        else { return }
        activeWorkspaceSwitch = WorkspaceSwitchActivity(
            operationID: activity.operationID,
            previousWorkspaceID: activity.previousWorkspaceID,
            previousWorkspaceName: activity.previousWorkspaceName,
            targetWorkspaceID: workspace.id,
            targetWorkspaceName: workspace.name,
            reason: reason,
            phase: .preparing,
            startedAt: activity.startedAt,
            phaseStartedAt: switchTimingPolicy.now()
        )
        #if DEBUG
            workspaceSwitchPhaseDidChangeHandlerForTesting?(.preparing)
        #endif
    }

    private func completeWorkspaceSwitchOperation(
        _ operationID: UUID,
        originalResult: WorkspaceSwitchResult
    ) async -> WorkspaceSwitchResult {
        let originalActivity = activeWorkspaceSwitch
        // Startup-specific disposition, before generic recovery: a newer synchronous selection
        // can make `activeWorkspaceID != previous` although startup published nothing. A revoked,
        // unpublished startup that unloaded no roots, or any unfinished startup while the window
        // closes, retires without recovery, clearing, readiness invalidation, or blocked notice.
        if !originalResult.didSwitch,
           let attempt = initialDefaultAttempt(owning: operationID),
           isPreparingForWindowClose
           || (
               attempt.isSuperseded
                   && !attempt.didPublishSelection
                   && rootsUnloadedWorkspaceSwitchOperationID != operationID
           )
        {
            returnToSystemAfterSwitchCancellationOperationID = nil
            #if DEBUG
                debugRecordCodemapFullLoadCompletion(operationID: operationID, result: originalResult)
            #endif
            finishWorkspaceSwitchOperation(operationID)
            return originalResult
        }
        let crossedDestructiveBoundary = rootsUnloadedWorkspaceSwitchOperationID == operationID
            || activeWorkspaceID != originalActivity?.previousWorkspaceID
        let deletionTokenExpired = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID]?.isActive == false
        if deletionTokenExpired, !originalResult.didSwitch, !crossedDestructiveBoundary {
            let finalResult: WorkspaceSwitchResult
            let targetName = activeWorkspaceSwitch?.targetWorkspaceName ?? "workspace"
            finalResult = .cancelled(
                "Workspace switch to \"\(targetName)\" was cancelled because deletion teardown timed out."
            )
            invalidateWorkspaceSearchReadiness()
            #if DEBUG
                debugRecordCodemapFullLoadCompletion(operationID: operationID, result: finalResult)
            #endif
            finishWorkspaceSwitchOperation(operationID)
            return finalResult
        }
        var finalResult = originalResult
        let explicitlyRequestedRecovery = returnToSystemAfterSwitchCancellationOperationID == operationID
        let needsRecovery = !originalResult.didSwitch
            && committedWorkspaceSwitchOperationID != operationID
            && (explicitlyRequestedRecovery || crossedDestructiveBoundary)

        if !originalResult.didSwitch,
           !needsRecovery,
           committedWorkspaceSwitchOperationID != operationID
        {
            invalidateWorkspaceSearchReadiness()
        }

        if needsRecovery, let originalActivity {
            returnToSystemAfterSwitchCancellationOperationID = nil
            let recoveryResult = await recoverWorkspaceSwitch(
                operationID: operationID,
                originalActivity: originalActivity,
                explicitlyReturnToSystem: explicitlyRequestedRecovery,
                allowExpiredDeletionRecovery: deletionTokenExpired && crossedDestructiveBoundary
            )
            let isClosingStartup = isPreparingForWindowClose && initialDefaultAttempt(owning: operationID) != nil
            if !recoveryResult.didSwitch, !isClosingStartup {
                let detail = recoveryResult.message ?? "Unknown recovery failure."
                let message = "Workspace switch recovery could not restore a usable workspace: \(detail)"
                pendingWorkspaceSwitchBlockedNotice = WorkspaceSwitchBlockedNotice(message: message)
                finalResult = .blocked(message)
            }
        }
        if finalResult.didSwitch, committedWorkspaceSwitchOperationID == operationID {
            clearWorkspaceSwitchBlockedNotice(blockedBy: operationID)
        }
        #if DEBUG
            debugRecordCodemapFullLoadCompletion(operationID: operationID, result: finalResult)
        #endif
        finishWorkspaceSwitchOperation(operationID)
        return finalResult
    }

    private func recoverWorkspaceSwitch(
        operationID: UUID,
        originalActivity: WorkspaceSwitchActivity,
        explicitlyReturnToSystem: Bool,
        allowExpiredDeletionRecovery: Bool = false
    ) async -> WorkspaceSwitchResult {
        guard ownsWorkspaceSwitchOperation(operationID) else {
            return .blocked("Workspace switch recovery lost operation ownership.")
        }
        if let deletionToken = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID],
           !deletionToken.isActive,
           !allowExpiredDeletionRecovery
        {
            return .cancelled("Workspace switch recovery was cancelled because deletion teardown timed out.")
        }

        let fallback = getOrCreateSystemWorkspace()
        var recoveryTargets: [WorkspaceModel] = []
        if !explicitlyReturnToSystem,
           let previousWorkspaceID = originalActivity.previousWorkspaceID,
           previousWorkspaceID != originalActivity.targetWorkspaceID,
           let previousWorkspace = workspaces.first(where: { $0.id == previousWorkspaceID })
        {
            recoveryTargets.append(previousWorkspace)
        }
        if !recoveryTargets.contains(where: { $0.id == fallback.id }) {
            recoveryTargets.append(fallback)
        }

        recoveringWorkspaceSwitchOperationID = operationID
        defer {
            if recoveringWorkspaceSwitchOperationID == operationID {
                recoveringWorkspaceSwitchOperationID = nil
            }
        }
        committedWorkspaceSwitchOperationID = nil
        #if DEBUG
            if let workspaceSwitchRecoveryWillBeginHandlerForTesting {
                await workspaceSwitchRecoveryWillBeginHandlerForTesting()
            }
        #endif
        if let deletionToken = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID],
           !deletionToken.isActive,
           !allowExpiredDeletionRecovery
        {
            return .cancelled("Workspace switch recovery was cancelled because deletion teardown timed out.")
        }

        var failures: [String] = []
        for recoveryTarget in recoveryTargets {
            guard ownsWorkspaceSwitchOperation(operationID) else {
                return .blocked("Workspace switch recovery was superseded before fallback activation.")
            }
            if let deletionToken = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID],
               !deletionToken.isActive,
               !allowExpiredDeletionRecovery
            {
                return .cancelled("Workspace switch recovery was cancelled because deletion teardown timed out.")
            }
            if activeWorkspaceID == recoveryTarget.id,
               rootsUnloadedWorkspaceSwitchOperationID != operationID
            {
                return .switched
            }
            guard let activationLease = workspaceActivityCoordinator.beginActivation(workspaceID: recoveryTarget.id) else {
                failures.append("Workspace \"\(recoveryTarget.name)\" cannot be activated during recovery.")
                continue
            }
            defer { workspaceActivityCoordinator.endActivation(activationLease) }

            let recoveryReason = explicitlyReturnToSystem
                ? "returnToSystemAfterCancellation"
                : "recoverAfterPrecommitFailure"
            committedWorkspaceSwitchOperationID = nil
            retargetWorkspaceSwitchOperation(
                operationID,
                to: recoveryTarget,
                reason: recoveryReason
            )
            let deletionToken = allowExpiredDeletionRecovery
                ? nil
                : deletionCancellationTokenByWorkspaceSwitchOperationID[operationID]
            let recoveryTask = Task { @MainActor [weak self] in
                guard let self else {
                    return WorkspaceSwitchResult.blocked("Workspace switch recovery manager was released.")
                }
                return await performWorkspaceSwitch(
                    to: recoveryTarget,
                    saveState: false,
                    reason: recoveryReason,
                    operationID: operationID,
                    deletionToken: deletionToken
                )
            }
            let result = await recoveryTask.value
            if let deletionToken = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID],
               !deletionToken.isActive,
               !allowExpiredDeletionRecovery
            {
                return .cancelled("Workspace switch recovery was cancelled because deletion teardown timed out.")
            }
            if result.didSwitch {
                return result
            }
            failures.append("\(recoveryTarget.name): \(result.message ?? "unknown failure")")
        }

        return .blocked(failures.joined(separator: "; "))
    }

    private func blockageReport(
        requestedWorkspace: WorkspaceModel,
        activeSwitch: WorkspaceSwitchActivity,
        messageOverride: String? = nil
    ) -> WorkspaceSwitchBlockageReport {
        let now = switchTimingPolicy.now()
        let totalAge = max(0, now.timeIntervalSince(activeSwitch.startedAt))
        let phaseAge = max(0, now.timeIntervalSince(activeSwitch.phaseStartedAt))
        let isStale = totalAge >= switchTimingPolicy.staleThreshold
        let stateLabel = isStale ? "stale" : "active"
        let formattedTotalAge = String(format: "%.1f", totalAge)
        let formattedPhaseAge = String(format: "%.1f", phaseAge)
        let message = messageOverride ??
            "Workspace switch to \"\(requestedWorkspace.name)\" is blocked by a \(stateLabel) switch to \"\(activeSwitch.targetWorkspaceName)\" (reason: \(activeSwitch.reason), phase: \(activeSwitch.phase.displayName), total age: \(formattedTotalAge)s, phase age: \(formattedPhaseAge)s)."
        return WorkspaceSwitchBlockageReport(
            requestedTargetWorkspaceID: requestedWorkspace.id,
            requestedTargetWorkspaceName: requestedWorkspace.name,
            activeSwitch: activeSwitch,
            totalAge: totalAge,
            phaseAge: phaseAge,
            isStale: isStale,
            message: message
        )
    }

    private func publishWorkspaceSwitchBlockage(_ report: WorkspaceSwitchBlockageReport) {
        lastWorkspaceSwitchBlockageReport = report
        if report.isStale {
            Self.logger.error("\(report.message, privacy: .public)")
        } else {
            Self.logger.info("\(report.message, privacy: .public)")
        }
    }

    private func concurrentWorkspaceSwitchResult(
        requestedWorkspace: WorkspaceModel
    ) -> WorkspaceSwitchResult? {
        guard let activeSwitch = activeWorkspaceSwitch else { return nil }
        let report = blockageReport(
            requestedWorkspace: requestedWorkspace,
            activeSwitch: activeSwitch
        )
        publishWorkspaceSwitchBlockage(report)
        return .blocked(report.message)
    }

    private func cancellationResult(
        operationID: UUID,
        targetWorkspace: WorkspaceModel,
        boundary: String
    ) -> WorkspaceSwitchResult? {
        guard ownsWorkspaceSwitchOperation(operationID) else {
            return .cancelled("Workspace switch to \"\(targetWorkspace.name)\" was superseded at \(boundary).")
        }
        // Startup-only checks. Closing fences startup including its recovery; supersession does
        // not apply to recovery, which reuses the operation ID but is not a startup publication.
        // Published startup is not aborted merely because explicit intent arrived.
        if let attempt = initialDefaultAttempt(owning: operationID) {
            if isPreparingForWindowClose {
                return .cancelled("Initial workspace activation was cancelled because the window is closing at \(boundary).")
            }
            if recoveringWorkspaceSwitchOperationID != operationID,
               attempt.isSuperseded,
               !attempt.didPublishSelection
            {
                return .cancelled("Initial workspace activation was superseded at \(boundary).")
            }
        }
        if committedWorkspaceSwitchOperationID == operationID
            || recoveringWorkspaceSwitchOperationID == operationID
        {
            return nil
        }
        if let deletionToken = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID],
           !deletionToken.isActive
        {
            return .cancelled(
                "Workspace switch to \"\(targetWorkspace.name)\" was cancelled because deletion teardown timed out at \(boundary)."
            )
        }
        guard Task.isCancelled || returnToSystemAfterSwitchCancellationOperationID == operationID else { return nil }
        return .cancelled("Workspace switch to \"\(targetWorkspace.name)\" was cancelled at \(boundary).")
    }

    private func waitForChatBusyToClear() async -> Bool {
        guard isChatBusy else { return true }
        var remaining = switchTimingPolicy.chatBusySettleTimeoutNanoseconds
        let pollInterval = max(1, switchTimingPolicy.chatBusyPollIntervalNanoseconds)
        while isChatBusy, remaining > 0 {
            let interval = min(pollInterval, remaining)
            do {
                try await switchTimingPolicy.sleep(interval)
            } catch {
                return false
            }
            if Task.isCancelled {
                return false
            }
            remaining -= interval
        }
        return !isChatBusy
    }

    private func remainingSessionSummary() -> String {
        let items = activeSessionSnapshot().items
        guard !items.isEmpty else { return "no reported active sessions" }
        return items.map { $0.formattedCount() }.joined(separator: ", ")
    }

    @MainActor
    func requestWorkspaceSwitch(
        to newWorkspace: WorkspaceModel, saveState: Bool = true, reason: String = "userOrInternal", silent: Bool = false
    ) async -> WorkspaceSwitchResult {
        func userVisibleWorkspaceSwitchResult(_ result: WorkspaceSwitchResult, blockingOperationID: UUID? = nil) -> WorkspaceSwitchResult {
            silent ? result : self.userVisibleWorkspaceSwitchResult(result, blockingOperationID: blockingOperationID)
        }
        noteNonStartupWorkspaceActivationRequested()
        await joinAdmittedInitialDefaultActivationIfNeeded()
        if let cancellation = explicitActivationCancellation(for: newWorkspace) {
            return cancellation
        }
        if let creationResult = await workspaceCreationBarrierResult(workspaceID: newWorkspace.id) {
            return userVisibleWorkspaceSwitchResult(creationResult)
        }
        if let cancellation = explicitActivationCancellation(for: newWorkspace) {
            return cancellation
        }
        let currentBeforeAdmission = workspace(withID: newWorkspace.id)
        if newWorkspace.consolidatedIntoWorkspaceID != nil
            || currentBeforeAdmission?.consolidatedIntoWorkspaceID != nil
        {
            return userVisibleWorkspaceSwitchResult(
                .blocked("Workspace \"\(newWorkspace.name)\" is a consolidated recovery copy. Restore it before opening it.")
            )
        }
        if activeConsolidatedRestoreIDs.contains(newWorkspace.id) {
            return userVisibleWorkspaceSwitchResult(
                .blocked("Workspace \"\(newWorkspace.name)\" is still being restored and cannot be opened yet.")
            )
        }

        let isSuspectIncompleteRestore = authorityIncompleteConsolidatedRestoreIDs.contains(newWorkspace.id)
            || domainWorkspaceRevisionsByID[newWorkspace.id]?.dirtyRevision != nil
        if isSuspectIncompleteRestore {
            let classification = await refreshAuthorityConsolidatedRestoreClassification(
                workspaceID: newWorkspace.id
            )
            if let cancellation = explicitActivationCancellation(for: newWorkspace) {
                return cancellation
            }
            let currentAfterAdmission = workspace(withID: newWorkspace.id)
            let classificationBlocksSwitch = switch classification {
            case .clear:
                false
            case .unowned, .retired, .incomplete(_), .unavailable, .stale:
                true
            }
            if newWorkspace.consolidatedIntoWorkspaceID != nil
                || currentAfterAdmission?.consolidatedIntoWorkspaceID != nil
                || pendingConsolidatedRestoreIDs.contains(newWorkspace.id)
                || classificationBlocksSwitch
            {
                return userVisibleWorkspaceSwitchResult(
                    .blocked("Workspace \"\(newWorkspace.name)\" has not finished restoration and cannot be opened yet.")
                )
            }
        }
        if let concurrentResult = concurrentWorkspaceSwitchResult(requestedWorkspace: newWorkspace) {
            return userVisibleWorkspaceSwitchResult(
                concurrentResult,
                blockingOperationID: activeWorkspaceSwitch?.operationID
            )
        }
        if newWorkspace.id == activeWorkspaceID {
            // Benign no-op (launch restore, save-and-exit on the system workspace, MCP
            // switch to the current workspace): stay silent instead of raising the
            // blocked-notice alert reserved for actionable blockages.
            return .blocked("Already on workspace \"\(newWorkspace.name)\".")
        }
        if isRefreshing {
            return userVisibleWorkspaceSwitchResult(
                .blocked("Cannot switch workspaces while refresh is in progress.")
            )
        }
        guard let activationLease = workspaceActivityCoordinator.beginActivation(workspaceID: newWorkspace.id) else {
            return userVisibleWorkspaceSwitchResult(
                .blocked("Workspace \"\(newWorkspace.name)\" is being deleted and cannot be activated.")
            )
        }
        defer { workspaceActivityCoordinator.endActivation(activationLease) }
        #if DEBUG
            await workspaceActivationLeaseDidAcquireHandlerForTesting?(newWorkspace.id)
        #endif
        if let cancellation = explicitActivationCancellation(for: newWorkspace) {
            return cancellation
        }
        guard let operationID = beginWorkspaceSwitchOperation(to: newWorkspace, reason: reason) else {
            let result = concurrentWorkspaceSwitchResult(requestedWorkspace: newWorkspace)
                ?? .blocked("Workspace switch already in progress.")
            return userVisibleWorkspaceSwitchResult(
                result,
                blockingOperationID: activeWorkspaceSwitch?.operationID
            )
        }

        let operationResult = await performRequestedWorkspaceSwitch(
            to: newWorkspace,
            saveState: saveState,
            reason: reason,
            operationID: operationID,
            silent: silent
        )
        let finalResult = await completeWorkspaceSwitchOperation(
            operationID,
            originalResult: operationResult
        )
        return userVisibleWorkspaceSwitchResult(finalResult)
    }

    private func userVisibleWorkspaceSwitchResult(
        _ result: WorkspaceSwitchResult,
        blockingOperationID: UUID? = nil
    ) -> WorkspaceSwitchResult {
        if case let .blocked(message) = result {
            pendingWorkspaceSwitchBlockedNotice = WorkspaceSwitchBlockedNotice(
                message: message,
                blockingOperationID: blockingOperationID
            )
        }
        return result
    }

    private func performRequestedWorkspaceSwitch(
        to newWorkspace: WorkspaceModel,
        saveState: Bool,
        reason: String,
        operationID: UUID,
        silent: Bool
    ) async -> WorkspaceSwitchResult {
        let activeSessions = activeSessionSnapshot()
        let preservedAgentProvider = agentSwitchSessionProvider.flatMap { provider in
            provider.preservedExecutionHost() == nil ? nil : provider
        }
        // Only count sessions this switch would end. Deletion still uses the complete snapshot.
        let snapshot = WorkspaceSwitchSessionSnapshot(items: activeSessions.items.filter {
            preservedAgentProvider == nil || $0.id != AgentModeWorkspaceSwitchSessionProvider.activityID
        })
        if snapshot.hasActiveSessions {
            guard !silent else { return .blocked("Cannot switch workspaces while sessions are active.") }
            advanceWorkspaceSwitchOperation(operationID, to: .awaitingConfirmation)
            let confirmation = WorkspaceSwitchConfirmation(
                targetWorkspaceName: newWorkspace.name,
                items: snapshot.items,
                preservesActiveAgentExecution: preservedAgentProvider != nil && activeSessions.items.contains {
                    $0.id == AgentModeWorkspaceSwitchSessionProvider.activityID && $0.count > 0
                }
            )
            let approved = await requestSwitchConfirmation(confirmation, operationID: operationID)
            if let cancellation = cancellationResult(
                operationID: operationID,
                targetWorkspace: newWorkspace,
                boundary: "confirmation"
            ) {
                return cancellation
            }
            guard approved else {
                return .cancelled(confirmation.cancelMessage)
            }

            advanceWorkspaceSwitchOperation(operationID, to: .cancellingSessions)
            await cancelActiveSessions(excluding: preservedAgentProvider)
            if let cancellation = cancellationResult(
                operationID: operationID,
                targetWorkspace: newWorkspace,
                boundary: "session cancellation"
            ) {
                return cancellation
            }

            if isChatBusy {
                advanceWorkspaceSwitchOperation(operationID, to: .waitingForChatIdle)
                let settled = await waitForChatBusyToClear()
                if let cancellation = cancellationResult(
                    operationID: operationID,
                    targetWorkspace: newWorkspace,
                    boundary: "chat busy settling"
                ) {
                    return cancellation
                }
                guard settled, !isChatBusy else {
                    guard let activeSwitch = activeWorkspaceSwitch,
                          activeSwitch.operationID == operationID
                    else {
                        return .blocked("Workspace switch could not verify chat session cleanup.")
                    }
                    let timeoutSeconds = Double(switchTimingPolicy.chatBusySettleTimeoutNanoseconds) / 1_000_000_000
                    let formattedTimeout = String(format: "%.1f", timeoutSeconds)
                    let message = "Workspace switch to \"\(newWorkspace.name)\" is blocked because isChatBusy remained true for \(formattedTimeout)s after session cancellation; remaining sessions: \(remainingSessionSummary())."
                    let report = blockageReport(
                        requestedWorkspace: newWorkspace,
                        activeSwitch: activeSwitch,
                        messageOverride: message
                    )
                    publishWorkspaceSwitchBlockage(report)
                    return .blocked(report.message)
                }
            }
            advanceWorkspaceSwitchOperation(operationID, to: .preparing)
        }

        return await performWorkspaceSwitch(
            to: newWorkspace,
            saveState: saveState,
            reason: reason,
            operationID: operationID
        )
    }

    private func requestSwitchConfirmation(
        _ confirmation: WorkspaceSwitchConfirmation,
        operationID: UUID
    ) async -> Bool {
        guard pendingSwitchConfirmationRequest == nil else { return false }
        return await withTaskCancellationHandler {
            if Task.isCancelled {
                return false
            }
            return await withCheckedContinuation { continuation in
                guard ownsWorkspaceSwitchOperation(operationID), !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                pendingSwitchConfirmationRequest = PendingSwitchConfirmationRequest(
                    operationID: operationID,
                    confirmationID: confirmation.id,
                    continuation: continuation
                )
                pendingSwitchConfirmation = confirmation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPendingSwitchConfirmation(
                    operationID: operationID,
                    confirmationID: confirmation.id
                )
            }
        }
    }

    private func cancelPendingSwitchConfirmation(
        operationID: UUID,
        confirmationID: UUID
    ) {
        guard let pending = pendingSwitchConfirmationRequest,
              pending.operationID == operationID,
              pending.confirmationID == confirmationID
        else { return }
        pendingSwitchConfirmationRequest = nil
        pendingSwitchConfirmation = nil
        pending.continuation.resume(returning: false)
    }

    func resolveSwitchConfirmation(id confirmationID: UUID, allow: Bool) {
        guard let pending = pendingSwitchConfirmationRequest,
              pending.confirmationID == confirmationID
        else { return }
        pendingSwitchConfirmationRequest = nil
        pendingSwitchConfirmation = nil
        pending.continuation.resume(returning: allow)
    }

    func dismissWorkspaceSwitchBlockedNotice(id noticeID: UUID) {
        guard pendingWorkspaceSwitchBlockedNotice?.id == noticeID else { return }
        pendingWorkspaceSwitchBlockedNotice = nil
    }

    #if DEBUG
        var workspaceSearchReadinessWaiterCountForTesting: Int {
            workspaceSearchReadinessWaiters.count
        }

        func setWorkspaceSwitchPhaseDidChangeHandlerForTesting(
            _ handler: ((WorkspaceSwitchPhase) -> Void)?
        ) {
            workspaceSwitchPhaseDidChangeHandlerForTesting = handler
        }

        func setWorkspaceDeleteWillExecuteHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Void)?
        ) {
            workspaceDeleteWillExecuteHandlerForTesting = handler
        }

        func setWorkspaceActivationLeaseDidAcquireHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Void)?
        ) {
            workspaceActivationLeaseDidAcquireHandlerForTesting = handler
        }

        /// Runs after authoritative routing reads, including recovery-aware exact-root admission.
        func setWorkspaceRoutingAuthorityDidSnapshotHandlerForTesting(
            _ handler: (@MainActor () async -> Void)?
        ) {
            workspaceRoutingAuthorityDidSnapshotHandlerForTesting = handler
        }

        func setPersistentFolderOpenDidSnapshotHandlerForTesting(
            _ handler: (@MainActor () async -> Void)?
        ) {
            persistentFolderOpenDidSnapshotHandlerForTesting = handler
        }

        func setWorkspaceSwitchRecoveryWillBeginHandlerForTesting(
            _ handler: (@MainActor () async -> Void)?
        ) {
            workspaceSwitchRecoveryWillBeginHandlerForTesting = handler
        }

        /// Startup-only hook, run before the initial Default lookup/create. `.fail` ends this
        /// attempt without resolving, creating, or switching.
        func setInitialDefaultResolutionHandlerForTesting(
            _ handler: (@MainActor () async -> InitialDefaultResolutionDecisionForTesting)?
        ) {
            initialDefaultResolutionHandlerForTesting = handler
        }

        /// Fires synchronously when the initial Default attempt first becomes superseded.
        func setInitialDefaultActivationDidSupersedeHandlerForTesting(
            _ handler: (@MainActor () -> Void)?
        ) {
            initialDefaultActivationDidSupersedeHandlerForTesting = handler
        }

        var hasEstablishedWorkspaceSelectionForTesting: Bool {
            hasEstablishedWorkspaceSelection
        }

        /// Inserts/removes a manager-owned active restore ID and republishes the normal union.
        func setActiveConsolidatedRestoreProtectionForTesting(_ workspaceID: UUID, isProtected: Bool) {
            if isProtected {
                activeConsolidatedRestoreIDs.insert(workspaceID)
            } else {
                activeConsolidatedRestoreIDs.remove(workspaceID)
            }
            publishPendingConsolidatedRestoreIDs()
        }

        func setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Void)?
        ) {
            workspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting = handler
        }

        func setWorkspaceSwitchDidFinishHandlerForTesting(
            _ handler: (@MainActor (UUID) -> Void)?
        ) {
            workspaceSwitchDidFinishHandlerForTesting = handler
        }

        func setWorkspaceSwitchReadinessDidInvalidateHandlerForTesting(
            _ handler: (@MainActor () async -> Void)?
        ) {
            workspaceSwitchReadinessDidInvalidateHandlerForTesting = handler
        }

        func setWorkspaceHydrationGenerationDidAdvanceHandlerForTesting(
            _ handler: (@MainActor () -> Void)?
        ) {
            workspaceHydrationGenerationDidAdvanceHandlerForTesting = handler
        }

        /// Fires after `activeWorkspaceID` is published and before root hydration is spawned,
        /// which is the only point where the workspace is "current" while its root catalog is
        /// still empty. Awaitable so a test can hold that window open.
        func setWorkspaceRootHydrationWillSpawnHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Void)?
        ) {
            workspaceRootHydrationWillSpawnHandlerForTesting = handler
        }

        func setWorkspaceRootCatalogDidCaptureRootsHandlerForTesting(
            _ handler: (@MainActor () async -> Void)?
        ) {
            workspaceRootCatalogDidCaptureRootsHandlerForTesting = handler
        }

        func republishReadyRootCatalogWithNextGenerationForTesting() {
            guard case let .ready(workspaceID, _, catalogGeneration, indexedGeneration, diagnostics) = workspaceSearchReadinessState else {
                preconditionFailure("Expected ready workspace state before advancing its test generation")
            }
            let generation = advanceWorkspaceHydrationGeneration()
            workspaceSearchReadinessState = .ready(
                workspaceID: workspaceID,
                generation: generation,
                catalogGeneration: catalogGeneration,
                indexedGeneration: indexedGeneration,
                diagnostics: diagnostics
            )
        }

        var workspaceRootHydrationDidReceiveRootForTesting: (@MainActor (UUID, UUID) async -> Void)?

        func hydrateWorkspaceFoldersForTesting(for workspace: WorkspaceModel) async {
            activeWorkspace = workspace
            invalidateRootReconciliation(workspaceID: nil, reason: .staleInvocation)
            let generation = advanceWorkspaceHydrationGeneration()
            await loadWorkspaceFolders(for: workspace, hydrationGeneration: generation)
        }
    #endif

    func awaitWorkspaceSearchReadiness(
        timeout: Duration,
        admission: WorkspaceReadinessAdmission = .searchIndex
    ) async throws -> WorkspaceSearchReadinessTicket {
        try Task.checkCancellation()
        guard let ticket = workspaceSearchReadinessState.ticket else {
            throw WorkspaceSearchReadinessWaitError.unavailable
        }
        if admission.admits(workspaceSearchReadinessState) {
            try validateWorkspaceSearchReadiness(ticket, admission: admission)
            return ticket
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard workspaceSearchReadinessState.ticket == ticket else {
                    continuation.resume(throwing: WorkspaceSearchReadinessWaitError.superseded)
                    return
                }
                if admission.admits(workspaceSearchReadinessState) {
                    do {
                        try validateWorkspaceSearchReadiness(ticket, admission: admission)
                        continuation.resume(returning: ticket)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                    return
                }

                let timeoutTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    self?.failWorkspaceSearchReadinessWaiter(
                        waiterID,
                        throwing: WorkspaceSearchReadinessWaitError.timedOut
                    )
                }
                workspaceSearchReadinessWaiters[waiterID] = WorkspaceSearchReadinessWaiter(
                    ticket: ticket,
                    admission: admission,
                    continuation: continuation,
                    timeoutTask: timeoutTask
                )
                if Task.isCancelled {
                    failWorkspaceSearchReadinessWaiter(waiterID, throwing: CancellationError())
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.failWorkspaceSearchReadinessWaiter(waiterID, throwing: CancellationError())
            }
        }
    }

    func awaitWorkspaceRootCatalogSnapshot(
        workspaceID: UUID,
        timeout: Duration
    ) async throws -> WorkspaceRootCatalogSnapshot {
        try Task.checkCancellation()
        guard activeWorkspaceID == workspaceID,
              activeWorkspace?.id == workspaceID
        else {
            throw WorkspaceRootCatalogSnapshotError.workspaceNotActive
        }

        let ticket: WorkspaceSearchReadinessTicket
        do {
            ticket = try await awaitWorkspaceSearchReadiness(
                timeout: timeout,
                admission: .rootCatalog
            )
        } catch let error as WorkspaceSearchReadinessWaitError {
            switch error {
            case .unavailable:
                throw WorkspaceRootCatalogSnapshotError.readinessUnavailable
            case .timedOut:
                throw WorkspaceRootCatalogSnapshotError.readinessTimedOut
            case .superseded:
                throw WorkspaceRootCatalogSnapshotError.readinessSuperseded
            }
        }
        try Task.checkCancellation()

        guard ticket.workspaceID == workspaceID else {
            throw WorkspaceRootCatalogSnapshotError.missingWorkspaceIdentity
        }
        try validateWorkspaceRootCatalogReadiness(ticket)
        guard let workspace = activeWorkspace,
              workspace.id == workspaceID
        else {
            throw WorkspaceRootCatalogSnapshotError.workspaceNotActive
        }
        let configuredRootPaths = uniqueWorkspaceRootLoadRequests(
            for: Self.loadableRepoPaths(for: workspace)
        ).map(\.canonicalPath)
        let primaryRootRefs = await fileManager.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace)
        try Task.checkCancellation()
        #if DEBUG
            await workspaceRootCatalogDidCaptureRootsHandlerForTesting?()
        #endif
        try Task.checkCancellation()

        try validateWorkspaceRootCatalogReadiness(ticket)
        guard activeWorkspaceID == workspaceID,
              let currentWorkspace = activeWorkspace,
              currentWorkspace.id == workspaceID
        else {
            throw WorkspaceRootCatalogSnapshotError.workspaceNotActive
        }
        let currentConfiguredRootPaths = uniqueWorkspaceRootLoadRequests(
            for: Self.loadableRepoPaths(for: currentWorkspace)
        ).map(\.canonicalPath)
        guard currentConfiguredRootPaths == configuredRootPaths else {
            throw WorkspaceRootCatalogSnapshotError.inconsistentRootProjection
        }

        var rootsByPath: [String: WorkspaceRootRef] = [:]
        for root in primaryRootRefs {
            guard rootsByPath.updateValue(root, forKey: root.standardizedFullPath) == nil else {
                throw WorkspaceRootCatalogSnapshotError.inconsistentRootProjection
            }
        }
        guard rootsByPath.count == configuredRootPaths.count,
              Set(rootsByPath.keys) == Set(configuredRootPaths)
        else {
            throw WorkspaceRootCatalogSnapshotError.inconsistentRootProjection
        }

        let orderedRoots = configuredRootPaths.compactMap { rootsByPath[$0] }
        guard orderedRoots.count == configuredRootPaths.count else {
            throw WorkspaceRootCatalogSnapshotError.inconsistentRootProjection
        }
        try Task.checkCancellation()

        return WorkspaceRootCatalogSnapshot(
            ticket: ticket,
            workspaceID: workspaceID,
            configuredRootPaths: configuredRootPaths,
            primaryRoots: orderedRoots
        )
    }

    private func validateWorkspaceRootCatalogReadiness(
        _ ticket: WorkspaceSearchReadinessTicket
    ) throws {
        do {
            try validateWorkspaceSearchReadiness(ticket, admission: .rootCatalog)
        } catch is WorkspaceSearchReadinessWaitError {
            throw WorkspaceRootCatalogSnapshotError.readinessSuperseded
        }
    }

    nonisolated func validateWorkspaceSearchReadinessSnapshot(
        _ ticket: WorkspaceSearchReadinessTicket
    ) throws {
        guard workspaceSearchReadinessFence.contains(ticket) else {
            throw WorkspaceSearchReadinessWaitError.superseded
        }
    }

    func validateWorkspaceSearchReadiness(
        _ ticket: WorkspaceSearchReadinessTicket,
        admission: WorkspaceReadinessAdmission = .searchIndex
    ) throws {
        guard admission.admits(workspaceSearchReadinessState),
              workspaceSearchReadinessState.ticket == ticket,
              workspaceHydrationGeneration == ticket.generation,
              activeWorkspaceID == ticket.workspaceID
        else {
            throw WorkspaceSearchReadinessWaitError.superseded
        }
    }

    private func reconcileWorkspaceSearchReadinessWaiters() {
        for waiterID in Array(workspaceSearchReadinessWaiters.keys) {
            guard let waiter = workspaceSearchReadinessWaiters[waiterID] else { continue }
            guard workspaceSearchReadinessState.ticket == waiter.ticket else {
                failWorkspaceSearchReadinessWaiter(
                    waiterID,
                    throwing: WorkspaceSearchReadinessWaitError.superseded
                )
                continue
            }
            guard waiter.admission.admits(workspaceSearchReadinessState) else { continue }
            do {
                try validateWorkspaceSearchReadiness(waiter.ticket, admission: waiter.admission)
                succeedWorkspaceSearchReadinessWaiter(waiterID, ticket: waiter.ticket)
            } catch {
                failWorkspaceSearchReadinessWaiter(waiterID, throwing: error)
            }
        }
    }

    private func succeedWorkspaceSearchReadinessWaiter(
        _ waiterID: UUID,
        ticket: WorkspaceSearchReadinessTicket
    ) {
        guard let waiter = workspaceSearchReadinessWaiters.removeValue(forKey: waiterID) else { return }
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(returning: ticket)
    }

    private func failWorkspaceSearchReadinessWaiter(
        _ waiterID: UUID,
        throwing error: any Error
    ) {
        guard let waiter = workspaceSearchReadinessWaiters.removeValue(forKey: waiterID) else { return }
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(throwing: error)
    }

    @discardableResult
    func reactivateWorkspaceAfterReplacement(
        _ workspace: WorkspaceModel,
        reason: String = "restoredWorkspaceReplacement"
    ) async -> WorkspaceSwitchResult {
        noteNonStartupWorkspaceActivationRequested()
        // Join an admitted (possibly published) startup first so a same-ID reactivation of its
        // target waits for it instead of returning concurrent-blocked.
        await joinAdmittedInitialDefaultActivationIfNeeded()
        if let cancellation = explicitActivationCancellation(for: workspace) {
            return cancellation
        }
        guard workspace.id == activeWorkspaceID else {
            return await performDirectWorkspaceSwitch(
                to: workspace,
                saveState: false,
                reason: reason,
                deletionToken: nil,
                initialDefaultAttempt: nil
            )
        }
        if let concurrentResult = concurrentWorkspaceSwitchResult(requestedWorkspace: workspace) {
            return concurrentResult
        }
        if isRefreshing {
            return .blocked("Cannot reload the active workspace while refresh is in progress.")
        }
        guard let activationLease = workspaceActivityCoordinator.beginActivation(workspaceID: workspace.id) else {
            return .blocked("Workspace \"\(workspace.name)\" is being deleted and cannot be reloaded.")
        }
        defer { workspaceActivityCoordinator.endActivation(activationLease) }
        #if DEBUG
            await workspaceActivationLeaseDidAcquireHandlerForTesting?(workspace.id)
        #endif
        if let cancellation = explicitActivationCancellation(for: workspace) {
            return cancellation
        }
        guard let operationID = beginWorkspaceSwitchOperation(to: workspace, reason: reason) else {
            return concurrentWorkspaceSwitchResult(requestedWorkspace: workspace)
                ?? .blocked("Workspace reload already in progress.")
        }
        let operationResult = await performWorkspaceSwitch(
            to: workspace,
            saveState: false,
            reason: reason,
            operationID: operationID
        )
        return await completeWorkspaceSwitchOperation(
            operationID,
            originalResult: operationResult
        )
    }

    @discardableResult
    func switchWorkspace(
        to newWorkspace: WorkspaceModel,
        saveState: Bool = true,
        reason: String = "internal",
        deletionToken: WorkspaceDeletionCancellationToken? = nil
    ) async -> WorkspaceSwitchResult {
        noteNonStartupWorkspaceActivationRequested()
        return await performDirectWorkspaceSwitch(
            to: newWorkspace,
            saveState: saveState,
            reason: reason,
            deletionToken: deletionToken,
            initialDefaultAttempt: nil
        )
    }

    /// Shared direct-switch body. Only the constructor's startup runner passes an attempt;
    /// every other caller is ordinary explicit activation that already superseded startup.
    private func performDirectWorkspaceSwitch(
        to newWorkspace: WorkspaceModel,
        saveState: Bool,
        reason: String,
        deletionToken: WorkspaceDeletionCancellationToken?,
        initialDefaultAttempt: InitialDefaultActivationAttempt?
    ) async -> WorkspaceSwitchResult {
        if initialDefaultAttempt == nil {
            await joinAdmittedInitialDefaultActivationIfNeeded()
        }
        guard deletionToken?.isActive ?? true else {
            return .cancelled("Workspace switch to \"\(newWorkspace.name)\" was cancelled because deletion teardown timed out.")
        }
        if let interruption = preAdmissionInterruption(for: newWorkspace, initialDefaultAttempt: initialDefaultAttempt) {
            return interruption
        }
        if let creationResult = await workspaceCreationBarrierResult(workspaceID: newWorkspace.id) {
            return creationResult
        }
        guard deletionToken?.isActive ?? true else {
            return .cancelled("Workspace switch to \"\(newWorkspace.name)\" was cancelled because deletion teardown timed out.")
        }
        if let interruption = preAdmissionInterruption(for: newWorkspace, initialDefaultAttempt: initialDefaultAttempt) {
            return interruption
        }
        if let concurrentResult = concurrentWorkspaceSwitchResult(requestedWorkspace: newWorkspace) {
            return concurrentResult
        }
        if newWorkspace.id == activeWorkspaceID {
            return .blocked("Already on workspace \"\(newWorkspace.name)\".")
        }
        if isRefreshing {
            return .blocked("Cannot switch workspaces while refresh is in progress.")
        }
        guard let activationLease = workspaceActivityCoordinator.beginActivation(workspaceID: newWorkspace.id) else {
            return .blocked("Workspace \"\(newWorkspace.name)\" is being deleted and cannot be activated.")
        }
        defer { workspaceActivityCoordinator.endActivation(activationLease) }
        #if DEBUG
            await workspaceActivationLeaseDidAcquireHandlerForTesting?(newWorkspace.id)
        #endif
        if let interruption = preAdmissionInterruption(for: newWorkspace, initialDefaultAttempt: initialDefaultAttempt) {
            return interruption
        }
        guard let operationID = beginWorkspaceSwitchOperation(
            to: newWorkspace,
            reason: reason,
            deletionToken: deletionToken
        ) else {
            return concurrentWorkspaceSwitchResult(requestedWorkspace: newWorkspace)
                ?? .blocked("Workspace switch already in progress.")
        }
        // Link startup ownership immediately on admission, before any suspension.
        initialDefaultAttempt?.switchOperationID = operationID
        let operationResult = await performWorkspaceSwitch(
            to: newWorkspace,
            saveState: saveState,
            reason: reason,
            operationID: operationID,
            deletionToken: deletionToken
        )
        return await completeWorkspaceSwitchOperation(
            operationID,
            originalResult: operationResult
        )
    }

    private func performWorkspaceSwitch(
        to newWorkspace: WorkspaceModel,
        saveState: Bool,
        reason: String,
        operationID: UUID,
        deletionToken: WorkspaceDeletionCancellationToken? = nil
    ) async -> WorkspaceSwitchResult {
        if newWorkspace.isSystemWorkspace {
            do {
                try await waitForSystemWorkspaceCreation(workspaceID: newWorkspace.id)
            } catch {
                return .cancelled("Workspace switch to Default was cancelled during creation.")
            }
            if let cancellation = cancellationResult(operationID: operationID, targetWorkspace: newWorkspace, boundary: "waiting for Default creation") {
                return cancellation
            }
            guard workspace(withID: newWorkspace.id) != nil
                || FileManager.default.fileExists(atPath: workspaceFileURL(for: newWorkspace).path)
            else {
                return .blocked("Default workspace creation failed. Try again to return to Default.")
            }
        }
        guard ownsWorkspaceSwitchOperation(operationID) else {
            return .cancelled("Workspace switch to \"\(newWorkspace.name)\" was superseded before preparation.")
        }
        guard deletionToken?.isActive ?? true else {
            return .cancelled("Workspace switch to \"\(newWorkspace.name)\" was cancelled because deletion teardown timed out.")
        }
        guard !isRefreshing else {
            return .blocked("Cannot switch workspaces while refresh is in progress.")
        }
        guard !isChatBusy else {
            return .blocked("Cannot switch workspaces while chat is busy.")
        }

        // The switch operation already owns lifecycle admission. Retire and join the
        // old root flight before any hydration, root teardown, or active-ID change.
        let reconciliationJoinSpan = StartupPhaseLog.begin(.rootReconciliationJoin, window: promptViewModel.windowID)
        cancelRootReconciliationForLifecycleTransition()
        await awaitRootReconciliationShutdown()
        reconciliationJoinSpan.end()
        if let cancellation = cancellationResult(operationID: operationID, targetWorkspace: newWorkspace, boundary: "joining root reconciliation") {
            return cancellation
        }

        let totalStart = switchTimingPolicy.now()
        var shouldSchedulePostSwitchGitDataLoad = false
        var rootsUnloadedBeforeFolderLoad = false
        let previousActiveWorkspace = activeWorkspace
        let effectiveSaveState = Self.effectiveRestoreSaveState(
            requestedSaveState: saveState,
            reason: reason,
            previousWorkspace: previousActiveWorkspace
        )
        #if DEBUG
            let restorePerfStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let previousWorkspaceID = activeWorkspaceID
            let previousWorkspaceName = previousActiveWorkspace?.name ?? "nil"
            if let restorePerfStartMS {
                debugStartWorkspaceOpenTrace(
                    targetWorkspace: newWorkspace,
                    previousWorkspace: previousActiveWorkspace,
                    operationID: operationID,
                    switchStartMS: restorePerfStartMS
                )
            }
        #endif
        logWorkspaceSwitch("BEGIN switch to \"\(newWorkspace.name)\" saveState=\(saveState) effectiveSaveState=\(effectiveSaveState)")
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.begin",
                fields: debugWorkspaceOpenTraceFields().merging([
                    "reason": reason,
                    "restored": "\(reason == "restore")",
                    "saveState": "\(saveState)",
                    "effectiveSaveState": "\(effectiveSaveState)",
                    "targetName": newWorkspace.name,
                    "previousWorkspaceID": restorePerfRecorder.shortID(previousWorkspaceID),
                    "previousName": previousWorkspaceName,
                    "targetRoots": "\(Self.loadableRepoPaths(for: newWorkspace).count)",
                    "loadedRoots": "\(fileManager.rootFolders.count)"
                ], uniquingKeysWith: { current, _ in current })
            )
        #endif

        let signpost = WorkspaceExitPerf.begin("switchWorkspace")
        defer { WorkspaceExitPerf.end("switchWorkspace", signpost) }

        postSwitchGitDataLoadTasks.values.forEach { $0.cancel() }
        stopPollTimer()
        if shouldShowWorkspaceSwitchOverlay(for: newWorkspace) {
            showWorkspaceSwitchOverlay(for: newWorkspace)
        }
        defer {
            if ownsWorkspaceSwitchOperation(operationID) {
                let shouldReturnToSystem = returnToSystemAfterSwitchCancellationOperationID == operationID
                hideWorkspaceSwitchOverlay(reason: "switch defer cleanup")
                if !isPreparingForWindowClose {
                    promptViewModel.startTokenCountUpdateTimer()
                    startPollTimer()
                }
                let totalDuration = switchTimingPolicy.now().timeIntervalSince(totalStart)
                logWorkspaceSwitch("END switch to \"\(newWorkspace.name)\" total=\(String(format: "%.3f", totalDuration))s shouldReturnToSystem=\(shouldReturnToSystem)")
                #if DEBUG
                    if let restorePerfStartMS {
                        let counts = fileManager.restorePerfLoadedTreeCounts()
                        restorePerfRecorder.event(
                            "workspaceSwitch.end",
                            fields: debugWorkspaceOpenTraceFields().merging([
                                "reason": reason,
                                "restored": "\(reason == "restore")",
                                "saveState": "\(saveState)",
                                "effectiveSaveState": "\(effectiveSaveState)",
                                "activeWorkspaceID": restorePerfRecorder.shortID(activeWorkspaceID),
                                "loadedRoots": "\(counts.rootCount)",
                                "loadedFolders": "\(counts.folderCount)",
                                "loadedFiles": "\(counts.fileCount)",
                                "shouldReturnToSystem": "\(shouldReturnToSystem)",
                                "total": restorePerfRecorder.formatElapsedMS(since: restorePerfStartMS)
                            ], uniquingKeysWith: { current, _ in current })
                        )
                    }
                    debugFinishWorkspaceOpenTrace()
                #endif
                if shouldSchedulePostSwitchGitDataLoad,
                   !isPreparingForWindowClose,
                   let switchedWorkspace = activeWorkspace,
                   switchedWorkspace.id == newWorkspace.id,
                   !switchedWorkspace.isSystemWorkspace,
                   !shouldReturnToSystem
                {
                    schedulePostSwitchGitDataLoad(for: switchedWorkspace, reason: "postSwitch")
                }
            }
        }
        let hydrationGeneration = beginWorkspaceHydration(for: newWorkspace)
        #if DEBUG
            if let workspaceSwitchReadinessDidInvalidateHandlerForTesting {
                await workspaceSwitchReadinessDidInvalidateHandlerForTesting()
            }
        #endif
        let schedulerStopSpan = StartupPhaseLog.begin(.tokenSchedulerStop, window: promptViewModel.windowID)
        await promptViewModel.stopTokenCountUpdateTimer()
        schedulerStopSpan.end()
        await workspaceSearchService.reset()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "preparation"
        ) {
            return cancellation
        }

        if effectiveSaveState, let oldActive = activeWorkspace {
            advanceWorkspaceSwitchOperation(operationID, to: .savingCurrentWorkspace)
            let saveUnloadStart = Date()
            logWorkspaceSwitch("save/unload BEGIN from \"\(oldActive.name)\"")
            #if DEBUG
                debugSelectionOwnerTraceEvent("switch.saveState.before", workspace: oldActive)
            #endif
            let saveSignpost = WorkspaceExitPerf.begin("switchWorkspace.saveAndUnload")
            defer { WorkspaceExitPerf.end("switchWorkspace.saveAndUnload", saveSignpost) }
            if let index = workspaces.firstIndex(where: { $0.id == oldActive.id }) {
                // Use snapshot to avoid Set→Array conversion on hot path
                let savedPromptIDs = promptViewModel.getSelectedPromptIDsSnapshot()
                workspaces[index].selectedMetaPromptIDs = savedPromptIDs
            }
            _ = await pollAndSaveStateWithOutcomeAsync(
                source: .workspaceSwitchSaveState,
                skippingUnusedStartupDefault: reason == Self.agentDeepLinkSwitchReason
            )
            if let cancellation = cancellationResult(
                operationID: operationID,
                targetWorkspace: newWorkspace,
                boundary: "saving current workspace"
            ) {
                return cancellation
            }
            advanceWorkspaceSwitchOperation(operationID, to: .unloadingRoots)
            #if DEBUG
                let preloadUnloadStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            await fileManager.detachAllRootFolderPresentations()
            rootsUnloadedBeforeFolderLoad = true
            markWorkspaceSwitchRootsUnloaded(operationID)
            if let cancellation = cancellationResult(
                operationID: operationID,
                targetWorkspace: newWorkspace,
                boundary: "unloading roots"
            ) {
                return cancellation
            }
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.preloadUnloadRootFolders",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(oldActive.id),
                        "workspaceName": oldActive.name,
                        "outcome": "completed",
                        "duration": preloadUnloadStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            let saveUnloadDuration = Date().timeIntervalSince(saveUnloadStart)
            logWorkspaceSwitch("save/unload END from \"\(oldActive.name)\" duration=\(String(format: "%.3f", saveUnloadDuration))s")
        }

        advanceWorkspaceSwitchOperation(operationID, to: .loadingTargetWorkspace)
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "loading target workspace"
        ) {
            return cancellation
        }
        let diskLoadStart = Date()
        logWorkspaceSwitch("workspace disk load BEGIN target=\"\(newWorkspace.name)\"")
        if let wsIndex = workspaces.firstIndex(where: { $0.id == newWorkspace.id }) {
            let targetBeforeLoad = workspaces[wsIndex]
            let diskURL = workspaceFileURL(for: newWorkspace)
            if domainWorkspaceAuthorityClient != nil {
                await refreshCanonicalRootState(workspaceID: newWorkspace.id)
                if let cancellation = cancellationResult(operationID: operationID, targetWorkspace: newWorkspace, boundary: "refreshing canonical roots") {
                    return cancellation
                }
            } else if FileManager.default.fileExists(atPath: diskURL.path) {
                do {
                    let upgraded = try await Self.loadWorkspaceFromFileAsync(at: diskURL, scheduleNormalizationWriteback: false)
                    if let cancellation = cancellationResult(
                        operationID: operationID,
                        targetWorkspace: newWorkspace,
                        boundary: "loading target workspace"
                    ) {
                        return cancellation
                    }
                    guard let publishIndex = workspaceIndex(for: targetBeforeLoad.id),
                          workspaces[publishIndex] == targetBeforeLoad
                    else {
                        return .blocked("Workspace \"\(newWorkspace.name)\" changed while it was being loaded.")
                    }
                    workspaces[publishIndex] = upgraded
                    recordRepoPathBaseline(for: upgraded)
                } catch {
                    print("Error reloading workspace from disk: \(error)")
                }
            }
            guard let loadedWorkspace = workspace(withID: newWorkspace.id) else {
                return .blocked("Workspace \"\(newWorkspace.name)\" changed while it was being loaded.")
            }
            guard loadedWorkspace.consolidatedIntoWorkspaceID == nil,
                  !pendingConsolidatedRestoreIDs.contains(loadedWorkspace.id)
            else {
                return .blocked("Workspace \"\(loadedWorkspace.name)\" is a consolidated recovery copy. Restore it before opening it.")
            }
            guard await canActivateWorkspaceAfterAuthorityCheck(
                workspaceID: loadedWorkspace.id
            ) else {
                return .blocked("Workspace \"\(loadedWorkspace.name)\" could not be verified for activation. Refresh or restore it first.")
            }
            #if DEBUG
                await workspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting?(loadedWorkspace.id)
            #endif
            if let cancellation = cancellationResult(
                operationID: operationID,
                targetWorkspace: newWorkspace,
                boundary: "publishing active workspace"
            ) {
                return cancellation
            }
            if let rejection = initialDefaultPublicationRejection(
                operationID: operationID,
                workspaceID: loadedWorkspace.id
            ) {
                return rejection
            }
            activeWorkspaceID = loadedWorkspace.id // Set the active ID
        } else {
            let diskURL = workspaceFileURL(for: newWorkspace)
            guard FileManager.default.fileExists(atPath: diskURL.path) else {
                let message = "Workspace switch could not load \"\(newWorkspace.name)\" because its workspace file is missing at \(diskURL.path)."
                print("‼️ switchWorkspace: \(message)")
                return .blocked(message)
            }

            do {
                let upgraded = try await Self.loadWorkspaceFromFileAsync(at: diskURL, scheduleNormalizationWriteback: false)
                if let cancellation = cancellationResult(
                    operationID: operationID,
                    targetWorkspace: newWorkspace,
                    boundary: "loading target workspace"
                ) {
                    return cancellation
                }
                guard workspaceIndex(for: upgraded.id) == nil else {
                    return .blocked("Workspace \"\(newWorkspace.name)\" changed while it was being loaded.")
                }
                workspaces.append(upgraded)
                recordRepoPathBaseline(for: upgraded)
                guard upgraded.consolidatedIntoWorkspaceID == nil,
                      !pendingConsolidatedRestoreIDs.contains(upgraded.id)
                else {
                    return .blocked("Workspace \"\(upgraded.name)\" is a consolidated recovery copy. Restore it before opening it.")
                }
                guard await canActivateWorkspaceAfterAuthorityCheck(
                    workspaceID: upgraded.id
                ) else {
                    return .blocked("Workspace \"\(upgraded.name)\" could not be verified for activation. Refresh or restore it first.")
                }
                #if DEBUG
                    await workspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting?(upgraded.id)
                #endif
                if let cancellation = cancellationResult(
                    operationID: operationID,
                    targetWorkspace: newWorkspace,
                    boundary: "publishing active workspace"
                ) {
                    return cancellation
                }
                if let rejection = initialDefaultPublicationRejection(
                    operationID: operationID,
                    workspaceID: upgraded.id
                ) {
                    return rejection
                }
                activeWorkspaceID = upgraded.id
            } catch {
                let message = "Workspace switch could not load \"\(newWorkspace.name)\" from disk: \(error.localizedDescription)"
                print("‼️ switchWorkspace: \(message)")
                return .blocked(message)
            }
        }
        let diskLoadDuration = Date().timeIntervalSince(diskLoadStart)
        logWorkspaceSwitch("workspace disk load END target=\"\(newWorkspace.name)\" duration=\(String(format: "%.3f", diskLoadDuration))s")
        #if DEBUG
            debugSelectionOwnerTraceEvent("switch.diskLoad.after", workspace: activeWorkspace)
            restorePerfRecorder.log(
                "workspaceSwitch.diskLoad managerID=\(instanceID.uuidString.prefix(8)) reason=\(reason) restored=\(reason == "restore") workspaceID=\(restorePerfRecorder.shortID(newWorkspace.id)) duration=\(restorePerfRecorder.formatMS(diskLoadDuration * 1000))"
            )
        #endif

        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "loading target workspace"
        ) {
            return cancellation
        }

        guard let activeWS = activeWorkspace else {
            return .blocked("Workspace switch to \"\(newWorkspace.name)\" did not produce an active workspace.")
        }
        let loadSignpost = WorkspaceExitPerf.begin("switchWorkspace.loadWorkspace")
        defer { WorkspaceExitPerf.end("switchWorkspace.loadWorkspace", loadSignpost) }
        let restoredHeavyFileState = activeComposeTabHeavyFileStateSnapshot(in: activeWS)
        if let restoredTabID = restoredHeavyFileState?.tabID {
            activationSnapshotSuspendedTabIDs.insert(restoredTabID)
        }
        defer {
            if let restoredTabID = restoredHeavyFileState?.tabID {
                activationSnapshotSuspendedTabIDs.remove(restoredTabID)
            }
        }
        runGitDataMaintenanceOnWorkspaceOpen(activeWS)

        let overlayVisibilityGate = WorkspaceSwitchOverlayVisibilityGate { [weak self] in
            guard let self else { return }
            guard !Task.isCancelled else { return }
            guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: activeWS.id) else { return }
            hideWorkspaceSwitchOverlay(reason: "primary roots visible workspace=\"\(activeWS.name)\"")
        }
        func loadTargetWorkspaceFolders() async {
            await loadWorkspaceFolders(
                for: activeWS,
                hydrationGeneration: hydrationGeneration,
                gitDataRootLoadMode: .deferredAfterSwitch,
                initialUnloadMode: rootsUnloadedBeforeFolderLoad ? .skipPreviouslyCompleted : .perform,
                onInitialRootUnloadCompleted: { [weak self] in
                    self?.markWorkspaceSwitchRootsUnloaded(operationID)
                },
                onAllPrimaryRootsVisible: {
                    overlayVisibilityGate.markPrimaryRootsVisible()
                }
            )
        }

        // Same-ID replacement reloads use loadWorkspaceFolders as the destructive unload
        // boundary. Keep that path serial so cancellation/recovery observes the existing
        // roots-unloaded marker in the same task that owns the switch operation.
        let shouldOverlapRootHydration = activeWS.id != previousActiveWorkspace?.id
        var folderLoadStart: Date?
        let folderLoadTask: Task<Void, Never>?
        if shouldOverlapRootHydration {
            folderLoadStart = Date()
            logWorkspaceSwitch("catalog hydration BEGIN workspace=\"\(activeWS.name)\" roots=\(activeWS.repoPaths.count)")
            #if DEBUG
                await workspaceRootHydrationWillSpawnHandlerForTesting?(activeWS.id)
            #endif
            // Releasing a gate after close must not launch fresh startup-owned hydration.
            // Scoped to startup/close so ordinary switch behavior is unchanged.
            if isPreparingForWindowClose || initialDefaultAttempt(owning: operationID) != nil,
               let cancellation = cancellationResult(
                   operationID: operationID,
                   targetWorkspace: newWorkspace,
                   boundary: "spawning root hydration"
               )
            {
                return cancellation
            }
            folderLoadTask = Task { @MainActor in
                await loadTargetWorkspaceFolders()
            }
        } else {
            folderLoadTask = nil
        }
        var folderLoadCompleted = !shouldOverlapRootHydration
        defer {
            if !folderLoadCompleted {
                folderLoadTask?.cancel()
            }
        }

        // Restore path-based state while catalog/search hydration is already in flight when
        // the switch target differs from the outgoing workspace. This activation phase must
        // not require root descendant UI projection; final checkbox reconciliation still
        // happens after target hydration and selection replay below.
        advanceWorkspaceSwitchOperation(operationID, to: .restoringState)
        await Task.yield()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "restoring state"
        ) {
            return cancellation
        }
        let restoreStart = Date()
        logWorkspaceSwitch("restore state BEGIN workspace=\"\(activeWS.name)\"")
        // If roots were already unloaded during save/unload, this restore-time refresh is
        // a harmless no-op. Otherwise, defer it until after target root hydration so we
        // do not walk outgoing roots that `loadWorkspaceFolders` will immediately unload.
        let restoreStateSpan = StartupPhaseLog.begin(.switchRestoreState, window: promptViewModel.windowID)
        await restoreWorkspaceState(
            activeWS,
            refreshExistingRootFolderState: rootsUnloadedBeforeFolderLoad
        )
        restoreStateSpan.end()
        let restoreDuration = Date().timeIntervalSince(restoreStart)
        logWorkspaceSwitch("restore state END workspace=\"\(activeWS.name)\" duration=\(String(format: "%.3f", restoreDuration))s")
        #if DEBUG
            restorePerfRecorder.log(
                "workspaceSwitch.restoreState managerID=\(instanceID.uuidString.prefix(8)) reason=\(reason) restored=\(reason == "restore") workspaceID=\(restorePerfRecorder.shortID(activeWS.id)) duration=\(restorePerfRecorder.formatMS(restoreDuration * 1000))"
            )
        #endif
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "restoring state"
        ) {
            return cancellation
        }
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: activeWS.id) else {
            return .cancelled("Workspace switch to \"\(newWorkspace.name)\" was superseded during state restoration.")
        }
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.activationReady",
                fields: [
                    "managerID": String(instanceID.uuidString.prefix(8)),
                    "reason": reason,
                    "restored": "\(reason == "restore")",
                    "workspaceID": restorePerfRecorder.shortID(activeWS.id),
                    "generation": "\(hydrationGeneration)",
                    "durationSinceSwitchBegin": restorePerfStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured",
                    "restoreStateDuration": restorePerfRecorder.formatMS(restoreDuration * 1000),
                    "uiRootShells": "\(fileManager.rootFolders.count)",
                    "uiVisibleRootShells": "\(fileManager.visibleRootFolders.count)"
                ]
            )
        #endif

        // Finish primary root catalog/search hydration. Root shells attach as catalogs complete;
        // watchers, slices and codemap scans are post-catalog work.
        overlayVisibilityGate.markRestoreStateReady()
        advanceWorkspaceSwitchOperation(operationID, to: .hydratingRoots)
        let hydrationJoinSpan = StartupPhaseLog.begin(.switchHydrationJoin, window: promptViewModel.windowID)
        if let folderLoadTask {
            await folderLoadTask.value
            folderLoadCompleted = true
        } else {
            folderLoadStart = Date()
            logWorkspaceSwitch("catalog hydration BEGIN workspace=\"\(activeWS.name)\" roots=\(activeWS.repoPaths.count)")
            await loadTargetWorkspaceFolders()
        }
        hydrationJoinSpan.end()
        let folderLoadDuration = folderLoadStart.map { Date().timeIntervalSince($0) } ?? 0
        logWorkspaceSwitch("catalog hydration END workspace=\"\(activeWS.name)\" duration=\(String(format: "%.3f", folderLoadDuration))s")
        #if DEBUG
            let folderCounts = fileManager.restorePerfLoadedTreeCounts()
            restorePerfRecorder.log(
                "workspaceSwitch.folderLoad managerID=\(instanceID.uuidString.prefix(8)) reason=\(reason) restored=\(reason == "restore") workspaceID=\(restorePerfRecorder.shortID(activeWS.id)) rootCount=\(activeWS.repoPaths.count) loadedRoots=\(folderCounts.rootCount) loadedFolders=\(folderCounts.folderCount) loadedFiles=\(folderCounts.fileCount) duration=\(restorePerfRecorder.formatMS(folderLoadDuration * 1000))"
            )
        #endif
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "hydrating roots"
        ) {
            return cancellation
        }
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: activeWS.id) else {
            return .cancelled("Workspace switch to \"\(newWorkspace.name)\" was superseded during root hydration.")
        }

        let selectionReplaySpan = StartupPhaseLog.begin(.switchSelectionReplay, window: promptViewModel.windowID)
        await replayActiveComposeTabHeavyFileStateAfterHydration(restoredHeavyFileState, workspaceID: activeWS.id)
        selectionReplaySpan.end()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "replaying hydrated selection"
        ) {
            return cancellation
        }
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: activeWS.id) else {
            return .cancelled("Workspace switch to \"\(newWorkspace.name)\" was superseded while replaying hydrated selection.")
        }

        #if DEBUG
            let postHydrationRefreshStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        fileManager.refreshRootFolderState()
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.postHydration.refreshRootFolderState",
                fields: debugWorkspaceOpenTraceFields().merging([
                    "workspaceID": restorePerfRecorder.shortID(activeWS.id),
                    "generation": "\(hydrationGeneration)",
                    "rootCount": "\(fileManager.rootFolders.count)",
                    "selectedFiles": "\(fileManager.selectedFiles.count)",
                    "duration": postHydrationRefreshStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ], uniquingKeysWith: { _, new in new })
            )
        #endif

        // Another yield after state restoration
        advanceWorkspaceSwitchOperation(operationID, to: .notifyingListeners)
        await Task.yield()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "notifying listeners"
        ) {
            return cancellation
        }

        // Publishing the activated workspace to listeners is the switch commit boundary.
        // Cancellation observed after this point cannot turn a committed activation into
        // a cancelled result.
        markWorkspaceSwitchCommitted(operationID)
        let listenerNotifySpan = StartupPhaseLog.begin(.switchListenerNotify, window: promptViewModel.windowID)

        // Notify listeners that workspace switched.
        #if DEBUG
            let listenerStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        notifyWorkspaceDidSwitch(activeWorkspace)
        listenerNotifySpan.end()
        #if DEBUG
            if let listenerStartMS {
                restorePerfRecorder.event(
                    "workspaceSwitch.listeners",
                    fields: debugWorkspaceOpenTraceFields().merging([
                        "reason": reason,
                        "restored": "\(reason == "restore")",
                        "workspaceID": restorePerfRecorder.shortID(activeWS.id),
                        "listenerCount": "\(workspaceDidSwitchListeners.count)",
                        "duration": restorePerfRecorder.formatElapsedMS(since: listenerStartMS)
                    ], uniquingKeysWith: { _, new in new })
                )
            }
        #endif
        logWorkspaceSwitch("notifyWorkspaceDidSwitch fired workspace=\"\(activeWS.name)\"")

        // Give post-switch listeners one turn to enqueue their own restore work
        // before exposing the main UI again.
        await Task.yield()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "notifying listeners"
        ) {
            return cancellation
        }
        hideWorkspaceSwitchOverlay(reason: "restore seeded workspace=\"\(activeWS.name)\"")

        // Final yield before marking complete
        advanceWorkspaceSwitchOperation(operationID, to: .finalizing)
        await Task.yield()
        if let cancellation = cancellationResult(
            operationID: operationID,
            targetWorkspace: newWorkspace,
            boundary: "finalizing"
        ) {
            return cancellation
        }

        // Mark as initialized at the end
        completeInitialization()
        shouldSchedulePostSwitchGitDataLoad = true
        logWorkspaceSwitch("completeInitialization called workspace=\"\(activeWS.name)\"")
        return .switched
    }

    @MainActor
    func cancelCurrentWorkspaceSwitchAndReturnToSystem() async {
        if isSwitchingWorkspace {
            hideWorkspaceSwitchOverlay(reason: "user cancel requested")
            let operationID = activeWorkspaceSwitch?.operationID
            if committedWorkspaceSwitchOperationID == operationID
                || recoveringWorkspaceSwitchOperationID == operationID
            {
                return
            }
            returnToSystemAfterSwitchCancellationOperationID = operationID
            if let operationID,
               let pending = pendingSwitchConfirmationRequest,
               pending.operationID == operationID
            {
                cancelPendingSwitchConfirmation(
                    operationID: operationID,
                    confirmationID: pending.confirmationID
                )
            }
            invalidateWorkspaceSearchReadiness()
            await workspaceSearchService.reset()
            fileManager.cancelAllLoadingTasks()
            return
        }
        await exitToSystemWorkspaceAfterCancellation()
    }

    @MainActor
    private func exitToSystemWorkspaceAfterCancellation() async {
        #if DEBUG
            if let workspaceSwitchRecoveryWillBeginHandlerForTesting {
                await workspaceSwitchRecoveryWillBeginHandlerForTesting()
            }
        #endif
        let fallback = getOrCreateSystemWorkspace()
        guard activeWorkspaceID != fallback.id else { return }
        _ = await switchWorkspace(to: fallback, saveState: false)
    }

    /// Called only after the user confirms deletion, while the coordinator owns its lease.
    func closeForConfirmedWorkspaceDeletion(
        workspaceID: UUID,
        deletionToken: WorkspaceDeletionCancellationToken? = nil
    ) async -> String? {
        guard deletionToken?.isActive ?? true else { return nil }
        guard activeWorkspaceID == workspaceID else { return nil }
        guard activeWorkspace?.isSystemWorkspace != true else {
            return "The welcome workspace is not a saved workspace."
        }
        guard !isSwitchingWorkspace else {
            return "Workspace switch is in progress. Wait for it to finish and try deleting this workspace again."
        }
        await cancelActiveSessions(for: deletionToken)
        guard deletionToken?.isActive ?? true else { return nil }
        guard !isSwitchingWorkspace else {
            return "Workspace switch is in progress. Wait for it to finish and try deleting this workspace again."
        }
        fileManager.cancelAllLoadingTasks()
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while isSwitchingWorkspace || isRefreshing || isChatBusy,
              deletionToken?.isActive ?? true,
              ContinuousClock.now < deadline
        {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard deletionToken?.isActive ?? true else { return nil }
        guard activeWorkspaceID == workspaceID else { return nil }
        let fallback = getOrCreateSystemWorkspace()
        guard deletionToken?.isActive ?? true else { return nil }
        let result = await switchWorkspace(
            to: fallback,
            saveState: false,
            reason: "confirmedWorkspaceDeletion",
            deletionToken: deletionToken
        )
        guard deletionToken?.isActive ?? true else { return nil }
        guard result.didSwitch else {
            return "Could not close the workspace after stopping its running work: \(result)"
        }
        guard activeWorkspaceID != workspaceID else {
            return "Could not close the workspace because it remained active after switch recovery. Try deleting it again."
        }
        return nil
    }

    /// Runs git data maintenance when a workspace is opened.
    /// This handles version upgrades, legacy purge, and retention enforcement (max 25 snapshots, 7 day expiry).
    private func runGitDataMaintenanceOnWorkspaceOpen(_ workspace: WorkspaceModel) {
        let workspaceDir = workspaceDirectory(for: workspace)
        let workspaceName = workspace.name
        Task.detached(priority: .utility) {
            let result = await GitDiffDataMaintenance.shared.runOnWorkspaceOpen(workspaceDirectory: workspaceDir)
            if result.versionUpgraded || result.legacyPurgePerformed {
                print("[GitDataMaintenance] Upgraded git data for workspace: \(workspaceName)")
            }
            if result.expiredSnapshotsDeleted > 0 || result.excessSnapshotsDeleted > 0 {
                print("[GitDataMaintenance] Cleanup for \(workspaceName): expired=\(result.expiredSnapshotsDeleted), excess=\(result.excessSnapshotsDeleted)")
            }
        }
    }

    #if DEBUG
        var postSwitchGitDataLoadShutdownWillJoinForTesting: ((Int) -> Void)?

        /// Test support: joins active loads and cancelled predecessors that still own cleanup.
        func waitUntilPostSwitchGitDataLoadComplete() async {
            await awaitPostSwitchGitDataLoadShutdown()
        }
    #endif

    /// Closing prevents new admission before this snapshot, so every owned load is joined.
    func awaitPostSwitchGitDataLoadShutdown() async {
        let tasks = Array(postSwitchGitDataLoadTasks.values)
        #if DEBUG
            postSwitchGitDataLoadShutdownWillJoinForTesting?(tasks.count)
        #endif
        for task in tasks {
            await task.value
        }
    }

    private func schedulePostSwitchGitDataLoad(for workspace: WorkspaceModel, reason: String) {
        guard !isPreparingForWindowClose else { return }
        let token = UUID()
        let workspaceID = workspace.id
        postSwitchGitDataLoadTasks[token] = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            defer {
                self.postSwitchGitDataLoadTasks.removeValue(forKey: token)
            }
            await ensureGitDataRootLoadedForActiveWorkspace(
                reason: reason,
                expectedWorkspaceID: workspaceID
            )
        }
    }

    func ensureGitDataRootLoadedForActiveWorkspace(reason: String) async {
        await ensureGitDataRootLoadedForActiveWorkspace(reason: reason, expectedWorkspaceID: nil)
    }

    private func ensureGitDataRootLoadedForActiveWorkspace(reason: String, expectedWorkspaceID: UUID?) async {
        let start = Date()
        #if DEBUG
            let startMS = restorePerfRecorder.timestampMSIfEnabled()
            let expectedIDString = expectedWorkspaceID.map { restorePerfRecorder.shortID($0) } ?? "nil"
            let initialWorkspace = activeWorkspace
            var activeWorkspaceIDString = initialWorkspace.map { restorePerfRecorder.shortID($0.id) } ?? "nil"
            var activeWorkspaceName = initialWorkspace?.name ?? "nil"
        #endif
        var outcome = "success"
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.gitDataLoad.postSwitch.begin",
                fields: [
                    "workspaceID": activeWorkspaceIDString,
                    "workspaceName": activeWorkspaceName,
                    "expectedWorkspaceID": expectedIDString,
                    "reason": reason
                ]
            )
        #endif
        defer {
            let duration = Date().timeIntervalSince(start)
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.gitDataLoad.postSwitch.end",
                    fields: [
                        "workspaceID": activeWorkspaceIDString,
                        "workspaceName": activeWorkspaceName,
                        "expectedWorkspaceID": expectedIDString,
                        "reason": reason,
                        "outcome": outcome,
                        "duration": startMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? restorePerfRecorder.formatMS(duration * 1000)
                    ]
                )
            #endif
        }

        guard !isPreparingForWindowClose, !Task.isCancelled else {
            outcome = "cancelled"
            return
        }
        guard let workspace = activeWorkspace else {
            outcome = "noActiveWorkspace"
            return
        }
        #if DEBUG
            activeWorkspaceIDString = restorePerfRecorder.shortID(workspace.id)
            activeWorkspaceName = workspace.name
        #endif
        guard workspace.isSystemWorkspace == false else {
            outcome = "systemWorkspace"
            return
        }
        if let expectedWorkspaceID, workspace.id != expectedWorkspaceID {
            outcome = "staleWorkspace"
            return
        }
        guard !isSwitchingWorkspace else {
            outcome = "switchingWorkspace"
            return
        }

        logWorkspaceSwitch("post-switch ensureGitDataRootLoaded BEGIN workspace=\"\(workspace.name)\" reason=\(reason)")
        do {
            _ = try await fileManager.ensureGitDataRootLoaded(
                workspace: workspace,
                workspaceManager: self,
                refreshRootFolderStateAfterLoad: false
            )
            if Task.isCancelled {
                outcome = "cancelled"
            }
        } catch {
            outcome = error is CancellationError ? "cancelled" : "error"
            logWorkspaceSwitch(
                "post-switch ensureGitDataRootLoaded FAILED workspace=\"\(workspace.name)\" " +
                    "reason=\(reason) error=\(error.localizedDescription)"
            )
        }
        logWorkspaceSwitch("post-switch ensureGitDataRootLoaded END workspace=\"\(workspace.name)\" reason=\(reason) duration=\(String(format: "%.3f", Date().timeIntervalSince(start)))s outcome=\(outcome)")
    }

    // MARK: - STATE POLLING

    private func collectWorkspaceState() -> (expandedFolders: [String], selection: StoredSelection, promptText: String, promptIDs: [UUID]) {
        let (name, base) = activeComposeTabContext()
        let snapshot = collectComposeTabSnapshot(name: name, base: base)
        return (snapshot.expandedFolders, snapshot.selection, snapshot.promptText, snapshot.selectedMetaPromptIDs)
    }

    static func selectionForSaveSnapshot(
        liveUISelection: StoredSelection,
        storedSelection: StoredSelection,
        canonicalSelection: StoredSelection?,
        canonicalTabID: UUID?,
        activeTabID: UUID
    ) -> WorkspaceSelectionForSaveDecision {
        if canonicalTabID == activeTabID, let canonicalSelection {
            return WorkspaceSelectionForSaveDecision(selection: canonicalSelection, owner: .canonicalCoordinator)
        }
        _ = liveUISelection // live UI is retained for diagnostics only; stored compose-tab state is canonical fallback.
        return WorkspaceSelectionForSaveDecision(selection: storedSelection, owner: .storedComposeTab)
    }

    private func workspaceSaveMetadata(
        for workspace: WorkspaceModel,
        source: WorkspaceSaveSource,
        owner: WorkspaceSaveOwner? = nil
    ) -> WorkspaceSavePayloadMetadata {
        let activeTabID = workspace.activeComposeTabID ?? workspace.composeTabs.first?.id
        let activeSelection = activeTabID.flatMap { id in workspace.composeTabs.first(where: { $0.id == id })?.selection }
        let key = activeTabID.map { WorkspaceTabSelectionKey(workspaceID: workspace.id, tabID: $0) }
        let candidateRevision = selectionRevision(workspaceID: workspace.id, tabID: activeTabID)
        let recordedSelection = key.flatMap { revisedSelectionByWorkspaceTab[$0] }
        let revision = (candidateRevision > 0 && recordedSelection == activeSelection) ? candidateRevision : 0
        return WorkspaceSavePayloadMetadata(
            source: source,
            owner: owner ?? WorkspaceSaveOwner(windowID: promptViewModel.windowID, managerID: instanceID),
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            workspaceDateModified: workspace.dateModified,
            activeTabID: activeTabID,
            activeSelectionRevision: revision,
            activeSelection: activeSelection
        )
    }

    nonisolated static func metadata(
        for workspace: WorkspaceModel,
        source: WorkspaceSaveSource,
        owner: WorkspaceSaveOwner = .none,
        activeSelectionRevision: UInt64 = 0
    ) -> WorkspaceSavePayloadMetadata {
        let activeTabID = workspace.activeComposeTabID ?? workspace.composeTabs.first?.id
        let activeSelection = activeTabID.flatMap { id in workspace.composeTabs.first(where: { $0.id == id })?.selection }
        return WorkspaceSavePayloadMetadata(
            source: source,
            owner: owner,
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            workspaceDateModified: workspace.dateModified,
            activeTabID: activeTabID,
            activeSelectionRevision: activeSelectionRevision,
            activeSelection: activeSelection
        )
    }

    #if DEBUG
        @MainActor
        private func debugSelectionOwnerTraceEvent(_ phase: String, workspace explicitWorkspace: WorkspaceModel? = nil) {
            guard restorePerfRecorder.isEnabled else { return }
            let workspace = explicitWorkspace ?? activeWorkspace
            let workspaceTabID = workspace?.activeComposeTabID ?? workspace?.composeTabs.first?.id
            let workspaceTab = workspaceTabID.flatMap { id in
                workspace?.composeTabs.first(where: { $0.id == id }) ?? composeTab(with: id)
            }
            let coordinatorSnapshot = selectionCoordinator?.activeSelectionSnapshot(flushPendingUI: false)
            let uiSnapshot = fileManager.snapshotSelection()

            var fields: [String: String] = [
                "phase": phase,
                "workspaceID": restorePerfRecorder.shortID(workspace?.id),
                "workspaceName": workspace?.name ?? "nil",
                "workspaceTabID": restorePerfRecorder.shortID(workspaceTabID),
                "promptTabID": restorePerfRecorder.shortID(promptViewModel.activeComposeTabID),
                "coordinatorTabID": restorePerfRecorder.shortID(coordinatorSnapshot?.tabID),
                "fileManagerTabID": restorePerfRecorder.shortID(fileManager.currentTabIDForDebugOwnerTrace)
            ]
            if let workspaceSelection = workspaceTab?.selection {
                fields.merge(WorkspaceSelectionDebugSignature.fields(for: workspaceSelection, prefix: "workspace")) { current, _ in current }
            }
            if let coordinatorSelection = coordinatorSnapshot?.selection {
                fields.merge(WorkspaceSelectionDebugSignature.fields(for: coordinatorSelection, prefix: "coordinator")) { current, _ in current }
            }
            fields.merge(WorkspaceSelectionDebugSignature.fields(for: uiSnapshot, prefix: "ui")) { current, _ in current }
            restorePerfRecorder.event("workspaceSelection.ownerTrace", fields: fields)
        }
    #endif

    private func activeComposeTabContext() -> (String, ComposeTabState?) {
        guard let workspaceID = activeWorkspaceID,
              let index = workspaces.firstIndex(where: { $0.id == workspaceID })
        else {
            return ("Tab", nil)
        }
        let workspace = workspaces[index]
        let activeID = workspace.activeComposeTabID
        let tab = workspace.composeTabs.first(where: { $0.id == activeID }) ?? workspace.composeTabs.first
        let name = tab?.name ?? "Tab"
        return (name, tab)
    }

    func attachSelectionCoordinator(_ coordinator: WorkspaceSelectionCoordinator) {
        selectionCoordinator = coordinator
    }

    /// Coalesces high-frequency UI captures before issuing one durable working-state command.
    private func publishWorkingDocumentToDomainAuthority(_ workspace: WorkspaceModel) {
        guard !workspace.isEphemeral,
              !agentAdmissionRecoveryOwnsWorkspace(workspace.id),
              let domainWorkspaceAuthorityClient
        else { return }
        guard let writeBaseline = fullDocumentWriteBaseline(workspaceID: workspace.id) else {
            requestFullDocumentAdoption(workspaceID: workspace.id)
            reportDomainAuthorityFailure(WorkspacePersistenceFailure(category: .workspaceChanged), workspaceID: workspace.id, operation: "working_commit")
            return
        }
        abandonAgentAdmissionRecoveryWorkingCommits(workspaceID: workspace.id)
        let workspaceID = workspace.id
        workingPublicationGenerationByWorkspaceID[workspaceID, default: 0] &+= 1
        let publicationGeneration = workingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
        let generation = domainWorkingCommitGeneration[workspaceID, default: 0] &+ 1
        domainWorkingCommitGeneration[workspaceID] = generation
        domainWorkingCommitTasks[workspaceID]?.cancel()
        let fileURL = workspaceFileURL(for: workspace)
        let operationID = UUID()
        let expectedWorkspaceRevision = writeBaseline.workingRevision
        let publishedStateVersion = stateVersionByWorkspaceID[workspaceID, default: 0]
        let permitsLocalDescendants = self.workspace(withID: workspaceID) == workspace
        domainWorkingCommitTasks[workspaceID] = Task { @MainActor [weak self] in
            defer {
                if self?.domainWorkingCommitGeneration[workspaceID] == generation {
                    self?.domainWorkingCommitTasks.removeValue(forKey: workspaceID)
                }
            }
            do {
                #if DEBUG
                    await self?.workingPublicationDidCaptureForTesting?(workspaceID)
                #endif
                try await Task.sleep(for: .milliseconds(200))
                guard let self,
                      domainWorkingCommitGeneration[workspaceID] == generation,
                      self.workspace(withID: workspaceID)?.isEphemeral == false
                else { return }
                let document = try await WorkspaceFileDecodeCache.shared.documentPreparation.document(for: workspace, fileURL: fileURL)
                try Task.checkCancellation()
                guard domainWorkingCommitGeneration[workspaceID] == generation,
                      self.workspace(withID: workspaceID)?.isEphemeral == false
                else { return }
                try registerPendingFullDocumentWrite(
                    workspace, baseline: writeBaseline, operationIDs: [operationID],
                    permitsLocalDescendants: permitsLocalDescendants, preparedDigest: document.contentDigest
                )
                defer { pendingFullDocumentWrites.removeValue(forKey: operationID) }
                let outcome = try await domainWorkspaceAuthorityClient.replaceWorkingFailClosed(
                    document,
                    expectedWorkspaceRevision: expectedWorkspaceRevision,
                    operationID: operationID
                )
                #if DEBUG
                    let abandonAfterOutcome = cancelWorkingCommitAfterOutcomeWorkspaceIDsForTesting.remove(workspaceID) != nil
                #else
                    let abandonAfterOutcome = false
                #endif
                applyDomainAuthorityOutcome(outcome, workspaceID: workspaceID)
                // The authority applied these bytes even if this task was cancelled afterward.
                recordOwnWorkingCommit(
                    outcome,
                    workspaceID: workspaceID,
                    publicationGeneration: publicationGeneration
                )
                updateRecoveryBackupBlock(
                    after: outcome,
                    workspaceID: workspaceID,
                    draft: workspace,
                    stateVersion: publishedStateVersion,
                    committedPhase: .working
                )
                guard !abandonAfterOutcome, !Task.isCancelled, outcome.errorCode != .cancelled else { return }
                if !Self.isSuccessfulDomainOutcome(outcome) {
                    reportDomainAuthorityIssue(outcome, operation: "working_commit")
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.reportDomainAuthorityFailure(
                    error,
                    workspaceID: workspaceID,
                    operation: "working_commit"
                )
            }
        }
    }

    /// Presentation preparation only: flush the editor into this manager before calling. This
    /// joins the existing publisher and returns its exact canonical working bytes, not a saved
    /// session receipt or permission to start a provider. The host must still capture its own
    /// command/context/root resources afterward. Cancellation never cancels the shared publisher.
    func publishCanonicalComposeInput(workspaceID: UUID, tabID: UUID) async throws -> DomainWorkspaceSnapshot {
        try Task.checkCancellation()
        guard canCommitComposeTabPresentation(workspaceID: workspaceID),
              let authority = domainWorkspaceAuthorityClient,
              let workspace = workspace(withID: workspaceID), !workspace.isEphemeral,
              workspace.composeTabs.count(where: { $0.id == tabID }) == 1
        else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }
        let stateVersion = stateVersionByWorkspaceID[workspaceID, default: 0]
        let previousGeneration = domainWorkingCommitGeneration[workspaceID, default: 0]
        publishWorkingDocumentToDomainAuthority(workspace)
        guard let publisher = domainWorkingCommitTasks[workspaceID],
              let generation = domainWorkingCommitGeneration[workspaceID], generation != previousGeneration,
              let publicationGeneration = workingPublicationGenerationByWorkspaceID[workspaceID]
        else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }
        await publisher.value
        try Task.checkCancellation()
        guard !isPreparingForWindowClose,
              domainWorkingCommitGeneration[workspaceID] == generation,
              stateVersionByWorkspaceID[workspaceID, default: 0] == stateVersion,
              self.workspace(withID: workspaceID) == workspace,
              let committed = ownWorkingCommitProvenanceByWorkspaceID[workspaceID],
              committed.publicationGeneration == publicationGeneration
        else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }
        guard let canonical = await authority.canonicalWorkspaceSnapshot(workspaceID) else {
            throw WorkspacePersistenceFailure(category: .workspaceChanged)
        }
        try Task.checkCancellation()
        guard !isPreparingForWindowClose,
              domainWorkingCommitGeneration[workspaceID] == generation,
              stateVersionByWorkspaceID[workspaceID, default: 0] == stateVersion,
              self.workspace(withID: workspaceID) == workspace,
              ownWorkingCommitProvenanceByWorkspaceID[workspaceID] == committed,
              canonical.health != .removed,
              canonical.revisions.workingRevision == committed.workingRevision,
              canonical.document.contentDigest == committed.contentDigest,
              canonical.contexts.contains(where: { $0.metadata.identity.contextID == tabID && $0.health != .removed })
        else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }
        return canonical
    }

    func runtimeOwnedDefaultWorkspaceCandidate() -> WorkspaceModel? {
        if let existing = workspaces.first(where: { $0.isSystemWorkspace }) {
            return existing
        }
        var workspace = WorkspaceModel(name: "Default", repoPaths: [])
        workspace.isSystemWorkspace = true
        workspaces.append(workspace)
        return workspace
    }

    /// Cache reuse requires model lineage, not merely a revision learned from a read or error.
    func hasAdoptedFullDocumentBaseline(workspaceID: UUID, contentDigest: String) -> Bool {
        adoptedFullDocumentGeneration(workspaceID: workspaceID, contentDigest: contentDigest) != nil
    }

    /// Cached local overlays must retain the exact model lineage from which they were captured.
    func adoptedFullDocumentGeneration(workspaceID: UUID, contentDigest: String) -> UInt64? {
        guard let baseline = fullDocumentWriteBaselines[workspaceID],
              baseline.contentDigest == contentDigest,
              baseline.adoptionGeneration == fullDocumentAdoptionGenerations[workspaceID, default: 0],
              let local = workspace(withID: workspaceID),
              workspaceFileURL(for: local) == baseline.fileURL
        else { return nil }
        return baseline.adoptionGeneration
    }

    /// Preserve an owned descendant of these exact canonical bytes, never infer a write baseline.
    func qualifiedDomainWorkspaceDescendant(_ record: DomainWorkspaceSnapshot) -> WorkspaceModel? {
        let workspaceID = record.document.workspaceID
        guard let local = workspace(withID: workspaceID), !local.isEphemeral,
              let baseline = fullDocumentWriteBaseline(workspaceID: workspaceID),
              baseline.workingRevision == record.revisions.workingRevision,
              baseline.contentDigest == record.document.contentDigest,
              baseline.fileURL == record.document.fileURL
        else { return nil }
        return local
    }

    private func fullDocumentWriteBaseline(workspaceID: UUID) -> FullDocumentWriteBaseline? {
        guard catalogApplicationDepth == 0, !requiresFullCatalogReconciliation,
              let baseline = fullDocumentWriteBaselines[workspaceID],
              hasAdoptedFullDocumentBaseline(workspaceID: workspaceID, contentDigest: baseline.contentDigest),
              domainWorkspaceRevisionsByID[workspaceID]?.workingRevision == baseline.workingRevision,
              domainWorkspaceDigestsByID[workspaceID] == baseline.contentDigest
        else { return nil }
        return baseline
    }

    /// Presentation mutations need one qualified local descendant before selecting a writer.
    /// The subsequent domain save still checks the exact revision and document digest.
    func canCommitComposeTabPresentation(workspaceID: UUID) -> Bool {
        guard !isPreparingForWindowClose,
              let workspace = workspace(withID: workspaceID),
              !agentAdmissionRecoveryOwnsWorkspace(workspaceID),
              workspaceAgentAdmissionCoordinator.activeCount(for: workspaceID) == 0
        else { return false }
        return workspace.isEphemeral || fullDocumentWriteBaseline(workspaceID: workspaceID) != nil
    }

    private func preserveSameDocumentWriteBaseline(workspaceID: UUID, revisions: DomainRevisionState?, digest: String?) {
        guard let revisions, let digest,
              let baseline = fullDocumentWriteBaselines[workspaceID],
              baseline.contentDigest == digest,
              revisions.workingRevision >= baseline.workingRevision
        else { return }
        fullDocumentWriteBaselines[workspaceID] = FullDocumentWriteBaseline(
            workingRevision: revisions.workingRevision, contentDigest: digest,
            adoptionGeneration: baseline.adoptionGeneration, fileURL: baseline.fileURL
        )
    }

    private func invalidateFullDocumentAdoption(workspaceID: UUID) {
        fullDocumentAdoptionGenerations[workspaceID, default: 0] &+= 1
        fullDocumentWriteBaselines.removeValue(forKey: workspaceID)
    }

    private func adoptFullDocumentBaseline(workspaceID: UUID, revisions: DomainRevisionState, digest: String, fileURL: URL) {
        guard domainWorkspaceRevisionsByID[workspaceID]?.workingRevision == revisions.workingRevision,
              domainWorkspaceDigestsByID[workspaceID] == digest
        else { return }
        fullDocumentWriteBaselines[workspaceID] = FullDocumentWriteBaseline(
            workingRevision: revisions.workingRevision, contentDigest: digest,
            adoptionGeneration: fullDocumentAdoptionGenerations[workspaceID, default: 0], fileURL: fileURL
        )
    }

    private func requestFullDocumentAdoption(workspaceID: UUID) {
        // The bridge's per-record cache gate forces an actual decode for this missing witness.
        // This requests its existing owned refresh, not another persistence or catalog owner.
        guard workspace(withID: workspaceID) != nil else { return }
        domainCatalogRefreshRequest?(false)
    }

    private func registerPendingFullDocumentWrite(
        _ workspace: WorkspaceModel,
        baseline: FullDocumentWriteBaseline,
        operationIDs: [UUID],
        permitsLocalDescendants: Bool,
        preparedDigest: String? = nil
    ) throws {
        let currentBaseline = fullDocumentWriteBaseline(workspaceID: workspace.id)
        guard currentBaseline == baseline else {
            // A newer qualified lineage makes this captured write stale, but needs no catalog
            // adoption. Keep refusing the stale proposal without reloading every workspace.
            if currentBaseline == nil { requestFullDocumentAdoption(workspaceID: workspace.id) }
            throw WorkspacePersistenceFailure(category: .workspaceChanged)
        }
        let digest = try preparedDigest ?? DomainWorkspaceAuthorityClient.documentDigest(for: workspace)
        var acknowledgedComposeTabEdits: [UUID: ComposeTabState] = [:]
        if !unpublishedComposeTabEdits.isEmpty {
            for tab in workspace.composeTabs {
                let identity = WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: tab.id)
                if let edit = unpublishedComposeTabEdits[identity],
                   !Self.composeTabSnapshotHasMeaningfulChanges(tab, comparedTo: edit, touchModified: false)
                {
                    acknowledgedComposeTabEdits[tab.id] = edit
                }
            }
        }
        let pending = PendingFullDocumentWrite(
            workspaceID: workspace.id, baseline: baseline,
            resultingRevision: baseline.workingRevision &+ (digest == baseline.contentDigest ? 0 : 1),
            contentDigest: digest,
            requiredLocalProposal: permitsLocalDescendants ? nil : workspace,
            acknowledgedComposeTabEdits: acknowledgedComposeTabEdits
        )
        for operationID in operationIDs {
            pendingFullDocumentWrites[operationID] = pending
        }
    }

    private func pendingFullDocumentWriteMatches(
        operationID: UUID?, workspaceID: UUID, workingRevision: UInt64, digest: String
    ) -> Bool {
        guard let operationID, let pending = pendingFullDocumentWrites[operationID],
              pending.workspaceID == workspaceID,
              pending.resultingRevision == workingRevision, pending.contentDigest == digest,
              fullDocumentAdoptionGenerations[workspaceID, default: 0] == pending.baseline.adoptionGeneration,
              let current = fullDocumentWriteBaselines[workspaceID],
              let local = workspace(withID: workspaceID),
              pending.requiredLocalProposal == nil || pending.requiredLocalProposal == local,
              workspaceFileURL(for: local) == pending.baseline.fileURL,
              current.fileURL == pending.baseline.fileURL,
              current == pending.baseline
              || (
                  current.workingRevision == workingRevision && current.contentDigest == digest
                      && current.adoptionGeneration == pending.baseline.adoptionGeneration
              )
        else { return false }
        return true
    }

    private func acknowledgePendingFullDocumentWrite(
        _ outcome: DomainCommandOutcome, workspaceID: UUID, adoptsBaseline: Bool = true
    ) {
        guard Self.isSuccessfulDomainOutcome(outcome),
              let revisions = outcome.workspace?.revisions ?? outcome.after,
              let digest = outcome.workspace?.document.contentDigest ?? outcome.resultingDigest,
              let pending = pendingFullDocumentWrites[outcome.operationID],
              pending.workspaceID == workspaceID, pending.resultingRevision == revisions.workingRevision,
              pending.contentDigest == digest
        else { return }
        // This receipt proves the captured bytes were published even after a newer baseline arrives.
        acknowledgeComposeTabEdits(pending)
        guard adoptsBaseline, pendingFullDocumentWriteMatches(
            operationID: outcome.operationID, workspaceID: workspaceID,
            workingRevision: revisions.workingRevision, digest: digest
        )
        else { return }
        adoptFullDocumentBaseline(workspaceID: workspaceID, revisions: revisions, digest: digest, fileURL: pending.baseline.fileURL)
    }

    private struct DomainAuthorityIssueClearance {
        let issueID: UUID?
    }

    private func applyDomainAuthorityOutcome(
        _ outcome: DomainCommandOutcome,
        workspaceID: UUID,
        issueClearance: DomainAuthorityIssueClearance? = nil
    ) {
        if let revisions = outcome.workspace?.revisions ?? outcome.after,
           let current = domainWorkspaceRevisionsByID[workspaceID],
           revisions.workingRevision < current.workingRevision || revisions.savedRevision < current.savedRevision
        {
            acknowledgePendingFullDocumentWrite(outcome, workspaceID: workspaceID, adoptsBaseline: false)
            return
        }
        applyDomainAuthorityBaseline(
            workspaceID: workspaceID,
            revisions: outcome.workspace?.revisions ?? outcome.after,
            digest: outcome.workspace?.document.contentDigest ?? outcome.resultingDigest,
            health: outcome.workspace?.health,
            catalogRevision: outcome.catalogRevision
        )
        acknowledgePendingFullDocumentWrite(outcome, workspaceID: workspaceID)
        if Self.isSuccessfulDomainOutcome(outcome),
           issueClearance == nil || issueClearance?.issueID == domainWorkspaceAuthorityIssue?.id,
           domainWorkspaceAuthorityIssue?.workspaceID == workspaceID,
           domainWorkspaceAuthorityIssue?.kind == .commandFailure
        {
            publishDomainAuthorityIssueIfChanged(nil)
        }
        synchronizeDomainAuthorityIssueForActiveWorkspace(operation: "authority_outcome")
    }

    func applyDomainAuthorityBaseline(
        workspaceID: UUID,
        revisions: DomainRevisionState,
        digest: String,
        health: DomainAuthorityHealth,
        catalogRevision: UInt64
    ) {
        if let current = domainWorkspaceRevisionsByID[workspaceID],
           revisions.workingRevision < current.workingRevision || revisions.savedRevision < current.savedRevision
        {
            return
        }
        preserveSameDocumentWriteBaseline(workspaceID: workspaceID, revisions: revisions, digest: digest)
        domainWorkspaceRevisionsByID[workspaceID] = revisions
        domainWorkspaceDigestsByID[workspaceID] = digest
        observeDomainWorkspaceHealth(health, workspaceID: workspaceID)
        domainWorkspaceCatalogRevision = max(domainWorkspaceCatalogRevision, catalogRevision)
        synchronizeDomainAuthorityIssueForActiveWorkspace(operation: "authority_projection")
    }

    private func applyDomainAuthorityBaseline(
        workspaceID: UUID,
        revisions: DomainRevisionState?,
        digest: String?,
        health: DomainAuthorityHealth?,
        catalogRevision: UInt64
    ) {
        if let revisions, let current = domainWorkspaceRevisionsByID[workspaceID],
           revisions.workingRevision < current.workingRevision || revisions.savedRevision < current.savedRevision
        {
            return
        }
        preserveSameDocumentWriteBaseline(workspaceID: workspaceID, revisions: revisions, digest: digest)
        if let revisions {
            domainWorkspaceRevisionsByID[workspaceID] = revisions
        }
        if let digest {
            domainWorkspaceDigestsByID[workspaceID] = digest
        }
        if let health {
            observeDomainWorkspaceHealth(health, workspaceID: workspaceID)
        }
        domainWorkspaceCatalogRevision = max(domainWorkspaceCatalogRevision, catalogRevision)
    }

    /// Stamp every authority observation, even an equal value: a suspended snapshot may contain
    /// an intermediate health state this manager never observed. Local edits do not use this owner.
    private func observeDomainWorkspaceHealth(_ health: DomainAuthorityHealth?, workspaceID: UUID) {
        domainAuthorityHealthGeneration += 1
        domainWorkspaceHealthByID[workspaceID] = health
        domainWorkspaceHealthGenerations[workspaceID] = health == nil ? nil : domainAuthorityHealthGeneration
    }

    private func hasNewerConflictingDomainHealth(
        workspaceID: UUID, health: DomainAuthorityHealth, since generation: UInt64
    ) -> Bool {
        domainWorkspaceHealthGenerations[workspaceID, default: 0] > generation
            && domainWorkspaceHealthByID[workspaceID] != health
    }

    private func authorityIssue(
        workspaceID: UUID?,
        operation: String,
        health: DomainAuthorityHealth,
        diagnostic: String? = nil
    ) -> DomainWorkspaceAuthorityIssue? {
        switch health {
        case .writable:
            nil
        case let .externalConflict(reason):
            DomainWorkspaceAuthorityIssue(
                workspaceID: workspaceID,
                operation: operation,
                kind: .externalConflict,
                reason: reason,
                diagnostic: diagnostic
            )
        case let .degradedReadOnly(reason):
            DomainWorkspaceAuthorityIssue(
                workspaceID: workspaceID,
                operation: operation,
                kind: .degradedReadOnly,
                reason: reason,
                diagnostic: diagnostic
            )
        case .removed:
            DomainWorkspaceAuthorityIssue(
                workspaceID: workspaceID,
                operation: operation,
                kind: .removed,
                reason: health.reason,
                diagnostic: diagnostic
            )
        }
    }

    private var domainAuthorityIssuePublicationGeneration: UInt64 = 0
    private var latestDomainAuthorityIssuePublication: DomainWorkspaceAuthorityIssue?

    private func publishDomainAuthorityIssueIfChanged(_ issue: DomainWorkspaceAuthorityIssue?) {
        let changed = domainWorkspaceAuthorityIssue?.workspaceID != issue?.workspaceID
            || domainWorkspaceAuthorityIssue?.operation != issue?.operation
            || domainWorkspaceAuthorityIssue?.kind != issue?.kind
            || domainWorkspaceAuthorityIssue?.reason != issue?.reason
            || domainWorkspaceAuthorityIssue?.diagnostic != issue?.diagnostic
        // Preserve the actual deduplicated ID, including a newer same-payload report during clearance.
        let nextIssue = changed ? issue : domainWorkspaceAuthorityIssue
        let targetChanged = latestDomainAuthorityIssuePublication != nextIssue
        latestDomainAuthorityIssuePublication = nextIssue
        guard changed || targetChanged else { return }
        // An ordinary no-op needs no generation. A reentrant same-payload report can still change
        // the pending clearance target and must advance replay, even before @Published assigns nil.
        domainAuthorityIssuePublicationGeneration += 1
        guard changed else { return }
        var generation: UInt64
        repeat {
            generation = domainAuthorityIssuePublicationGeneration
            domainWorkspaceAuthorityIssue = latestDomainAuthorityIssuePublication
            // @Published sends before assignment: restore a reentrant request overwritten by this setter.
        } while generation != domainAuthorityIssuePublicationGeneration
            && domainWorkspaceAuthorityIssue != latestDomainAuthorityIssuePublication
    }

    private func synchronizeDomainAuthorityIssueForActiveWorkspace(operation: String) {
        guard let activeWorkspaceID,
              let health = domainWorkspaceHealthByID[activeWorkspaceID]
        else { return }
        if let issue = authorityIssue(
            workspaceID: activeWorkspaceID,
            operation: operation,
            health: health
        ) {
            publishDomainAuthorityIssueIfChanged(issue)
        } else if let current = domainWorkspaceAuthorityIssue,
                  current.kind == .externalConflict
                  || current.kind == .degradedReadOnly
                  || current.kind == .removed
        {
            publishDomainAuthorityIssueIfChanged(nil)
        }
    }

    // MARK: - Recovery-backup blocks (#335)

    /// Records or clears the recovery-backup block a working commit or save outcome implies.
    /// `committedPhase` is the durability point a success reached.
    private func updateRecoveryBackupBlock(
        after outcome: DomainCommandOutcome,
        workspaceID: UUID,
        draft: WorkspaceModel,
        stateVersion: Int,
        committedPhase: WorkspaceRecoveryBackupBlock.Phase
    ) {
        if Self.isSuccessfulDomainOutcome(outcome) {
            clearRecoveryBackupBlock(workspaceID: workspaceID, durableStateVersion: stateVersion, committedPhase: committedPhase)
        } else if outcome.errorCode == .recoveryBackupRequired {
            recordRecoveryBackupBlock(
                workspaceID: workspaceID,
                draft: draft,
                stateVersion: stateVersion,
                reason: outcome.diagnostic ?? "recovery_backup_unavailable",
                phase: outcome.recoveryBackupLocation == .savedDocument ? .saved : .working
            )
        }
    }

    private func recordRecoveryBackupBlock(
        workspaceID: UUID,
        draft: WorkspaceModel,
        stateVersion: Int,
        reason: String,
        phase: WorkspaceRecoveryBackupBlock.Phase
    ) {
        // The window's current model is the newest draft; the refused payload is the fallback.
        let latest = workspace(withID: workspaceID) ?? draft
        if var block = recoveryBackupBlocks[workspaceID] {
            if !block.isConflicted {
                block.reason = reason
            }
            block.phase = block.phase == .saved || phase == .saved ? .saved : .working
            block.draft = latest
            block.draftStateVersion = max(block.draftStateVersion, stateVersion)
            recoveryBackupBlocks[workspaceID] = block
        } else {
            let block = WorkspaceRecoveryBackupBlock(
                workspaceID: workspaceID,
                reason: reason,
                phase: phase,
                draft: latest,
                draftStateVersion: stateVersion,
                baseDigest: fullDocumentWriteBaselines[workspaceID]?.contentDigest
            )
            recoveryBackupBlocks[workspaceID] = block
            captureRecoveryBackupBase(workspaceID: workspaceID, blockID: block.id)
        }
        Self.logger.error(
            "Workspace saves blocked until a recovery backup succeeds workspace=\(workspaceID.uuidString, privacy: .public) reason=\(reason, privacy: .public)"
        )
    }

    /// Captures the canonical contents the draft descends from, so newer canonical contents can
    /// be merged rather than overwritten. Left nil (and therefore conflicting) if the authority
    /// already moved past the draft's baseline.
    private func captureRecoveryBackupBase(workspaceID: UUID, blockID: UUID) {
        guard let domainWorkspaceAuthorityClient else { return }
        Task { @MainActor [weak self] in
            #if DEBUG
                await self?.recoveryBackupBaseCaptureGateForTesting?()
            #endif
            guard let snapshot = await domainWorkspaceAuthorityClient.canonicalWorkspaceSnapshot(workspaceID),
                  let self,
                  var block = recoveryBackupBlocks[workspaceID],
                  block.id == blockID,
                  block.base == nil,
                  snapshot.document.contentDigest == block.baseDigest,
                  let base = try? Self.decodeDomainWorkspaceProjection(
                      documentBytes: snapshot.document.documentBytes,
                      fileURL: snapshot.document.fileURL
                  )
            else { return }
            block.base = base
            recoveryBackupBlocks[workspaceID] = block
        }
    }

    /// Clears a block only when a save that captured at least the blocked draft reached the
    /// blocked phase's durability point (a working-copy commit never clears a saved block).
    private func clearRecoveryBackupBlock(
        workspaceID: UUID,
        durableStateVersion: Int,
        committedPhase: WorkspaceRecoveryBackupBlock.Phase
    ) {
        guard let block = recoveryBackupBlocks[workspaceID],
              !block.isConflicted,
              durableStateVersion >= block.draftStateVersion,
              block.phase == .working || committedPhase == .saved
        else { return }
        recoveryBackupBlocks.removeValue(forKey: workspaceID)
    }

    private struct RecoveryBackupOverlay {
        var workspaces: [WorkspaceModel]
        /// Blocked workspaces whose local draft (or merge) replaces the projection.
        var heldWorkspaceIDs: Set<UUID> = []
        /// Merged drafts that now descend from the projected canonical contents.
        var adoptedWorkspaceIDs: Set<UUID> = []
    }

    /// Catalog reconciliation would replace a blocked workspace's unsaved draft with canonical
    /// bytes. Scoped to blocked workspaces only:
    /// - unchanged canonical contents keep the draft and its write baseline;
    /// - newer canonical contents are merged onto the draft at compose-tab level and the merged
    ///   draft adopts the newer baseline, so working commits keep journaling it;
    /// - a conflicting change fails closed: the draft stays visible, saving is refused, and the
    ///   CAS witness is dropped so nothing can overwrite the newer contents.
    private func applyingRecoveryBackupDraftOverlay(
        to projection: [WorkspaceModel],
        decodedWorkspaceIDs: Set<UUID>,
        projectedDigestsByWorkspaceID: [UUID: String]
    ) -> RecoveryBackupOverlay {
        var overlay = RecoveryBackupOverlay(workspaces: projection)
        guard !recoveryBackupBlocks.isEmpty else { return overlay }
        var retainedBlocks: [UUID: WorkspaceRecoveryBackupBlock] = [:]
        for index in overlay.workspaces.indices {
            let workspaceID = overlay.workspaces[index].id
            guard var block = recoveryBackupBlocks[workspaceID] else { continue }
            let canonical = overlay.workspaces[index]
            let draft = workspace(withID: workspaceID) ?? block.draft
            let canonicalDigest = projectedDigestsByWorkspaceID[workspaceID]
            // The base comes only from decoded authority bytes (`captureRecoveryBackupBase`), never
            // from this projected row: while the write baseline matches, the projection may be the
            // window's own draft. An unknown base keeps holding the draft.
            if !decodedWorkspaceIDs.contains(workspaceID) || block.isConflicted || canonicalDigest == block.baseDigest {
                overlay.workspaces[index] = draft
                overlay.heldWorkspaceIDs.insert(workspaceID)
                block.draft = draft
                retainedBlocks[workspaceID] = block
                continue
            }
            let result: WorkspaceRecoveryDraftMerge.Result = if let base = block.base {
                WorkspaceRecoveryDraftMerge.merge(base: base, draft: draft, canonical: canonical)
            } else {
                .conflict([workspaceID])
            }
            switch result {
            case let .merged(merged) where merged == canonical && block.phase == .working:
                // Nothing of the draft remains uncommitted; the canonical contents win normally.
                continue
            case let .merged(merged):
                // The merged draft is journaled from the newer baseline, but saving stays blocked
                // until a saved commit succeeds; holding it also keeps a later, staler projection
                // from replacing it. Once the canonical contents catch up, the block simply rebases.
                overlay.workspaces[index] = merged
                overlay.heldWorkspaceIDs.insert(workspaceID)
                if merged != canonical {
                    overlay.adoptedWorkspaceIDs.insert(workspaceID)
                }
                block.draft = merged
                // Re-captured from decoded authority bytes for the new digest (never this row).
                block.base = nil
                block.baseDigest = canonicalDigest
                block.phase = .saved
                retainedBlocks[workspaceID] = block
                captureRecoveryBackupBase(workspaceID: workspaceID, blockID: block.id)
            case let .conflict(tabIDs):
                overlay.workspaces[index] = draft
                overlay.heldWorkspaceIDs.insert(workspaceID)
                invalidateFullDocumentAdoption(workspaceID: workspaceID)
                block.draft = draft
                block.conflictingTabIDs = tabIDs
                block.reason = "conflicting_changes"
                retainedBlocks[workspaceID] = block
            }
        }
        // A workspace that left the catalog (explicit deletion) takes its block with it.
        if retainedBlocks != recoveryBackupBlocks {
            recoveryBackupBlocks = retainedBlocks
        }
        return overlay
    }

    /// After a merged draft is installed, it descends from the projected canonical contents:
    /// adopt that baseline and journal the merged draft as working state.
    private func adoptRecoveryBackupMerges(_ workspaceIDs: Set<UUID>) {
        for workspaceID in workspaceIDs {
            guard let revisions = domainWorkspaceRevisionsByID[workspaceID],
                  let digest = domainWorkspaceDigestsByID[workspaceID],
                  let merged = workspace(withID: workspaceID)
            else { continue }
            adoptFullDocumentBaseline(
                workspaceID: workspaceID,
                revisions: revisions,
                digest: digest,
                fileURL: domainWorkspaceFileURLsByID[workspaceID] ?? workspaceFileURL(for: merged)
            )
            Task { @MainActor [weak self] in
                self?.publishWorkingDocumentToDomainAuthority(merged)
            }
        }
    }

    /// One bounded save attempt for a blocked workspace. A conflicted draft is never saved: newer
    /// contents from another writer are not overwritten.
    @discardableResult
    func retryRecoveryBackupBlockedSave(workspaceID: UUID) async -> Bool {
        guard let block = recoveryBackupBlocks[workspaceID],
              !block.isConflicted,
              let index = workspaceIndex(for: workspaceID)
        else { return false }
        let result = await saveWorkspaceAsync(
            workspaceID: workspaceID,
            fileURL: workspaceFileURL(for: workspaces[index]),
            source: "recoveryBackupRetry",
            remainingRetryCount: 0
        )
        if case .success = result {
            return recoveryBackupBlocks[workspaceID] == nil
        }
        return false
    }

    #if DEBUG
        /// Awaited before the base capture reads the authority, so tests can order it.
        var recoveryBackupBaseCaptureGateForTesting: (@MainActor () async -> Void)?

        func recordRecoveryBackupBlockForTesting(
            workspaceID: UUID,
            draft: WorkspaceModel,
            stateVersion: Int,
            phase: WorkspaceRecoveryBackupBlock.Phase
        ) {
            recordRecoveryBackupBlock(
                workspaceID: workspaceID,
                draft: draft,
                stateVersion: stateVersion,
                reason: "injected",
                phase: phase
            )
        }

        func applyRecoveryBackupCommitForTesting(
            workspaceID: UUID,
            stateVersion: Int,
            committedPhase: WorkspaceRecoveryBackupBlock.Phase
        ) {
            clearRecoveryBackupBlock(workspaceID: workspaceID, durableStateVersion: stateVersion, committedPhase: committedPhase)
        }
    #endif

    /// Explicitly drops a blocked draft and reloads the authority's current contents.
    func discardRecoveryBlockedDraft(workspaceID: UUID) {
        guard recoveryBackupBlocks.removeValue(forKey: workspaceID) != nil else { return }
        invalidateFullDocumentAdoption(workspaceID: workspaceID)
        requestFullDocumentAdoption(workspaceID: workspaceID)
    }

    func reportDomainAuthorityIssue(_ outcome: DomainCommandOutcome, operation: String) {
        let workspaceID = outcome.workspace?.document.workspaceID
        if let workspace = outcome.workspace,
           let healthIssue = authorityIssue(
               workspaceID: workspaceID,
               operation: operation,
               health: workspace.health,
               diagnostic: outcome.diagnostic
           )
        {
            publishDomainAuthorityIssueIfChanged(healthIssue)
        } else {
            publishDomainAuthorityIssueIfChanged(DomainWorkspaceAuthorityIssue(
                workspaceID: workspaceID,
                operation: operation,
                kind: .commandFailure,
                diagnostic: outcome.diagnostic ?? outcome.disposition.rawValue
            ))
        }
        if let workspaceID,
           let workspace = workspace(withID: workspaceID)
        {
            workspaceSaveTracer.event(
                "workspaceSave.domain.rejected",
                metadata: workspaceSaveMetadata(for: workspace, source: .directUnknown),
                url: workspaceFileURL(for: workspace),
                extra: [
                    "operation": operation,
                    "disposition": outcome.disposition.rawValue,
                    "errorCode": outcome.errorCode?.rawValue ?? "none",
                    "authorityHealth": String(describing: outcome.workspace?.health ?? .removed),
                    "authorityReason": outcome.workspace?.health.reason ?? "none"
                ]
            )
        }
    }

    func reportDomainProjectionFailure(_ error: Error) {
        domainProjectionReportGeneration += 1
        publishDomainAuthorityIssueIfChanged(DomainWorkspaceAuthorityIssue(
            workspaceID: nil,
            operation: "projection",
            kind: .projectionFailure,
            diagnostic: error.localizedDescription
        ))
    }

    func reportDomainAuthorityFailure(
        _ error: Error,
        workspaceID: UUID?,
        operation: String
    ) {
        publishDomainAuthorityIssueIfChanged(DomainWorkspaceAuthorityIssue(
            workspaceID: workspaceID,
            operation: operation,
            kind: .commandFailure,
            diagnostic: error.localizedDescription
        ))
        Self.logger.error("Domain workspace authority \(operation, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
    }

    func reportWindowRestoreFailure(_ error: Error, workspaceID: UUID?) {
        guard !isPreparingForWindowClose else { return }
        reportDomainAuthorityFailure(error, workspaceID: workspaceID, operation: "window_restore")
        guard !isPreparingForWindowClose else { return }
        pendingWorkspaceSwitchBlockedNotice = WorkspaceSwitchBlockedNotice(message: error.localizedDescription)
    }

    func refreshDomainWorkspaceAuthority() async {
        guard let domainWorkspaceAuthorityClient else { return }
        let snapshot = await domainWorkspaceAuthorityClient.reloadExternalChanges()
        for workspace in snapshot.workspaces {
            let workspaceID = workspace.document.workspaceID
            applyDomainAuthorityBaseline(
                workspaceID: workspaceID,
                revisions: workspace.revisions,
                digest: workspace.document.contentDigest,
                health: workspace.health,
                catalogRevision: snapshot.catalogRevision
            )
            if currentDomainAuthorityIsWritableAndDecodable(workspace, workspaceID: workspaceID) {
                await retryRetainedAgentAdmissionRecoveriesAfterWritableAuthorityRefresh(
                    workspaceID: workspaceID
                )
            }
        }
        synchronizeDomainAuthorityIssueForActiveWorkspace(operation: "external_refresh")
    }

    func domainAuthorityAdmissionIssue(for workspaceID: UUID) async -> DomainWorkspaceAuthorityIssue? {
        guard let domainWorkspaceAuthorityClient else { return nil }
        guard let snapshot = await domainWorkspaceAuthorityClient.canonicalWorkspaceSnapshot(workspaceID) else {
            return authorityIssue(
                workspaceID: workspaceID,
                operation: "agent_admission",
                health: .removed
            )
        }
        applyDomainAuthorityBaseline(
            workspaceID: workspaceID,
            revisions: snapshot.revisions,
            digest: snapshot.document.contentDigest,
            health: snapshot.health,
            catalogRevision: domainWorkspaceCatalogRevision
        )
        if currentDomainAuthorityIsWritableAndDecodable(snapshot, workspaceID: workspaceID) {
            await retryRetainedAgentAdmissionRecoveriesAfterWritableAuthorityRefresh(
                workspaceID: workspaceID
            )
        }
        return authorityIssue(
            workspaceID: workspaceID,
            operation: "agent_admission",
            health: snapshot.health
        )
    }

    private func currentDomainAuthorityIsWritableAndDecodable(
        _ snapshot: DomainWorkspaceSnapshot,
        workspaceID: UUID
    ) -> Bool {
        guard snapshot.document.workspaceID == workspaceID,
              snapshot.health.acceptsMutations,
              let workspace = try? Self.decodeDomainWorkspaceProjection(
                  documentBytes: snapshot.document.documentBytes,
                  fileURL: snapshot.document.fileURL
              )
        else { return false }
        return workspace.id == workspaceID
    }

    /// The existing writable-authority admission check is the production trigger for a retained
    /// recovery. Eligibility follows the current canonical snapshot rather than the historical
    /// failure category; the recovery body rechecks health and exact identity before mutation.
    /// Undecodable current bytes therefore remain blocked without an overwrite, while a repaired
    /// document becomes eligible on the next existing authority, admission, or async-save refresh.
    private func retryRetainedAgentAdmissionRecoveriesAfterWritableAuthorityRefresh(
        workspaceID: UUID
    ) async {
        let recoveryIDs = retainedProvisionalAgentAdmissionRecoveryIDs(for: workspaceID)
            .sorted { $0.uuidString < $1.uuidString }
        for recoveryID in recoveryIDs {
            guard let state = retainedProvisionalAgentAdmissionRecoveryState(recoveryID: recoveryID),
                  case .blockedManual = state
            else { continue }
            _ = await retryRetainedProvisionalAgentAdmissionRecovery(recoveryID: recoveryID)
        }
    }

    fileprivate static func isSuccessfulDomainOutcome(_ outcome: DomainCommandOutcome) -> Bool {
        outcome.disposition == .applied
            || outcome.disposition == .unchanged
            || outcome.disposition == .deduplicated
    }

    private struct AuthorityIncompleteRestoreCandidate {
        let workspaceID: UUID
        let savedFileURL: URL
    }

    private enum SavedConsolidationMarkerStatus {
        case marked
        case unmarked
        case unreadable
    }

    private struct AuthorityIncompleteRestoreState {
        let workspace: WorkspaceModel
        let fileURL: URL
        let revisions: DomainRevisionState
        let contentDigest: String
        let health: DomainAuthorityHealth
        let catalogRevision: UInt64
    }

    private enum AuthorityConsolidatedRestoreClassification {
        case clear
        case unowned
        case retired
        case incomplete(AuthorityIncompleteRestoreState)
        case unavailable
        case stale
    }

    private func publishPendingConsolidatedRestoreIDs() {
        let pending = activeConsolidatedRestoreIDs
            .union(authorityIncompleteConsolidatedRestoreIDs)
        if pendingConsolidatedRestoreIDs != pending {
            pendingConsolidatedRestoreIDs = pending
        }
    }

    private func removeConsolidatedRestoreTracking(workspaceID: UUID) {
        cancelAuthorityRestoreClassification()
        activeConsolidatedRestoreIDs.remove(workspaceID)
        authorityIncompleteConsolidatedRestoreIDs.remove(workspaceID)
        publishPendingConsolidatedRestoreIDs()
    }

    private func authorityIncompleteRestoreCandidates(
        workspaces: [WorkspaceModel],
        fileURLsByWorkspaceID: [UUID: URL],
        revisionsByWorkspaceID: [UUID: DomainRevisionState]
    ) -> [AuthorityIncompleteRestoreCandidate] {
        workspaces.compactMap { workspace in
            guard workspace.consolidatedIntoWorkspaceID == nil,
                  revisionsByWorkspaceID[workspace.id]?.dirtyRevision != nil,
                  let fileURL = fileURLsByWorkspaceID[workspace.id]
            else { return nil }
            return AuthorityIncompleteRestoreCandidate(
                workspaceID: workspace.id,
                savedFileURL: fileURL
            )
        }
    }

    /// Reads the saved workspace document directly. The decode cache represents presentation
    /// state and may already contain the marker-cleared working document, so it cannot classify
    /// whether the separate saved phase completed.
    private nonisolated static func savedConsolidationMarkerStatus(
        for candidate: AuthorityIncompleteRestoreCandidate
    ) -> SavedConsolidationMarkerStatus {
        guard FileManager.default.fileExists(atPath: candidate.savedFileURL.path) else {
            return .unreadable
        }
        do {
            let data = try Data(contentsOf: candidate.savedFileURL)
            let saved = try JSONDecoder().decode(WorkspaceModel.self, from: data)
            guard saved.id == candidate.workspaceID else { return .unreadable }
            return saved.consolidatedIntoWorkspaceID == nil ? .unmarked : .marked
        } catch {
            return .unreadable
        }
    }

    private nonisolated static func authorityIncompleteRestoreIDs(
        from candidates: [AuthorityIncompleteRestoreCandidate]
    ) async -> Set<UUID> {
        await Task.detached(priority: .utility) {
            Set(candidates.compactMap { candidate in
                switch Self.savedConsolidationMarkerStatus(for: candidate) {
                case .marked, .unreadable:
                    candidate.workspaceID
                case .unmarked:
                    nil
                }
            })
        }.value
    }

    private func cancelAuthorityRestoreClassification() {
        authorityIncompleteRestoreClassificationTask?.cancel()
        authorityIncompleteRestoreClassificationTask = nil
        authorityRestoreClassificationAttemptID = nil
        authorityRestoreClassificationCoverage.pendingScopedAttemptID = nil
    }

    private func beginAuthorityRestoreClassification(publicationSequence: UInt64) -> UUID? {
        guard !isPreparingForWindowClose, !Task.isCancelled,
              publicationSequence >= lastDomainProjectionSequence,
              publicationSequence >= lastAuthorityRecoveryClassificationSequence
        else { return nil }
        cancelAuthorityRestoreClassification()
        let attemptID = UUID()
        authorityRestoreClassificationAttemptID = attemptID
        lastAuthorityRecoveryClassificationSequence = publicationSequence
        return attemptID
    }

    private func ownsAuthorityRestoreClassification(_ attemptID: UUID, publicationSequence: UInt64) -> Bool {
        authorityRestoreClassificationAttemptID == attemptID
            && !isPreparingForWindowClose && !Task.isCancelled
            && publicationSequence >= lastDomainProjectionSequence
            && publicationSequence >= lastAuthorityRecoveryClassificationSequence
    }

    private func completedAuthorityRestoreClassification(_ result: AuthorityRestoreClassificationResult) -> Bool {
        guard case let .completed(attemptID, publicationSequence) = result else { return false }
        return ownsAuthorityRestoreClassification(attemptID, publicationSequence: publicationSequence)
    }

    @discardableResult
    private func scheduleAuthorityIncompleteRestoreClassification(
        workspaces: [WorkspaceModel],
        fileURLsByWorkspaceID: [UUID: URL],
        revisionsByWorkspaceID: [UUID: DomainRevisionState],
        publicationSequence: UInt64,
        unavailableWorkspaceIDs: Set<UUID> = [],
        preservingCurrentCoverage: Bool = false
    ) -> Task<AuthorityRestoreClassificationResult, Never> {
        // Retry must not revoke unfinished scoped work or overwrite newer member evidence.
        guard !preservingCurrentCoverage || authorityRestoreClassificationCoverage.pendingScopedAttemptID == nil else {
            return Task { .superseded }
        }
        let protectedIDs = unavailableWorkspaceIDs.union(preservingCurrentCoverage ? authorityRestoreClassificationCoverage.protectedIDs : [])
        guard let attemptID = beginAuthorityRestoreClassification(publicationSequence: publicationSequence) else {
            return Task { .superseded }
        }
        authorityRestoreClassificationCoverage.protectedIDs = protectedIDs
        let candidates = authorityIncompleteRestoreCandidates(
            workspaces: workspaces.filter { !protectedIDs.contains($0.id) },
            fileURLsByWorkspaceID: fileURLsByWorkspaceID,
            revisionsByWorkspaceID: revisionsByWorkspaceID
        )
        let candidateIDs = Set(candidates.map(\.workspaceID))
        // Unknown is not saved-phase evidence. Genuine absence/non-candidacy still clears guards.
        authorityIncompleteConsolidatedRestoreIDs.formIntersection(candidateIDs.union(protectedIDs))
        publishPendingConsolidatedRestoreIDs()
        guard ownsAuthorityRestoreClassification(attemptID, publicationSequence: publicationSequence) else {
            return Task { .superseded }
        }
        guard !candidates.isEmpty else {
            return Task { .completed(attemptID: attemptID, publicationSequence: publicationSequence) }
        }

        let task = Task<AuthorityRestoreClassificationResult, Never> { @MainActor [weak self] in
            guard let self,
                  ownsAuthorityRestoreClassification(attemptID, publicationSequence: publicationSequence)
            else { return .superseded }
            #if DEBUG
                await beforeAuthorityRestoreSavedReadForTesting?(nil)
            #endif
            guard ownsAuthorityRestoreClassification(attemptID, publicationSequence: publicationSequence) else { return .superseded }
            let incompleteIDs = await Self.authorityIncompleteRestoreIDs(from: candidates)
            guard ownsAuthorityRestoreClassification(attemptID, publicationSequence: publicationSequence) else { return .superseded }
            // Consult live guards, never a pre-await capture. The attempt owns both membership and results.
            authorityIncompleteConsolidatedRestoreIDs = incompleteIDs.union(
                authorityIncompleteConsolidatedRestoreIDs.intersection(protectedIDs)
            )
            publishPendingConsolidatedRestoreIDs()
            guard ownsAuthorityRestoreClassification(attemptID, publicationSequence: publicationSequence) else { return .superseded }
            authorityIncompleteRestoreClassificationTask = nil
            return .completed(attemptID: attemptID, publicationSequence: publicationSequence)
        }
        authorityIncompleteRestoreClassificationTask = task
        return task
    }

    @discardableResult
    private func refreshAuthorityIncompleteRestoreClassification(
        workspaces: [WorkspaceModel],
        fileURLsByWorkspaceID: [UUID: URL],
        revisionsByWorkspaceID: [UUID: DomainRevisionState],
        publicationSequence: UInt64,
        unavailableWorkspaceIDs: Set<UUID>,
        preservingCurrentCoverage: Bool = false
    ) async -> AuthorityRestoreClassificationResult {
        // Cleanup/inventory supersede, then join, the same owner used by accepted projections.
        // A scoped attempt can revoke coverage of unrelated candidates: task termination alone
        // does not certify completion. Cleanup must require the still-current completion witness.
        let task = scheduleAuthorityIncompleteRestoreClassification(
            workspaces: workspaces, fileURLsByWorkspaceID: fileURLsByWorkspaceID,
            revisionsByWorkspaceID: revisionsByWorkspaceID, publicationSequence: publicationSequence,
            unavailableWorkspaceIDs: unavailableWorkspaceIDs, preservingCurrentCoverage: preservingCurrentCoverage
        )
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        return completedAuthorityRestoreClassification(result) ? result : .superseded
    }

    /// Revalidates one workspace's consolidated-restore state against the authority.
    ///
    /// Read only the target's authoritative document and recovery state. Catalog-wide bootstrap
    /// and reconciliation must not hold the window's only workspace switch.
    private func refreshAuthorityConsolidatedRestoreClassification(
        workspaceID: UUID
    ) async -> AuthorityConsolidatedRestoreClassification {
        guard let domainWorkspaceAuthorityClient else { return .clear }
        guard let target = workspace(withID: workspaceID) else { return .unavailable }
        let snapshot = await domainWorkspaceAuthorityClient.activationSnapshot(
            workspaceID: workspaceID,
            fileURL: workspaceFileURL(for: target)
        )
        // Even unknown scoped evidence supersedes an older bulk classifier. It cannot authorize
        // a saved-phase read, but must revoke that older attempt before preserving the live guard.
        guard let attemptID = beginAuthorityRestoreClassification(publicationSequence: snapshot.publicationSequence) else { return .stale }
        authorityRestoreClassificationCoverage.protectedIDs.insert(workspaceID)
        authorityRestoreClassificationCoverage.pendingScopedAttemptID = attemptID
        defer {
            if authorityRestoreClassificationCoverage.pendingScopedAttemptID == attemptID {
                authorityRestoreClassificationCoverage.pendingScopedAttemptID = nil
            }
        }
        guard let authoritative = snapshot.workspace else { return .unowned }
        guard let working = try? decodeDomainWorkspaceCatalogRecord(authoritative) else { return .unavailable }

        if working.consolidatedIntoWorkspaceID != nil {
            authorityIncompleteConsolidatedRestoreIDs.remove(workspaceID)
            publishPendingConsolidatedRestoreIDs()
            return .retired
        }
        guard authoritative.revisions.dirtyRevision != nil else {
            authorityIncompleteConsolidatedRestoreIDs.remove(workspaceID)
            publishPendingConsolidatedRestoreIDs()
            return .clear
        }

        let candidate = AuthorityIncompleteRestoreCandidate(
            workspaceID: workspaceID,
            savedFileURL: authoritative.document.fileURL
        )
        #if DEBUG
            await beforeAuthorityRestoreSavedReadForTesting?(workspaceID)
        #endif
        guard ownsAuthorityRestoreClassification(attemptID, publicationSequence: snapshot.publicationSequence) else { return .stale }
        let savedStatus = await Task.detached(priority: .utility) {
            Self.savedConsolidationMarkerStatus(for: candidate)
        }.value
        guard ownsAuthorityRestoreClassification(attemptID, publicationSequence: snapshot.publicationSequence) else { return .stale }
        switch savedStatus {
        case .marked:
            authorityIncompleteConsolidatedRestoreIDs.insert(workspaceID)
            publishPendingConsolidatedRestoreIDs()
            return .incomplete(AuthorityIncompleteRestoreState(
                workspace: working,
                fileURL: authoritative.document.fileURL,
                revisions: authoritative.revisions,
                contentDigest: authoritative.document.contentDigest,
                health: authoritative.health,
                catalogRevision: snapshot.catalogRevision
            ))
        case .unmarked:
            authorityIncompleteConsolidatedRestoreIDs.remove(workspaceID)
            publishPendingConsolidatedRestoreIDs()
            return .clear
        case .unreadable:
            authorityIncompleteConsolidatedRestoreIDs.insert(workspaceID)
            publishPendingConsolidatedRestoreIDs()
            return .unavailable
        }
    }

    /// Disk load may observe the older saved phase while authority already owns a newer working
    /// lifecycle transition. Authority-backed activation therefore proceeds only from a fresh,
    /// clear classification, followed by one final local projection check.
    private func canActivateWorkspaceAfterAuthorityCheck(workspaceID: UUID) async -> Bool {
        guard let target = workspace(withID: workspaceID) else { return false }
        // The empty system workspace is the window shell, not a saved project activation.
        // Its initialization must be independent of catalog migration and recovery.
        if target.isSystemWorkspace, target.repoPaths.isEmpty,
           target.consolidatedIntoWorkspaceID == nil,
           !pendingConsolidatedRestoreIDs.contains(workspaceID)
        {
            guard let client = domainWorkspaceAuthorityClient else { return true }
            guard let snapshot = try? await systemWorkspaceActivationSnapshot(for: target, using: client),
                  let metadata = snapshot.workspace?.document.metadata,
                  metadata.isSystemWorkspace, metadata.repoPaths.isEmpty, metadata.consolidatedIntoWorkspaceID == nil,
                  let current = workspace(withID: workspaceID)
            else { return false }
            return current.isSystemWorkspace && current.repoPaths.isEmpty
                && current.consolidatedIntoWorkspaceID == nil
                && !pendingConsolidatedRestoreIDs.contains(workspaceID)
                && !isPreparingForWindowClose
        }
        if domainWorkspaceAuthorityClient != nil, !target.isEphemeral {
            switch await refreshAuthorityConsolidatedRestoreClassification(workspaceID: workspaceID) {
            case .clear:
                break
            case .unowned:
                guard let creation = pendingPersistentWorkspaceCreationsByWorkspaceID[workspaceID] else {
                    return false
                }
                do {
                    let outcome = try await creation.join()
                    guard Self.isSuccessfulDomainOutcome(outcome) else { return false }
                } catch {
                    return false
                }
                guard case .clear = await refreshAuthorityConsolidatedRestoreClassification(
                    workspaceID: workspaceID
                ) else {
                    return false
                }
            case .retired, .incomplete(_), .unavailable, .stale:
                return false
            }
        }
        guard let current = workspace(withID: workspaceID) else { return false }
        return current.consolidatedIntoWorkspaceID == nil
            && !pendingConsolidatedRestoreIDs.contains(workspaceID)
    }

    private func isOlderDomainRevision(_ revision: DomainRevisionState, workspaceID: UUID) -> Bool {
        guard let current = domainWorkspaceRevisionsByID[workspaceID] else { return false }
        return revision.workingRevision < current.workingRevision || revision.savedRevision < current.savedRevision
    }

    private func applyDomainMetadataSnapshot(
        revisions: [UUID: DomainRevisionState], digests: [UUID: String], health: [UUID: DomainAuthorityHealth], catalogRevision: UInt64,
        retainingWorkspaceIDs: Set<UUID> = []
    ) {
        for id in domainWorkspaceRevisionsByID.keys where revisions[id] == nil && !retainingWorkspaceIDs.contains(id) {
            domainWorkspaceRevisionsByID.removeValue(forKey: id)
            domainWorkspaceDigestsByID.removeValue(forKey: id)
            observeDomainWorkspaceHealth(nil, workspaceID: id)
            invalidateFullDocumentAdoption(workspaceID: id)
            forgetWorkingPublicationTracking(workspaceID: id)
        }
        for (id, revision) in revisions where !isOlderDomainRevision(revision, workspaceID: id) {
            preserveSameDocumentWriteBaseline(workspaceID: id, revisions: revision, digest: digests[id])
            domainWorkspaceRevisionsByID[id] = revision
            domainWorkspaceDigestsByID[id] = digests[id]
            observeDomainWorkspaceHealth(health[id], workspaceID: id)
        }
        domainWorkspaceCatalogRevision = max(domainWorkspaceCatalogRevision, catalogRevision)
    }

    // MARK: Accepted catalog application (#1142)

    /// Last accepted reconciliation (full or metadata); zero means none. This is internal membership
    /// evidence for caches and metadata eligibility, never chooser readiness by itself.
    private(set) var domainCatalogReconciliationGeneration: UInt64 = 0
    private var acceptedCatalogMembership: (available: Set<UUID>, unavailable: Set<UUID>)?
    private var catalogApplicationDepth = 0
    private var hasAcceptedCompleteChooserCatalog = false
    /// Incomplete accepted row sets (last-complete when available) receive only local deltas.
    private var chooserRetainsLastCompleteRows = false

    private var chooserOpeningCheck: (
        id: UUID, targets: Set<WorkspaceOpeningAvailability.Target>, task: Task<Void, Never>
    )?

    /// Set by unaccepted bulk replacement or an uncertain save; only an accepted complete full
    /// reconciliation clears it, so metadata/self-echo cannot certify unresolved retained state.
    private(set) var requiresFullCatalogReconciliation = false

    /// Initialization can finish after only the System Default point read. Restoring a saved
    /// identity needs accepted catalog membership, never the constructor's legacy disk index.
    /// Legacy managers have no separate authority catalog to await.
    var hasAcceptedDomainCatalogForRestoration: Bool {
        domainWorkspaceAuthorityClient == nil
            || (domainCatalogReconciliationGeneration > 0 && !requiresFullCatalogReconciliation)
    }

    /// Retained unavailable rows and consolidated recovery copies are not restore targets.
    /// Authority-backed System workspaces need the same accepted membership as other saved IDs.
    func isWorkspaceAvailableForWindowRestoration(_ workspaceID: UUID) -> Bool {
        guard let workspace = workspace(withID: workspaceID), !workspace.isEphemeral,
              workspace.consolidatedIntoWorkspaceID == nil,
              !pendingConsolidatedRestoreIDs.contains(workspaceID)
        else { return false }
        guard domainWorkspaceAuthorityClient != nil else { return true }
        guard hasAcceptedDomainCatalogForRestoration, let membership = acceptedCatalogMembership else { return false }
        return membership.available.contains(workspaceID) && !membership.unavailable.contains(workspaceID)
    }

    /// The only production boundary that may establish accepted catalog membership. Validates the
    /// whole catalog before reconciling decoded models and last-known unavailable members.
    @discardableResult
    func applyDomainWorkspaceCatalog(
        _ snapshot: DomainWorkspaceCatalogSnapshot,
        projection: DomainCatalogProjection,
        preferredActiveWorkspaceID: UUID?,
        rootMapPolicy: DomainCatalogRootMapPolicy,
        attempt: DomainCatalogAttempt? = nil
    ) -> DomainCatalogApplicationResult {
        let attempt = attempt ?? beginDomainCatalogAttempt()
        if let rejection = catalogAdmissionRejection(snapshot, projection: projection, attempt: attempt) {
            if case let .invalidCatalog(reason) = rejection {
                reportDomainCatalogFailure(
                    reason == "not_bootstrapped" ? .notBootstrapped : .modelProjection(reason),
                    snapshot: snapshot, attempt: attempt
                )
            }
            return .rejected(rejection)
        }
        let records = snapshot.workspaces
        func map<Value>(_ value: (DomainWorkspaceSnapshot) -> Value) -> [UUID: Value] {
            Dictionary(uniqueKeysWithValues: records.map { ($0.document.workspaceID, value($0)) })
        }
        let revisions = map(\.revisions)
        let digests = map(\.document.contentDigest)
        let health = map(\.health)
        catalogApplicationDepth += 1
        defer { catalogApplicationDepth -= 1 }
        let kind: DomainCatalogApplicationReceipt.Kind
        let applied: Bool
        switch projection {
        case let .full(models):
            kind = .full
            applied = applyDomainWorkspaceProjection(
                models,
                canonicalRepoPathsByWorkspaceID: rootMapPolicy == .snapshotMetadata ? map(\.document.metadata.repoPaths) : nil,
                fileURLsByWorkspaceID: map(\.document.fileURL),
                revisionsByWorkspaceID: revisions, digestsByWorkspaceID: digests, healthByWorkspaceID: health,
                catalogRevision: snapshot.catalogRevision, preferredActiveWorkspaceID: preferredActiveWorkspaceID,
                publicationSequence: snapshot.publicationSequence,
                unavailableWorkspaceIDs: snapshot.unavailableWorkspaceIDs
            )
        case .metadata:
            kind = .metadata
            applied = applyDomainAuthorityMetadataProjection(
                revisionsByWorkspaceID: revisions, digestsByWorkspaceID: digests, healthByWorkspaceID: health,
                catalogRevision: snapshot.catalogRevision, publicationSequence: snapshot.publicationSequence,
                canonicalSystemWorkspaceIDs: Set(records.compactMap { record in
                    record.document.metadata.isSystemWorkspace && !record.document.metadata.isEphemeral
                        ? record.document.workspaceID : nil
                }),
                unavailableWorkspaceIDs: snapshot.unavailableWorkspaceIDs
            )
        }
        guard applied else { return .rejected(.stalePublication) }
        // Synchronous reconciliation subscribers may close, cancel, or resolve a newer attempt.
        if let rejection = catalogReadRejection(snapshot, attempt: attempt) { return .rejected(rejection) }
        let completeness = catalogCompleteness(of: snapshot)
        // Scoped clearance: only the failure/issue that existed when this attempt began, never a newer
        // report with the same kind or payload. Command and record-health issues keep their owners.
        let current = workspaceChooserPresentation.failure
        let resolvesCurrent = current.map { failure in
            attempt.failureWitness == .init(id: failure.id, reportVersion: failure.reportVersion)
                && snapshot.publicationSequence >= failure.publicationSequence
                && snapshot.catalogRevision >= failure.catalogRevision
        } ?? true
        let issueWitness = currentProjectionIssueWitness
        // Full clears the projection issue that existed when the attempt began; metadata clears only
        // the issue owned by the chooser failure it resolves.
        let clearsProjectionIssue = switch kind {
        case .full: attempt.projectionIssueWitness == issueWitness
        case .metadata: resolvesCurrent && current?.legacyIssue == issueWitness
        }
        if issueWitness != nil, clearsProjectionIssue {
            publishDomainAuthorityIssueIfChanged(nil)
        }
        // Credit only after every synchronous reconciliation/issue subscriber returned with ownership intact.
        if let rejection = catalogReadRejection(snapshot, attempt: attempt) { return .rejected(rejection) }
        if kind == .full {
            // Production callers supply freshly decoded canonical records, or bridge cache rows
            // whose per-document witness was checked. Lifecycle/root overlays are owned descendants.
            for record in records {
                adoptFullDocumentBaseline(
                    workspaceID: record.document.workspaceID, revisions: record.revisions,
                    digest: record.document.contentDigest, fileURL: record.document.fileURL
                )
            }
        }
        domainCatalogReconciliationGeneration += 1
        acceptedCatalogMembership = (Set(digests.keys), snapshot.unavailableWorkspaceIDs)
        lastResolvedDomainCatalogAttempt = (snapshot.publicationSequence, attempt.generation)
        lastAcceptedDomainCatalog = (snapshot.publicationSequence, snapshot.catalogRevision)
        if kind == .full, completeness == .complete { requiresFullCatalogReconciliation = false }
        publishAcceptedChooserCatalog(
            stamp: .init(
                publicationSequence: snapshot.publicationSequence, catalogRevision: snapshot.catalogRevision,
                reconciliationGeneration: domainCatalogReconciliationGeneration, isComplete: completeness == .complete
            ),
            refreshFailure: resolvesCurrent ? completeness.failure : current,
            unavailableWorkspaceIDs: snapshot.unavailableWorkspaceIDs
        )
        return .accepted(.init(
            kind: kind, publicationSequence: snapshot.publicationSequence, catalogRevision: snapshot.catalogRevision,
            reconciliationGeneration: domainCatalogReconciliationGeneration, completeness: completeness
        ))
    }

    /// One coherent value after the whole reconciliation returned. Before any complete baseline the
    /// accepted available rows are shown with their warning; afterwards the last complete list stays.
    private func publishAcceptedChooserCatalog(
        stamp: WorkspaceChooserAcceptanceStamp,
        refreshFailure: WorkspaceChooserFailure?,
        unavailableWorkspaceIDs: Set<UUID>
    ) {
        // Retained models are not newly decoded rows. Before a complete chooser baseline,
        // show only available members; afterwards the existing last-complete policy owns rows.
        let accepted = WorkspaceChooserCatalog(
            workspaces: workspaces.filter { !unavailableWorkspaceIDs.contains($0.id) }, source: .authority(stamp)
        )
        let refresh = refreshFailure.map(WorkspaceChooserRefresh.failed) ?? .current
        if stamp.isComplete {
            hasAcceptedCompleteChooserCatalog = true
            chooserRetainsLastCompleteRows = false
            publishChooserRows(accepted, refresh: refresh)
        } else if hasAcceptedCompleteChooserCatalog, case let .ready(retained, _) = workspaceChooserPresentation {
            chooserRetainsLastCompleteRows = true
            // An incomplete read can retain a known member whose document could not be read.
            // An absent member of that same accepted catalog has no opening target.
            let knownIDs = Set(accepted.workspaces.map(\.id)).union(unavailableWorkspaceIDs)
            var qualified = retained
            qualified.workspaces.removeAll { !knownIDs.contains($0.id) }
            publishChooserRows(qualified, refresh: refresh)
        } else {
            chooserRetainsLastCompleteRows = true
            publishChooserRows(accepted, refresh: refresh)
        }
    }

    /// Admitted local mutations update a ready chooser without an authority echo. Loading/failure are
    /// never promoted, accepted reconciliation publishes itself, and an unaccepted import waits.
    private func refreshChooserRowsAfterLocalMutation(from oldValue: [WorkspaceModel]) {
        guard catalogApplicationDepth == 0, !isPreparingForWindowClose, !requiresFullCatalogReconciliation,
              case .ready(var catalog, let refresh) = workspaceChooserPresentation
        else { return }
        if chooserRetainsLastCompleteRows {
            catalog.applyLocalDelta(from: oldValue, to: workspaces)
        } else {
            catalog.workspaces = workspaces
        }
        publishChooserRows(catalog, refresh: refresh)
    }

    private func openingTarget(for workspace: WorkspaceModel, checkingDocument: Bool = false) -> WorkspaceOpeningAvailability.Target {
        .init(
            folders: workspace.isSystemWorkspace ? [] : workspace.repoPaths,
            document: checkingDocument && !workspace.isEphemeral ? domainWorkspaceFileURLsByID[workspace.id] : nil
        )
    }

    private func publishChooserRows(_ rows: WorkspaceChooserCatalog, refresh: WorkspaceChooserRefresh) {
        var catalog = rows
        let members = Set(catalog.workspaces.map(\.id))
        catalog.unavailableDocuments = members.filter { id in
            acceptedCatalogMembership?.unavailable.contains(id) == true
                || domainWorkspaceHealthByID[id]?.acceptsMutations == false
        }
        catalog.openingTargets = Dictionary(
            catalog.workspaces.compactMap { workspace in
                let target = openingTarget(for: workspace)
                return target.requiresFolder ? (workspace.id, target) : nil
            },
            uniquingKeysWith: { _, newest in newest }
        )
        if case let .ready(previous, _) = workspaceChooserPresentation {
            let currentTargets = Set(catalog.openingTargets.values)
            catalog.openingEvidence = previous.openingEvidence.filter { currentTargets.contains($0.key) }
        }
        workspaceChooserPresentation = .ready(catalog, refresh: refresh)
        refreshWorkspaceOpeningAvailability(recheck: false)
    }

    /// Revalidate on entry and focus. Metadata-only catalog updates reuse matching path evidence.
    func refreshWorkspaceOpeningAvailability(recheck: Bool = true) {
        guard !isPreparingForWindowClose,
              case let .ready(catalog, _) = workspaceChooserPresentation else { return }
        let targets = Set(catalog.openingTargets.values)
        if chooserOpeningCheck?.targets == targets { return }
        if let previous = chooserOpeningCheck {
            chooserOpeningCheck = nil
            previous.task.cancel()
        }
        guard !targets.isEmpty, recheck || targets.contains(where: { catalog.openingEvidence[$0] == nil }) else { return }
        let id = UUID()
        let task = Task { [weak self] in
            let evidence = try? await WorkspaceOpeningAvailability.inspect(targets)
            guard let self, chooserOpeningCheck?.id == id else { return }
            chooserOpeningCheck = nil
            guard !isPreparingForWindowClose, let evidence,
                  case .ready(var current, let refresh) = workspaceChooserPresentation
            else { return }
            current.openingEvidence.merge(evidence) { _, latest in latest }
            workspaceChooserPresentation = .ready(current, refresh: refresh)
        }
        chooserOpeningCheck = (id, targets, task)
    }

    #if DEBUG
        func awaitWorkspaceOpeningAvailabilityForTesting() async {
            await chooserOpeningCheck?.task.value
        }
    #endif

    /// Read admission precedes decoding and ordinary failure reporting; exhaustion is reported separately.
    func catalogReadRejection(_ snapshot: DomainWorkspaceCatalogSnapshot, attempt: DomainCatalogAttempt) -> DomainCatalogRejection? {
        if isPreparingForWindowClose { return .closing }
        if Task.isCancelled { return .cancelled }
        if snapshot.publicationSequence < lastDomainProjectionSequence { return .stalePublication }
        if snapshot.catalogRevision < domainWorkspaceCatalogRevision { return .staleCatalogRevision }
        if !isOrderedAfterResolvedCatalogAttempt(snapshot.publicationSequence, attempt) { return .superseded }
        // A point read can learn a health-only transition without advancing any revision or
        // publication floor. Fence the entire read/preparation attempt, including metadata and
        // covering handoffs. A later attempt may read a legitimate recovery; merely disagreeing
        // with health known before its read is not evidence that its snapshot is stale.
        if snapshot.workspaces.contains(where: { record in
            hasNewerConflictingDomainHealth(
                workspaceID: record.document.workspaceID, health: record.health,
                since: attempt.authorityHealthGeneration
            )
        }) {
            return .superseded
        }
        return nil
    }

    private func catalogAdmissionRejection(
        _ snapshot: DomainWorkspaceCatalogSnapshot,
        projection: DomainCatalogProjection,
        attempt: DomainCatalogAttempt
    ) -> DomainCatalogRejection? {
        if let rejection = catalogReadRejection(snapshot, attempt: attempt) { return rejection }
        guard snapshot.isBootstrapped else { return .invalidCatalog("not_bootstrapped") }
        // Competing complete-catalog transactions are never partially accepted; callers refetch.
        if catalogApplicationDepth > 0 { return .reentrant }
        let recordIDs = snapshot.workspaces.map(\.document.workspaceID)
        let membership = Set(recordIDs)
        guard membership.count == recordIDs.count else { return .invalidCatalog("duplicate_record_id") }
        switch projection {
        case let .full(models):
            let modelIDs = models.map(\.id)
            guard modelIDs.count == recordIDs.count, Set(modelIDs) == membership else {
                return .invalidCatalog("model_set_mismatch")
            }
        case let .metadata(baselineGeneration):
            guard domainCatalogReconciliationGeneration > 0,
                  baselineGeneration == domainCatalogReconciliationGeneration,
                  !requiresFullCatalogReconciliation,
                  acceptedCatalogMembership?.available == membership,
                  acceptedCatalogMembership?.unavailable == snapshot.unavailableWorkspaceIDs
            else { return .fullProjectionRequired }
        }
        return nil
    }

    /// Bulk replacement with models the authority never supplied (backup import). In authority mode
    /// the chooser keeps its accepted value, and metadata/self-echo cannot vouch for this baseline,
    /// until an accepted complete full reconciliation; no accepted generation is fabricated.
    func replaceWorkspacesFromUnacceptedImport(_ imported: [WorkspaceModel]) {
        if domainWorkspaceAuthorityClient != nil { requiresFullCatalogReconciliation = true }
        workspaces = imported
        // One refresh through the Bridge's owned task; failure uses the normal warning/Retry path.
        if requiresFullCatalogReconciliation { domainCatalogRefreshRequest?(false) }
    }

    /// Shared identity-checked record decode for catalog projection and scoped restore classification.
    func decodeDomainWorkspaceCatalogRecord(_ record: DomainWorkspaceSnapshot) throws -> WorkspaceModel {
        try checkDomainWorkspaceCatalogRecordDecoding(record)
        return try Self.decodeDomainWorkspaceCatalogRecordBytes(record)
    }

    /// Fault injection stays on the manager's actor; immutable bytes are decoded separately.
    func checkDomainWorkspaceCatalogRecordDecoding(_ record: DomainWorkspaceSnapshot) throws {
        #if DEBUG
            if let error = catalogRecordDecodeFailureForTesting?(record.document.workspaceID) { throw error }
        #endif
    }

    nonisolated static func decodeDomainWorkspaceCatalogRecordBytes(_ record: DomainWorkspaceSnapshot) throws -> WorkspaceModel {
        let model = try Self.decodeDomainWorkspaceProjection(
            documentBytes: record.document.documentBytes,
            fileURL: record.document.fileURL
        )
        guard model.id == record.document.workspaceID else {
            throw NSError(domain: "WorkspaceChooserCatalog", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Decoded workspace identity does not match authoritative record identity."
            ])
        }
        return model
    }

    /// Local provenance observed across CPU preparation. Even an equal-value setter or a point
    /// adoption can require a new cache reuse plan without invalidating decoded canonical bytes.
    struct CatalogPreparationWitness: Equatable {
        let publicationSerial: UInt64
        let reconciliationGeneration: UInt64
        let requiresFullReconciliation: Bool
        let adoptionGenerations: [UUID: UInt64]
        let stateVersions: [UUID: Int]
        let revisions: [UUID: DomainRevisionState]
        let digests: [UUID: String]
        let health: [UUID: DomainAuthorityHealth]
    }

    var catalogPreparationWitness: CatalogPreparationWitness {
        CatalogPreparationWitness(
            publicationSerial: workspacePublicationSerial,
            reconciliationGeneration: domainCatalogReconciliationGeneration,
            requiresFullReconciliation: requiresFullCatalogReconciliation,
            adoptionGenerations: fullDocumentAdoptionGenerations,
            stateVersions: stateVersionByWorkspaceID,
            revisions: domainWorkspaceRevisionsByID,
            digests: domainWorkspaceDigestsByID,
            health: domainWorkspaceHealthByID
        )
    }

    #if DEBUG
        private var catalogRecordDecodeFailureForTesting: ((UUID) -> Error?)?
        var beforeAuthorityRestoreSavedReadForTesting: ((UUID?) async -> Void)?

        /// Injects a decode error for selected records on every catalog decode path of this manager.
        func setCatalogRecordDecodeFailureForTesting(_ failure: ((UUID) -> Error?)?) {
            catalogRecordDecodeFailureForTesting = failure
        }

        func awaitWorkspaceReloadForTesting() async {
            await reloadWorkspacesTask?.value
        }

        func awaitAuthorityIncompleteRestoreClassificationForTesting() async {
            _ = await authorityIncompleteRestoreClassificationTask?.value
        }
    #endif

    /// An accepted reconciliation, not chooser health, proves the one-record baseline. A healthy
    /// projected member can echo while other members or a refresh are unavailable; this never clears
    /// their warnings or certifies catalog completeness. Import/uncertain-save fences still require
    /// full reconciliation, and the Bridge separately validates event origin and canonical health.
    func admitsDomainSelfEcho(baselineGeneration: UInt64) -> Bool {
        guard !isPreparingForWindowClose,
              baselineGeneration > 0,
              baselineGeneration == domainCatalogReconciliationGeneration,
              !requiresFullCatalogReconciliation,
              case let .ready(catalog, _) = workspaceChooserPresentation,
              case .authority = catalog.source
        else { return false }
        return true
    }

    /// Accepts a self-echo's one-record baseline; never certifies or replaces catalog membership.
    /// The health generation belongs to the canonical read's start, before its await.
    func acceptDomainAuthoritySelfEchoBaseline(
        workspaceID: UUID,
        revisions: DomainRevisionState,
        digest: String,
        health: DomainAuthorityHealth,
        catalogRevision: UInt64,
        publicationSequence: UInt64,
        baselineGeneration: UInt64,
        authorityHealthGeneration: UInt64,
        operationID: UUID?,
        eventRevisions: DomainRevisionState?
    ) -> Bool {
        guard let eventRevisions,
              eventRevisions.workingRevision == revisions.workingRevision,
              hasAdoptedFullDocumentBaseline(workspaceID: workspaceID, contentDigest: digest)
              || pendingFullDocumentWriteMatches(
                  operationID: operationID,
                  workspaceID: workspaceID,
                  workingRevision: revisions.workingRevision,
                  digest: digest
              ),
              admitsDomainSelfEcho(baselineGeneration: baselineGeneration),
              !Task.isCancelled,
              publicationSequence >= lastDomainProjectionSequence,
              catalogRevision >= domainWorkspaceCatalogRevision,
              !isOlderDomainRevision(revisions, workspaceID: workspaceID),
              !hasNewerConflictingDomainHealth(
                  workspaceID: workspaceID, health: health, since: authorityHealthGeneration
              )
        else { return false }
        applyDomainAuthorityBaseline(
            workspaceID: workspaceID, revisions: revisions, digest: digest, health: health,
            catalogRevision: catalogRevision
        )
        if let operationID, let pending = pendingFullDocumentWrites[operationID],
           pendingFullDocumentWriteMatches(
               operationID: operationID,
               workspaceID: workspaceID,
               workingRevision: revisions.workingRevision,
               digest: digest
           )
        {
            adoptFullDocumentBaseline(workspaceID: workspaceID, revisions: revisions, digest: digest, fileURL: pending.baseline.fileURL)
            acknowledgeComposeTabEdits(pending)
        }
        lastDomainProjectionSequence = publicationSequence
        return true
    }

    /// Aggregate health and member availability, evaluated after reconciliation was admitted.
    private func catalogCompleteness(
        of snapshot: DomainWorkspaceCatalogSnapshot
    ) -> DomainCatalogCompleteness {
        let kind: WorkspaceChooserFailure.Kind
        if snapshot.health != .writable {
            kind = .authorityUnavailable(snapshot.health)
        } else if !snapshot.unavailableWorkspaceIDs.isEmpty {
            kind = .unavailableMembers(snapshot.unavailableWorkspaceIDs)
        } else {
            return .complete
        }
        return .incomplete(makeChooserFailure(kind, snapshot: snapshot, legacyIssue: nil))
    }

    // MARK: Catalog failure identity (#1142)

    private var domainCatalogAttemptGeneration: UInt64 = 0
    private var domainCatalogFailureReportVersion: UInt64 = 0
    /// Latest resolved (accepted or reported) attempt and latest accepted catalog, for ordering/coverage.
    private var lastResolvedDomainCatalogAttempt: (sequence: UInt64, generation: UInt64) = (0, 0)
    private var lastAcceptedDomainCatalog: (sequence: UInt64, catalogRevision: UInt64)?
    /// Advances on every `reportDomainProjectionFailure`, even when the publisher deduplicates content.
    private var domainProjectionReportGeneration: UInt64 = 0

    /// Captured before an attempt's first await; see `DomainCatalogAttempt`.
    func beginDomainCatalogAttempt() -> DomainCatalogAttempt {
        domainCatalogAttemptGeneration += 1
        return DomainCatalogAttempt(
            generation: domainCatalogAttemptGeneration,
            failureWitness: workspaceChooserPresentation.failure.map { .init(id: $0.id, reportVersion: $0.reportVersion) },
            projectionIssueWitness: currentProjectionIssueWitness,
            authorityHealthGeneration: domainAuthorityHealthGeneration
        )
    }

    /// Sequence first, then attempt generation: a late same-sequence attempt never replaces a newer one.
    private func isOrderedAfterResolvedCatalogAttempt(_ sequence: UInt64, _ attempt: DomainCatalogAttempt) -> Bool {
        let last = lastResolvedDomainCatalogAttempt
        return sequence > last.sequence || (sequence == last.sequence && attempt.generation >= last.generation)
    }

    /// Whether an accepted reconciliation already covers this snapshot, so a rejected attempt needs no
    /// refetch or failure.
    func coversDomainCatalog(_ snapshot: DomainWorkspaceCatalogSnapshot) -> Bool {
        guard let accepted = lastAcceptedDomainCatalog else { return false }
        return accepted.sequence >= snapshot.publicationSequence && accepted.catalogRevision >= snapshot.catalogRevision
    }

    private var currentProjectionIssueWitness: DomainProjectionIssueWitness? {
        guard let issue = domainWorkspaceAuthorityIssue, issue.kind == .projectionFailure else { return nil }
        return DomainProjectionIssueWitness(issueID: issue.id, reportGeneration: domainProjectionReportGeneration)
    }

    /// Reports a rejected catalog attempt: no rows before any accepted catalog, otherwise the accepted
    /// rows are retained with a warning. Also publishes the legacy projection issue and records the
    /// actual (possibly deduplicated) issue it produced.
    @discardableResult
    func reportDomainCatalogFailure(
        _ kind: WorkspaceChooserFailure.Kind,
        error: Error? = nil,
        snapshot: DomainWorkspaceCatalogSnapshot?,
        attempt: DomainCatalogAttempt
    ) -> Bool {
        let sequence = snapshot?.publicationSequence ?? lastDomainProjectionSequence
        if kind != .catalogChangedDuringRefresh, let snapshot,
           catalogReadRejection(snapshot, attempt: attempt) != nil { return false }
        guard !isPreparingForWindowClose, !Task.isCancelled,
              isOrderedAfterResolvedCatalogAttempt(sequence, attempt)
        else { return false }
        lastResolvedDomainCatalogAttempt = (sequence, attempt.generation)
        reportDomainProjectionFailure(error ?? NSError(
            domain: "WorkspaceChooserCatalog",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Runtime workspace catalog could not be applied (\(kind))."]
        ))
        // Legacy issue emission can synchronously close, cancel, or resolve a newer attempt.
        guard !isPreparingForWindowClose, !Task.isCancelled,
              isOrderedAfterResolvedCatalogAttempt(sequence, attempt)
        else { return false }
        setChooserFailure(makeChooserFailure(
            kind, snapshot: snapshot, legacyIssue: currentProjectionIssueWitness
        ))
        return true
    }

    /// Equivalent causes keep their ID; every report gets a new version and an idle recovery.
    private func makeChooserFailure(
        _ kind: WorkspaceChooserFailure.Kind,
        snapshot: DomainWorkspaceCatalogSnapshot?,
        legacyIssue: DomainProjectionIssueWitness?
    ) -> WorkspaceChooserFailure {
        domainCatalogFailureReportVersion += 1
        let current = workspaceChooserPresentation.failure
        return WorkspaceChooserFailure(
            id: current.flatMap { $0.kind == kind ? $0.id : nil } ?? UUID(),
            kind: kind,
            publicationSequence: snapshot?.publicationSequence ?? lastDomainProjectionSequence,
            catalogRevision: snapshot?.catalogRevision ?? domainWorkspaceCatalogRevision,
            reportVersion: domainCatalogFailureReportVersion,
            legacyIssue: legacyIssue
        )
    }

    /// Marks the current failure retrying under the Bridge's refresh ID; false when nothing to retry.
    @discardableResult
    func beginWorkspaceChooserRetry(_ refreshID: UUID) -> Bool {
        guard !isPreparingForWindowClose, var failure = workspaceChooserPresentation.failure else { return false }
        if failure.recovery != .retrying(refreshID) {
            failure.recovery = .retrying(refreshID)
            setChooserFailure(failure)
        }
        return true
    }

    /// A finished or cancelled refresh returns its still-current retrying failure to idle, rows unchanged.
    func finishWorkspaceChooserRetry(_ refreshID: UUID) {
        guard !isPreparingForWindowClose, var failure = workspaceChooserPresentation.failure,
              failure.recovery == .retrying(refreshID)
        else { return }
        failure.recovery = .idle
        setChooserFailure(failure)
    }

    private func setChooserFailure(_ failure: WorkspaceChooserFailure) {
        switch workspaceChooserPresentation {
        case .loading, .failed: workspaceChooserPresentation = .failed(failure)
        case let .ready(catalog, _): workspaceChooserPresentation = .ready(catalog, refresh: .failed(failure))
        }
    }

    /// Low-level reconciliation; returns whether it applied. Calling it directly never establishes
    /// chooser readiness: production catalog callers use `applyDomainWorkspaceCatalog`.
    @discardableResult
    func applyDomainWorkspaceProjection(
        _ projectedWorkspaces: [WorkspaceModel],
        canonicalRepoPathsByWorkspaceID: [UUID: [String]]? = nil,
        fileURLsByWorkspaceID: [UUID: URL],
        revisionsByWorkspaceID: [UUID: DomainRevisionState],
        digestsByWorkspaceID: [UUID: String],
        healthByWorkspaceID: [UUID: DomainAuthorityHealth],
        catalogRevision: UInt64,
        preferredActiveWorkspaceID: UUID?,
        publicationSequence: UInt64,
        unavailableWorkspaceIDs: Set<UUID> = []
    ) -> Bool {
        guard admitsDomainProjection(publicationSequence: publicationSequence, catalogRevision: catalogRevision) else {
            return false
        }
        lastDomainProjectionSequence = publicationSequence
        let persistedProjection = projectedWorkspaces.filter { !$0.isEphemeral }
        let decodedWorkspaceIDs = Set(persistedProjection.map(\.id))
        // Unavailable means authority still owns the member, not that it was removed. Retain
        // only a previously accepted model or an already-decoded established active model
        // (including restored selection), not other startup disk rows. Retained values must
        // not become fresh canonical/repair evidence.
        let retainedWorkspaces = workspaces.filter { workspace in
            !workspace.isEphemeral
                && unavailableWorkspaceIDs.contains(workspace.id)
                && !decodedWorkspaceIDs.contains(workspace.id)
                && (
                    domainWorkspaceRevisionsByID[workspace.id] != nil
                        || (hasEstablishedWorkspaceSelection && activeWorkspaceID == workspace.id)
                )
        }
        let retainedWorkspaceIDs = Set(retainedWorkspaces.map(\.id))
        let persistedWorkspaceIDs = decodedWorkspaceIDs.union(retainedWorkspaceIDs)
        // Canonical System evidence comes from the incoming persisted projection, before any
        // local ephemeral/creation/session reconciliation can append records.
        let canonicalSystemWorkspaceIDs = Set(persistedProjection.filter(\.isSystemWorkspace).map(\.id))
        let previousCanonicalManifests = canonicalRootStateByWorkspaceID.mapValues(\.manifest)
        let staleWorkspaceIDs = Set(revisionsByWorkspaceID.compactMap { id, revision in
            isOlderDomainRevision(revision, workspaceID: id) ? id : nil
        })
        var repairBaselines: [UUID: AgentSessionLifecycleAuthority.ProjectionRepairBaseline] = [:]
        for workspaceID in decodedWorkspaceIDs where !staleWorkspaceIDs.contains(workspaceID) {
            if let revision = revisionsByWorkspaceID[workspaceID], let digest = digestsByWorkspaceID[workspaceID] {
                repairBaselines[workspaceID] = .working(revision: revision.workingRevision, digest: digest)
            }
        }
        for workspace in workspaces where !workspace.isEphemeral && !persistedWorkspaceIDs.contains(workspace.id) {
            // A failed decode or a still-publishing creation is not canonical absence.
            if !unavailableWorkspaceIDs.contains(workspace.id),
               revisionsByWorkspaceID[workspace.id] == nil, digestsByWorkspaceID[workspace.id] == nil,
               workspaceCreationTasksByID[workspace.id] == nil,
               pendingPersistentWorkspaceCreationsByWorkspaceID[workspace.id] == nil,
               systemWorkspaceCreationWaiters[workspace.id] == nil
            {
                repairBaselines[workspace.id] = .absent
            }
        }
        let rootPreparedProjection = persistedProjection.map { presentation in
            if staleWorkspaceIDs.contains(presentation.id), let current = workspace(withID: presentation.id) {
                return current
            }
            var canonical = presentation
            // The bridge may retain a local overlay in its presentation cache after
            // suppressing self-echo. Only snapshot metadata supplies root authority.
            if let paths = canonicalRepoPathsByWorkspaceID?[presentation.id] {
                canonical.repoPaths = paths
            }
            var projected = presentation
            if let revisions = revisionsByWorkspaceID[canonical.id] {
                projected.repoPaths = observeCanonicalRoots(canonical, revisions: revisions, publishesRoots: false)
            }
            return projected
        }
        var localProjection = Self.preservingLocalEphemeralWorkspaces(
            in: rootPreparedProjection + retainedWorkspaces,
            currentWorkspaces: workspaces
        )
        // A confirmed deletion can time out while an explicitly created workspace is still
        // publishing its first authority record. Keep that local creation visible until its own
        // task finishes; otherwise the reload below would make the later create fail closed and
        // strand the user's new workspace after a deletion retry.
        localProjection.append(contentsOf: workspaces.filter { workspace in
            !workspace.isEphemeral
                && !persistedWorkspaceIDs.contains(workspace.id)
                && (
                    workspaceCreationTasksByID[workspace.id] != nil
                        || pendingPersistentWorkspaceCreationsByWorkspaceID[workspace.id] != nil
                        || systemWorkspaceCreationWaiters[workspace.id] != nil
                )
        })
        if domainWorkspaceAuthorityClient != nil {
            // A projected canonical transition (external reload, cross-window commit, deletion)
            // can replace workspace content without touching this manager's dirty-tracking
            // versions, so confirmed read registrations keyed on those versions must be
            // re-validated against the projected digests.
            invalidateConfirmedDomainReadRegistrations(
                previousDigestsByWorkspaceID: domainWorkspaceDigestsByID,
                projectedDigestsByWorkspaceID: digestsByWorkspaceID.filter {
                    decodedWorkspaceIDs.contains($0.key) && !unavailableWorkspaceIDs.contains($0.key)
                }
            )
            let projectedFileURLs = fileURLsByWorkspaceID.filter { persistedWorkspaceIDs.contains($0.key) && !staleWorkspaceIDs.contains($0.key) }
            domainWorkspaceFileURLsByID = projectedFileURLs.merging(domainWorkspaceFileURLsByID.filter { staleWorkspaceIDs.contains($0.key) || retainedWorkspaceIDs.contains($0.key) }) { incoming, _ in incoming }
            applyDomainMetadataSnapshot(
                revisions: revisionsByWorkspaceID.filter { decodedWorkspaceIDs.contains($0.key) },
                digests: digestsByWorkspaceID, health: healthByWorkspaceID, catalogRevision: catalogRevision,
                retainingWorkspaceIDs: retainedWorkspaceIDs
            )
        } else {
            let trackedWorkspaceIDs = Set(confirmedDomainReadRegistrationsByWorkspaceID.keys)
                .union(pendingDomainReadRegistrationsByWorkspaceID.keys)
            for workspaceID in trackedWorkspaceIDs {
                invalidateDomainReadRegistration(for: workspaceID)
            }
        }
        let lifecycleProjection = agentSessionProjectionReconciler?(
            localProjection,
            workspaces,
            repairBaselines
        )
        let recoveryOverlay = applyingRecoveryBackupDraftOverlay(
            to: lifecycleProjection?.workspaces ?? localProjection,
            decodedWorkspaceIDs: decodedWorkspaceIDs,
            projectedDigestsByWorkspaceID: digestsByWorkspaceID
        )
        var reconciledWorkspaces = recoveryOverlay.workspaces
        applyVisibleComposeTabSelection(to: &reconciledWorkspaces)
        for projected in reconciledWorkspaces
            where decodedWorkspaceIDs.contains(projected.id) && !staleWorkspaceIDs.contains(projected.id)
            && !recoveryOverlay.heldWorkspaceIDs.contains(projected.id)
            && workspace(withID: projected.id) != projected
        {
            // An unrelated catalog row or unchanged cached overlay is not a new local lineage.
            // Replacing a proposal with canonical bytes is, even at the same authority revision.
            invalidateFullDocumentAdoption(workspaceID: projected.id)
        }
        workspaces = reconciledWorkspaces
        adoptRecoveryBackupMerges(recoveryOverlay.adoptedWorkspaceIDs)
        scheduleAuthorityIncompleteRestoreClassification(
            workspaces: reconciledWorkspaces,
            fileURLsByWorkspaceID: domainWorkspaceFileURLsByID,
            revisionsByWorkspaceID: domainWorkspaceRevisionsByID,
            publicationSequence: publicationSequence,
            unavailableWorkspaceIDs: unavailableWorkspaceIDs
        )
        for workspaceID in decodedWorkspaceIDs {
            if let canonical = canonicalRootStateByWorkspaceID[workspaceID] {
                acceptRootReconciliationTarget(workspaceID: workspaceID, repoPaths: canonical.repoPaths)
                if previousCanonicalManifests[workspaceID] != canonical.manifest {
                    requestRootReconciliation(workspaceID: workspaceID)
                }
            }
        }
        for workspaceID in canonicalRootStateByWorkspaceID.keys where !persistedWorkspaceIDs.contains(workspaceID) {
            canonicalRootStateByWorkspaceID.removeValue(forKey: workspaceID)
            supersedeExplicitRootEdits(workspaceID: workspaceID)
            removeRootReconciliationTarget(workspaceID: workspaceID)
        }
        reconcileProjectedWorkspaceSelection(
            preferredActiveWorkspaceID: preferredActiveWorkspaceID,
            canonicalSystemWorkspaceIDs: canonicalSystemWorkspaceIDs
        )
        if let protectedWorkspaceIDs = lifecycleProjection?.newlyRequiredRepairWorkspaceIDs {
            for workspaceID in protectedWorkspaceIDs {
                bumpStateVersion(for: workspaceID)
            }
        }
        // Projection-issue recovery is scoped by witness at `applyDomainWorkspaceCatalog`.
        synchronizeDomainAuthorityIssueForActiveWorkspace(operation: "authority_projection")
        return true
    }

    /// Apply the window's tab selection after document and carrier reconciliation. This is a
    /// presentation overlay and never a reason to repair or publish a canonical document.
    private func applyVisibleComposeTabSelection(to projection: inout [WorkspaceModel]) {
        guard let activeWorkspaceID, let index = projection.firstIndex(where: { $0.id == activeWorkspaceID }) else { return }
        let workspace = projection[index]
        let selected = projectedComposeTabSelection(in: workspace)
        if workspace.activeComposeTabID != selected { projection[index].activeComposeTabID = selected }
    }

    private func projectedComposeTabSelection(in workspace: WorkspaceModel) -> UUID? {
        if !isSwitchingWorkspace, workspace.id == activeWorkspaceID,
           let selection = promptViewModel.presentedComposeTabSelection, selection.workspaceID == workspace.id
        {
            return resolvePresentableComposeTabSelection(in: workspace, preserving: selection)
        }
        if canPresentComposeTab(workspaceID: workspace.id, tabID: workspace.activeComposeTabID) {
            return workspace.activeComposeTabID
        }
        return resolvePresentableComposeTabSelection(in: workspace)
    }

    func canPresentComposeTab(workspaceID: UUID, tabID: UUID?) -> Bool {
        guard let tabID else { return true }
        return !workspaceActivityCoordinator.isComposeTabFencedForRetirement(workspaceID: workspaceID, tabID: tabID)
    }

    func resolvePresentableComposeTabSelection(
        in workspace: WorkspaceModel, preserving visible: WorkspaceComposeTabSelection? = nil
    ) -> UUID? {
        let excluded = workspaceActivityCoordinator.fencedComposeTabIDs(workspaceID: workspace.id)
        return WorkspaceComposeTabSelection.resolve(in: workspace, preserving: visible, excluding: excluded)
    }

    func hasPresentedComposeTab(workspaceID: UUID, tabIDs: Set<UUID>) -> Bool {
        if let selected = promptViewModel.presentedComposeTabSelection,
           selected.workspaceID == workspaceID, tabIDs.contains(selected.tabID)
        {
            return true
        }
        return inFlightComposeTabPresentations.values.contains {
            $0.workspaceID == workspaceID && tabIDs.contains($0.tabID)
        }
    }

    func hasUnpublishedArchiveTabEdits(workspaceID: UUID, canonicalTabs: [UUID: ComposeTabState]) -> Bool {
        for (tabID, canonical) in canonicalTabs {
            let identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID)
            guard let edit = unpublishedComposeTabEdits[identity],
                  let local = composeTab(for: identity),
                  local.activeAgentSessionID == canonical.activeAgentSessionID,
                  !Self.composeTabSnapshotHasMeaningfulChanges(local, comparedTo: edit, touchModified: false)
            else { continue }
            if Self.composeTabSnapshotHasMeaningfulChanges(local, comparedTo: canonical, touchModified: false) { return true }
            unpublishedComposeTabEdits.removeValue(forKey: identity)
        }
        return false
    }

    private func recordUnpublishedComposeTabEdit(_ tab: ComposeTabState, replacing previous: ComposeTabState, workspaceID: UUID) {
        guard domainWorkspaceAuthorityClient != nil,
              let sessionID = tab.activeAgentSessionID, sessionID == previous.activeAgentSessionID,
              Self.composeTabSnapshotHasMeaningfulChanges(tab, comparedTo: previous, touchModified: false)
        else { return }
        let identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tab.id)
        unpublishedComposeTabEdits[identity] = tab
    }

    private func pruneUnpublishedComposeTabEdits() {
        unpublishedComposeTabEdits = unpublishedComposeTabEdits.filter { identity, edit in
            guard let workspaceIndex = workspaceIndexMap[identity.workspaceID],
                  let tabIndex = modelRoutingTabIndexes[identity.workspaceID]?[identity.tabID],
                  workspaces[workspaceIndex].composeTabs.indices.contains(tabIndex)
            else { return false }
            return workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID == edit.activeAgentSessionID
        }
    }

    private func acknowledgeComposeTabEdits(_ write: PendingFullDocumentWrite) {
        for (tabID, edit) in write.acknowledgedComposeTabEdits {
            let identity = WorkspaceSelectionIdentity(workspaceID: write.workspaceID, tabID: tabID)
            if unpublishedComposeTabEdits[identity] == edit { unpublishedComposeTabEdits.removeValue(forKey: identity) }
        }
    }

    /// Mirror committed archive rows without changing the editor of a different tab.
    func projectCommittedLaneArchive(canonical: WorkspaceModel, archived: [StashedTab], revision: UInt64) {
        let byTabID = Dictionary(uniqueKeysWithValues: archived.map { ($0.tab.id, $0) })
        guard !isPreparingForWindowClose, let index = workspaceIndex(for: canonical.id),
              !hasPresentedComposeTab(workspaceID: canonical.id, tabIDs: Set(byTabID.keys)),
              (domainWorkspaceRevisionsByID[canonical.id]?.workingRevision ?? 0) <= revision else { return }
        var local = workspaces[index]
        let moving = local.composeTabs.compactMap { tab -> StashedTab? in
            guard let stashed = byTabID[tab.id], stashed.tab.activeAgentSessionID == tab.activeAgentSessionID
            else { return nil }
            return stashed
        }
        guard !moving.isEmpty else { return }
        let ids = Set(moving.map(\.tab.id))
        local.composeTabs.removeAll { ids.contains($0.id) }
        local.stashedTabs.removeAll { ids.contains($0.tab.id) }
        local.stashedTabs.append(contentsOf: moving)
        if local.composeTabs.isEmpty { local.composeTabs = canonical.composeTabs }
        let visible = activeWorkspaceID == canonical.id ? promptViewModel.presentedComposeTabSelection : nil
        local.activeComposeTabID = resolvePresentableComposeTabSelection(in: local, preserving: visible)
        workspaces[index] = local
        if activeWorkspaceID == canonical.id, let current = workspace(withID: canonical.id) {
            promptViewModel.refreshComposeTabsFromWorkspace(current)
        }
    }

    /// Rejects before any mutation: closing, cancelled, older publication, or a catalog revision below
    /// the floor (including a newer baseline learned from a command outcome).
    private func admitsDomainProjection(publicationSequence: UInt64, catalogRevision: UInt64) -> Bool {
        !isPreparingForWindowClose
            && !Task.isCancelled
            && publicationSequence >= lastDomainProjectionSequence
            && catalogRevision >= domainWorkspaceCatalogRevision
    }

    /// Canonical projections intentionally exclude ephemeral records. Preserve locally owned
    /// ephemeral session state while replacing durable workspaces from authority or disk.
    private static func preservingLocalEphemeralWorkspaces(
        in projectedWorkspaces: [WorkspaceModel],
        currentWorkspaces: [WorkspaceModel]
    ) -> [WorkspaceModel] {
        let localEphemeralWorkspaces = currentWorkspaces.filter(\.isEphemeral)
        let localEphemeralByID = Dictionary(
            localEphemeralWorkspaces.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let projectedWorkspaceIDs = Set(projectedWorkspaces.map(\.id))
        var localProjection = projectedWorkspaces.map { projected in
            localEphemeralByID[projected.id] ?? projected
        }
        localProjection.append(contentsOf: localEphemeralWorkspaces.filter {
            !projectedWorkspaceIDs.contains($0.id)
        })
        return localProjection
    }

    /// Selection-only reconciliation shared by full and metadata-only projection. Owns the
    /// "selection changed to non-nil → request root reconciliation" side effect.
    private func reconcileProjectedWorkspaceSelection(
        preferredActiveWorkspaceID: UUID?,
        canonicalSystemWorkspaceIDs: Set<UUID>
    ) {
        // Also fences a late Bridge application after startup ownership was cleared by close.
        guard !isPreparingForWindowClose else { return }
        let previousActiveWorkspaceID = activeWorkspaceID
        if hasEstablishedWorkspaceSelection {
            reconcileEstablishedProjectedWorkspaceSelection(
                preferredActiveWorkspaceID: preferredActiveWorkspaceID,
                canonicalSystemWorkspaceIDs: canonicalSystemWorkspaceIDs
            )
        } else {
            reconcileFirstProjectedWorkspaceSelection(
                canonicalSystemWorkspaceIDs: canonicalSystemWorkspaceIDs
            )
        }
        if previousActiveWorkspaceID != activeWorkspaceID,
           !isPreparingForWindowClose, !isSwitchingWorkspace, activeWorkspaceSwitch == nil
        {
            onSettledProjectedWorkspaceSelection?(activeWorkspace)
        }
        if previousActiveWorkspaceID != activeWorkspaceID, let activeWorkspaceID {
            requestRootReconciliation(workspaceID: activeWorkspaceID)
        }
    }

    private func reconcileEstablishedProjectedWorkspaceSelection(
        preferredActiveWorkspaceID: UUID?, canonicalSystemWorkspaceIDs: Set<UUID>
    ) {
        func isEligible(_ workspace: WorkspaceModel) -> Bool {
            workspace.consolidatedIntoWorkspaceID == nil
                && !pendingConsolidatedRestoreIDs.contains(workspace.id)
                && (systemWorkspaceCreationWaiters[workspace.id] == nil || canonicalSystemWorkspaceIDs.contains(workspace.id))
        }

        if let preferred = workspace(withID: preferredActiveWorkspaceID), isEligible(preferred),
           preferred.id == activeWorkspaceID || domainWorkspaceRevisionsByID[preferred.id]?.dirtyRevision == nil
        {
            adoptProjectedActiveWorkspaceID(preferred.id)
            return
        }
        if let activeWorkspace, isEligible(activeWorkspace) { return }
        let fallback = workspaces.first { workspace in
            isEligible(workspace) && (workspace.isEphemeral || domainWorkspaceRevisionsByID[workspace.id]?.dirtyRevision == nil)
        }
        adoptProjectedActiveWorkspaceID(fallback?.id)
    }

    /// A never-established window never gets a first selection invented from catalog order:
    /// the initial Default attempt or any admitted switch owns activation, and otherwise only an
    /// eligible canonical System workspace may be adopted. No workspace is created here.
    private func reconcileFirstProjectedWorkspaceSelection(canonicalSystemWorkspaceIDs: Set<UUID>) {
        guard initialDefaultActivationAttempt == nil, activeWorkspaceSwitch == nil else { return }
        let systemCandidate = workspaces.first { workspace in
            canonicalSystemWorkspaceIDs.contains(workspace.id)
                && workspace.isSystemWorkspace
                && !workspace.isEphemeral
                && workspace.consolidatedIntoWorkspaceID == nil
                && !pendingConsolidatedRestoreIDs.contains(workspace.id)
                && domainWorkspaceRevisionsByID[workspace.id]?.dirtyRevision == nil
        }
        if let systemCandidate {
            adoptProjectedActiveWorkspaceID(systemCandidate.id)
        } else if activeWorkspaceID != nil {
            // Never-established means any stored ID is dangling or ineligible.
            activeWorkspaceID = nil
        }
    }

    private func adoptProjectedActiveWorkspaceID(_ workspaceID: UUID?) {
        guard let workspaceID else {
            activeWorkspaceID = nil
            return
        }
        guard let workspace = workspace(withID: workspaceID),
              workspace.consolidatedIntoWorkspaceID == nil,
              !pendingConsolidatedRestoreIDs.contains(workspaceID)
        else {
            activeWorkspaceID = nil
            return
        }
        guard workspaceID != activeWorkspaceID else { return }
        guard let activationLease = workspaceActivityCoordinator.beginActivation(workspaceID: workspaceID) else {
            activeWorkspaceID = nil
            return
        }
        defer { workspaceActivityCoordinator.endActivation(activationLease) }
        activeWorkspaceID = workspaceID
    }

    @discardableResult
    func applyDomainAuthorityMetadataProjection(
        revisionsByWorkspaceID: [UUID: DomainRevisionState],
        digestsByWorkspaceID: [UUID: String],
        healthByWorkspaceID: [UUID: DomainAuthorityHealth],
        catalogRevision: UInt64,
        publicationSequence: UInt64,
        canonicalSystemWorkspaceIDs: Set<UUID>,
        unavailableWorkspaceIDs: Set<UUID> = []
    ) -> Bool {
        guard admitsDomainProjection(publicationSequence: publicationSequence, catalogRevision: catalogRevision) else {
            return false
        }
        lastDomainProjectionSequence = publicationSequence
        invalidateConfirmedDomainReadRegistrations(
            previousDigestsByWorkspaceID: domainWorkspaceDigestsByID,
            projectedDigestsByWorkspaceID: digestsByWorkspaceID.filter { !unavailableWorkspaceIDs.contains($0.key) }
        )
        applyDomainMetadataSnapshot(
            revisions: revisionsByWorkspaceID, digests: digestsByWorkspaceID, health: healthByWorkspaceID,
            catalogRevision: catalogRevision, retainingWorkspaceIDs: unavailableWorkspaceIDs
        )
        scheduleAuthorityIncompleteRestoreClassification(
            workspaces: workspaces,
            fileURLsByWorkspaceID: domainWorkspaceFileURLsByID,
            revisionsByWorkspaceID: domainWorkspaceRevisionsByID,
            publicationSequence: publicationSequence,
            unavailableWorkspaceIDs: unavailableWorkspaceIDs
        )
        // A later no-digest publication must still let a failed-startup window converge on
        // System. Established metadata-only behavior is unchanged. Empty evidence fails closed.
        if !hasEstablishedWorkspaceSelection {
            reconcileProjectedWorkspaceSelection(
                preferredActiveWorkspaceID: nil,
                canonicalSystemWorkspaceIDs: canonicalSystemWorkspaceIDs
            )
        }
        synchronizeDomainAuthorityIssueForActiveWorkspace(operation: "authority_health_projection")
        return true
    }

    func collectComposeTabSnapshot(name: String, base: ComposeTabState? = nil) -> ComposeTabState {
        let resolvedName = name.isEmpty ? (base?.name ?? "Tab") : name
        var snapshot = base ?? ComposeTabState(name: resolvedName)
        snapshot.name = resolvedName
        snapshot.lastModified = Date()

        // Only apply live UI state if this is the currently active tab.
        // For inactive tabs (e.g., when switching workspaces), preserve the base's stored state.
        let isActiveTab = base?.id == promptViewModel.activeComposeTabID

        if isActiveTab {
            // Active tab: capture live state from view models unless a coordinator-driven
            // mirror apply is in progress. During mirror applies the compose-tab
            // StoredSelection is already authoritative; re-snapshotting the UI can
            // create selection feedback loops.
            if selectionCoordinator?.isApplyingSelectionMirror != true {
                let liveUISelection = fileManager.snapshotSelection()
                snapshot.selection = selectionCoordinator?.selectionForActiveUISnapshot(
                    liveUISelection,
                    tabID: snapshot.id
                ) ?? liveUISelection
            }
            // Expansion comes from a Set. Equal UI emissions and saves must retain the
            // stored order instead of treating incidental enumeration order as a content edit.
            let expandedFolders = fileManager.snapshotExpandedFolderFullPaths()
            if let base,
               expandedFolders == base.expandedFolders
               || Set(expandedFolders) == Set(base.expandedFolders)
            {
                snapshot.expandedFolders = base.expandedFolders
            } else {
                snapshot.expandedFolders = expandedFolders
            }
            snapshot.promptText = promptViewModel.promptText
            snapshot.selectedMetaPromptIDs = promptViewModel.getSelectedPromptIDsSnapshot()
            snapshot.activeSubView = promptViewModel.storedActiveSubView
            snapshot.contextOverrides = promptViewModel.currentContextBuilderOverridesSnapshot()
        }
        // else: keep base's values (already copied when snapshot = base)

        return snapshot
    }

    /// Builds the compose-tab state payload for an MCP tab-context snapshot.
    ///
    /// WorkspaceManager remains the source of persisted compose-tab data. When
    /// `flushPendingUISelection` is requested for the active tab, the selection
    /// coordinator is the only component asked to flush/return active selection;
    /// inactive tabs always return their stored `ComposeTabState` unchanged.
    @MainActor
    func collectMCPTabContextComposeSnapshot(
        tabID: UUID,
        workspaceID requestedWorkspaceID: UUID? = nil,
        captureActiveUIState: Bool,
        flushPendingUISelection: Bool
    ) -> (workspaceID: UUID, snapshot: ComposeTabState)? {
        let workspaceIndex: Int? = if let requestedWorkspaceID {
            workspaces.firstIndex(where: { $0.id == requestedWorkspaceID })
        } else {
            workspaces.firstIndex { workspace in
                workspace.composeTabs.contains(where: { $0.id == tabID })
            }
        }

        guard let workspaceIndex,
              workspaces.indices.contains(workspaceIndex),
              let tabIndex = workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == tabID })
        else {
            return nil
        }

        let workspace = workspaces[workspaceIndex]
        let base = workspace.composeTabs[tabIndex]
        let isActiveTab = workspace.id == activeWorkspaceID && tabID == promptViewModel.activeComposeTabID
        guard isActiveTab, captureActiveUIState else {
            return (workspace.id, base)
        }

        var snapshot = collectComposeTabSnapshot(name: base.name, base: base)
        if flushPendingUISelection,
           let activeSelectionSnapshot = selectionCoordinator?.activeSelectionSnapshot(flushPendingUI: true),
           activeSelectionSnapshot.tabID == tabID
        {
            snapshot.selection = activeSelectionSnapshot.selection
        }
        return (workspace.id, snapshot)
    }

    /// Returns the current expanded folder paths for creating a new tab.
    /// Inherits from live UI if active workspace, otherwise from stored tab state.
    @MainActor
    func expandedFoldersSnapshotForNewTab(workspaceIndex: Int) -> [String] {
        guard workspaces.indices.contains(workspaceIndex) else { return [] }

        let ws = workspaces[workspaceIndex]

        // Active workspace: use live snapshot from file manager
        if ws.id == activeWorkspaceID {
            return fileManager.snapshotExpandedFolderFullPaths()
        }

        // Inactive workspace: use stored tab state
        let activeID = ws.activeComposeTabID
        let tab = ws.composeTabs.first(where: { $0.id == activeID }) ?? ws.composeTabs.first
        return tab?.expandedFolders ?? []
    }

    /// Safely retrieve a tab snapshot by its ID from the active workspace
    /// Returns nil if the tab is not found in the active workspace
    func composeTabSnapshot(for tabID: UUID) -> ComposeTabState? {
        guard let workspaceID = activeWorkspaceID,
              let index = workspaceIndexMap[workspaceID],
              workspaces.indices.contains(index) else { return nil }
        return workspaces[index].composeTabs.first(where: { $0.id == tabID })
    }

    // MARK: - In-memory snapshot publishing (no disk I/O)

    /// In-memory commit of the active tab (no disk save)
    @MainActor
    private func updateComposeTabFastNoDirty(_ tab: ComposeTabState, touchModified: Bool = false) {
        guard let activeWorkspaceID,
              let workspaceIndex = workspaces.firstIndex(where: { $0.id == activeWorkspaceID }),
              let tabIndex = workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == tab.id })
        else { return }

        let oldSelection = workspaces[workspaceIndex].composeTabs[tabIndex].selection
        var updatedTab = tab
        if touchModified {
            updatedTab.lastModified = Date()
        }
        _ = updateStoredComposeTabSnapshot(updatedTab, workspaceID: activeWorkspaceID)
        recordSelectionRevisionIfChanged(
            workspaceIndex: workspaceIndex,
            tabIndex: tabIndex,
            oldSelection: oldSelection,
            newSelection: updatedTab.selection,
            reason: "updateComposeTabFastNoDirty.uiSnapshotCommit"
        )
    }

    /// Build a fresh snapshot of the active tab, optionally commit to memory, then publish.
    /// This does NOT write to disk.
    @MainActor
    func publishActiveComposeTabSnapshot(commitToMemory: Bool = true, touchModified: Bool = false) {
        let (name, base) = activeComposeTabContext()

        // NEW: Suppress snapshot emissions for non-target tabs while an MCP tab-context apply is running
        if let applyingID = applyingTabContextID, let activeBase = base, activeBase.id != applyingID {
            // Drop transient emission entirely to prevent cross-tab state contamination
            return
        }
        if selectionCoordinator?.isApplyingSelectionMirror == true {
            return
        }
        if let activeBase = base,
           activationSnapshotSuspendedTabIDs.contains(activeBase.id)
        {
            return
        }

        let snapshot = collectComposeTabSnapshot(name: name, base: base)

        // Respect per-tab suspension: avoid mutating composeTabs during UI apply,
        // so mirroring can treat these as transient snapshots.
        let shouldCommit: Bool = commitToMemory && !isSnapshotCommitSuspended(forTabID: snapshot.id)
        let didChange = Self.composeTabSnapshotHasMeaningfulChanges(snapshot, comparedTo: base, touchModified: touchModified)
        guard didChange else { return }
        if shouldCommit {
            updateComposeTabFastNoDirty(snapshot, touchModified: touchModified)
        }
        composeTabSnapshotSubject.send(snapshot)
    }

    private static func composeTabSnapshotHasMeaningfulChanges(
        _ snapshot: ComposeTabState,
        comparedTo base: ComposeTabState?,
        touchModified: Bool
    ) -> Bool {
        guard let baseline = base else { return true }
        var comparableSnapshot = snapshot
        if !touchModified {
            comparableSnapshot.lastModified = baseline.lastModified
        }
        return comparableSnapshot != baseline
    }

    @MainActor
    func setSnapshotsSuspended(_ suspended: Bool, forTabID id: UUID) {
        if suspended {
            suspendedSnapshotCommitTabIDs.insert(id)
        } else {
            suspendedSnapshotCommitTabIDs.remove(id)
        }
    }

    @MainActor
    private func isSnapshotCommitSuspended(forTabID id: UUID) -> Bool {
        suspendedSnapshotCommitTabIDs.contains(id)
            || activationSnapshotSuspendedTabIDs.contains(id)
            || applyingTabContextID == id
            || applyingTabContextDepthByTabID[id, default: 0] > 0
    }

    @MainActor
    func beginApplyingTabContext(forTabID id: UUID) {
        let nextDepth = applyingTabContextDepthByTabID[id, default: 0] + 1
        applyingTabContextDepthByTabID[id] = nextDepth
        applyingTabContextID = id
        if nextDepth == 1 {
            setSnapshotsSuspended(true, forTabID: id)
        }
    }

    @MainActor
    func endApplyingTabContext(forTabID id: UUID) {
        guard let depth = applyingTabContextDepthByTabID[id] else { return }
        if depth > 1 {
            applyingTabContextDepthByTabID[id] = depth - 1
            return
        }
        applyingTabContextDepthByTabID.removeValue(forKey: id)
        if applyingTabContextID == id {
            applyingTabContextID = nil
        }
        setSnapshotsSuspended(false, forTabID: id)
    }

    @MainActor
    func applyComposeTabState(_ tab: ComposeTabState) async {
        await applyComposeTabStateInternal(tabID: tab.id, markWorkspaceDirtyAfterApply: false)
    }

    @MainActor
    func applyComposeTabStateAsync(tab: ComposeTabState, windowID: Int? = nil) async {
        _ = windowID
        composeTabApplyTask?.cancel()
        composeTabApplyTaskID = UUID()
        let taskID = composeTabApplyTaskID
        let tabID = tab.id

        let applyTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.composeTabApplyTaskID == taskID {
                    self.composeTabApplyTask = nil
                    self.composeTabApplyTaskTabID = nil
                }
            }
            await applyComposeTabStateInternal(tabID: tabID, markWorkspaceDirtyAfterApply: true)
        }

        composeTabApplyTask = applyTask
        composeTabApplyTaskTabID = tabID
        await applyTask.value
    }

    @MainActor
    func cancelComposeTabStateApplication(forTabID tabID: UUID) async {
        guard composeTabApplyTaskTabID == tabID else { return }
        composeTabApplyTaskID = UUID()
        let task = composeTabApplyTask
        composeTabApplyTask = nil
        composeTabApplyTaskTabID = nil
        task?.cancel()
        await task?.value
    }

    @MainActor
    private func applyComposeTabStateInternal(
        tabID: UUID,
        markWorkspaceDirtyAfterApply: Bool,
        performFinalRecount: Bool = true
    ) async {
        guard let workspaceID = activeWorkspaceID,
              canPresentComposeTab(workspaceID: workspaceID, tabID: tabID)
        else { return }
        let identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID)
        guard let initialTab = composeTab(for: identity) else { return }
        let presentationID = UUID()
        inFlightComposeTabPresentations[presentationID] = identity
        beginApplyingTabContext(forTabID: tabID)
        promptViewModel.tokenCountingViewModel.suspendAutomaticRecounts()
        defer {
            inFlightComposeTabPresentations.removeValue(forKey: presentationID)
            promptViewModel.tokenCountingViewModel.resumeAutomaticRecounts()
            endApplyingTabContext(forTabID: tabID)
        }

        await applyComposeTabFastUIState(initialTab)
        #if DEBUG
            await composeTabFastStateDidApplyHandlerForTesting?(tabID)
        #endif
        await Task.yield()
        guard !Task.isCancelled, activeWorkspaceID == workspaceID,
              let refreshedTab = composeTab(for: identity)
        else { return }
        await applyComposeTabHeavyFileState(refreshedTab)
        guard !Task.isCancelled else { return }
        if performFinalRecount {
            await promptViewModel.tokenCountingViewModel.forceImmediateRecount(windowOrdinal: promptViewModel.windowID)
        }
        guard markWorkspaceDirtyAfterApply else { return }
        if markWorkspaceDirtyIfTabStillActive(tabID: tabID) {
            pollAndSaveState()
        }
    }

    @MainActor
    private func applyComposeTabFastUIState(_ tab: ComposeTabState) async {
        promptViewModel.promptText = tab.promptText
        // NOTE: We no longer apply tab.selectedMetaPromptIDs here.
        // Prompt selection should follow the copy preset, not be overridden per-tab.
        // The preset's stored prompt selection is managed at the workspace level.

        if let explicit = tab.activeSubView {
            promptViewModel.setFilesTabSelection(.explicit(explicit), source: .workspaceApply)
        } else {
            promptViewModel.setFilesTabSelection(.followDefault, source: .workspaceApply)
        }
        await promptViewModel.applyContextBuilderOverrides(tab.contextOverrides)
        fileManager.onActiveTabChangedFast(tab)
    }

    @MainActor
    private func applyComposeTabHeavyFileState(_ tab: ComposeTabState) async {
        guard !Task.isCancelled else { return }
        guard let active = activeWorkspace, active.activeComposeTabID == tab.id else { return }
        await fileManager.restoreExpansionState(from: tab.expandedFolders)
        await fileManager.onActiveTabChangedHeavy(for: tab.id, selection: tab.selection)
        selectionCoordinator?.refreshDeferredUISelectionFence(forTabID: tab.id)
    }

    private struct ComposeTabHeavyFileStateSnapshot {
        let tabID: UUID
    }

    private func activeComposeTabHeavyFileStateSnapshot(
        in workspace: WorkspaceModel
    ) -> ComposeTabHeavyFileStateSnapshot? {
        guard let activeTabID = workspace.activeComposeTabID,
              workspace.composeTabs.contains(where: { $0.id == activeTabID })
        else { return nil }
        return ComposeTabHeavyFileStateSnapshot(tabID: activeTabID)
    }

    @MainActor
    private func replayActiveComposeTabHeavyFileStateAfterHydration(
        _ snapshot: ComposeTabHeavyFileStateSnapshot?,
        workspaceID: UUID
    ) async {
        guard let snapshot,
              let workspace = activeWorkspace, workspace.id == workspaceID,
              workspace.activeComposeTabID == snapshot.tabID,
              let currentTab = workspace.composeTabs.first(where: { $0.id == snapshot.tabID })
        else { return }

        beginApplyingTabContext(forTabID: snapshot.tabID)
        defer { endApplyingTabContext(forTabID: snapshot.tabID) }
        await fileManager.withDeferredSelectionSliceSnapshotRebuild(reason: "workspaceRestore.postHydrationReplay") {
            await fileManager.restoreExpansionState(from: currentTab.expandedFolders)
            await fileManager.onActiveTabChangedHeavy(for: currentTab.id, selection: currentTab.selection)
            selectionCoordinator?.refreshDeferredUISelectionFence(forTabID: currentTab.id)
        }
    }

    @MainActor
    private func markWorkspaceDirtyIfTabStillActive(tabID: UUID) -> Bool {
        guard let active = activeWorkspace,
              active.activeComposeTabID == tabID,
              updateActiveComposeTabSelection(
                  workspaceID: active.id, activeComposeTabID: tabID, dateModified: Date()
              ),
              activeWorkspaceID == active.id,
              composeTabCarrierWorkspace(workspaceID: active.id)?.workspace.activeComposeTabID == tabID
        else { return false }

        markWorkspaceDirty(workspaceID: active.id)
        return true
    }

    private static func resolveComposeTabRoutingSnapshot(
        tabID: UUID,
        workspaces: [WorkspaceModel],
        activeWorkspaceID: UUID?,
        activeComposeTabID: UUID?,
        captureActiveUIState: Bool,
        liveSnapshotProvider: (ComposeTabState) -> ComposeTabState
    ) -> (workspaceID: UUID, snapshot: ComposeTabState, usesLiveUIState: Bool)? {
        for workspace in workspaces {
            guard let tab = workspace.composeTabs.first(where: { $0.id == tabID }) else { continue }
            let usesLiveUIState = captureActiveUIState
                && workspace.id == activeWorkspaceID
                && tab.id == activeComposeTabID
            let snapshot = usesLiveUIState ? liveSnapshotProvider(tab) : tab
            return (workspace.id, snapshot, usesLiveUIState)
        }
        return nil
    }

    func resolveComposeTabRoutingSnapshot(
        for tabID: UUID,
        captureActiveUIState: Bool = true
    ) -> (workspaceID: UUID, snapshot: ComposeTabState, usesLiveUIState: Bool)? {
        Self.resolveComposeTabRoutingSnapshot(
            tabID: tabID,
            workspaces: workspaces,
            activeWorkspaceID: activeWorkspaceID,
            activeComposeTabID: promptViewModel.activeComposeTabID,
            captureActiveUIState: captureActiveUIState
        ) { [weak self] base in
            guard let self else { return base }
            return collectComposeTabSnapshot(name: base.name, base: base)
        }
    }

    static func test_resolveComposeTabRoutingSnapshot(
        for tabID: UUID,
        workspaces: [WorkspaceModel],
        activeWorkspaceID: UUID?,
        activeComposeTabID: UUID?,
        captureActiveUIState: Bool = true,
        liveSnapshotProvider: (ComposeTabState) -> ComposeTabState = { $0 }
    ) -> (workspaceID: UUID, snapshot: ComposeTabState, usesLiveUIState: Bool)? {
        resolveComposeTabRoutingSnapshot(
            tabID: tabID,
            workspaces: workspaces,
            activeWorkspaceID: activeWorkspaceID,
            activeComposeTabID: activeComposeTabID,
            captureActiveUIState: captureActiveUIState,
            liveSnapshotProvider: liveSnapshotProvider
        )
    }

    struct ComposeTabBindingCandidate: Equatable {
        let tabID: UUID
        let workspaceID: UUID
        let workspaceName: String
        let isActiveInWorkspace: Bool
        let repoPaths: [String]
    }

    func composeTab(with id: UUID) -> ComposeTabState? {
        for workspace in workspaces {
            if let tab = workspace.composeTabs.first(where: { $0.id == id }) {
                return tab
            }
        }
        return nil
    }

    func composeTab(for identity: WorkspaceSelectionIdentity) -> ComposeTabState? {
        workspaces.first(where: { $0.id == identity.workspaceID })?
            .composeTabs.first(where: { $0.id == identity.tabID })
    }

    func composeTabName(with id: UUID) -> String? {
        composeTab(with: id)?.name
    }

    func bindingCandidate(forContextID id: UUID) -> ComposeTabBindingCandidate? {
        guard let workspace = activeWorkspace,
              let tab = workspace.composeTabs.first(where: { $0.id == id })
        else { return nil }
        return ComposeTabBindingCandidate(
            tabID: tab.id,
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            isActiveInWorkspace: workspace.activeComposeTabID == tab.id,
            repoPaths: workspace.repoPaths
        )
    }

    func storedBindingCandidate(forContextID id: UUID) -> ComposeTabBindingCandidate? {
        for workspace in workspaces {
            guard let tab = workspace.composeTabs.first(where: { $0.id == id }) else { continue }
            return ComposeTabBindingCandidate(
                tabID: tab.id,
                workspaceID: workspace.id,
                workspaceName: workspace.name,
                isActiveInWorkspace: workspace.activeComposeTabID == tab.id,
                repoPaths: workspace.repoPaths
            )
        }
        return nil
    }

    func bindingCandidates(matchingWorkingDirs dirs: [String], includeHidden: Bool = false) -> [ComposeTabBindingCandidate] {
        Self.bindingCandidates(
            matchingWorkingDirs: dirs,
            workspaces: workspaces,
            activeWorkspaceID: activeWorkspaceID,
            includeHidden: includeHidden
        )
    }

    func hasAnyWorkspaceMatch(matchingWorkingDirs dirs: [String]) -> Bool {
        Self.hasAnyWorkspaceMatch(matchingWorkingDirs: dirs, workspaces: workspaces)
    }

    nonisolated static func test_bindingCandidates(
        matchingWorkingDirs dirs: [String],
        workspaces: [WorkspaceModel],
        activeWorkspaceID: UUID?,
        includeHidden: Bool = false
    ) -> [ComposeTabBindingCandidate] {
        bindingCandidates(
            matchingWorkingDirs: dirs,
            workspaces: workspaces,
            activeWorkspaceID: activeWorkspaceID,
            includeHidden: includeHidden
        )
    }

    nonisolated static func test_hasAnyWorkspaceMatch(
        matchingWorkingDirs dirs: [String],
        workspaces: [WorkspaceModel]
    ) -> Bool {
        hasAnyWorkspaceMatch(matchingWorkingDirs: dirs, workspaces: workspaces)
    }

    nonisolated static func normalizedExactWorkspaceDirectorySet(_ paths: [String]) -> [String] {
        WorkspaceRootSetKey(paths: paths).normalizedPaths
    }

    private nonisolated static func sortedWorkspaceMatches(_ workspaces: [WorkspaceModel]) -> [WorkspaceModel] {
        workspaces.sorted { lhs, rhs in
            let lhsKey = lhs.name.lowercased()
            let rhsKey = rhs.name.lowercased()
            if lhsKey != rhsKey {
                return lhsKey < rhsKey
            }
            if lhs.name != rhs.name {
                return lhs.name < rhs.name
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    nonisolated static func exactWorkspaceMatches(
        forNormalizedWorkingDirs normalizedWorkingDirs: [String],
        workspaces: [WorkspaceModel],
        includeHidden: Bool = true
    ) -> [WorkspaceModel] {
        let requestedRootSetKey = WorkspaceRootSetKey(paths: normalizedWorkingDirs)
        guard !requestedRootSetKey.isEmpty else { return [] }
        return sortedWorkspaceMatches(workspaces.filter { workspace in
            !workspace.isSystemWorkspace
                && (includeHidden || !workspace.isHiddenInMenus)
                && WorkspaceRootSetKey(paths: workspace.repoPaths) == requestedRootSetKey
        })
    }

    nonisolated static func supersetWorkspaceMatches(
        forNormalizedWorkingDirs normalizedWorkingDirs: [String],
        workspaces: [WorkspaceModel],
        includeHidden: Bool = true
    ) -> [WorkspaceModel] {
        let requestedRootSetKey = WorkspaceRootSetKey(paths: normalizedWorkingDirs)
        guard !requestedRootSetKey.isEmpty else { return [] }
        let requestedDirectories = Set(requestedRootSetKey.normalizedPaths.map { $0.lowercased() })
        return sortedWorkspaceMatches(workspaces.filter { workspace in
            guard !workspace.isSystemWorkspace,
                  includeHidden || !workspace.isHiddenInMenus else { return false }
            let workspaceRootSetKey = WorkspaceRootSetKey(paths: workspace.repoPaths)
            let workspaceDirectories = Set(workspaceRootSetKey.normalizedPaths.map { $0.lowercased() })
            return workspaceDirectories.count > requestedDirectories.count
                && workspaceDirectories.isSuperset(of: requestedDirectories)
        })
    }

    nonisolated static func test_exactWorkspaceMatches(
        forWorkingDirs workingDirs: [String],
        workspaces: [WorkspaceModel],
        includeHidden: Bool = true
    ) -> [WorkspaceModel] {
        exactWorkspaceMatches(
            forNormalizedWorkingDirs: workingDirs,
            workspaces: workspaces,
            includeHidden: includeHidden
        )
    }

    nonisolated static func test_supersetWorkspaceMatches(
        forWorkingDirs workingDirs: [String],
        workspaces: [WorkspaceModel],
        includeHidden: Bool = true
    ) -> [WorkspaceModel] {
        supersetWorkspaceMatches(
            forNormalizedWorkingDirs: workingDirs,
            workspaces: workspaces,
            includeHidden: includeHidden
        )
    }

    private nonisolated static func bindingCandidates(
        matchingWorkingDirs dirs: [String],
        workspaces: [WorkspaceModel],
        activeWorkspaceID: UUID?,
        includeHidden: Bool = false
    ) -> [ComposeTabBindingCandidate] {
        let normalizedDirs = normalizedBindingDirs(dirs)
        guard !normalizedDirs.isEmpty,
              let activeWorkspaceID,
              let workspace = workspaces.first(where: { $0.id == activeWorkspaceID }),
              includeHidden || !workspace.isHiddenInMenus,
              workspaceMatchesWorkingDirs(workspace, normalizedDirs: normalizedDirs)
        else {
            return []
        }

        let tab = workspace.composeTabs.first(where: { $0.id == workspace.activeComposeTabID }) ?? workspace.composeTabs.first
        guard let tab else { return [] }
        return [
            ComposeTabBindingCandidate(
                tabID: tab.id,
                workspaceID: workspace.id,
                workspaceName: workspace.name,
                isActiveInWorkspace: workspace.activeComposeTabID == tab.id,
                repoPaths: workspace.repoPaths
            )
        ]
    }

    private nonisolated static func hasAnyWorkspaceMatch(
        matchingWorkingDirs dirs: [String],
        workspaces: [WorkspaceModel]
    ) -> Bool {
        let normalizedDirs = normalizedBindingDirs(dirs)
        guard !normalizedDirs.isEmpty else { return false }
        return workspaces.contains { workspace in
            workspaceMatchesWorkingDirs(workspace, normalizedDirs: normalizedDirs)
        }
    }

    private nonisolated static func normalizedBindingDirs(_ dirs: [String]) -> [String] {
        dirs.map(normalizeBindingPath).filter { !$0.isEmpty }
    }

    private nonisolated static func workspaceMatchesWorkingDirs(
        _ workspace: WorkspaceModel,
        normalizedDirs: [String]
    ) -> Bool {
        let normalizedRoots = workspace.repoPaths.map(Self.normalizeBindingPath).filter { !$0.isEmpty }
        guard !normalizedRoots.isEmpty else { return false }
        return normalizedDirs.allSatisfy { dir in
            normalizedRoots.contains { root in
                Self.bindingPath(dir, isWithinOrEqualTo: root)
            }
        }
    }

    private nonisolated static func normalizeBindingPath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    private nonisolated static func bindingPath(_ child: String, isWithinOrEqualTo parent: String) -> Bool {
        if child == parent {
            return true
        }
        let normalizedParent = parent.hasSuffix("/") ? parent : parent + "/"
        return child.hasPrefix(normalizedParent)
    }

    func composeTabNameLookup(forWorkspaceID workspaceID: UUID) -> [UUID: String] {
        guard let index = workspaceIndexMap[workspaceID], workspaces.indices.contains(index) else {
            return [:]
        }
        // Compose tab IDs are expected to be unique, but use a
        // duplicate-tolerant (last-wins) init so we never SIGTRAP if a bug
        // ever produces a duplicate — a stale name lookup is strictly
        // better than a crash.
        return Dictionary(
            workspaces[index].composeTabs.map { ($0.id, $0.name) },
            uniquingKeysWith: { _, last in last }
        )
    }

    @MainActor
    func setActiveChatSessionID(_ sessionID: UUID?, forTabID tabID: UUID) {
        guard var tab = composeTab(with: tabID) else { return }
        tab.activeChatSessionID = sessionID
        updateComposeTabStoredOnly(tab)
    }

    @MainActor
    func setActiveChatSessionID(_ sessionID: UUID?, for identity: WorkspaceSelectionIdentity) {
        guard var tab = composeTab(for: identity) else { return }
        tab.activeChatSessionID = sessionID
        _ = updateComposeTabStoredOnly(tab, inWorkspaceID: identity.workspaceID)
    }

    @MainActor
    func activeChatSessionID(forTabID tabID: UUID) -> UUID? {
        composeTab(with: tabID)?.activeChatSessionID
    }

    struct ActiveAgentSessionReferenceCleanupResult: Equatable {
        let composeTabIDs: Set<UUID>
        let stashedTabIDs: Set<UUID>

        var didChange: Bool {
            !composeTabIDs.isEmpty || !stashedTabIDs.isEmpty
        }
    }

    @MainActor
    func activeAgentSessionID(forTabID tabID: UUID, inWorkspaceID workspaceID: UUID? = nil) -> UUID? {
        for workspace in workspaces where workspaceID == nil || workspace.id == workspaceID {
            if let tab = workspace.composeTabs.first(where: { $0.id == tabID }) {
                return tab.activeAgentSessionID
            }
            if let stashed = workspace.stashedTabs.first(where: { $0.tab.id == tabID }) {
                return stashed.tab.activeAgentSessionID
            }
        }
        return nil
    }

    @MainActor
    @discardableResult
    func clearActiveAgentSessionIDReferences(
        matching sessionID: UUID,
        inWorkspaceID workspaceID: UUID? = nil
    ) -> ActiveAgentSessionReferenceCleanupResult {
        var composeTabIDs = Set<UUID>()
        var stashedTabIDs = Set<UUID>()
        var changedWorkspaceIDs = Set<UUID>()
        let now = Date()

        for workspaceIndex in workspaces.indices where workspaceID == nil || workspaces[workspaceIndex].id == workspaceID {
            var didChangeWorkspace = false

            for tabIndex in workspaces[workspaceIndex].composeTabs.indices
                where workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID == sessionID
            {
                let tabID = workspaces[workspaceIndex].composeTabs[tabIndex].id
                workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID = nil
                workspaces[workspaceIndex].composeTabs[tabIndex].lastModified = now
                composeTabIDs.insert(tabID)
                didChangeWorkspace = true
            }

            for stashedIndex in workspaces[workspaceIndex].stashedTabs.indices
                where workspaces[workspaceIndex].stashedTabs[stashedIndex].tab.activeAgentSessionID == sessionID
            {
                let tabID = workspaces[workspaceIndex].stashedTabs[stashedIndex].tab.id
                workspaces[workspaceIndex].stashedTabs[stashedIndex].tab.activeAgentSessionID = nil
                workspaces[workspaceIndex].stashedTabs[stashedIndex].tab.lastModified = now
                stashedTabIDs.insert(tabID)
                didChangeWorkspace = true
            }

            if didChangeWorkspace {
                workspaces[workspaceIndex].dateModified = now
                changedWorkspaceIDs.insert(workspaces[workspaceIndex].id)
            }
        }

        for id in changedWorkspaceIDs {
            bumpStateVersion(for: id)
        }
        if !changedWorkspaceIDs.isEmpty {
            let workspacesToSave = workspaces.filter { changedWorkspaceIDs.contains($0.id) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                for workspace in workspacesToSave {
                    _ = try? await saveWorkspaceToFileAsync(workspace, source: .clearActiveAgentSessionIDReferences)
                }
            }
        }

        return ActiveAgentSessionReferenceCleanupResult(
            composeTabIDs: composeTabIDs,
            stashedTabIDs: stashedTabIDs
        )
    }

    /// Bulk delete acknowledges only the current, verified workspace projection, without queuing
    /// an older workspace value that could overwrite an intervening binding.
    func settleDeletedAgentSessionReferences(
        _ sessionIDs: Set<UUID>, workspaceID: UUID, expectedTabIDs: [UUID: UUID]? = nil
    ) async -> Set<UUID> {
        guard !sessionIDs.isEmpty else { return [] }
        guard var workspace = composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace else { return sessionIDs }
        if !Self.clearDeletedAgentSessionReferences(sessionIDs, expectedTabIDs: expectedTabIDs, in: &workspace).isEmpty {
            guard replaceComposeTabCarriers(
                workspaceID: workspaceID, composeTabs: workspace.composeTabs, stashedTabs: workspace.stashedTabs,
                dateModified: workspace.dateModified
            ) else { return sessionIDs }
            bumpStateVersion(for: workspaceID)
        }
        let readback: WorkspaceModel?
        if workspace.isEphemeral {
            readback = composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace
        } else {
            let save = await pollAndSaveStateWithOutcomeAsync(workspaceID: workspaceID, allowRetainedAgentAdmissionRecoveryRetry: false)
            guard save.acceptedForLifecycleAdmission, save.workspaceID == workspaceID else { return sessionIDs }
            readback = await durableWorkspaceForMutationReadback(workspaceID: workspaceID)
        }
        guard let readback, composeTabCarrierWorkspace(workspaceID: workspaceID) != nil else { return sessionIDs }
        return Self.remainingDeletedAgentSessionReferences(sessionIDs, in: readback)
    }

    /// A committed unlink can outlive its window. Recover only the admitted bindings from the
    /// current canonical document, using the durable Agent carrier journal and its revision CAS.
    func settleDeletedAgentSessionReferencesInCanonicalWorkspace(
        _ sessionIDs: Set<UUID>, expectedTabIDs: [UUID: UUID], workspaceID: UUID,
        fileURL: URL, connectionID: UUID?
    ) async -> Set<UUID> {
        guard !sessionIDs.isEmpty else { return [] }
        guard let authority = domainWorkspaceAuthorityClient else { return sessionIDs }
        let origin = DomainCommandOrigin.appMCP(connectionID: connectionID)
        func readWorkspace() async -> (DomainWorkspaceSnapshot, WorkspaceModel)? {
            guard let snapshot = await authority.canonicalWorkspaceSnapshot(workspaceID),
                  snapshot.document.workspaceID == workspaceID, snapshot.document.fileURL == fileURL,
                  snapshot.health.acceptsMutations, !snapshot.document.metadata.isEphemeral,
                  let workspace = try? await WorkspaceFileDecodeCache.shared.documentPreparation.decode([snapshot]).models[workspaceID],
                  workspace.id == workspaceID, !workspace.composeTabsDecodeWasLossy
            else { return nil }
            return (snapshot, workspace)
        }
        for _ in 0 ..< 3 {
            guard let (snapshot, current) = await readWorkspace() else { return sessionIDs }
            var proposed = current
            let clearing = Self.clearDeletedAgentSessionReferences(sessionIDs, expectedTabIDs: expectedTabIDs, in: &proposed)
            guard !clearing.isEmpty else {
                return Self.remainingDeletedAgentSessionReferences(sessionIDs, in: current)
            }
            guard let document = try? await WorkspaceFileDecodeCache.shared.documentPreparation.document(for: proposed, fileURL: fileURL)
            else { return sessionIDs }
            let outcome = await authority.store.replaceWorkingAgentCarrier(
                document: document, workspaceRevision: snapshot.revisions.workingRevision,
                origin: origin, operationID: UUID(), validatesOrigin: {
                    await MainActor.run {
                        clearing.allSatisfy { AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: $0) }
                    }
                }
            )
            if outcome.errorCode == .stateConflict, outcome.diagnostic == "workspace_revision_mismatch" { continue }
            guard outcome.errorCode == nil, [.applied, .unchanged, .deduplicated].contains(outcome.disposition),
                  (outcome.resultingDigest ?? outcome.workspace?.document.contentDigest) == document.contentDigest,
                  let revision = outcome.after ?? outcome.workspace?.revisions
            else { return sessionIDs }
            if snapshot.revisions.dirtyRevision == nil {
                _ = try? await authority.saveFailClosed(
                    document, expectedWorkspaceRevision: revision.workingRevision,
                    expectedContentDigest: document.contentDigest, origin: origin
                )
            }
            guard let (_, readback) = await readWorkspace() else { return sessionIDs }
            let remaining = Self.remainingDeletedAgentSessionReferences(sessionIDs, in: readback)
            if remaining.isDisjoint(with: clearing) { return remaining }
        }
        return sessionIDs
    }

    private static func clearDeletedAgentSessionReferences(
        _ sessionIDs: Set<UUID>, expectedTabIDs: [UUID: UUID]?, in workspace: inout WorkspaceModel
    ) -> Set<UUID> {
        func matchingSessionID(_ tab: ComposeTabState) -> UUID? {
            guard let id = tab.activeAgentSessionID, sessionIDs.contains(id),
                  expectedTabIDs == nil || expectedTabIDs?[id] == tab.id
            else { return nil }
            return id
        }
        let now = Date()
        var changed = Set<UUID>()
        for index in workspace.composeTabs.indices {
            guard let id = matchingSessionID(workspace.composeTabs[index]) else { continue }
            workspace.composeTabs[index].activeAgentSessionID = nil
            workspace.composeTabs[index].lastModified = now
            changed.insert(id)
        }
        for index in workspace.stashedTabs.indices {
            guard let id = matchingSessionID(workspace.stashedTabs[index].tab) else { continue }
            workspace.stashedTabs[index].tab.activeAgentSessionID = nil
            workspace.stashedTabs[index].tab.lastModified = now
            changed.insert(id)
        }
        if !changed.isEmpty { workspace.dateModified = now }
        return changed
    }

    private static func remainingDeletedAgentSessionReferences(
        _ sessionIDs: Set<UUID>, in workspace: WorkspaceModel
    ) -> Set<UUID> {
        Set(workspace.composeTabs.compactMap(\.activeAgentSessionID))
            .union(workspace.stashedTabs.compactMap(\.tab.activeAgentSessionID))
            .intersection(sessionIDs)
    }

    @MainActor
    @discardableResult
    func compareAndSetActiveAgentSessionID(
        expected expectedSessionID: UUID?,
        replacement sessionID: UUID?,
        forTabID tabID: UUID,
        inWorkspaceID workspaceID: UUID? = nil
    ) -> Bool {
        for workspaceIndex in workspaces.indices where workspaceID == nil || workspaces[workspaceIndex].id == workspaceID {
            if let tabIndex = workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == tabID }) {
                guard workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID == expectedSessionID else { return false }
                workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID = sessionID
                workspaces[workspaceIndex].composeTabs[tabIndex].lastModified = Date()
                workspaces[workspaceIndex].dateModified = Date()
                markWorkspaceDirty(workspaceID: workspaces[workspaceIndex].id)
                return true
            }

            if let stashedIndex = workspaces[workspaceIndex].stashedTabs.firstIndex(where: { $0.tab.id == tabID }) {
                guard workspaces[workspaceIndex].stashedTabs[stashedIndex].tab.activeAgentSessionID == expectedSessionID else { return false }
                workspaces[workspaceIndex].stashedTabs[stashedIndex].tab.activeAgentSessionID = sessionID
                workspaces[workspaceIndex].stashedTabs[stashedIndex].tab.lastModified = Date()
                workspaces[workspaceIndex].dateModified = Date()
                markWorkspaceDirty(workspaceID: workspaces[workspaceIndex].id)
                return true
            }
        }
        return false
    }

    func updateComposeTab(_ tab: ComposeTabState, workspaceID: UUID? = nil, markDirty: Bool = true) {
        for workspaceIndex in workspaces.indices where workspaceID == nil || workspaces[workspaceIndex].id == workspaceID {
            if let tabIndex = workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == tab.id }) {
                let editedWorkspaceID = workspaces[workspaceIndex].id
                guard canPresentComposeTab(workspaceID: editedWorkspaceID, tabID: tab.id) else { return }
                let previous = workspaces[workspaceIndex].composeTabs[tabIndex]
                recordUnpublishedComposeTabEdit(tab, replacing: previous, workspaceID: editedWorkspaceID)
                workspaces[workspaceIndex].composeTabs[tabIndex] = tab
                recordSelectionRevisionIfChanged(
                    workspaceIndex: workspaceIndex,
                    tabIndex: tabIndex,
                    oldSelection: previous.selection,
                    newSelection: tab.selection,
                    reason: "updateComposeTab"
                )
                workspaces[workspaceIndex].dateModified = Date()
                if workspaces[workspaceIndex].id == activeWorkspaceID {
                    promptViewModel.refreshComposeTabsFromWorkspace(workspaces[workspaceIndex], syncPromptTextFor: tab.id)
                }
                if markDirty {
                    markWorkspaceDirty()
                }
                return
            }
        }
    }

    /// Performs one selection mirror attempt. The coordinator owns identity fencing and repair.
    @MainActor
    func applySelectionMirrorAttempt(
        _ selection: StoredSelection,
        forTabID tabID: UUID,
        workspaceID: UUID
    ) async {
        guard let active = activeWorkspace,
              active.id == workspaceID,
              active.activeComposeTabID == tabID
        else { return }

        beginApplyingTabContext(forTabID: tabID)
        defer { endApplyingTabContext(forTabID: tabID) }
        await fileManager.applyStoredSelection(selection)
        promptViewModel.tokenCountingViewModel.markDirty(.selection)
    }

    /// Publishes canonical selection for the exact tab; only the active tab updates the file UI.
    @MainActor
    func applyStoredSelectionMirrorForReadFileAutoSelection(
        for identity: WorkspaceSelectionIdentity
    ) async -> WorkspaceSelectionCoordinator.SelectionMirrorOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard let active = activeWorkspace,
              active.id == identity.workspaceID,
              let tab = composeTab(for: identity)
        else { return .invalidated }
        if active.activeComposeTabID != identity.tabID {
            updateComposeTabSelectionPresentation(tab.selection, for: identity)
            return .converged
        }

        let outcome: WorkspaceSelectionCoordinator.SelectionMirrorOutcome
        if let selectionCoordinator {
            outcome = await selectionCoordinator.mirrorSelectionToActiveUI(tab.selection, forTabID: identity.tabID)
        } else {
            await applySelectionMirrorAttempt(
                tab.selection,
                forTabID: identity.tabID,
                workspaceID: identity.workspaceID
            )
            outcome = composeTab(for: identity)?.selection == tab.selection ? .converged : .invalidated
        }
        guard !Task.isCancelled, outcome != .cancelled else { return .cancelled }
        guard let current = activeWorkspace,
              current.id == identity.workspaceID,
              let currentTab = composeTab(for: identity)
        else { return .invalidated }
        if current.activeComposeTabID != identity.tabID {
            updateComposeTabSelectionPresentation(currentTab.selection, for: identity)
            return .converged
        }
        return outcome
    }

    func updateComposeTabSelectionPresentation(_ selection: StoredSelection, forTabID tabID: UUID) {
        promptViewModel.updateComposeTabSelectionPresentation(selection, forTabID: tabID)
    }

    func updateComposeTabSelectionPresentation(
        _ selection: StoredSelection,
        for identity: WorkspaceSelectionIdentity
    ) {
        guard activeWorkspaceID == identity.workspaceID else { return }
        promptViewModel.updateComposeTabSelectionPresentation(selection, forTabID: identity.tabID)
    }

    /// Keeps MCP-owned compose-tab selection canonical across the exact peer hosts that were
    /// open when the source mutation registered. Host generations prevent delayed work from
    /// crossing a manager replacement/reopen boundary, and closing windows are rechecked before
    /// any canonical or UI mutation occurs.
    @MainActor
    func propagateMCPSelectionToPeerHosts(_ propagation: MCPSelectionPeerPropagation) async {
        var visitedManagers = Set<ObjectIdentifier>()
        visitedManagers.insert(ObjectIdentifier(self))
        for window in WindowStatesManager.shared.allWindows {
            guard !window.isClosing else { continue }
            let peer = window.workspaceManager
            let peerMutationFence = MCPSelectionPeerMutationFence(
                hostID: peer.mcpSelectionPropagationHostID
            )
            guard propagation.peerHostIDs.contains(peerMutationFence.hostID),
                  peer.canCommitMCPSelectionPeerMutation(peerMutationFence),
                  visitedManagers.insert(ObjectIdentifier(peer)).inserted,
                  let tab = peer.composeTab(for: propagation.identity)
            else { continue }

            if let peerCoordinator = peer.selectionCoordinator {
                _ = await peerCoordinator.persistSelection(
                    propagation.selection,
                    for: propagation.identity,
                    source: .mcpPeerContext,
                    mirrorToUIIfActive: propagation.mirrorToUIIfActive,
                    peerSourceRevision: propagation.sourceRevision,
                    peerMutationFence: peerMutationFence
                )
            } else {
                guard peer.canCommitMCPSelectionPeerMutation(peerMutationFence),
                      peer.acceptMCPPeerSelectionRevision(
                          propagation.sourceRevision,
                          for: propagation.identity
                      ) else { continue }
                if tab.selection != propagation.selection {
                    guard peer.canCommitMCPSelectionPeerMutation(peerMutationFence) else { continue }
                    var updatedTab = tab
                    updatedTab.selection = propagation.selection
                    _ = peer.updateComposeTabStoredOnly(
                        updatedTab,
                        inWorkspaceID: propagation.identity.workspaceID
                    )
                }
                guard peer.canCommitMCPSelectionPeerMutation(peerMutationFence) else { continue }
                peer.updateComposeTabSelectionPresentation(
                    propagation.selection,
                    for: propagation.identity
                )
                if propagation.mirrorToUIIfActive,
                   peer.canCommitMCPSelectionPeerMutation(peerMutationFence),
                   peer.activeWorkspace?.id == propagation.identity.workspaceID,
                   peer.activeWorkspace?.activeComposeTabID == propagation.identity.tabID
                {
                    await peer.applySelectionMirrorAttempt(
                        propagation.selection,
                        forTabID: propagation.identity.tabID,
                        workspaceID: propagation.identity.workspaceID
                    )
                }
            }
        }
    }

    /// Silent "stored-only" update: updates the compose tab in the backing store
    /// without reloading PromptViewModel's compose tabs or publishing snapshots.
    /// Used by MCP virtual context commits to avoid triggering empty live-UI snapshots.
    @MainActor
    func updateComposeTabStoredOnly(_ tab: ComposeTabState) {
        guard let workspaceID = workspaces.first(where: { workspace in
            workspace.composeTabs.contains(where: { $0.id == tab.id })
        })?.id else { return }
        _ = updateComposeTabStoredOnly(tab, inWorkspaceID: workspaceID)
    }

    /// Workspace-qualified stored update. Preserve first-match lookup for duplicate IDs;
    /// dirty the workspace that was actually mutated rather than whichever workspace is active.
    @MainActor
    @discardableResult
    func updateComposeTabStoredOnly(_ tab: ComposeTabState, inWorkspaceID workspaceID: UUID) -> Bool {
        guard canPresentComposeTab(workspaceID: workspaceID, tabID: tab.id),
              let workspaceIndex = workspaces.firstIndex(where: { $0.id == workspaceID }),
              let tabIndex = workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == tab.id })
        else { return false }

        let previous = workspaces[workspaceIndex].composeTabs[tabIndex]
        // Selection equality alone must not discard session-identity or other content edits.
        guard previous != tab else { return true }
        var updatedTab = tab
        updatedTab.lastModified = Date()
        var replacement = workspaces[workspaceIndex]
        replacement.composeTabs[tabIndex] = updatedTab
        replacement.dateModified = Date()
        // The snapshot path's indexed identity proof is an optimization, not lookup authority:
        // ambiguous/unresolvable IDs still mutate the first match through generic maintenance.
        if workspaceIndexMap[workspaceID] == workspaceIndex,
           modelRoutingTabIndexes[workspaceID]?[tab.id] == tabIndex,
           previous.activeAgentSessionID == updatedTab.activeAgentSessionID
        {
            composeTabPresentationPublication = (workspaceID, [tab.id])
        }
        recordUnpublishedComposeTabEdit(updatedTab, replacing: previous, workspaceID: workspaceID)
        workspaces[workspaceIndex] = replacement
        // Synchronous publication subscribers can reorder or remove either owner.
        // Reacquire both identities; a removed target must not revise its former neighbor.
        if let storedWorkspaceIndex = workspaces.firstIndex(where: { $0.id == workspaceID }),
           let storedTabIndex = workspaces[storedWorkspaceIndex].composeTabs.firstIndex(where: { $0.id == tab.id })
        {
            recordSelectionRevisionIfChanged(
                workspaceIndex: storedWorkspaceIndex,
                tabIndex: storedTabIndex,
                oldSelection: previous.selection,
                newSelection: updatedTab.selection,
                reason: "updateComposeTabStoredOnly"
            )
        }

        // Important: do NOT call promptViewModel.loadComposeTabsFromWorkspace(...)
        // and do NOT publish snapshots here. We only persist the stored tab data.
        bumpStateVersion(for: workspaceID)
        return true
    }

    struct WorkspaceTabSliceRebasePlan: Equatable {
        let identity: WorkspaceSelectionIdentity
        let fullPath: String
        let expectedRanges: [LineRange]
        let rebasedRanges: [LineRange]

        init?(
            identity: WorkspaceSelectionIdentity,
            fullPath: String,
            expectedRanges: [LineRange],
            rebasedRanges: [LineRange]
        ) {
            guard let standardizedFullPath = StoredSelectionPathNormalization.standardizedPath(fullPath) else {
                return nil
            }
            self.identity = identity
            self.fullPath = standardizedFullPath
            self.expectedRanges = SliceRangeMath.normalize(expectedRanges)
            self.rebasedRanges = SliceRangeMath.normalize(rebasedRanges)
        }
    }

    nonisolated static func rebasedStoredSelectionSlices(
        _ selection: StoredSelection,
        for fullPath: String,
        transform: ([LineRange]) -> [LineRange]
    ) -> StoredSelection? {
        guard let standardizedFullPath = StoredSelectionPathNormalization.standardizedPath(fullPath) else {
            return nil
        }

        let normalizedSlices = StoredSelectionPathNormalization.standardizedSlices(selection.slices)
        guard let existingRanges = normalizedSlices[standardizedFullPath] else {
            return nil
        }

        let nextRanges = SliceRangeMath.normalize(transform(existingRanges))
        return storedSelection(
            selection,
            replacingSlices: normalizedSlices,
            for: standardizedFullPath,
            with: nextRanges
        )
    }

    nonisolated static func rebasedStoredSelectionSlices(
        _ selection: StoredSelection,
        applying plan: WorkspaceTabSliceRebasePlan
    ) -> StoredSelection? {
        let normalizedSlices = StoredSelectionPathNormalization.standardizedSlices(selection.slices)
        guard let currentRanges = normalizedSlices[plan.fullPath] else {
            return nil
        }
        let normalizedCurrent = SliceRangeMath.normalize(currentRanges)
        if normalizedCurrent == plan.rebasedRanges {
            return nil
        }
        guard normalizedCurrent == plan.expectedRanges else {
            return nil
        }
        return storedSelection(
            selection,
            replacingSlices: normalizedSlices,
            for: plan.fullPath,
            with: plan.rebasedRanges
        )
    }

    private nonisolated static func storedSelection(
        _ selection: StoredSelection,
        replacingSlices normalizedSlices: [String: [LineRange]],
        for standardizedFullPath: String,
        with nextRanges: [LineRange]
    ) -> StoredSelection? {
        var nextSlices = normalizedSlices
        if nextRanges.isEmpty {
            nextSlices.removeValue(forKey: standardizedFullPath)
        } else {
            nextSlices[standardizedFullPath] = nextRanges
        }

        guard nextSlices != selection.slices else { return nil }
        return StoredSelection(
            selectedPaths: selection.selectedPaths,
            manualCodemapPaths: selection.manualCodemapPaths,
            slices: nextSlices,
            codemapAutoEnabled: selection.codemapAutoEnabled
        )
    }

    nonisolated static func normalizedPresetPath(_ rawPath: String) -> String? {
        WorkspacePresetSelectionComparison.normalizedLegacyComparisonPath(rawPath)
    }

    nonisolated static func isPresetSelectionDirty(
        presetPaths: [String],
        selectionPaths: [(absolute: String, relative: String)]
    ) -> Bool {
        WorkspacePresetSelectionComparison.isDirty(
            presetPaths: presetPaths,
            selectionPaths: selectionPaths
        )
    }

    @MainActor
    func dropSlicesForFileAcrossTabs(fullPath: String) {
        rebaseSlicesForFileAcrossTabs(fullPath: fullPath) { _ in [] }
    }

    @MainActor
    func rebaseSlicesForFileAcrossTabs(
        fullPath: String,
        transform: ([LineRange]) -> [LineRange]
    ) {
        guard let workspaceID = activeWorkspaceID,
              let wi = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }

        let tabs = workspaces[wi].composeTabs
        guard !tabs.isEmpty else { return }

        for var tab in tabs {
            #if DEBUG
                MCPApplyEditsRebaseProbeRecorder.recordTabInspection(fullPath: fullPath)
            #endif
            guard !tab.selection.slices.isEmpty,
                  let nextSelection = Self.rebasedStoredSelectionSlices(tab.selection, for: fullPath, transform: transform)
            else { continue }

            tab.selection = nextSelection
            tab.lastModified = Date()
            #if DEBUG
                MCPApplyEditsRebaseProbeRecorder.recordTabWrite(fullPath: fullPath)
            #endif
            updateComposeTabStoredOnly(tab)
        }
    }

    @MainActor
    func rebaseSlicesForFileAcrossTabs(
        fullPath: String,
        asyncTransform: @Sendable (UUID, [LineRange]) async -> [LineRange]
    ) async {
        guard let standardizedFullPath = StoredSelectionPathNormalization.standardizedPath(fullPath),
              let workspaceID = activeWorkspaceID,
              let workspace = workspaces.first(where: { $0.id == workspaceID }) else { return }
        let targets = workspace.composeTabs.map {
            (identity: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: $0.id), fullPath: standardizedFullPath)
        }
        await rebaseSlicesForFilesAcrossTabs(targets: targets) { identity, _, ranges in
            await asyncTransform(identity.tabID, ranges)
        }
    }

    @MainActor
    func rebaseSlicesForFilesAcrossTabs(
        targets: [(identity: WorkspaceSelectionIdentity, fullPath: String)],
        asyncTransform: @Sendable (WorkspaceSelectionIdentity, String, [LineRange]) async -> [LineRange]
    ) async {
        var seen = Set<String>()
        var plans: [WorkspaceTabSliceRebasePlan] = []
        for target in targets {
            guard let standardizedFullPath = StoredSelectionPathNormalization.standardizedPath(target.fullPath) else {
                continue
            }
            let dedupeKey = "\(target.identity.workspaceID.uuidString):\(target.identity.tabID.uuidString):\(standardizedFullPath)"
            guard seen.insert(dedupeKey).inserted else { continue }
            guard let currentTab = composeTab(for: target.identity),
                  !currentTab.selection.slices.isEmpty
            else { continue }
            let currentSlices = StoredSelectionPathNormalization.standardizedSlices(currentTab.selection.slices)
            guard let currentRanges = currentSlices[standardizedFullPath] else { continue }
            let nextRanges = await asyncTransform(target.identity, standardizedFullPath, currentRanges)
            if let plan = WorkspaceTabSliceRebasePlan(
                identity: target.identity,
                fullPath: standardizedFullPath,
                expectedRanges: currentRanges,
                rebasedRanges: nextRanges
            ) {
                plans.append(plan)
            }
        }
        await applyPlannedSliceRebasesAcrossTabs(plans)
    }

    @MainActor
    func applyPlannedSliceRebasesAcrossTabs(_ plans: [WorkspaceTabSliceRebasePlan]) async {
        var seen = Set<String>()
        for plan in plans {
            let dedupeKey = "\(plan.identity.workspaceID.uuidString):\(plan.identity.tabID.uuidString):\(plan.fullPath)"
            guard seen.insert(dedupeKey).inserted else { continue }
            #if DEBUG
                MCPApplyEditsRebaseProbeRecorder.recordTabInspection(fullPath: plan.fullPath)
            #endif
            for _ in 0 ..< 3 {
                guard var latestTab = composeTab(for: plan.identity),
                      let nextSelection = Self.rebasedStoredSelectionSlices(latestTab.selection, applying: plan)
                else { break }

                let expectedSelection = latestTab.selection
                let persistedSelection: StoredSelection
                if let selectionCoordinator {
                    persistedSelection = await selectionCoordinator.persistSelection(
                        nextSelection,
                        for: plan.identity,
                        source: .mcpTabContext,
                        mirrorToUIIfActive: true,
                        expectedCurrentSelection: expectedSelection
                    )
                } else {
                    latestTab.selection = nextSelection
                    latestTab.lastModified = Date()
                    persistedSelection = updateComposeTabStoredOnly(
                        latestTab,
                        inWorkspaceID: plan.identity.workspaceID
                    ) ? nextSelection : expectedSelection
                }
                guard persistedSelection == nextSelection else { continue }
                #if DEBUG
                    MCPApplyEditsRebaseProbeRecorder.recordTabWrite(fullPath: plan.fullPath)
                #endif
                break
            }
        }
    }

    // ─────────────────────────────────────────────────────────────
    // MARK: - State helpers

    /// Only normalize the fields that the initial Default/Chat initialization can supply.
    /// Any other difference, including a live draft not yet in the workspace model, requires saving.
    private func departureHasOnlyStartupState(workspaceID: UUID) -> Bool {
        guard let (startup, digest) = startupDefaultDeparture, startup.id == workspaceID,
              activeWorkspaceID == workspaceID, domainWorkspaceDigestsByID[workspaceID] == digest,
              let revisions = domainWorkspaceRevisionsByID[workspaceID], revisions.dirtyRevision == nil,
              !hasUnsavedWorkingPublication(workspaceID: workspaceID),
              var current = workspace(withID: workspaceID), current.composeTabs.count == 1,
              !current.normalizationRequiresSave, !current.composeTabsDecodeWasLossy,
              let tab = startup.composeTabs.first, promptViewModel.activeComposeTabID == tab.id,
              !isSnapshotCommitSuspended(forTabID: tab.id),
              promptViewModel.selectedCopyPresetID == (startup.copyPresetId ?? BuiltInCopyPresets.standard.id),
              promptViewModel.selectedChatPresetID == (startup.chatPresetId ?? ChatPreset.BuiltIn.chat.id),
              promptViewModel.workingCopyCustomizations == (startup.copyCustomizations ?? .init())
        else { return false }
        if let chatID = current.composeTabs[0].activeChatSessionID {
            guard isUnusedAutomaticChat?(chatID) == true else { return false }
        }
        let (name, _) = activeComposeTabContext()
        var live = collectComposeTabSnapshot(name: name, base: current.composeTabs[0])
        if let canonical = selectionCoordinator?.activeSelectionSnapshot(flushPendingUI: false),
           canonical.tabID == tab.id, canonical.selection != tab.selection
        {
            return false
        }
        live.activeChatSessionID = nil
        live.lastModified = tab.lastModified
        guard live == tab else { return false }
        current.composeTabs[0].lastModified = tab.lastModified
        current.composeTabs[0].activeChatSessionID = nil
        current.dateModified = startup.dateModified
        if current.currentPromptText == tab.promptText { current.currentPromptText = startup.currentPromptText }
        return current == startup
    }

    /// ─────────────────────────────────────────────────────────────
    private func updateWorkspaceState(
        _ workspace: inout WorkspaceModel,
        with state: (
            expandedFolders: [String],
            selection: StoredSelection,
            promptText: String,
            promptIDs: [UUID]
        )
    ) {
        workspace.currentPromptText = state.promptText
        workspace.selectedMetaPromptIDs = state.promptIDs
        workspace.copyPresetId = promptViewModel.selectedCopyPresetID
        workspace.copyCustomizations = promptViewModel.workingCopyCustomizations
        workspace.chatPresetId = promptViewModel.selectedChatPresetID
        workspace.dateModified = Date()
    }

    private func workspaceCaptureMirrorsMatch(
        _ workspace: WorkspaceModel,
        promptText: String,
        promptIDs: [UUID]
    ) -> Bool {
        workspace.currentPromptText == promptText
            && workspace.selectedMetaPromptIDs == promptIDs
            && workspace.copyPresetId == promptViewModel.selectedCopyPresetID
            && workspace.copyCustomizations == promptViewModel.workingCopyCustomizations
            && workspace.chatPresetId == promptViewModel.selectedChatPresetID
    }

    @discardableResult
    private func captureActiveTabSnapshotForWorkspaceIndex(
        _ index: Int, source: WorkspaceSaveSource = .pollAndSaveState, publishWorkingCapture: Bool = true
    ) -> ComposeTabState? {
        guard workspaces.indices.contains(index) else { return nil }
        var workspace = workspaces[index]
        // Live editor contents belong to the presented tab, even if a document publication
        // has just changed the manager's model. A mismatch cannot be captured into either tab.
        if let presented = promptViewModel.presentedComposeTabSelection,
           presented.workspaceID != workspace.id || presented.tabID != workspace.activeComposeTabID
        {
            return nil
        }
        let (name, _) = activeComposeTabContext()
        if let activeTabID = workspace.activeComposeTabID,
           let tabIndex = workspace.composeTabs.firstIndex(where: { $0.id == activeTabID })
        {
            guard !isSnapshotCommitSuspended(forTabID: activeTabID) else { return nil }
            #if DEBUG
                debugSelectionOwnerTraceEvent("save.capture.before", workspace: workspace)
            #endif
            let storedSelection = workspace.composeTabs[tabIndex].selection
            var snapshot = collectComposeTabSnapshot(name: name, base: workspace.composeTabs[tabIndex])
            let liveUISelection = snapshot.selection
            let canonical = selectionCoordinator?.activeSelectionSnapshot(flushPendingUI: false)
            let saveSelection = Self.selectionForSaveSnapshot(
                liveUISelection: liveUISelection,
                storedSelection: storedSelection,
                canonicalSelection: canonical?.selection,
                canonicalTabID: canonical?.tabID,
                activeTabID: activeTabID
            )
            snapshot.selection = saveSelection.selection
            let storedTab = workspace.composeTabs[tabIndex]
            // The caller still owns dirty-state persistence and interrupted-save convergence.
            // This guard only avoids publishing a capture that adds timestamps without content.
            let tabChanged = Self.composeTabSnapshotHasMeaningfulChanges(snapshot, comparedTo: storedTab, touchModified: false)
            guard tabChanged || !workspaceCaptureMirrorsMatch(workspace, promptText: snapshot.promptText, promptIDs: snapshot.selectedMetaPromptIDs)
            else { return nil }
            if !tabChanged { snapshot.lastModified = storedTab.lastModified }
            recordUnpublishedComposeTabEdit(snapshot, replacing: storedTab, workspaceID: workspace.id)
            workspace.composeTabs[tabIndex] = snapshot
            updateWorkspaceState(
                &workspace,
                with: (snapshot.expandedFolders, snapshot.selection, snapshot.promptText, snapshot.selectedMetaPromptIDs)
            )
            if workspaces[index].composeTabs[tabIndex].activeAgentSessionID == snapshot.activeAgentSessionID,
               workspaces[index].composeTabs[tabIndex].id == snapshot.id
            {
                composeTabPresentationPublication = (workspace.id, [snapshot.id])
            }
            workspaces[index] = workspace
            if publishWorkingCapture {
                publishWorkingDocumentToDomainAuthority(workspace)
                #if DEBUG
                    workspaceSaveCapturePublicationCountByWorkspaceIDForTesting[workspace.id, default: 0] += 1
                #endif
            }
            let metadata = workspaceSaveMetadata(for: workspace, source: source)
            workspaceSaveTracer.capture(
                metadata: metadata,
                url: workspaceFileURL(for: workspace),
                liveUI: liveUISelection,
                stored: storedSelection,
                canonical: canonical?.selection,
                chosenOwner: saveSelection.owner
            )
            #if DEBUG
                debugSelectionOwnerTraceEvent("save.capture.after", workspace: workspace)
            #endif
            return snapshot
        } else {
            let legacy = collectWorkspaceState()
            guard !workspaceCaptureMirrorsMatch(workspace, promptText: legacy.promptText, promptIDs: legacy.promptIDs) else { return nil }
            updateWorkspaceState(&workspace, with: legacy)
            composeTabPresentationPublication = (workspace.id, [])
            workspaces[index] = workspace
            if publishWorkingCapture {
                publishWorkingDocumentToDomainAuthority(workspace)
                #if DEBUG
                    workspaceSaveCapturePublicationCountByWorkspaceIDForTesting[workspace.id, default: 0] += 1
                #endif
            }
            return nil
        }
    }

    private func reloadComposeTabsAfterSaveCaptureIfNeeded(
        _ workspace: WorkspaceModel,
        capturedSnapshot: ComposeTabState?
    ) {
        let activeTabID = resolvePresentableComposeTabSelection(in: workspace, preserving: promptViewModel.presentedComposeTabSelection)
        if capturedSnapshot?.id == activeTabID,
           promptViewModel.activeComposeTabID == activeTabID,
           promptViewModel.currentComposeTabs.map(\.id) == workspace.composeTabs.map(\.id),
           promptViewModel.currentComposeTabs.filter({ $0.id != activeTabID })
           == workspace.composeTabs.filter({ $0.id != activeTabID })
        {
            return
        }
        guard promptViewModel.currentComposeTabs != workspace.composeTabs
            || promptViewModel.activeComposeTabID != activeTabID
        else { return }
        promptViewModel.refreshComposeTabsFromWorkspace(workspace)
        #if DEBUG
            savePathComposeTabReloadCountForTesting += 1
        #endif
    }

    func persistAgentAdmission(
        _ identity: AgentProvisionalAdmissionIdentity,
        source: WorkspaceSaveSource = .agentSessionLifecycleAdmission,
        timing: WorkspaceAgentAdmissionTiming? = nil
    ) async -> AgentAdmissionPersistenceReceipt {
        // The initiating admission owns this unpublished proposal. A peer catalog refresh
        // may legitimately replace the window projection; it never inherits the proposal.
        let activation = rootActivationGeneration
        let provisionalTab: ComposeTabState? = workspace(withID: identity.workspaceID).flatMap { local in
            guard !local.isEphemeral,
                  WorkspaceAgentAdmissionDocument.recoveryProjection(in: local, identity: identity).containsIdentity else { return nil }
            return local.composeTabs.first(where: { $0.id == identity.tabID })
        }
        func ownsActivation() -> Bool {
            !Task.isCancelled && !isPreparingForWindowClose && !isSwitchingWorkspace
                && activeWorkspaceID == identity.workspaceID && rootActivationGeneration == activation
        }
        let receipt = await persistAgentAdmissionAttempt(identity, source: source, timing: timing)
        // A pre-commit conflict may have been a peer's ordinary save. Reconcile through the
        // existing document/protected-identity owner once, then save the same provisional tab.
        // A working commit (including one later superseded) belongs to recovery, never replay.
        guard receipt.commitEvidence == .none, !receipt.outcome.workingCommitted,
              receipt.outcome.normalizedFailureCategory == .authorityRevisionConflict
              || receipt.outcome.normalizedFailureCategory == .workspaceChanged,
              ownsActivation(), let provisionalTab,
              let client = domainWorkspaceAuthorityClient,
              let refresh = domainCatalogRefreshAwaiter,
              let before = await client.canonicalWorkspaceSnapshot(identity.workspaceID),
              ownsActivation(), before.health.acceptsMutations, before.revisions.dirtyRevision == nil,
              let canonicalBefore = try? Self.decodeDomainWorkspaceProjection(
                  documentBytes: before.document.documentBytes, fileURL: before.document.fileURL
              ),
              case .absent = WorkspaceAgentAdmissionDocument.recoveryProjection(in: canonicalBefore, identity: identity)
        else { return receipt }
        timing?.begin(.catalogRefresh)
        let didRefresh = await refresh()
        timing?.end()
        guard didRefresh, ownsActivation(),
              let after = await client.canonicalWorkspaceSnapshot(identity.workspaceID),
              ownsActivation(), after.health.acceptsMutations,
              let canonicalAfter = try? Self.decodeDomainWorkspaceProjection(
                  documentBytes: after.document.documentBytes, fileURL: after.document.fileURL
              )
        else { return receipt }

        // An own save may have settled while projection was awaited. Exact canonical evidence
        // is stronger than the lost response; do not publish the same identity again.
        if WorkspaceAgentAdmissionDocument.recoveryProjection(in: canonicalAfter, identity: identity).containsIdentity {
            let evidence: AgentAdmissionPersistenceCommitEvidence = after.revisions.dirtyRevision == nil
                ? .saved(revision: after.revisions.savedRevision, digest: after.document.contentDigest)
                : .canonicalWorking(revision: after.revisions.workingRevision, digest: after.document.contentDigest)
            return AgentAdmissionPersistenceReceipt(outcome: receipt.outcome, commitEvidence: evidence)
        }
        guard ownsActivation(), after.revisions.dirtyRevision == nil,
              case .absent = WorkspaceAgentAdmissionDocument.recoveryProjection(in: canonicalAfter, identity: identity),
              let index = workspaces.firstIndex(where: { $0.id == identity.workspaceID && !$0.isEphemeral }),
              let baseline = fullDocumentWriteBaseline(workspaceID: identity.workspaceID),
              baseline.workingRevision == after.revisions.workingRevision,
              baseline.contentDigest == after.document.contentDigest,
              baseline.fileURL == after.document.fileURL
        else { return receipt }
        let current = workspaces[index]
        switch WorkspaceAgentAdmissionDocument.recoveryProjection(in: current, identity: identity) {
        case .absent:
            workspaces[index].composeTabs.append(provisionalTab)
        case .removed:
            guard current.composeTabs.first(where: { $0.id == identity.tabID }) == provisionalTab else { return receipt }
        case .conflict:
            return receipt
        }
        guard ownsActivation() else { return receipt }
        markWorkspaceDirty(workspaceID: identity.workspaceID)
        return await persistAgentAdmissionAttempt(identity, source: source, timing: timing)
    }

    private func persistAgentAdmissionAttempt(
        _ identity: AgentProvisionalAdmissionIdentity,
        source: WorkspaceSaveSource,
        timing: WorkspaceAgentAdmissionTiming?
    ) async -> AgentAdmissionPersistenceReceipt {
        timing?.recordSaveAttempt()
        let outcome = await pollAndSaveStateWithOutcomeAsync(
            workspaceID: identity.workspaceID,
            source: source,
            allowRetainedAgentAdmissionRecoveryRetry: false,
            publishWorkingCapture: false,
            requiringAgentAdmission: identity
        )
        guard let workspace = workspace(withID: identity.workspaceID), !workspace.isEphemeral else {
            return AgentAdmissionPersistenceReceipt(outcome: outcome, commitEvidence: .none)
        }

        #if DEBUG
            if await agentAdmissionPersistenceVerificationHandlerForTesting?(
                identity.workspaceID
            ) == false {
                return AgentAdmissionPersistenceReceipt(outcome: outcome, commitEvidence: .none)
            }
        #endif

        if let domainWorkspaceAuthorityClient,
           let snapshot = await domainWorkspaceAuthorityClient.canonicalWorkspaceSnapshot(identity.workspaceID),
           let canonical = try? Self.decodeDomainWorkspaceProjection(
               documentBytes: snapshot.document.documentBytes,
               fileURL: snapshot.document.fileURL
           ),
           WorkspaceAgentAdmissionDocument.recoveryProjection(in: canonical, identity: identity).containsIdentity
        {
            let evidence: AgentAdmissionPersistenceCommitEvidence = if snapshot.revisions.dirtyRevision == nil {
                .saved(
                    revision: snapshot.revisions.savedRevision,
                    digest: snapshot.document.contentDigest
                )
            } else {
                .canonicalWorking(
                    revision: snapshot.revisions.workingRevision,
                    digest: snapshot.document.contentDigest
                )
            }
            return AgentAdmissionPersistenceReceipt(outcome: outcome, commitEvidence: evidence)
        }

        guard domainWorkspaceAuthorityClient == nil,
              outcome.acceptedForLifecycleAdmission,
              let data = try? Data(contentsOf: workspaceFileURL(for: workspace)),
              let persisted = try? Self.decodeDomainWorkspaceProjection(
                  documentBytes: data,
                  fileURL: workspaceFileURL(for: workspace)
              ),
              WorkspaceAgentAdmissionDocument.recoveryProjection(in: persisted, identity: identity).containsIdentity,
              let document = try? DomainWorkspaceDocument.decode(
                  documentBytes: data,
                  fileURL: workspaceFileURL(for: workspace)
              )
        else {
            return AgentAdmissionPersistenceReceipt(outcome: outcome, commitEvidence: .none)
        }
        return AgentAdmissionPersistenceReceipt(
            outcome: outcome,
            commitEvidence: .saved(revision: nil, digest: document.contentDigest)
        )
    }

    func recoverProvisionalAgentAdmission(
        _ identity: AgentProvisionalAdmissionIdentity
    ) async -> AgentAdmissionRecoveryOutcome {
        await recoverProvisionalAgentAdmission(identity, mutation: .removeTab)
    }

    func recoverProvisionalAgentSessionBinding(
        _ identity: AgentProvisionalAdmissionIdentity
    ) async -> AgentAdmissionRecoveryOutcome {
        await recoverProvisionalAgentAdmission(identity, mutation: .clearBinding)
    }

    private func recoverProvisionalAgentAdmission(
        _ identity: AgentProvisionalAdmissionIdentity,
        mutation: AgentAdmissionRecoveryMutation
    ) async -> AgentAdmissionRecoveryOutcome {
        agentAdmissionRecoveryOwners.insert(identity)
        let key = AgentAdmissionRecoveryKey(identity: identity, mutation: mutation)
        if let existing = agentAdmissionRecoveryTasks[key] {
            #if DEBUG
                await agentAdmissionRecoveryDidCoalesceHandlerForTesting?(identity)
            #endif
            return await existing.task.value
        }
        let token = UUID()
        let task = Task<AgentAdmissionRecoveryOutcome, Never> { @MainActor [weak self] in
            guard let self else {
                return AgentAdmissionRecoveryOutcome.failed(.workspaceChanged)
            }
            return await performProvisionalAgentAdmissionRecovery(key)
        }
        agentAdmissionRecoveryTasks[key] = (token, task)
        let outcome = await task.value
        if agentAdmissionRecoveryTasks[key]?.token == token {
            agentAdmissionRecoveryTasks.removeValue(forKey: key)
        }
        switch outcome {
        case .retryablePartial, .failed, .blockedManual:
            break
        case .recovered, .alreadyRecovered, .localOnly, .ownershipChanged:
            finishProvisionalAgentAdmissionRecovery(identity)
        }
        return outcome
    }

    func finishProvisionalAgentAdmissionRecovery(
        _ identity: AgentProvisionalAdmissionIdentity
    ) {
        agentAdmissionRecoveryOwners.remove(identity)
        agentAdmissionRecoveryWorkingCommits = agentAdmissionRecoveryWorkingCommits.filter {
            $0.key.identity != identity
        }
    }

    private struct InMemoryAdmissionRemoval {
        let workspaceIndex: Int
        let stateVersion: Int
    }

    private struct PreparedInMemoryAdmissionRemoval {
        let workspaceIndex: Int
        let recoveredWorkspace: WorkspaceModel?
        let promptMutation: PromptAdmissionRecoveryMutation?
        let stateVersion: Int
    }

    private enum PromptAdmissionRecoveryMutation {
        case remove(PromptViewModel.ProvisionalAgentAdmissionProjectionRemoval)
        case replace(WorkspaceModel)
    }

    private func prepareProvisionalAdmissionRemovalFromMemory(
        _ identity: AgentProvisionalAdmissionIdentity,
        mutation: AgentAdmissionRecoveryMutation
    ) -> PreparedInMemoryAdmissionRemoval? {
        guard let index = workspaceIndex(for: identity.workspaceID) else { return nil }
        let projection = WorkspaceAgentAdmissionDocument.recoveryProjection(
            in: workspaces[index],
            identity: identity,
            mutation: mutation
        )
        let recoveredWorkspace: WorkspaceModel?
        switch projection {
        case .conflict: return nil
        case .absent: recoveredWorkspace = nil
        case let .removed(recovered): recoveredWorkspace = recovered
        }
        let promptMutation: PromptAdmissionRecoveryMutation?
        if activeWorkspaceID == identity.workspaceID {
            switch mutation {
            case .removeTab:
                guard let prepared = promptViewModel.prepareProvisionalAgentAdmissionProjectionRemoval(identity)
                else { return nil }
                promptMutation = .remove(prepared)
            case .clearBinding:
                var live = workspaces[index]
                live.composeTabs = promptViewModel.currentComposeTabs
                live.stashedTabs = promptViewModel.currentStashedTabs
                live.activeComposeTabID = promptViewModel.activeComposeTabID
                switch WorkspaceAgentAdmissionDocument.recoveryProjection(
                    in: live,
                    identity: identity,
                    mutation: mutation
                ) {
                case .conflict:
                    return nil
                case .absent:
                    promptMutation = nil
                case let .removed(recovered):
                    promptMutation = .replace(recovered)
                }
            }
        } else {
            promptMutation = nil
        }
        return PreparedInMemoryAdmissionRemoval(
            workspaceIndex: index,
            recoveredWorkspace: recoveredWorkspace,
            promptMutation: promptMutation,
            stateVersion: stateVersionByWorkspaceID[identity.workspaceID, default: 0]
        )
    }

    private func applyProvisionalAdmissionRemovalFromMemory(
        _ removal: PreparedInMemoryAdmissionRemoval,
        identity: AgentProvisionalAdmissionIdentity
    ) -> InMemoryAdmissionRemoval? {
        guard workspaces.indices.contains(removal.workspaceIndex),
              workspaces[removal.workspaceIndex].id == identity.workspaceID
        else { return nil }
        if let recoveredWorkspace = removal.recoveredWorkspace {
            workspaces[removal.workspaceIndex] = recoveredWorkspace
        }
        if let promptMutation = removal.promptMutation {
            switch promptMutation {
            case let .remove(promptRemoval):
                promptViewModel.applyProvisionalAgentAdmissionProjectionRemoval(promptRemoval)
            case let .replace(workspace):
                promptViewModel.loadComposeTabsFromWorkspace(workspace)
            }
        }
        return InMemoryAdmissionRemoval(
            workspaceIndex: removal.workspaceIndex,
            stateVersion: removal.stateVersion
        )
    }

    private func removeProvisionalAdmissionFromMemory(
        _ identity: AgentProvisionalAdmissionIdentity,
        mutation: AgentAdmissionRecoveryMutation
    ) -> InMemoryAdmissionRemoval? {
        guard let removal = prepareProvisionalAdmissionRemovalFromMemory(
            identity,
            mutation: mutation
        ) else { return nil }
        return applyProvisionalAdmissionRemovalFromMemory(removal, identity: identity)
    }

    /// Recovery must not race pre-rollback state (which can still contain the provisional tab)
    /// into canonical after it rolls back. It supersedes this window's own saves rather than
    /// cancelling them (#1089): a save that has not reached its authority write bails before
    /// writing, and one already writing completes before recovery reads canonical state, which
    /// recovery handles whether or not those bytes contain the provisional identity.
    private func drainWorkingCommitsForAdmissionRecovery(workspaceID: UUID) async {
        ownSaveFenceByWorkspaceID[workspaceID, default: 0] &+= 1
        if activeWorkspaceID == workspaceID || pollTimerSaveWorkspaceID == workspaceID {
            pollTimerSaveGeneration &+= 1
        }
        let ownSaves = ownTrackedSaveTasks(workspaceID: workspaceID)
        #if DEBUG
            agentAdmissionRecoveryWillDrainOwnSavesHandlerForTesting?(workspaceID, ownSaves.count)
        #endif
        // A delayed working commit is not a save and may still carry pre-rollback bytes. It is
        // cancelled; if its bytes already landed, its provenance lets the next save converge them.
        domainWorkingCommitGeneration[workspaceID, default: 0] &+= 1
        if let pending = domainWorkingCommitTasks.removeValue(forKey: workspaceID) {
            pending.cancel()
            await pending.value
        }
        for task in ownSaves {
            await task.value
        }
    }

    private func agentAdmissionRecoveryOwnsWorkspace(_ workspaceID: UUID) -> Bool {
        agentAdmissionRecoveryOwners.contains {
            $0.workspaceID == workspaceID
        }
    }

    private func abandonAgentAdmissionRecoveryWorkingCommits(workspaceID: UUID) {
        agentAdmissionRecoveryWorkingCommits = agentAdmissionRecoveryWorkingCommits.filter {
            $0.key.identity.workspaceID != workspaceID
        }
    }

    private func retainAgentAdmissionRecoveryWorkingCommit(
        _ commit: AgentAdmissionRecoveryWorkingCommit,
        for key: AgentAdmissionRecoveryKey
    ) {
        abandonAgentAdmissionRecoveryWorkingCommits(workspaceID: key.identity.workspaceID)
        agentAdmissionRecoveryWorkingCommits[key] = commit
    }

    private func performProvisionalAgentAdmissionRecovery(
        _ key: AgentAdmissionRecoveryKey
    ) async -> AgentAdmissionRecoveryOutcome {
        let identity = key.identity
        let mutation = key.mutation
        guard let workspace = workspace(withID: identity.workspaceID) else {
            return .failed(.workspaceChanged)
        }
        if workspace.isEphemeral {
            guard removeProvisionalAdmissionFromMemory(identity, mutation: mutation) != nil else {
                return .ownershipChanged
            }
            return .localOnly
        }
        guard let domainWorkspaceAuthorityClient else {
            return await recoverLegacyProvisionalAgentAdmission(key)
        }

        #if DEBUG
            if let injectedFailure = agentAdmissionRecoveryFailureCategoryHandlerForTesting?(
                identity.workspaceID
            ) {
                return .failed(injectedFailure)
            }
        #endif

        #if DEBUG
            let hooks = WorkspaceAgentAdmissionRecovery.Hooks(
                allowWorkingSave: { await self.agentAdmissionRecoveryWorkingCommitHandlerForTesting?(identity.workspaceID, $0) ?? true },
                observeSaveResponse: { await self.agentAdmissionRecoverySaveResponseHandlerForTesting?(identity.workspaceID, $0) ?? true },
                allowReplacementPreparation: { self.agentAdmissionRecoveryReplacementPreparationHandlerForTesting?(identity.workspaceID) ?? true },
                interceptReplacement: { await self.agentAdmissionRecoveryReplacementDispatchHandlerForTesting?(identity.workspaceID, $0) },
                observeReplacementResponse: { await self.agentAdmissionRecoveryReplacementResponseHandlerForTesting?(identity.workspaceID, $0) ?? true },
                allowCanonicalRead: { await self.agentAdmissionRecoveryPostReplacementCanonicalReadHandlerForTesting?(identity.workspaceID) ?? true }
            )
        #else
            let hooks = WorkspaceAgentAdmissionRecovery.Hooks()
        #endif
        return await WorkspaceAgentAdmissionRecovery.recover(
            identity: identity, mutation: mutation,
            store: domainWorkspaceAuthorityClient.store,
            origin: .appPresentation(windowID: domainWorkspaceAuthorityClient.windowID),
            decode: { try Self.decodeDomainWorkspaceProjection(documentBytes: $0.documentBytes, fileURL: $0.fileURL) },
            workingCommit: .init(
                read: { self.agentAdmissionRecoveryWorkingCommits[key] },
                record: { self.retainAgentAdmissionRecoveryWorkingCommit($0, for: key) },
                forget: { self.agentAdmissionRecoveryWorkingCommits.removeValue(forKey: key) }
            ),
            projection: .init(
                drainWrites: { await self.drainWorkingCommitsForAdmissionRecovery(workspaceID: identity.workspaceID) },
                remove: { self.removeProvisionalAdmissionFromMemory(identity, mutation: mutation) },
                prepareWrite: { self.prepareAdmissionRecoveryProjectionWrite(workspaceID: identity.workspaceID, snapshot: $0) },
                observeOutcome: { self.applyDomainAuthorityOutcome($0, workspaceID: identity.workspaceID) },
                reconcile: {
                    self.reconcileRecoveredAdmission(identity, mutation: mutation, removal: $0, snapshot: $1)
                },
                resolveConflict: {
                    self.terminalRecoveryOutcomeForCanonicalConflict(
                        identity, mutation: mutation, removal: $0, canonical: $1, snapshot: $2
                    )
                }
            ),
            hooks: hooks
        )
    }

    private func prepareAdmissionRecoveryProjectionWrite(
        workspaceID: UUID,
        snapshot: DomainWorkspaceSnapshot
    ) -> WorkspaceAgentAdmissionRecovery.ProjectionWrite {
        let baseline = fullDocumentWriteBaseline(workspaceID: workspaceID).flatMap { baseline in
            baseline.workingRevision == snapshot.revisions.workingRevision
                && baseline.contentDigest == snapshot.document.contentDigest
                && baseline.fileURL == snapshot.document.fileURL ? baseline : nil
        }
        return .init(
            register: { recovered, operationID in
                if let baseline, self.fullDocumentWriteBaseline(workspaceID: workspaceID) == baseline {
                    // Only carry forward an adopted ancestor, not unrelated unprojected bytes.
                    try? self.registerPendingFullDocumentWrite(
                        recovered, baseline: baseline,
                        operationIDs: [operationID], permitsLocalDescendants: true
                    )
                }
                return { self.pendingFullDocumentWrites.removeValue(forKey: operationID) }
            },
            didReadCanonical: { working, operationID in
                guard self.pendingFullDocumentWriteMatches(
                    operationID: operationID, workspaceID: workspaceID,
                    workingRevision: working.revisions.workingRevision, digest: working.document.contentDigest
                ) else { return }
                // Only exact canonical evidence resolves a lost response.
                self.applyDomainAuthorityBaseline(
                    workspaceID: workspaceID, revisions: working.revisions,
                    digest: working.document.contentDigest, health: working.health,
                    catalogRevision: self.domainWorkspaceCatalogRevision
                )
                self.adoptFullDocumentBaseline(
                    workspaceID: workspaceID, revisions: working.revisions,
                    digest: working.document.contentDigest, fileURL: working.document.fileURL
                )
            }
        )
    }

    private func reconcileRecoveredAdmission(
        _ identity: AgentProvisionalAdmissionIdentity,
        mutation: AgentAdmissionRecoveryMutation,
        removal: InMemoryAdmissionRemoval?,
        snapshot: DomainWorkspaceSnapshot
    ) {
        let stateVersionUnchanged = removal.map {
            stateVersionByWorkspaceID[identity.workspaceID, default: 0] == $0.stateVersion
        } == true
        var appliedCanonicalToUnchangedState = false
        if stateVersionUnchanged,
           let index = removal?.workspaceIndex,
           workspaces.indices.contains(index),
           workspaces[index].id == identity.workspaceID,
           let canonical = try? Self.decodeDomainWorkspaceProjection(
               documentBytes: snapshot.document.documentBytes,
               fileURL: snapshot.document.fileURL
           ),
           case .absent = WorkspaceAgentAdmissionDocument.recoveryProjection(
               in: canonical,
               identity: identity,
               mutation: mutation
           )
        {
            workspaces[index] = canonical
            appliedCanonicalToUnchangedState = true
        } else if removal != nil {
            _ = removeProvisionalAdmissionFromMemory(identity, mutation: mutation)
        }
        applyDomainAuthorityBaseline(
            workspaceID: identity.workspaceID,
            revisions: snapshot.revisions,
            digest: snapshot.document.contentDigest,
            health: snapshot.health,
            catalogRevision: domainWorkspaceCatalogRevision
        )
        if appliedCanonicalToUnchangedState {
            invalidateFullDocumentAdoption(workspaceID: identity.workspaceID)
            adoptFullDocumentBaseline(
                workspaceID: identity.workspaceID,
                revisions: snapshot.revisions,
                digest: snapshot.document.contentDigest,
                fileURL: snapshot.document.fileURL
            )
        }
        if let removal,
           appliedCanonicalToUnchangedState,
           snapshot.revisions.dirtyRevision == nil
        {
            lastSavedVersionByWorkspaceID[identity.workspaceID] = removal.stateVersion
            markLocalModelMatchesSavedCanonical(workspaceID: identity.workspaceID)
        }
        WorkspaceFileDecodeCache.shared.invalidate(url: snapshot.document.fileURL)
    }

    private static func canonicalAdmissionSuccessor(
        in canonical: WorkspaceModel,
        identity: AgentProvisionalAdmissionIdentity
    ) -> (tab: ComposeTabState, index: Int)? {
        let matches = canonical.composeTabs.indices.filter {
            canonical.composeTabs[$0].id == identity.tabID
        }
        guard matches.count == 1,
              let index = matches.first,
              canonical.composeTabs[index].activeAgentSessionID != identity.sessionID
        else { return nil }
        return (canonical.composeTabs[index], index)
    }

    private static func reconcilingCanonicalAdmissionSuccessor(
        in local: WorkspaceModel,
        canonical: WorkspaceModel,
        identity: AgentProvisionalAdmissionIdentity
    ) -> WorkspaceModel? {
        guard local.id == identity.workspaceID,
              canonical.id == identity.workspaceID,
              let successor = canonicalAdmissionSuccessor(in: canonical, identity: identity)
        else { return nil }

        var reconciled = local
        reconciled.composeTabs.removeAll {
            $0.id == identity.tabID || $0.activeAgentSessionID == identity.sessionID
        }
        reconciled.stashedTabs.removeAll {
            $0.tab.id == identity.tabID || $0.tab.activeAgentSessionID == identity.sessionID
        }
        reconciled.composeTabs.insert(
            successor.tab,
            at: min(successor.index, reconciled.composeTabs.count)
        )
        if canonical.activeComposeTabID == identity.tabID {
            reconciled.activeComposeTabID = identity.tabID
        } else if !reconciled.composeTabs.contains(where: {
            $0.id == reconciled.activeComposeTabID
        }) {
            reconciled.activeComposeTabID = canonical.activeComposeTabID.flatMap { canonicalActiveID in
                reconciled.composeTabs.contains(where: { $0.id == canonicalActiveID })
                    ? canonicalActiveID
                    : nil
            } ?? reconciled.composeTabs.first?.id
        }
        return reconciled
    }

    private func terminalRecoveryOutcomeForCanonicalConflict(
        _ identity: AgentProvisionalAdmissionIdentity,
        mutation: AgentAdmissionRecoveryMutation,
        removal: InMemoryAdmissionRemoval?,
        canonical: WorkspaceModel,
        snapshot: DomainWorkspaceSnapshot
    ) -> AgentAdmissionRecoveryOutcome {
        guard Self.canonicalAdmissionSuccessor(in: canonical, identity: identity) != nil else {
            return .ownershipChanged
        }
        guard reconcileCanonicalAdmissionSuccessor(
            identity,
            mutation: mutation,
            removal: removal,
            canonical: canonical,
            snapshot: snapshot
        ) else {
            return .failed(.durabilityUncertain)
        }
        return .ownershipChanged
    }

    /// A durable successor owns the contested identity. Reconcile every local presentation while
    /// recovery still suppresses ordinary writers so a stale removal cannot be published afterward.
    private func reconcileCanonicalAdmissionSuccessor(
        _ identity: AgentProvisionalAdmissionIdentity,
        mutation _: AgentAdmissionRecoveryMutation,
        removal: InMemoryAdmissionRemoval?,
        canonical: WorkspaceModel,
        snapshot: DomainWorkspaceSnapshot
    ) -> Bool {
        let index = removal?.workspaceIndex ?? workspaceIndex(for: identity.workspaceID)
        guard let index,
              workspaces.indices.contains(index),
              workspaces[index].id == identity.workspaceID
        else { return false }

        let stateVersionUnchanged = removal.map {
            stateVersionByWorkspaceID[identity.workspaceID, default: 0] == $0.stateVersion
        } == true
        let managerProjection: WorkspaceModel
        if stateVersionUnchanged {
            managerProjection = canonical
        } else {
            guard let merged = Self.reconcilingCanonicalAdmissionSuccessor(
                in: workspaces[index],
                canonical: canonical,
                identity: identity
            ) else { return false }
            managerProjection = merged
        }

        var promptProjection: WorkspaceModel?
        if activeWorkspaceID == identity.workspaceID {
            var live = workspaces[index]
            live.composeTabs = promptViewModel.currentComposeTabs
            live.stashedTabs = promptViewModel.currentStashedTabs
            live.activeComposeTabID = promptViewModel.activeComposeTabID
            promptProjection = Self.reconcilingCanonicalAdmissionSuccessor(
                in: live,
                canonical: canonical,
                identity: identity
            )
            guard promptProjection != nil else { return false }
        }

        workspaces[index] = managerProjection
        if let promptProjection {
            promptViewModel.loadComposeTabsFromWorkspace(promptProjection)
        }
        applyDomainAuthorityBaseline(
            workspaceID: identity.workspaceID,
            revisions: snapshot.revisions,
            digest: snapshot.document.contentDigest,
            health: snapshot.health,
            catalogRevision: domainWorkspaceCatalogRevision
        )
        if stateVersionUnchanged {
            invalidateFullDocumentAdoption(workspaceID: identity.workspaceID)
            adoptFullDocumentBaseline(
                workspaceID: identity.workspaceID,
                revisions: snapshot.revisions,
                digest: snapshot.document.contentDigest,
                fileURL: snapshot.document.fileURL
            )
        }
        if stateVersionUnchanged,
           snapshot.revisions.dirtyRevision == nil,
           let removal
        {
            lastSavedVersionByWorkspaceID[identity.workspaceID] = removal.stateVersion
            markLocalModelMatchesSavedCanonical(workspaceID: identity.workspaceID)
        }
        WorkspaceFileDecodeCache.shared.invalidate(url: snapshot.document.fileURL)
        return true
    }

    private func recoverLegacyProvisionalAgentAdmission(
        _ key: AgentAdmissionRecoveryKey
    ) async -> AgentAdmissionRecoveryOutcome {
        let identity = key.identity
        let mutation = key.mutation
        guard let workspace = workspace(withID: identity.workspaceID) else {
            return .failed(.workspaceChanged)
        }
        let fileURL = workspaceFileURL(for: workspace)
        await workspaceDiskWriter.flush(url: fileURL)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return .failed(.durabilityUncertain)
        }
        let persisted: WorkspaceModel
        do {
            guard let loaded = try Self.loadPersistedWorkspaceFromFile(
                at: fileURL,
                scheduleNormalizationWriteback: false
            ) else { return .failed(.unrecoverableDocument) }
            persisted = loaded
        } catch {
            return .failed(.unrecoverableDocument)
        }
        switch WorkspaceAgentAdmissionDocument.recoveryProjection(
            in: persisted,
            identity: identity,
            mutation: mutation
        ) {
        case .conflict:
            return .ownershipChanged
        case .absent:
            guard removeProvisionalAdmissionFromMemory(identity, mutation: mutation) != nil else {
                return .ownershipChanged
            }
            return .alreadyRecovered(revision: nil, digest: nil)
        case let .removed(recoveredPersisted):
            let data: Data
            do {
                data = try JSONEncoder().encode(recoveredPersisted)
            } catch {
                return .failed(.persistenceFailure)
            }
            guard let removalBeforeWrite = prepareProvisionalAdmissionRemovalFromMemory(
                identity,
                mutation: mutation
            ) else {
                return .ownershipChanged
            }
            await drainWorkingCommitsForAdmissionRecovery(workspaceID: identity.workspaceID)
            WorkspaceFileDecodeCache.shared.invalidate(url: fileURL)
            await workspaceDiskWriter.enqueueAndWait(data: data, url: fileURL)
            await workspaceDiskWriter.flush(url: fileURL)
            WorkspaceFileDecodeCache.shared.invalidate(url: fileURL)
            let verified: WorkspaceModel
            do {
                guard let loaded = try Self.loadPersistedWorkspaceFromFile(
                    at: fileURL,
                    scheduleNormalizationWriteback: false
                ) else { return .failed(.durabilityUncertain) }
                verified = loaded
            } catch {
                return .failed(.durabilityUncertain)
            }
            guard verified.id == identity.workspaceID,
                  verified == recoveredPersisted,
                  case .absent = WorkspaceAgentAdmissionDocument.recoveryProjection(
                      in: verified,
                      identity: identity,
                      mutation: mutation
                  )
            else { return .failed(.durabilityUncertain) }
            guard let currentRemoval = prepareProvisionalAdmissionRemovalFromMemory(
                identity,
                mutation: mutation
            ) else {
                return .failed(.durabilityUncertain)
            }
            if stateVersionByWorkspaceID[identity.workspaceID, default: 0] == removalBeforeWrite.stateVersion,
               workspaces.indices.contains(currentRemoval.workspaceIndex),
               workspaces[currentRemoval.workspaceIndex].id == identity.workspaceID
            {
                workspaces[currentRemoval.workspaceIndex] = verified
                if let promptMutation = currentRemoval.promptMutation {
                    switch promptMutation {
                    case let .remove(promptRemoval):
                        promptViewModel.applyProvisionalAgentAdmissionProjectionRemoval(promptRemoval)
                    case let .replace(workspace):
                        promptViewModel.loadComposeTabsFromWorkspace(workspace)
                    }
                }
                lastSavedVersionByWorkspaceID[identity.workspaceID] = removalBeforeWrite.stateVersion
                markLocalModelMatchesSavedCanonical(workspaceID: identity.workspaceID)
            } else if applyProvisionalAdmissionRemovalFromMemory(
                currentRemoval,
                identity: identity
            ) == nil {
                return .failed(.durabilityUncertain)
            }
            return .recovered(revision: nil, digest: nil)
        }
    }

    static let agentAdmissionCanonicalOwnershipKey = WorkspaceAgentAdmissionReadiness.agentAdmissionCanonicalOwnershipKey
    static let agentAdmissionConvergenceFailureCategoryKey = WorkspaceAgentAdmissionReadiness.agentAdmissionConvergenceFailureCategoryKey

    /// One bounded attempt, no loop: prove ownership of the dirty canonical revision, finish that
    /// save with a revision-pinned fail-closed command, then return a fresh admission read.
    private func resolveDirtyCanonicalForAgentAdmission(
        workspaceID: UUID,
        client: DomainWorkspaceAuthorityClient
    ) async -> (ownership: WorkspaceAgentAdmissionReadiness.DirtyOwnership?, refreshed: DomainWorkspaceAdmissionSnapshot?) {
        // Like an explicit save, this supersedes a queued capture: a delayed working commit must not
        // land between the ownership proof and the pinned save. The capture stays unsaved locally
        // and is persisted by the next ordinary save.
        var awaitedPendingCommit = false
        if let pending = domainWorkingCommitTasks.removeValue(forKey: workspaceID) {
            pending.cancel()
            await pending.value
            awaitedPendingCommit = true
        }
        guard let current = await client.canonicalWorkspaceSnapshot(workspaceID),
              current.health.acceptsMutations
        else { return await (nil, client.agentAdmissionSnapshot(workspaceID)) }
        guard current.revisions.dirtyRevision != nil else {
            return await (nil, client.agentAdmissionSnapshot(workspaceID))
        }
        guard let provenance = ownedCanonicalWorkingProvenance(current, workspaceID: workspaceID) else {
            if ownWorkingCommitProvenanceByWorkspaceID[workspaceID] != nil {
                forgetSupersededOwnWorkingPublication(workspaceID: workspaceID)
            }
            recordOwnedWorkingConvergence(
                "notOwned",
                workspaceID: workspaceID,
                source: .agentAdmissionOwnedWorkingConvergence
            )
            // Evidence must describe the state this decision saw, which a landed commit changed.
            return await (
                .notOwnedByWindow,
                awaitedPendingCommit ? client.agentAdmissionSnapshot(workspaceID) : nil
            )
        }
        let result = await convergeOwnedWorkingPublication(
            workspaceID: workspaceID,
            provenance: provenance,
            fileURL: current.document.fileURL,
            source: .agentAdmissionOwnedWorkingConvergence
        )
        let refreshed = await client.agentAdmissionSnapshot(workspaceID)
        switch result {
        case .converged:
            // A write that landed after the pinned save is not this attempt's to converge.
            let stillDirty = refreshed.snapshot?.revisions.dirtyRevision != nil
            return (stillDirty ? .notOwnedByWindow : nil, refreshed)
        case let .failed(category):
            return (.ownedConvergenceFailed(category), refreshed)
        }
    }

    private func refreshCanonicalWorkspaceForAgentAdmission(
        workspaceID: UUID,
        timing: WorkspaceAgentAdmissionTiming? = nil
    ) async throws {
        guard let initialWorkspace = workspace(withID: workspaceID) else {
            throw NSError(
                domain: "RepoPrompt.AgentAdmission",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The target workspace disappeared before Agent admission."]
            )
        }
        guard !initialWorkspace.isEphemeral, let domainWorkspaceAuthorityClient else { return }
        timing?.begin(.refresh)
        defer { timing?.end() }
        let initial: WorkspaceAgentAdmissionReadiness.Sample
        #if DEBUG
            if let agentAdmissionCanonicalSnapshotHandlerForTesting {
                initial = await .init(snapshot: agentAdmissionCanonicalSnapshotHandlerForTesting(workspaceID))
            } else {
                initial = await .init(domainWorkspaceAuthorityClient.agentAdmissionSnapshot(workspaceID))
            }
        #else
            initial = await .init(domainWorkspaceAuthorityClient.agentAdmissionSnapshot(workspaceID))
        #endif
        let snapshot = try await WorkspaceAgentAdmissionReadiness.requireClean(
            initial: initial,
            refresh: { await domainWorkspaceAuthorityClient.agentAdmissionSnapshot(workspaceID) },
            awaitOwnedSave: {
                let ownSaves = self.ownTrackedSaveTasks(workspaceID: workspaceID)
                guard !ownSaves.isEmpty else { return false }
                timing?.begin(.save)
                defer { timing?.end() }
                #if DEBUG
                    self.agentAdmissionWillAwaitOwnSavesHandlerForTesting?(workspaceID, ownSaves.count)
                #endif
                for task in ownSaves {
                    try await Self.awaitOwnSaveCompletion(task)
                }
                return true
            },
            finishOwnedWorkingSave: {
                await self.resolveDirtyCanonicalForAgentAdmission(workspaceID: workspaceID, client: domainWorkspaceAuthorityClient)
            },
            timing: timing
        )
        let canonicalIdentityEnvelope = try JSONDecoder().decode(
            WorkspaceTabIdentityEnvelope.self,
            from: snapshot.document.documentBytes
        )
        var canonicalTabIDs = Set<UUID>()
        for tabID in canonicalIdentityEnvelope.composeTabs.map(\.id)
            + canonicalIdentityEnvelope.stashedTabs.map(\.tab.id)
        {
            guard canonicalTabIDs.insert(tabID).inserted else {
                throw AgentAdmissionCanonicalRefreshError.duplicateTabID(tabID)
            }
        }
        let canonical = try Self.decodeDomainWorkspaceProjection(
            documentBytes: snapshot.document.documentBytes,
            fileURL: snapshot.document.fileURL
        )
        guard canonical.id == workspaceID else {
            throw NSError(
                domain: "RepoPrompt.AgentAdmission",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Canonical workspace identity changed before Agent admission."]
            )
        }

        guard let currentIndex = workspaceIndex(for: workspaceID) else {
            throw NSError(
                domain: "RepoPrompt.AgentAdmission",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The target workspace disappeared before Agent admission."]
            )
        }
        let currentWorkspace = workspaces[currentIndex]
        let refreshedWorkspace = try Self.refreshingAgentSessionIdentities(in: currentWorkspace, from: canonical)
        if refreshedWorkspace != currentWorkspace {
            var projected = workspaces
            projected[currentIndex] = refreshedWorkspace
            let lifecycleProjection = agentSessionProjectionReconciler?(
                projected,
                workspaces,
                [workspaceID: .working(revision: snapshot.revisions.workingRevision, digest: snapshot.document.contentDigest)]
            )
            projected = lifecycleProjection?.workspaces ?? projected
            applyVisibleComposeTabSelection(to: &projected)
            workspaces = projected
            if let protectedWorkspaceIDs = lifecycleProjection?.newlyRequiredRepairWorkspaceIDs {
                for protectedWorkspaceID in protectedWorkspaceIDs {
                    bumpStateVersion(for: protectedWorkspaceID)
                }
            }
            if activeWorkspaceID == workspaceID,
               let refreshed = workspace(withID: workspaceID)
            {
                promptViewModel.refreshComposeTabsFromWorkspace(refreshed)
            }
            WorkspaceFileDecodeCache.shared.invalidate(url: snapshot.document.fileURL)
        }

        domainWorkspaceFileURLsByID[workspaceID] = snapshot.document.fileURL
        applyDomainAuthorityBaseline(
            workspaceID: workspaceID,
            revisions: snapshot.revisions,
            digest: snapshot.document.contentDigest,
            health: snapshot.health,
            catalogRevision: domainWorkspaceCatalogRevision
        )
    }

    private static func refreshingAgentSessionIdentities(
        in local: WorkspaceModel,
        from canonical: WorkspaceModel
    ) throws -> WorkspaceModel {
        let canonicalTabs = canonical.composeTabs + canonical.stashedTabs.map(\.tab)
        var canonicalTabsByID: [UUID: ComposeTabState] = [:]
        for tab in canonicalTabs {
            guard canonicalTabsByID.updateValue(tab, forKey: tab.id) == nil else {
                throw AgentAdmissionCanonicalRefreshError.duplicateTabID(tab.id)
            }
        }

        let canonicalComposeTabIDs = Set(canonical.composeTabs.map(\.id))
        let canonicalStashedTabIDs = Set(canonical.stashedTabs.map(\.tab.id))
        let localTabs = local.composeTabs + local.stashedTabs.map(\.tab)
        let localTabsByID = Dictionary(localTabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var refreshed = local
        refreshed.composeTabs = local.composeTabs.compactMap { localTab in
            guard let canonicalTab = canonicalTabsByID[localTab.id] else {
                return localTab.activeAgentSessionID == nil ? localTab : nil
            }
            guard canonicalComposeTabIDs.contains(localTab.id) else { return nil }
            var merged = localTab
            merged.activeAgentSessionID = canonicalTab.activeAgentSessionID
            return merged
        }
        var refreshedComposeTabIDs = Set(refreshed.composeTabs.map(\.id))
        for canonicalTab in canonical.composeTabs where refreshedComposeTabIDs.insert(canonicalTab.id).inserted {
            var merged = localTabsByID[canonicalTab.id] ?? canonicalTab
            merged.activeAgentSessionID = canonicalTab.activeAgentSessionID
            refreshed.composeTabs.append(merged)
        }

        refreshed.stashedTabs = local.stashedTabs.compactMap { localStashed in
            guard let canonicalTab = canonicalTabsByID[localStashed.tab.id] else {
                return localStashed.tab.activeAgentSessionID == nil ? localStashed : nil
            }
            guard canonicalStashedTabIDs.contains(localStashed.tab.id) else { return nil }
            var merged = localStashed
            merged.tab.activeAgentSessionID = canonicalTab.activeAgentSessionID
            return merged
        }
        var refreshedStashedTabIDs = Set(refreshed.stashedTabs.map(\.tab.id))
        for canonicalStashed in canonical.stashedTabs
            where refreshedStashedTabIDs.insert(canonicalStashed.tab.id).inserted
        {
            var merged = canonicalStashed
            if let localTab = localTabsByID[canonicalStashed.tab.id] {
                merged.tab = localTab
                merged.tab.activeAgentSessionID = canonicalStashed.tab.activeAgentSessionID
            }
            refreshed.stashedTabs.append(merged)
        }

        let refreshedTabIDs = refreshed.composeTabs.map(\.id) + refreshed.stashedTabs.map(\.tab.id)
        if let duplicateID = Dictionary(grouping: refreshedTabIDs, by: { $0 })
            .first(where: { $0.value.count > 1 })?.key
        {
            throw AgentAdmissionCanonicalRefreshError.duplicateTabID(duplicateID)
        }
        refreshed.activeComposeTabID = canonical.activeComposeTabID
        let selection = local.activeComposeTabID.map { WorkspaceComposeTabSelection(workspaceID: local.id, tabID: $0) }
        refreshed.activeComposeTabID = WorkspaceComposeTabSelection.resolve(in: refreshed, preserving: selection)
        return refreshed
    }

    /// Must run inside the admission lease, before a new provisional binding is installed.
    /// Identity-only refresh can observe a newer digest without adopting its complete document.
    /// Join the existing projection owner to obtain that witness instead of rebasing stale bytes.
    func prepareAgentAdmissionWriteBaseline(
        workspaceID: UUID,
        timing: WorkspaceAgentAdmissionTiming? = nil
    ) async throws -> WorkspacePersistenceOutcome? {
        guard let workspace = workspace(withID: workspaceID), !workspace.isEphemeral,
              domainWorkspaceAuthorityClient != nil
        else { return nil }
        if fullDocumentWriteBaseline(workspaceID: workspaceID) != nil { return nil }
        let didRefresh: Bool
        if let refresh = domainCatalogRefreshAwaiter {
            timing?.begin(.catalogRefresh)
            didRefresh = await refresh()
            timing?.end()
        } else {
            didRefresh = false
        }
        guard didRefresh else {
            try Task.checkCancellation()
            return .rejected(
                reason: "workspace_save_failed", category: .workspaceChanged,
                domainDiagnostic: "agent_admission_document_adoption_unavailable"
            )
        }
        try Task.checkCancellation()
        try await refreshCanonicalWorkspaceForAgentAdmission(workspaceID: workspaceID, timing: timing)
        guard !isPreparingForWindowClose, activeWorkspaceID == workspaceID,
              fullDocumentWriteBaseline(workspaceID: workspaceID) != nil
        else {
            return .rejected(
                reason: "workspace_save_failed", category: .workspaceChanged,
                domainDiagnostic: "agent_admission_document_adoption_changed"
            )
        }
        return nil
    }

    func makeAgentAdmissionTiming() -> WorkspaceAgentAdmissionTiming {
        #if DEBUG
            if let factory = agentAdmissionTimingFactoryForTesting { return factory() }
        #endif
        return WorkspaceAgentAdmissionTiming()
    }

    func withAgentSessionAdmission<T>(
        workspaceID: UUID,
        admissionID: UUID,
        refreshCanonicalState: Bool = false,
        kind: WorkspaceAgentAdmissionTiming.Kind,
        classifyOutcome: @MainActor (T) -> WorkspaceAgentAdmissionTiming.Outcome = { _ in .committed },
        classifyError: @MainActor (Error) -> WorkspaceAgentAdmissionTiming.Outcome = { _ in .threw },
        timing injectedTiming: WorkspaceAgentAdmissionTiming? = nil,
        operation: @MainActor () async throws -> T
    ) async throws -> T {
        let timing = injectedTiming ?? makeAgentAdmissionTiming()
        return try await workspaceAgentAdmissionCoordinator.withAdmission(
            workspaceID: workspaceID, admissionID: admissionID, kind: kind,
            classifyOutcome: classifyOutcome, classifyError: classifyError, timing: timing,
            prepare: {
                if refreshCanonicalState {
                    try await self.refreshCanonicalWorkspaceForAgentAdmission(workspaceID: workspaceID, timing: timing)
                }
            }, operation: operation
        )
    }

    func reserveProvisionalAgentSession(
        workspaceID: UUID,
        sessionID: UUID,
        ownerID: UUID
    ) -> Bool {
        workspaceAgentAdmissionCoordinator.reserveProvisionalSession(
            workspaceID: workspaceID,
            sessionID: sessionID,
            ownerID: ownerID
        )
    }

    func releaseProvisionalAgentSession(
        workspaceID: UUID,
        sessionID: UUID,
        ownerID: UUID
    ) {
        workspaceAgentAdmissionCoordinator.releaseProvisionalSession(
            workspaceID: workspaceID,
            sessionID: sessionID,
            ownerID: ownerID
        )
    }

    func hasActiveProvisionalAgentSession(
        workspaceID: UUID,
        sessionID: UUID
    ) -> Bool {
        workspaceAgentAdmissionCoordinator.hasActiveProvisionalSession(
            workspaceID: workspaceID,
            sessionID: sessionID
        )
    }

    func retainProvisionalAgentAdmissionRecovery(
        recoveryID: UUID,
        workspaceID: UUID,
        sessionID: UUID,
        reservationOwnerID: UUID,
        start: AgentAdmissionRetainedRecoveryStart = .automatic,
        operation: @escaping @MainActor @Sendable () async -> AgentAdmissionRetainedRecoverySettlement
    ) {
        workspaceAgentAdmissionCoordinator.retainRecovery(
            recoveryID: recoveryID,
            workspaceID: workspaceID,
            sessionID: sessionID,
            reservationOwnerID: reservationOwnerID,
            start: start,
            operation: operation
        )
    }

    func retryRetainedProvisionalAgentAdmissionRecovery(
        recoveryID: UUID
    ) async -> AgentAdmissionRetainedRecoverySettlement? {
        await workspaceAgentAdmissionCoordinator.retryRetainedRecovery(recoveryID: recoveryID)
    }

    func retainedProvisionalAgentAdmissionRecoveryState(
        recoveryID: UUID
    ) -> AgentAdmissionRetainedRecoveryState? {
        workspaceAgentAdmissionCoordinator.retainedRecoveryState(recoveryID: recoveryID)
    }

    func retainedProvisionalAgentAdmissionRecoveryIDs(
        for workspaceID: UUID
    ) -> [UUID] {
        workspaceAgentAdmissionCoordinator.retainedRecoveryIDs(for: workspaceID)
    }

    func recordAgentAdmissionRecoveryBlocked(
        _ identity: AgentProvisionalAdmissionIdentity,
        category: WorkspacePersistenceFailureCategory,
        attempts: Int
    ) {
        let fields = [
            "event=agentAdmission.recovery.blockedManual",
            "workspace=\(WorkspaceAgentAdmissionCoordinator.redactedID(identity.workspaceID))",
            "recovery=\(WorkspaceAgentAdmissionCoordinator.redactedID(identity.recoveryID))",
            "session=\(WorkspaceAgentAdmissionCoordinator.redactedID(identity.sessionID))",
            "category=\(Self.sanitizedAdmissionDiagnostic(category.rawValue))",
            "attempts=\(attempts)"
        ].joined(separator: " ")
        Self.agentAdmissionLogger.notice("\(fields, privacy: .public)")
    }

    private func recordAgentAdmissionSaveFailure(
        _ failure: WorkspacePersistenceFailure,
        workspaceID: UUID,
        source: WorkspaceSaveSource
    ) {
        guard source.description.hasPrefix("agentSessionLifecycle") else { return }
        let event = switch failure.category {
        case .localSavePreparationRetryExhausted:
            "localRetryExhausted"
        case .authorityRevisionConflict, .authorityExternalConflict:
            "authorityConflict"
        case .durabilityUncertain:
            "durabilityUncertain"
        default:
            "rejected"
        }
        let fields = [
            "event=workspaceSave.agentAdmission.\(event)",
            "workspace=\(WorkspaceAgentAdmissionCoordinator.redactedID(workspaceID))",
            "source=\(Self.sanitizedAdmissionDiagnostic(source.description))",
            "category=\(failure.category.rawValue)",
            "domainError=\(failure.domainErrorCode?.rawValue ?? "nil")",
            "authorityStarted=\(failure.authorityStarted)",
            "acceptedOutcomeApplied=\(failure.acceptedOutcomeApplied)"
        ].joined(separator: " ")
        Self.agentAdmissionLogger.notice("\(fields, privacy: .public)")
    }

    private func recordAgentAdmissionSaveSuccess(
        workspaceID: UUID,
        stateVersion: Int,
        source: WorkspaceSaveSource
    ) {
        guard source.description.hasPrefix("agentSessionLifecycle") else { return }
        let fields = [
            "event=workspaceSave.agentAdmission.persisted",
            "workspace=\(WorkspaceAgentAdmissionCoordinator.redactedID(workspaceID))",
            "source=\(Self.sanitizedAdmissionDiagnostic(source.description))",
            "stateVersion=\(stateVersion)"
        ].joined(separator: " ")
        Self.agentAdmissionLogger.notice("\(fields, privacy: .public)")
    }

    private func recordAgentAdmissionLocalRetry(
        workspaceID: UUID,
        capturedStateVersion: Int,
        latestStateVersion: Int,
        remainingRetryCount: Int,
        source: WorkspaceSaveSource
    ) {
        guard source.description.hasPrefix("agentSessionLifecycle") else { return }
        let fields = [
            "event=workspaceSave.agentAdmission.localRetry",
            "workspace=\(WorkspaceAgentAdmissionCoordinator.redactedID(workspaceID))",
            "source=\(Self.sanitizedAdmissionDiagnostic(source.description))",
            "capturedStateVersion=\(capturedStateVersion)",
            "latestStateVersion=\(latestStateVersion)",
            "remainingRetryCount=\(remainingRetryCount)"
        ].joined(separator: " ")
        Self.agentAdmissionLogger.notice("\(fields, privacy: .public)")
    }

    private func hasUnsavedWorkingPublication(workspaceID: UUID) -> Bool {
        workingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
            != savedWorkingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
    }

    /// True when this window published working state that no completed save is known to cover:
    /// either a capture whose save never finished, or an own working commit newer than the last
    /// saved revision this window has observed. Local state versions alone cannot see either.
    private func needsOwnWorkingPublicationResolution(workspaceID: UUID) -> Bool {
        if hasUnsavedWorkingPublication(workspaceID: workspaceID) {
            return true
        }
        guard let own = ownWorkingCommitProvenanceByWorkspaceID[workspaceID] else { return false }
        guard let baseline = domainWorkspaceRevisionsByID[workspaceID] else { return true }
        return own.workingRevision > baseline.savedRevision
    }

    private func markWorkingPublicationSaved(workspaceID: UUID, generation: UInt64) {
        let current = savedWorkingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
        if generation > current {
            savedWorkingPublicationGenerationByWorkspaceID[workspaceID] = generation
        }
    }

    /// Revisions only move forward, so once canonical dirty state is not exactly this window's last
    /// commit it can never become this window's to save again. A later own commit re-records it.
    private func forgetSupersededOwnWorkingPublication(workspaceID: UUID) {
        let current = workingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
        markWorkingPublicationSaved(workspaceID: workspaceID, generation: current)
        ownWorkingCommitProvenanceByWorkspaceID.removeValue(forKey: workspaceID)
    }

    /// Recovery replaced the local model with (or verified it against) clean saved canonical
    /// state, which supersedes every earlier capture of this window.
    private func markLocalModelMatchesSavedCanonical(workspaceID: UUID) {
        let current = workingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
        markWorkingPublicationSaved(workspaceID: workspaceID, generation: current)
    }

    private func forgetWorkingPublicationTracking(workspaceID: UUID) {
        workingPublicationGenerationByWorkspaceID.removeValue(forKey: workspaceID)
        savedWorkingPublicationGenerationByWorkspaceID.removeValue(forKey: workspaceID)
        ownWorkingCommitProvenanceByWorkspaceID.removeValue(forKey: workspaceID)
    }

    /// Records the canonical working state this presentation's own successful working commit
    /// produced. Revisions only move forward, so an older outcome never replaces newer evidence.
    private func recordOwnWorkingCommit(
        _ outcome: DomainCommandOutcome,
        workspaceID: UUID,
        publicationGeneration: UInt64?
    ) {
        guard Self.isSuccessfulDomainOutcome(outcome),
              let revisions = outcome.workspace?.revisions ?? outcome.after,
              let digest = outcome.workspace?.document.contentDigest ?? outcome.resultingDigest
        else { return }
        if let existing = ownWorkingCommitProvenanceByWorkspaceID[workspaceID],
           existing.workingRevision > revisions.workingRevision
        {
            return
        }
        ownWorkingCommitProvenanceByWorkspaceID[workspaceID] = OwnWorkingCommitProvenance(
            workingRevision: revisions.workingRevision,
            contentDigest: digest,
            publicationGeneration: publicationGeneration
        )
    }

    /// Dirty canonical state is this window's to save only when it is exactly the revision and
    /// bytes this window last committed. There is no weaker fallback: foreign or unprovable dirty
    /// state (another window, an MCP tool, an earlier app session) stays fail-closed.
    private func ownedCanonicalWorkingProvenance(
        _ snapshot: DomainWorkspaceSnapshot,
        workspaceID: UUID
    ) -> OwnWorkingCommitProvenance? {
        guard snapshot.revisions.dirtyRevision != nil,
              let own = ownWorkingCommitProvenanceByWorkspaceID[workspaceID],
              own.workingRevision == snapshot.revisions.workingRevision,
              own.contentDigest == snapshot.document.contentDigest
        else { return nil }
        return own
    }

    private enum OwnedWorkingConvergenceResult {
        case converged
        case failed(WorkspacePersistenceFailureCategory)
    }

    /// Single bounded attempt to finish this window's interrupted save. It submits no new bytes:
    /// the authority persists its current working document only while it is still the proven
    /// revision (fail-closed CAS), so a concurrent writer yields a conflict, never a clobber.
    private func convergeOwnedWorkingPublication(
        workspaceID: UUID,
        provenance: OwnWorkingCommitProvenance,
        fileURL: URL,
        source: WorkspaceSaveSource
    ) async -> OwnedWorkingConvergenceResult {
        guard let domainWorkspaceAuthorityClient,
              !agentAdmissionRecoveryOwnsWorkspace(workspaceID)
        else { return .failed(.durabilityUncertain) }
        #if DEBUG
            await ownedWorkingConvergenceWillSaveHandlerForTesting?(workspaceID)
        #endif
        let outcome = await domainWorkspaceAuthorityClient.saveCommittedWorkingRevision(
            workspaceID: workspaceID,
            expectedWorkspaceRevision: provenance.workingRevision
        )
        let revisions = outcome.workspace?.revisions ?? outcome.after
        guard Self.isSuccessfulDomainOutcome(outcome), revisions?.dirtyRevision == nil else {
            // A conflict outcome describes a peer's newer revision. This window's model has not
            // adopted it, so it must not become this window's CAS baseline either.
            let category = WorkspacePersistenceFailureCategory.classify(domainErrorCode: outcome.errorCode)
            recordOwnedWorkingConvergence(
                "failed",
                workspaceID: workspaceID,
                source: source,
                category: category
            )
            return .failed(category)
        }
        applyDomainAuthorityOutcome(outcome, workspaceID: workspaceID)
        WorkspaceFileDecodeCache.shared.invalidate(url: fileURL)
        if let generation = provenance.publicationGeneration {
            markWorkingPublicationSaved(workspaceID: workspaceID, generation: generation)
        }
        recordOwnedWorkingConvergence("converged", workspaceID: workspaceID, source: source)
        return .converged
    }

    private enum UnsavedWorkingPublicationResolution {
        case converged
        case convergenceFailed(WorkspacePersistenceFailureCategory)
        case notOwned
        case canonicalClean
        case unavailable
    }

    /// Resolves an own publication whose save never completed while the local state version
    /// already looks saved. Reads canonical state without recording admission transitions.
    private func resolveUnsavedWorkingPublication(
        workspaceID: UUID,
        source: WorkspaceSaveSource
    ) async -> UnsavedWorkingPublicationResolution {
        guard let domainWorkspaceAuthorityClient,
              let snapshot = await domainWorkspaceAuthorityClient.canonicalWorkspaceSnapshot(workspaceID),
              snapshot.health.acceptsMutations
        else { return .unavailable }
        guard snapshot.revisions.dirtyRevision != nil else {
            if let own = ownWorkingCommitProvenanceByWorkspaceID[workspaceID],
               own.workingRevision <= snapshot.revisions.savedRevision
            {
                // A completed save (possibly a peer's) already covers this window's last commit.
                ownWorkingCommitProvenanceByWorkspaceID.removeValue(forKey: workspaceID)
            }
            return .canonicalClean
        }
        guard let provenance = ownedCanonicalWorkingProvenance(snapshot, workspaceID: workspaceID) else {
            // Another writer superseded this window's publication. It is not ours to persist;
            // stop re-reading the authority for it on every poll.
            forgetSupersededOwnWorkingPublication(workspaceID: workspaceID)
            recordOwnedWorkingConvergence("notOwned", workspaceID: workspaceID, source: source)
            return .notOwned
        }
        switch await convergeOwnedWorkingPublication(
            workspaceID: workspaceID,
            provenance: provenance,
            fileURL: snapshot.document.fileURL,
            source: source
        ) {
        case .converged:
            return .converged
        case let .failed(category):
            return .convergenceFailed(category)
        }
    }

    private func recordOwnedWorkingConvergence(
        _ result: String,
        workspaceID: UUID,
        source: WorkspaceSaveSource,
        category: WorkspacePersistenceFailureCategory? = nil
    ) {
        var fields = [
            "event=workspaceSave.ownedWorkingConvergence.\(result)",
            "workspace=\(WorkspaceAgentAdmissionCoordinator.redactedID(workspaceID))",
            "source=\(Self.sanitizedAdmissionDiagnostic(source.description))"
        ]
        if let category {
            fields.append("category=\(Self.sanitizedAdmissionDiagnostic(category.rawValue))")
        }
        Self.agentAdmissionLogger.notice("\(fields.joined(separator: " "), privacy: .public)")
    }

    private static func sanitizedAdmissionDiagnostic(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let scalars = raw.unicodeScalars.prefix(64).map {
            allowed.contains($0) ? Character(String($0)) : "_"
        }
        return String(scalars)
    }

    func pollAndSaveState(source: WorkspaceSaveSource = .pollAndSaveState) {
        guard let captured = captureActiveWorkspaceForSave(source: source) else { return }
        scheduleSave(
            workspaceID: captured.workspaceID, fileURL: captured.fileURL, source: source,
            recaptureActivationGeneration: captured.activationGeneration
        )
    }

    /// Capture/publication is shared; the caller chooses its existing persistence owner.
    private func captureActiveWorkspaceForSave(
        source: WorkspaceSaveSource,
        requiringReadyForeground: Bool = false
    ) -> (workspaceID: UUID, fileURL: URL, activationGeneration: UInt64)? {
        guard let active = activeWorkspace else { return nil }
        let workspaceID = active.id
        let activationGeneration = rootActivationGeneration

        // Post notification to allow SwiftUI views to flush pending state
        NotificationCenter.default.post(
            name: .workspaceWillSave,
            object: nil,
            userInfo: [
                "windowID": promptViewModel.windowID,
                "workspaceID": workspaceID
            ]
        )

        // 1) Call all "beforeSave" listeners, passing the active workspace
        if let active = activeWorkspace {
            for listenerRecord in beforeSaveListeners {
                listenerRecord.listener(active)
            }
        }

        guard activeWorkspaceID == workspaceID, rootActivationGeneration == activationGeneration,
              let index = workspaceIndex(for: workspaceID)
        else { return nil }
        if requiringReadyForeground {
            let tabID = workspaces[index].activeComposeTabID ?? workspaces[index].composeTabs.first?.id
            guard tabID == promptViewModel.activeComposeTabID,
                  tabID.map({ !isSnapshotCommitSuspended(forTabID: $0) }) ?? true
            else { return nil }
        }
        let snapshot = captureActiveTabSnapshotForWorkspaceIndex(index, source: source)
        guard let capturedWorkspace = workspace(withID: workspaceID) else { return nil }
        let fileURL = workspaceFileURL(for: capturedWorkspace)
        reloadComposeTabsAfterSaveCaptureIfNeeded(capturedWorkspace, capturedSnapshot: snapshot)
        if let snapshot {
            composeTabSnapshotSubject.send(snapshot)
        }
        return (workspaceID, fileURL, activationGeneration)
    }

    /// A dirty notification can precede the deferred publication of that same live UI edit.
    /// Recapture only for the active save owner; direct and inactive saves keep their model input.
    private func recaptureWorkspaceForSaveRetry(
        workspaceID: UUID,
        activationGeneration: UInt64?,
        fileURL: URL,
        source: WorkspaceSaveSource
    ) throws -> UInt64? {
        guard let activationGeneration,
              activeWorkspaceID == workspaceID, rootActivationGeneration == activationGeneration,
              !isSwitchingWorkspace, !isPreparingForWindowClose
        else { return nil }
        guard let captured = captureActiveWorkspaceForSave(source: source, requiringReadyForeground: true),
              captured.workspaceID == workspaceID, captured.activationGeneration == activationGeneration,
              captured.fileURL == fileURL
        else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }
        return workingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
    }

    func pollAndSaveStateAsync(
        source: WorkspaceSaveSource = .pollAndSaveStateAsync
    ) async {
        _ = await pollAndSaveStateWithOutcomeAsync(source: source)
    }

    /// The new Agent writer needs its carrier in canonical storage before its first
    /// payload write. Join the regular workspace save owner, then read back the
    /// binding that matters even if a pin or selection edit superseded the document.
    func persistForegroundAgentCarrier(_ binding: AgentPersistentSessionBindingIdentity) async -> Bool {
        guard let workspaceID = binding.workspaceID, activeWorkspaceID == workspaceID,
              activeAgentSessionID(forTabID: binding.tabID, inWorkspaceID: workspaceID) == binding.sessionID
        else { return false }
        _ = await pollAndSaveStateWithOutcomeAsync(
            workspaceID: workspaceID, source: .agentSessionLifecycleAdmission, publishWorkingCapture: false
        )
        guard let stored = await durableWorkspaceForMutationReadback(workspaceID: workspaceID),
              activeWorkspaceID == workspaceID,
              activeAgentSessionID(forTabID: binding.tabID, inWorkspaceID: workspaceID) == binding.sessionID
        else { return false }
        let matches = stored.composeTabs.filter { $0.id == binding.tabID || $0.activeAgentSessionID == binding.sessionID }
        return matches.count == 1 && matches.first?.id == binding.tabID && matches.first?.activeAgentSessionID == binding.sessionID
            && !stored.stashedTabs.contains { $0.tab.id == binding.tabID || $0.tab.activeAgentSessionID == binding.sessionID }
    }

    /// A point read of durable bytes, independent of local save-version bookkeeping. Canonical
    /// working state is journaled and survives restart even when the saved file is still older.
    /// This read never publishes a projection or advances this manager's authority baseline.
    func durableWorkspaceForMutationReadback(workspaceID: UUID) async -> WorkspaceModel? {
        guard !Task.isCancelled, !isPreparingForWindowClose,
              let local = workspace(withID: workspaceID), !local.isEphemeral
        else { return nil }
        let fileURL = workspaceFileURL(for: local)
        let persisted: WorkspaceModel?
        if let domainWorkspaceAuthorityClient {
            guard let snapshot = await domainWorkspaceAuthorityClient.canonicalWorkspaceSnapshot(workspaceID),
                  snapshot.health.acceptsMutations,
                  snapshot.document.workspaceID == workspaceID,
                  snapshot.document.fileURL == fileURL
            else { return nil }
            persisted = try? Self.decodeDomainWorkspaceProjection(
                documentBytes: snapshot.document.documentBytes,
                fileURL: snapshot.document.fileURL
            )
        } else {
            persisted = await Task.detached(priority: .utility) {
                guard let data = try? Data(contentsOf: fileURL) else { return nil as WorkspaceModel? }
                return try? Self.decodeDomainWorkspaceProjection(documentBytes: data, fileURL: fileURL)
            }.value
        }
        guard !Task.isCancelled, !isPreparingForWindowClose,
              let current = workspace(withID: workspaceID), !current.isEphemeral,
              workspaceFileURL(for: current) == fileURL,
              persisted?.id == workspaceID
        else { return nil }
        return persisted
    }

    /// `allowRetainedAgentAdmissionRecoveryRetry` is false at leased admission save call sites:
    /// a retained recovery retry acquires the same workspace lease and must run after release.
    func pollAndSaveStateWithOutcomeAsync(
        workspaceID requestedWorkspaceID: UUID? = nil,
        source: WorkspaceSaveSource = .pollAndSaveStateAsync,
        allowRetainedAgentAdmissionRecoveryRetry: Bool = true,
        skippingUnusedStartupDefault: Bool = false,
        publishWorkingCapture: Bool = true,
        requiringAgentAdmission: AgentProvisionalAdmissionIdentity? = nil
    ) async -> WorkspacePersistenceOutcome {
        guard !Task.isCancelled else {
            return .rejected(reason: "own_save_cancelled", category: .cancelled)
        }
        guard let workspaceID = requestedWorkspaceID ?? activeWorkspace?.id,
              let initialWorkspace = workspace(withID: workspaceID)
        else { return .rejected(reason: "active_workspace_unavailable") }
        guard !initialWorkspace.isEphemeral else { return .notRequired(workspaceID: workspaceID) }
        let globalFenceAtEntry = ownSaveFenceGeneration
        // Recovery drains tracked saves itself. Finish any permitted retained retry before
        // registering this caller's completion, or it would wait on its own save admission.
        if allowRetainedAgentAdmissionRecoveryRetry,
           agentAdmissionRecoveryOwnsWorkspace(workspaceID)
        {
            _ = await domainAuthorityAdmissionIssue(for: workspaceID)
        }
        guard !Task.isCancelled else {
            return .rejected(reason: "own_save_cancelled", category: .cancelled)
        }
        guard workspace(withID: workspaceID) != nil else {
            return .rejected(reason: "active_workspace_unavailable")
        }
        guard ownSaveFenceGeneration == globalFenceAtEntry else {
            return .rejected(reason: "own_save_superseded", category: .cancelled)
        }
        let fence = currentOwnSaveFence(workspaceID: workspaceID)
        let predecessors = ownTrackedSaveTasks(workspaceID: workspaceID)
        let taskID = UUID()
        let completion = OwnSaveWaitGate()
        let trackedCompletion = Task<Void, Never> { @MainActor in
            _ = try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                completion.install(continuation)
            }
        }
        // Keep execution in the caller's task (including its cancellation semantics), while
        // exposing its complete lifetime to subsequent saves, admission, recovery and close.
        scheduledWorkspaceSaveTasks[workspaceID, default: [:]][taskID] = trackedCompletion
        defer {
            completion.resume(with: .success(()))
            scheduledWorkspaceSaveTasks[workspaceID]?.removeValue(forKey: taskID)
            if scheduledWorkspaceSaveTasks[workspaceID]?.isEmpty == true {
                scheduledWorkspaceSaveTasks.removeValue(forKey: workspaceID)
            }
        }
        #if DEBUG
            ownSaveDidRegisterHandlerForTesting?(workspaceID, predecessors.count)
        #endif
        do {
            for predecessor in predecessors {
                try await Self.awaitOwnSaveCompletion(predecessor)
            }
            try Task.checkCancellation()
            return await pollAndSaveStateWithOutcomeAsync(
                workspaceID: workspaceID,
                source: source,
                allowRetainedAgentAdmissionRecoveryRetry: false,
                ownSaveFence: fence,
                skippingUnusedStartupDefault: skippingUnusedStartupDefault,
                publishWorkingCapture: publishWorkingCapture,
                requiringAgentAdmission: requiringAgentAdmission
            )
        } catch {
            return .rejected(reason: "own_save_cancelled", category: .cancelled)
        }
    }

    private func pollAndSaveStateWithOutcomeAsync(
        workspaceID requestedWorkspaceID: UUID? = nil,
        source: WorkspaceSaveSource,
        allowRetainedAgentAdmissionRecoveryRetry: Bool,
        ownSaveFence: OwnSaveFence?,
        skippingUnusedStartupDefault: Bool = false,
        publishWorkingCapture: Bool = true,
        requiringAgentAdmission: AgentProvisionalAdmissionIdentity? = nil
    ) async -> WorkspacePersistenceOutcome {
        guard let wsID = requestedWorkspaceID ?? activeWorkspace?.id,
              let currentWorkspace = workspace(withID: wsID)
        else {
            return .rejected(reason: "active_workspace_unavailable")
        }
        guard isOwnSaveFenceCurrent(ownSaveFence, workspaceID: wsID) else {
            return .rejected(reason: "own_save_superseded", category: .cancelled)
        }
        guard !currentWorkspace.isEphemeral else { return .notRequired(workspaceID: wsID) }
        if allowRetainedAgentAdmissionRecoveryRetry,
           agentAdmissionRecoveryOwnsWorkspace(wsID)
        {
            _ = await domainAuthorityAdmissionIssue(for: wsID)
        }
        guard !agentAdmissionRecoveryOwnsWorkspace(wsID) else {
            return .rejected(
                reason: "agent_admission_recovery_pending",
                category: .durabilityUncertain
            )
        }
        func includesRequiredAdmission(_ workspace: WorkspaceModel) -> Bool {
            guard let requiringAgentAdmission else { return true }
            return WorkspaceAgentAdmissionDocument.recoveryProjection(in: workspace, identity: requiringAgentAdmission).containsIdentity
        }
        // Joining a predecessor may let a peer document displace an unpublished lane before
        // this save captures anything. Return to the initiating admission without writing.
        guard includesRequiredAdmission(currentWorkspace) else {
            return .rejected(reason: "provisional_admission_capture_changed", category: .workspaceChanged)
        }
        let cur = stateVersionByWorkspaceID[wsID, default: 0]
        let last = lastSavedVersionByWorkspaceID[wsID, default: -1]

        if cur == last {
            // The local state version looks saved, but a save capture publishes working state
            // without bumping it. If that save was interrupted, canonical stays dirty with no live
            // save (#1089): finish it only when the dirty bytes are provably this window's own.
            guard needsOwnWorkingPublicationResolution(workspaceID: wsID) else {
                return .notRequired(workspaceID: wsID)
            }
            switch await resolveUnsavedWorkingPublication(workspaceID: wsID, source: source) {
            case .converged:
                return .persisted(workspaceID: wsID, stateVersion: cur)
            case let .convergenceFailed(category):
                recordAgentAdmissionSaveFailure(
                    WorkspacePersistenceFailure(category: category, authorityStarted: true),
                    workspaceID: wsID,
                    source: source
                )
                return .rejected(reason: "owned_working_convergence_failed", category: category)
            case .notOwned:
                // Foreign dirty state stays fail-closed; this window has nothing newer to save.
                return .notRequired(workspaceID: wsID)
            case .canonicalClean, .unavailable:
                // A capture that never reached canonical state is saved by the ordinary path below,
                // which re-captures it and reports any owning persistence failure.
                guard hasUnsavedWorkingPublication(workspaceID: wsID) else {
                    return .notRequired(workspaceID: wsID)
                }
            }
        }

        let recaptureActivationGeneration = activeWorkspaceID == wsID && !isSwitchingWorkspace
            ? rootActivationGeneration : nil

        // Post notification to allow SwiftUI views to flush pending state
        NotificationCenter.default.post(
            name: .workspaceWillSave,
            object: nil,
            userInfo: [
                "windowID": promptViewModel.windowID,
                "workspaceID": wsID
            ]
        )

        // Call before-save listeners for the workspace this admission is saving.
        if let targetWorkspace = workspace(withID: wsID) {
            for listenerRecord in beforeSaveListeners {
                listenerRecord.listener(targetWorkspace)
            }
        }

        guard let index = workspaceIndex(for: wsID) else {
            return .rejected(reason: "workspace_changed_before_capture")
        }
        // Test the proof after save notifications/listeners flush live edits and after joining
        // save predecessors. The capture or refusal follows without an actor suspension.
        if skippingUnusedStartupDefault, !Task.isCancelled, !isPreparingForWindowClose,
           isOwnSaveFenceCurrent(ownSaveFence, workspaceID: wsID),
           departureHasOnlyStartupState(workspaceID: wsID)
        {
            return .notRequired(workspaceID: wsID)
        }
        // A provisional Agent identity belongs to its leased durable save. Publishing
        // this capture separately can resurrect it after that save refuses and rolls back.
        // A later tab selection must not release this exact editor while its capture is writing.
        let presentationID = UUID()
        if let selected = promptViewModel.presentedComposeTabSelection,
           selected.workspaceID == wsID, selected.tabID == workspaces[index].activeComposeTabID
        {
            inFlightComposeTabPresentations[presentationID] = .init(workspaceID: wsID, tabID: selected.tabID)
        }
        defer { inFlightComposeTabPresentations.removeValue(forKey: presentationID) }
        let snapshot = captureActiveTabSnapshotForWorkspaceIndex(
            index, source: source, publishWorkingCapture: publishWorkingCapture
        )
        guard let capturedWorkspace = workspace(withID: wsID) else {
            return .rejected(reason: "workspace_changed_after_capture")
        }
        guard includesRequiredAdmission(capturedWorkspace) else {
            return .rejected(reason: "provisional_admission_capture_changed", category: .workspaceChanged)
        }
        let fileURL = workspaceFileURL(for: capturedWorkspace)
        reloadComposeTabsAfterSaveCaptureIfNeeded(capturedWorkspace, capturedSnapshot: snapshot)
        if let snapshot {
            composeTabSnapshotSubject.send(snapshot)
        }
        #if DEBUG
            if let workspacePersistenceOutcomeOverrideForTesting {
                return workspacePersistenceOutcomeOverrideForTesting
            }
        #endif
        let saveResult = await saveWorkspaceAsync(
            workspaceID: wsID,
            fileURL: fileURL,
            source: source,
            ownSaveFence: ownSaveFence,
            recaptureActivationGeneration: recaptureActivationGeneration
        )
        let savedStateVersion: Int
        switch saveResult {
        case let .success(version):
            savedStateVersion = version
        case let .failure(failure):
            if workspace(withID: wsID)?.isEphemeral == true {
                return .notRequired(workspaceID: wsID)
            }
            recordAgentAdmissionSaveFailure(
                failure,
                workspaceID: wsID,
                source: source
            )
            return .rejected(
                reason: failure.publicReason,
                category: failure.category,
                domainDiagnostic: failure.domainDiagnostic,
                domainErrorCode: failure.domainErrorCode,
                workingCommitted: failure.acceptedOutcomeApplied
            )
        }
        await workspaceDiskWriter.flush(url: fileURL)
        guard workspace(withID: wsID) != nil else {
            return .rejected(reason: "workspace_changed_after_save")
        }
        lastSavedVersionByWorkspaceID[wsID] = max(
            lastSavedVersionByWorkspaceID[wsID, default: -1],
            savedStateVersion
        )
        recordAgentAdmissionSaveSuccess(
            workspaceID: wsID,
            stateVersion: savedStateVersion,
            source: source
        )
        return .persisted(workspaceID: wsID, stateVersion: savedStateVersion)
    }

    func restoreWorkspaceState(
        _ workspace: WorkspaceModel,
        refreshExistingRootFolderState: Bool = true
    ) async {
        let wsID = workspace.id
        #if DEBUG
            let restoreStateStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        // If another workspace is active, don't apply UI state for this one.
        if let active = activeWorkspaceID, active != wsID {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "inactiveWorkspace",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        guard let index = workspaceIndex(for: wsID) else {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "missingWorkspaceIndex",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        // Work off a local copy so we don't rely on `index` after awaits.
        var upgraded = workspaces[index]
        #if DEBUG
            let normalizationStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let composeTabsBeforeNormalization = upgraded.composeTabs.count
        #endif
        upgraded.normalizeComposeTabInvariants()
        if !canPresentComposeTab(workspaceID: wsID, tabID: upgraded.activeComposeTabID) {
            upgraded.activeComposeTabID = resolvePresentableComposeTabSelection(
                in: upgraded, preserving: promptViewModel.presentedComposeTabSelection
            )
        }
        workspaces[index] = upgraded
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.normalization",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "composeTabsBefore": "\(composeTabsBeforeNormalization)",
                    "composeTabsAfter": "\(upgraded.composeTabs.count)",
                    "composeTabsNormalized": "\(upgraded.normalizationRequiresSave)",
                    "activeComposeTabID": restorePerfRecorder.shortID(upgraded.activeComposeTabID),
                    "duration": normalizationStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        #if DEBUG
            let loadComposeTabsStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        promptViewModel.loadComposeTabsFromWorkspace(upgraded)
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.loadComposeTabs",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "composeTabs": "\(upgraded.composeTabs.count)",
                    "stashedTabs": "\(upgraded.stashedTabs.count)",
                    "activeComposeTabID": restorePerfRecorder.shortID(upgraded.activeComposeTabID),
                    "duration": loadComposeTabsStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        guard let activeID = upgraded.activeComposeTabID,
              let activeTab = upgraded.composeTabs.first(where: { $0.id == activeID }) ?? upgraded.composeTabs.first
        else {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "missingActiveTab",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        promptViewModel.tokenCountingViewModel.suspendAutomaticRecounts()
        defer {
            promptViewModel.tokenCountingViewModel.resumeAutomaticRecounts()
        }

        #if DEBUG
            let applyComposeTabStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        #if DEBUG
            debugSelectionOwnerTraceEvent("restore.applyComposeTab.before", workspace: upgraded)
        #endif
        await fileManager.withDeferredSelectionSliceSnapshotRebuild(reason: "workspaceRestore.applyComposeTab") {
            await applyComposeTabStateInternal(
                tabID: activeTab.id,
                markWorkspaceDirtyAfterApply: false,
                performFinalRecount: false
            )
        }
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.applyComposeTab",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "tabID": restorePerfRecorder.shortID(activeTab.id),
                    "selectedPaths": "\(activeTab.selection.selectedPaths.count)",
                    "sliceFiles": "\(activeTab.selection.slices.count)",
                    "expandedFolders": "\(activeTab.expandedFolders.count)",
                    "selectedPromptIDs": "\(activeTab.selectedMetaPromptIDs.count)",
                    "duration": applyComposeTabStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        let latestAppliedTab = composeTab(with: activeID) ?? activeTab
        #if DEBUG
            debugSelectionOwnerTraceEvent("restore.applyComposeTab.after", workspace: activeWorkspace)
        #endif

        // Workspace may have been deleted/reordered while we were awaiting.
        if let active = activeWorkspaceID, active != wsID {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "switchedDuringApply",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        guard let idx2 = workspaceIndex(for: wsID) else {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "deletedDuringApply",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        #if DEBUG
            let legacyMirrorStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        workspaces[idx2].currentPromptText = latestAppliedTab.promptText
        workspaces[idx2].selectedMetaPromptIDs = latestAppliedTab.selectedMetaPromptIDs
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.legacyWorkspaceMirror",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "tabID": restorePerfRecorder.shortID(latestAppliedTab.id),
                    "selectedPaths": "\(latestAppliedTab.selection.selectedPaths.count)",
                    "expandedFolders": "\(latestAppliedTab.expandedFolders.count)",
                    "duration": legacyMirrorStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        // Yield after prompt updates
        await Task.yield()

        // Workspace might have been deleted/switched during yield.
        if let active = activeWorkspaceID, active != wsID {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "switchedDuringYield",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        guard let idx2 = workspaceIndex(for: wsID) else {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "deletedDuringYield",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        // 3️⃣.5 Restore preset selections and customizations (with safe fallbacks for migration)
        // IMPORTANT: Set workspace ID on fileManager BEFORE selectCopyPreset so GlobalSettings uses correct workspace
        #if DEBUG
            let copyPresetStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        fileManager.setCurrentWorkspaceID(wsID)

        if let savedCopyPreset = workspace.copyPresetId {
            promptViewModel.selectCopyPreset(savedCopyPreset)
        } else {
            promptViewModel.selectCopyPreset(BuiltInCopyPresets.standard.id)
        }

        let activeCopyPreset = promptViewModel.currentCopyPreset()
        let storedWorkspaceCustomizations = workspaces[idx2].copyCustomizations
        if activeCopyPreset.builtInKind == .manual {
            let sanitizedWorkspaceCustomizations = storedWorkspaceCustomizations?
                .removingCodeMapUsageOverride()
            let persistedWorkspaceCustomizations = sanitizedWorkspaceCustomizations?.hasCustomizations == true
                ? sanitizedWorkspaceCustomizations
                : nil
            promptViewModel.workingCopyCustomizations = persistedWorkspaceCustomizations ?? .init()
            if workspaces[idx2].copyCustomizations != persistedWorkspaceCustomizations {
                workspaces[idx2].copyCustomizations = persistedWorkspaceCustomizations
                markWorkspaceDirty()
            }
        } else {
            promptViewModel.workingCopyCustomizations = storedWorkspaceCustomizations ?? .init()
        }
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.copyPreset",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "savedCopyPreset": workspace.copyPresetId?.uuidString ?? "nil",
                    "activeCopyPreset": activeCopyPreset.id.uuidString,
                    "manualPreset": "\(activeCopyPreset.builtInKind == .manual)",
                    "customizationsDirty": "\(workspaces[idx2].copyCustomizations != storedWorkspaceCustomizations)",
                    "duration": copyPresetStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        let restoredChatPresetID = workspace.chatPresetId ?? ChatPreset.BuiltIn.chat.id
        #if DEBUG
            let chatPresetStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        promptViewModel.selectChatPreset(restoredChatPresetID)
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.chatPreset",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "chatPresetID": restoredChatPresetID.uuidString,
                    "duration": chatPresetStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        // Yield after prompt updates
        await Task.yield()

        if let active = activeWorkspaceID, active != wsID {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "switchedDuringPresetYield",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        guard workspaceIndex(for: wsID) != nil else {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "deletedDuringPresetYield",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        // 4️⃣ Ensure folder checkbox state is consistent for roots that remain loaded.
        // Workspace switches that are about to unload the outgoing roots defer this
        // reconciliation until the target workspace has hydrated.
        #if DEBUG
            let refreshRootFolderStateStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        if refreshExistingRootFolderState {
            fileManager.refreshRootFolderState()
        }
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.refreshRootFolderState",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "rootCount": "\(fileManager.rootFolders.count)",
                    "skipped": "\(!refreshExistingRootFolderState)",
                    "duration": refreshRootFolderStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        // 5️⃣ Update dirty-preset indicator
        #if DEBUG
            let activePresetDirtyCheckStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        checkIfActivePresetIsDirty(with: fileManager.selectedFiles)
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.activePresetDirtyCheck",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "selectedFiles": "\(fileManager.selectedFiles.count)",
                    "duration": activePresetDirtyCheckStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        #if DEBUG
            let settingsSyncStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        promptViewModel.syncSettingsFromSettingsManager()
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.settingsSync",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "duration": settingsSyncStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        if let active = activeWorkspaceID, active != wsID {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "switchedBeforeTokenRecount",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        guard workspaceIndex(for: wsID) != nil else {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "deletedBeforeTokenRecount",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        #if DEBUG
            let tokenRecountStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let tokenRecountWatchdogID = UUID()
            let tokenRecountTabID = latestAppliedTab.id
            let tokenRecountSelection = latestAppliedTab.selection
            let tokenRecountSelectedPaths = tokenRecountSelection.selectedPaths.count
            let tokenRecountSliceFiles = tokenRecountSelection.slices.count
            let tokenRecountSelectionFields = WorkspaceSelectionDebugSignature.unprefixedFields(for: tokenRecountSelection)
            debugSelectionOwnerTraceEvent("restore.tokenRecount.begin", workspace: activeWorkspace)
            restoreTokenRecountWatchdogIDs.insert(tokenRecountWatchdogID)
            var tokenRecountBeginFields = tokenRecountSelectionFields
            tokenRecountBeginFields["workspaceID"] = restorePerfRecorder.shortID(wsID)
            tokenRecountBeginFields["tabID"] = restorePerfRecorder.shortID(tokenRecountTabID)
            tokenRecountBeginFields["rootCount"] = "\(fileManager.rootFolders.count)"
            tokenRecountBeginFields["selectedFiles"] = "\(fileManager.selectedFiles.count)"
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.tokenRecount.begin",
                fields: tokenRecountBeginFields
            )
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self,
                      restoreTokenRecountWatchdogIDs.contains(tokenRecountWatchdogID)
                else { return }
                var fields = promptViewModel.tokenCountingViewModel.debugTokenRecountStateFields()
                fields["workspaceID"] = restorePerfRecorder.shortID(wsID)
                fields["tabID"] = restorePerfRecorder.shortID(tokenRecountTabID)
                fields["duration"] = tokenRecountStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                fields["rootCount"] = "\(fileManager.rootFolders.count)"
                fields["selectedFiles"] = "\(fileManager.selectedFiles.count)"
                fields["tabSelectedPaths"] = "\(tokenRecountSelectedPaths)"
                fields["tabSliceFiles"] = "\(tokenRecountSliceFiles)"
                for (key, value) in tokenRecountSelectionFields {
                    fields[key] = value
                }
                restorePerfRecorder.event("workspaceSwitch.restoreState.tokenRecount.watchdog", fields: fields)
            }
        #endif
        let forcedRecountSpan = StartupPhaseLog.begin(.forcedTokenRecount, window: promptViewModel.windowID)
        await promptViewModel.tokenCountingViewModel.forceImmediateRecount(windowOrdinal: promptViewModel.windowID)
        forcedRecountSpan.end()
        #if DEBUG
            restoreTokenRecountWatchdogIDs.remove(tokenRecountWatchdogID)
            var tokenRecountEndFields = tokenRecountSelectionFields
            tokenRecountEndFields["workspaceID"] = restorePerfRecorder.shortID(wsID)
            tokenRecountEndFields["duration"] = tokenRecountStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.tokenRecount",
                fields: tokenRecountEndFields
            )
        #endif
    }

    // MARK: - Duplicate Workspace Cleanup

    private struct WorkspaceDuplicateWindowSnapshot: Equatable {
        let windowID: Int
        let workspaceID: UUID
        let hasActiveWork: Bool
        let isFocused: Bool
    }

    private struct WorkspaceDuplicateGroupPlan {
        let normalizedRepoPaths: [String]
        let workspaces: [WorkspaceModel]
        let canonical: WorkspaceModel
        let duplicates: [WorkspaceModel]
        let summary: WorkspaceDuplicateGroupSummary
    }

    private struct WorkspaceDuplicateDeletionDecision: Equatable {
        let deletableWorkspaceIDs: Set<UUID>
        let skippedWorkspaceIDs: Set<UUID>
    }

    private var duplicateCleanupExcludedWorkspaceIDs: Set<UUID> {
        pendingConsolidatedRestoreIDs.union(acceptedCatalogMembership?.unavailable ?? [])
    }

    @MainActor
    func duplicateWorkspaceGroups(windowStates: WindowStatesManager? = nil) -> [WorkspaceDuplicateGroupSummary] {
        let windowStates = windowStates ?? WindowStatesManager.shared
        let windowSnapshots = Self.duplicateWindowSnapshots(from: windowStates)
        return Self.duplicateWorkspaceGroupPlans(
            workspaces: workspaces,
            windowSnapshots: windowSnapshots,
            excludingWorkspaceIDs: duplicateCleanupExcludedWorkspaceIDs
        ).map(\.summary)
    }

    @MainActor
    func consolidateDuplicateWorkspaces(windowStates: WindowStatesManager? = nil) async -> WorkspaceDuplicateCleanupResult {
        let windowStates = windowStates ?? WindowStatesManager.shared
        let initialWindowSnapshots = Self.duplicateWindowSnapshots(from: windowStates)
        var initialPlans = Self.duplicateWorkspaceGroupPlans(
            workspaces: workspaces,
            windowSnapshots: initialWindowSnapshots,
            excludingWorkspaceIDs: duplicateCleanupExcludedWorkspaceIDs
        )
        var groupsDetected = initialPlans.count
        guard !initialPlans.isEmpty else {
            return WorkspaceDuplicateCleanupResult(
                groupsDetected: 0,
                groupsConsolidated: 0,
                reassignedWindowIDs: [],
                retiredWorkspaceIDs: [],
                skipped: [],
                backupURL: nil
            )
        }

        // Cached groups only establish whether cleanup has work. Validate authority before any
        // backup, save, or window reassignment; a first-observed decode failure is not removal.
        if domainWorkspaceAuthorityClient != nil {
            do {
                try await refreshDuplicateCleanupAuthorityProjection()
            } catch {
                if !(error is DuplicateCleanupCatalogRejected || error is DuplicateCleanupClassificationSuperseded) {
                    reportDomainProjectionFailure(error)
                }
                let skipped = initialPlans.flatMap { plan in
                    plan.duplicates.map { duplicate in
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "authority_snapshot_unavailable: \(error.localizedDescription)"
                        )
                    }
                }
                return WorkspaceDuplicateCleanupResult(
                    groupsDetected: groupsDetected,
                    groupsConsolidated: 0,
                    reassignedWindowIDs: [],
                    retiredWorkspaceIDs: [],
                    skipped: skipped,
                    backupURL: nil
                )
            }
            initialPlans = Self.duplicateWorkspaceGroupPlans(
                workspaces: workspaces,
                windowSnapshots: Self.duplicateWindowSnapshots(from: windowStates),
                excludingWorkspaceIDs: duplicateCleanupExcludedWorkspaceIDs
            )
            groupsDetected = initialPlans.count
            guard !initialPlans.isEmpty else {
                return WorkspaceDuplicateCleanupResult(
                    groupsDetected: 0,
                    groupsConsolidated: 0,
                    reassignedWindowIDs: [],
                    retiredWorkspaceIDs: [],
                    skipped: [],
                    backupURL: nil
                )
            }
        }

        let backupURL: URL
        do {
            #if DEBUG
                let backupDirectoryURL = duplicateCleanupBackupDirectoryOverrideForTesting
            #else
                let backupDirectoryURL: URL? = nil
            #endif
            backupURL = try Self.writeDuplicateCleanupBackup(
                for: initialPlans,
                directoryURL: backupDirectoryURL
            )
        } catch {
            let skipped = initialPlans.flatMap { plan in
                plan.duplicates.map { duplicate in
                    WorkspaceDuplicateCleanupSkippedItem(
                        workspaceID: duplicate.id,
                        workspaceName: duplicate.name,
                        windowID: nil,
                        reason: "backup_failed: \(error.localizedDescription)"
                    )
                }
            }
            return WorkspaceDuplicateCleanupResult(
                groupsDetected: groupsDetected,
                groupsConsolidated: 0,
                reassignedWindowIDs: [],
                retiredWorkspaceIDs: [],
                skipped: skipped,
                backupURL: nil
            )
        }

        var reassignedWindowIDs: Set<Int> = []
        var retiredWorkspaceIDs: Set<UUID> = []
        var skipped: [WorkspaceDuplicateCleanupSkippedItem] = []
        var protectedWorkspaceIDs: Set<UUID> = []

        for plan in initialPlans {
            let canonical = plan.canonical
            let duplicateIDs = Set(plan.duplicates.map(\.id))
            let duplicateWindows = windowStates.allWindows.filter { window in
                guard let activeID = window.workspaceManager.activeWorkspace?.id else { return false }
                return duplicateIDs.contains(activeID)
            }

            for window in duplicateWindows {
                guard let activeWorkspace = window.workspaceManager.activeWorkspace,
                      duplicateIDs.contains(activeWorkspace.id) else { continue }
                let impact = window.makeCloseImpactSnapshot()
                if Self.closeImpactHasActiveWork(impact) {
                    protectedWorkspaceIDs.insert(activeWorkspace.id)
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: activeWorkspace.id,
                            workspaceName: activeWorkspace.name,
                            windowID: window.windowID,
                            reason: "active_work"
                        )
                    )
                    continue
                }

                await window.workspaceManager.pollAndSaveStateAsync(source: .duplicateCleanupPreSwitch)
                let switchResult = await window.workspaceManager.requestWorkspaceSwitch(to: canonical, saveState: true)
                if switchResult.didSwitch {
                    reassignedWindowIDs.insert(window.windowID)
                } else {
                    protectedWorkspaceIDs.insert(activeWorkspace.id)
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: activeWorkspace.id,
                            workspaceName: activeWorkspace.name,
                            windowID: window.windowID,
                            reason: switchResult.message ?? "switch_failed"
                        )
                    )
                }
            }
        }

        if domainWorkspaceAuthorityClient != nil {
            do {
                // Window switches await authority writes; validate again before retiring members.
                try await refreshDuplicateCleanupAuthorityProjection()
            } catch {
                // The boundary already reported invalid catalogs; closing/cancellation is not an error.
                if !(error is DuplicateCleanupCatalogRejected || error is DuplicateCleanupClassificationSuperseded) {
                    reportDomainProjectionFailure(error)
                }
                for plan in initialPlans {
                    for duplicate in plan.duplicates {
                        skipped.append(
                            WorkspaceDuplicateCleanupSkippedItem(
                                workspaceID: duplicate.id,
                                workspaceName: duplicate.name,
                                windowID: nil,
                                reason: "authority_snapshot_unavailable: \(error.localizedDescription)"
                            )
                        )
                    }
                }
                return WorkspaceDuplicateCleanupResult(
                    groupsDetected: groupsDetected,
                    groupsConsolidated: 0,
                    reassignedWindowIDs: reassignedWindowIDs.sorted(),
                    retiredWorkspaceIDs: [],
                    skipped: Self.deduplicatedSkippedItems(skipped),
                    backupURL: backupURL
                )
            }
        } else {
            let diskSnapshot = await loadWorkspaceSnapshotFromDisk()
            if !diskSnapshot.isEmpty {
                let localProjection = Self.preservingLocalEphemeralWorkspaces(
                    in: diskSnapshot,
                    currentWorkspaces: workspaces
                )
                let lifecycleProjection = agentSessionProjectionReconciler?(
                    localProjection,
                    workspaces,
                    [:]
                )
                workspaces = lifecycleProjection?.workspaces ?? localProjection
            }
        }

        let activeWorkspaceIDs = Set(windowStates.allWindows.compactMap { $0.workspaceManager.activeWorkspace?.id })
        let postSwitchWindowSnapshots = Self.duplicateWindowSnapshots(from: windowStates)
        let postSwitchPlans = Self.duplicateWorkspaceGroupPlans(
            workspaces: workspaces,
            windowSnapshots: postSwitchWindowSnapshots,
            excludingWorkspaceIDs: duplicateCleanupExcludedWorkspaceIDs
        )
        let postSwitchPlansByRoot = Dictionary(
            uniqueKeysWithValues: postSwitchPlans.map {
                (WorkspaceRootSetKey(paths: $0.normalizedRepoPaths), $0)
            }
        )
        let stablePostSwitchPlans = initialPlans.compactMap { initialPlan -> WorkspaceDuplicateGroupPlan? in
            let key = WorkspaceRootSetKey(paths: initialPlan.normalizedRepoPaths)
            guard let postSwitchPlan = postSwitchPlansByRoot[key],
                  Set(postSwitchPlan.workspaces.map(\.id)) == Set(initialPlan.workspaces.map(\.id))
            else {
                for duplicate in initialPlan.duplicates {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "group_changed"
                        )
                    )
                }
                return nil
            }
            return postSwitchPlan
        }

        let retirementClaim = workspaceActivityCoordinator.claimDeletion(
            workspaceIDs: Set(stablePostSwitchPlans.flatMap { $0.duplicates.map(\.id) })
        )
        protectedWorkspaceIDs.formUnion(retirementClaim.blockedReasonsByWorkspaceID.keys)
        defer { workspaceActivityCoordinator.releaseDeletion(retirementClaim.lease) }
        for workspaceID in retirementClaim.lease.workspaceIDs {
            for window in windowStates.allWindows {
                await window.oracleViewModel.drainTrackedAutosaves(for: workspaceID)
            }
        }

        var groupsConsolidated = 0
        for plan in stablePostSwitchPlans {
            guard let canonicalIndex = workspaceIndex(for: plan.canonical.id) else {
                for duplicate in plan.duplicates {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "canonical_missing"
                        )
                    )
                }
                continue
            }

            let decision = Self.duplicateDeletionDecision(
                duplicateWorkspaceIDs: Set(plan.duplicates.map(\.id)),
                protectedWorkspaceIDs: protectedWorkspaceIDs,
                activeWorkspaceIDs: activeWorkspaceIDs
            )
            let duplicatesToMerge = plan.duplicates.filter { decision.deletableWorkspaceIDs.contains($0.id) }
            guard !duplicatesToMerge.isEmpty else {
                for duplicate in plan.duplicates where decision.skippedWorkspaceIDs.contains(duplicate.id) {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: activeWorkspaceIDs.contains(duplicate.id) ? "still_active" : "protected"
                        )
                    )
                }
                continue
            }

            let activeWorkspaceIDsBeforeCommit = Set(windowStates.allWindows.compactMap { $0.workspaceManager.activeWorkspace?.id })
            let commitDuplicates = duplicatesToMerge.filter { duplicate in
                let stillActive = activeWorkspaceIDsBeforeCommit.contains(duplicate.id)
                if stillActive {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "still_active"
                        )
                    )
                }
                return !stillActive
            }
            guard !commitDuplicates.isEmpty else { continue }

            let canonicalBeforeMerge = workspaces[canonicalIndex]
            var sidecarReadyDuplicates: [WorkspaceModel] = []
            for duplicate in commitDuplicates {
                let agentBatch: WorkspaceSessionSidecarPreparedBatch?
                let chatBatch: WorkspaceSessionSidecarPreparedBatch?
                do {
                    agentBatch = try await AgentSessionDataService.shared.prepareWorkspaceSessionRehome(
                        from: duplicate,
                        to: canonicalBeforeMerge
                    )
                    chatBatch = try await ChatDataService.prepareWorkspaceSessionRehome(
                        from: duplicate,
                        to: canonicalBeforeMerge
                    )
                } catch {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "sidecar_preflight_failed: \(error.localizedDescription)"
                        )
                    )
                    continue
                }
                var committedAgentBatch: WorkspaceSessionSidecarPreparedBatch?
                do {
                    if let agentBatch {
                        try await AgentSessionDataService.shared.commitWorkspaceSessionRehome(agentBatch)
                        committedAgentBatch = agentBatch
                    }
                    if let chatBatch {
                        try await ChatDataService.commitWorkspaceSessionRehome(chatBatch)
                    }
                    sidecarReadyDuplicates.append(duplicate)
                } catch {
                    // Both families preflight before either writes, but they still commit serially,
                    // so a Chat rejection arrives once the Agent files are already published.
                    // Withdrawing them before this duplicate is reported as skipped is what stops the
                    // canonical workspace from advertising rehomed Agent sessions whose Chat
                    // counterparts stayed behind -- a state whose still-deletable duplicate holds the
                    // only copy of the history that did not come across.
                    var reason = "sidecar_migration_failed: \(error.localizedDescription)"
                    if let committedAgentBatch {
                        let unresolved = await AgentSessionDataService.shared
                            .rollbackWorkspaceSessionRehome(committedAgentBatch)
                        if !unresolved.isEmpty {
                            reason = "sidecar_migration_partial: \(error.localizedDescription)"
                                + " (\(unresolved.count) rehomed Agent session file(s) could not be withdrawn)"
                        }
                    }
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: reason
                        )
                    )
                }
            }
            guard !sidecarReadyDuplicates.isEmpty else { continue }
            let preparedWorkspaceIDs = Set(sidecarReadyDuplicates.map(\.id))
                .union([canonicalBeforeMerge.id])
            guard duplicateCleanupExcludedWorkspaceIDs.isDisjoint(with: preparedWorkspaceIDs) else {
                for duplicate in sidecarReadyDuplicates {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "workspace_dirty_or_restoring"
                        )
                    )
                }
                continue
            }
            guard let commitCanonicalIndex = workspaceIndex(for: canonicalBeforeMerge.id),
                  workspaces[commitCanonicalIndex] == canonicalBeforeMerge
            else {
                for duplicate in sidecarReadyDuplicates {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "canonical_changed"
                        )
                    )
                }
                continue
            }

            let merged = Self.mergedCanonicalWorkspace(
                canonical: canonicalBeforeMerge,
                duplicates: sidecarReadyDuplicates
            )
            // `saveWorkspaceToFileAsync` suppresses the originating window's authority echo using
            // this manager's current model. Publish the exact outbound value before the await so the
            // bridge cannot cache the old model under the new authoritative digest.
            workspaces[commitCanonicalIndex] = merged

            do {
                await workspaceDiskWriter.flush(url: workspaceFileURL(for: canonicalBeforeMerge))
                for duplicate in sidecarReadyDuplicates {
                    await workspaceDiskWriter.flush(url: workspaceFileURL(for: duplicate))
                }
                guard workspace(withID: merged.id) == merged else {
                    throw NSError(
                        domain: "WorkspaceDuplicateCleanup",
                        code: 6,
                        userInfo: [NSLocalizedDescriptionKey: "Canonical workspace changed before merge commit."]
                    )
                }
                let mergedURL = try await saveWorkspaceToFileAsync(merged, preserveDiskRepoPathsIfUnchangedSinceBaseline: false, source: .duplicateCleanupCanonicalMerge)
                await workspaceDiskWriter.flush(url: mergedURL)
            } catch {
                if domainWorkspaceAuthorityClient != nil {
                    _ = await reconcileDuplicateCleanupAuthorityAfterFailedSave()
                } else if let rollbackIndex = workspaceIndex(for: canonicalBeforeMerge.id),
                          workspaces[rollbackIndex] == merged
                {
                    workspaces[rollbackIndex] = canonicalBeforeMerge
                }
                for duplicate in sidecarReadyDuplicates {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: Self.duplicateCleanupPersistenceFailureReason(error)
                        )
                    )
                }
                continue
            }

            guard workspaceIndex(for: plan.canonical.id) != nil else {
                for duplicate in sidecarReadyDuplicates {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "canonical_missing"
                        )
                    )
                }
                continue
            }
            var retiredInGroup: Set<UUID> = []
            for duplicate in sidecarReadyDuplicates {
                if domainWorkspaceAuthorityClient != nil {
                    do {
                        try await persistDuplicateWorkspaceRetirement(
                            duplicate,
                            into: merged.id
                        )
                    } catch {
                        skipped.append(
                            WorkspaceDuplicateCleanupSkippedItem(
                                workspaceID: duplicate.id,
                                workspaceName: duplicate.name,
                                windowID: nil,
                                reason: Self.duplicateCleanupPersistenceFailureReason(error)
                            )
                        )
                        continue
                    }
                } else {
                    await preserveDuplicateWorkspaceStorage(duplicate)
                }
                retiredInGroup.insert(duplicate.id)
            }
            if domainWorkspaceAuthorityClient == nil {
                workspaces.removeAll { retiredInGroup.contains($0.id) }
            }
            retiredWorkspaceIDs.formUnion(retiredInGroup)
            if retiredInGroup == Set(plan.duplicates.map(\.id)) {
                groupsConsolidated += 1
            }

            for duplicate in plan.duplicates where decision.skippedWorkspaceIDs.contains(duplicate.id) {
                skipped.append(
                    WorkspaceDuplicateCleanupSkippedItem(
                        workspaceID: duplicate.id,
                        workspaceName: duplicate.name,
                        windowID: nil,
                        reason: activeWorkspaceIDs.contains(duplicate.id) ? "still_active" : "protected"
                    )
                )
            }
        }

        if !retiredWorkspaceIDs.isEmpty {
            await rebuildAndSaveIndexAsync()
            await workspaceDiskWriter.flush(url: workspaceIndexFileURL)
            for window in windowStates.allWindows {
                window.workspaceManager.reloadWorkspacesFromDisk()
            }
            NotificationCenter.default.post(
                name: .workspaceListDidChange,
                object: nil,
                userInfo: ["managerID": instanceID]
            )
        }

        return WorkspaceDuplicateCleanupResult(
            groupsDetected: groupsDetected,
            groupsConsolidated: groupsConsolidated,
            reassignedWindowIDs: reassignedWindowIDs.sorted(),
            retiredWorkspaceIDs: retiredWorkspaceIDs.sorted { $0.uuidString < $1.uuidString },
            skipped: Self.deduplicatedSkippedItems(skipped),
            backupURL: backupURL
        )
    }

    private func refreshDuplicateCleanupAuthorityProjection() async throws {
        let attempt = beginDomainCatalogAttempt()
        let projection = try await loadDuplicateCleanupAuthorityProjection()
        // A rejected application is not a reconciliation; never classify restores against it.
        if let rejection = applyDuplicateCleanupAuthorityProjection(projection, attempt: attempt).rejection {
            throw DuplicateCleanupCatalogRejected(rejection: rejection)
        }
        let classification = await refreshAuthorityIncompleteRestoreClassification(
            workspaces: workspaces,
            fileURLsByWorkspaceID: domainWorkspaceFileURLsByID,
            revisionsByWorkspaceID: domainWorkspaceRevisionsByID,
            publicationSequence: projection.snapshot.publicationSequence,
            unavailableWorkspaceIDs: projection.snapshot.unavailableWorkspaceIDs
        )
        guard completedAuthorityRestoreClassification(classification) else {
            throw DuplicateCleanupClassificationSuperseded()
        }
    }

    private struct DuplicateCleanupClassificationSuperseded: LocalizedError {
        var errorDescription: String? {
            "Runtime restore classification was superseded before completion."
        }
    }

    /// Reloads the cleanup planner from the same owner that will persist its decisions.
    /// The legacy index is intentionally not updated in authority mode and may omit live records.
    private func loadDuplicateCleanupAuthorityProjection() async throws -> (
        workspaces: [WorkspaceModel],
        snapshot: DomainWorkspaceCatalogSnapshot
    ) {
        guard let domainWorkspaceAuthorityClient else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Runtime workspace authority is unavailable."]
            )
        }
        let snapshot = await domainWorkspaceAuthorityClient.snapshot()
        guard snapshot.isBootstrapped, !snapshot.workspaces.isEmpty else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Runtime workspace catalog is not ready."]
            )
        }
        let workspaces = try snapshot.workspaces.map { try decodeDomainWorkspaceCatalogRecord($0) }
        return (workspaces, snapshot)
    }

    private struct DuplicateCleanupCatalogRejected: LocalizedError {
        let rejection: DomainCatalogRejection
        var errorDescription: String? {
            "Runtime workspace catalog was not accepted (\(rejection))."
        }
    }

    private func applyDuplicateCleanupAuthorityProjection(
        _ projection: (workspaces: [WorkspaceModel], snapshot: DomainWorkspaceCatalogSnapshot),
        attempt: DomainCatalogAttempt
    ) -> DomainCatalogApplicationResult {
        applyDomainWorkspaceCatalog(
            projection.snapshot,
            projection: .full(projection.workspaces),
            preferredActiveWorkspaceID: activeWorkspaceID,
            rootMapPolicy: .decodedModels,
            attempt: attempt
        )
    }

    #if DEBUG
        /// Exercises reconciliation admission only, not the persistence failure that calls it.
        func reconcileDuplicateCleanupAuthorityAfterFailedSaveForTesting() async -> Bool {
            await reconcileDuplicateCleanupAuthorityAfterFailedSave()
        }

        var beforeFailedSaveCatalogApplicationForTesting: ((DomainWorkspaceCatalogSnapshot) -> Void)?
    #endif

    /// A domain save can commit its working document before the saved-document phase fails. The
    /// outcome is therefore uncertain: rolling back locally can teach the presentation bridge a
    /// false model for the authoritative digest. Re-project the complete catalog instead. An empty
    /// bootstrapped catalog is valid here and authoritatively removes any local records.
    private func reconcileDuplicateCleanupAuthorityAfterFailedSave() async -> Bool {
        guard let domainWorkspaceAuthorityClient else { return false }
        // Until a full reconciliation is accepted, neither metadata nor self-echo may vouch for the
        // optimistic models. An accepted incomplete receipt still counts as reconciliation here.
        requiresFullCatalogReconciliation = true
        for refetchBudget in [1, 0] {
            let attempt = beginDomainCatalogAttempt()
            let snapshot = await domainWorkspaceAuthorityClient.snapshot()
            #if DEBUG
                beforeFailedSaveCatalogApplicationForTesting?(snapshot)
            #endif
            // Closing/cancellation: teardown owns saves; no error and no guessed rollback.
            guard !Task.isCancelled, !isPreparingForWindowClose else { return false }
            guard snapshot.isBootstrapped else {
                reportDomainCatalogFailure(.notBootstrapped, error: NSError(
                    domain: "WorkspaceDuplicateCleanup",
                    code: 7,
                    userInfo: [NSLocalizedDescriptionKey: "Runtime workspace catalog is not ready after a failed cleanup save."]
                ), snapshot: snapshot, attempt: attempt)
                return false
            }
            let result: DomainCatalogApplicationResult
            do {
                let projectedWorkspaces = try snapshot.workspaces.map { try decodeDomainWorkspaceCatalogRecord($0) }
                result = applyDuplicateCleanupAuthorityProjection((projectedWorkspaces, snapshot), attempt: attempt)
            } catch {
                // Keep the attempted prepublication until the bridge can provide a valid projection;
                // restoring a guessed fallback is what poisons its self-echo cache.
                reportDomainCatalogFailure(
                    .modelProjection(error.localizedDescription), error: error, snapshot: snapshot, attempt: attempt
                )
                return false
            }
            if result.receipt != nil { return true }
            // A newer accepted full already replaced the optimistic state, or teardown owns saves:
            // never roll back to a guessed fallback. Otherwise a stale floor gets one bounded refetch.
            guard let reason = result.rejection,
                  [.stalePublication, .staleCatalogRevision, .reentrant, .superseded].contains(reason),
                  requiresFullCatalogReconciliation
            else { return false }
            if refetchBudget == 0 {
                reportDomainCatalogFailure(.catalogChangedDuringRefresh, error: NSError(
                    domain: "WorkspaceDuplicateCleanup",
                    code: 8,
                    userInfo: [NSLocalizedDescriptionKey: "Runtime workspace catalog changed during failed-save reconciliation."]
                ), snapshot: snapshot, attempt: attempt)
            }
        }
        return false
    }

    private static func duplicateWindowSnapshots(from windowStates: WindowStatesManager) -> [WorkspaceDuplicateWindowSnapshot] {
        windowStates.allWindows.compactMap { window in
            guard let workspaceID = window.workspaceManager.activeWorkspace?.id else { return nil }
            return WorkspaceDuplicateWindowSnapshot(
                windowID: window.windowID,
                workspaceID: workspaceID,
                hasActiveWork: closeImpactHasActiveWork(window.makeCloseImpactSnapshot()),
                isFocused: window.isCurrentlyFocused
            )
        }
    }

    private nonisolated static func duplicateWorkspaceGroupPlans(
        workspaces: [WorkspaceModel],
        windowSnapshots: [WorkspaceDuplicateWindowSnapshot],
        excludingWorkspaceIDs: Set<UUID> = []
    ) -> [WorkspaceDuplicateGroupPlan] {
        let eligible = workspaces.filter { workspace in
            let key = WorkspaceRootSetKey(paths: workspace.repoPaths)
            return !workspace.isSystemWorkspace
                && !workspace.isEphemeral
                && workspace.consolidatedIntoWorkspaceID == nil
                && !excludingWorkspaceIDs.contains(workspace.id)
                && !key.isEmpty
        }
        let grouped = Dictionary(grouping: eligible) { workspace in
            WorkspaceRootSetKey(paths: workspace.repoPaths)
        }

        return grouped.compactMap { key, groupWorkspaces -> WorkspaceDuplicateGroupPlan? in
            guard groupWorkspaces.count > 1,
                  let canonical = cleanupCanonicalWorkspace(
                      in: groupWorkspaces,
                      windowSnapshots: windowSnapshots
                  ) else { return nil }
            let sortedWorkspaces = groupWorkspaces.sorted(by: cleanupWorkspaceSort)
            let duplicates = sortedWorkspaces.filter { $0.id != canonical.id }
            // Defensive: workspace IDs inside a duplicate group should be
            // unique, but use a duplicate-tolerant (last-wins) init so the
            // cleanup planner cannot SIGTRAP during recovery.
            let windowIDsByWorkspaceID = Dictionary(
                sortedWorkspaces.map { workspace -> (UUID, [Int]) in
                    let windowIDs = windowSnapshots
                        .filter { $0.workspaceID == workspace.id }
                        .map(\.windowID)
                        .sorted()
                    return (workspace.id, windowIDs)
                },
                uniquingKeysWith: { _, last in last }
            )
            let summary = WorkspaceDuplicateGroupSummary(
                id: key.normalizedPaths.joined(separator: " | "),
                normalizedRepoPaths: key.normalizedPaths,
                canonicalWorkspaceID: canonical.id,
                canonicalWorkspaceName: canonical.name,
                duplicateWorkspaceIDs: duplicates.map(\.id),
                duplicateWorkspaceNames: duplicates.map(\.name),
                windowIDsByWorkspaceID: windowIDsByWorkspaceID
            )
            return WorkspaceDuplicateGroupPlan(
                normalizedRepoPaths: key.normalizedPaths,
                workspaces: sortedWorkspaces,
                canonical: canonical,
                duplicates: duplicates,
                summary: summary
            )
        }
        .sorted { lhs, rhs in
            cleanupWorkspaceSort(lhs.canonical, rhs.canonical)
        }
    }

    private nonisolated static func cleanupCanonicalWorkspace(
        in workspaces: [WorkspaceModel],
        windowSnapshots: [WorkspaceDuplicateWindowSnapshot]
    ) -> WorkspaceModel? {
        guard !workspaces.isEmpty else { return nil }
        let snapshotsByWorkspaceID = Dictionary(grouping: windowSnapshots) { $0.workspaceID }

        func activeWork(_ workspace: WorkspaceModel) -> Bool {
            snapshotsByWorkspaceID[workspace.id]?.contains { $0.hasActiveWork } == true
        }

        func focused(_ workspace: WorkspaceModel) -> Bool {
            snapshotsByWorkspaceID[workspace.id]?.contains { $0.isFocused } == true
        }

        func lowestWindowID(_ workspace: WorkspaceModel) -> Int? {
            snapshotsByWorkspaceID[workspace.id]?.map(\.windowID).min()
        }

        return workspaces.sorted { lhs, rhs in
            let lhsActiveWork = activeWork(lhs)
            let rhsActiveWork = activeWork(rhs)
            if lhsActiveWork != rhsActiveWork {
                return lhsActiveWork
            }

            let lhsFocused = focused(lhs)
            let rhsFocused = focused(rhs)
            if lhsFocused != rhsFocused {
                return lhsFocused
            }

            switch (lowestWindowID(lhs), lowestWindowID(rhs)) {
            case let (.some(lhsWindowID), .some(rhsWindowID)) where lhsWindowID != rhsWindowID:
                return lhsWindowID < rhsWindowID
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            default:
                break
            }

            let lhsVisible = !lhs.isHiddenInMenus
            let rhsVisible = !rhs.isHiddenInMenus
            if lhsVisible != rhsVisible {
                return lhsVisible
            }
            if lhs.lastUsed != rhs.lastUsed {
                return lhs.lastUsed > rhs.lastUsed
            }
            if lhs.dateModified != rhs.dateModified {
                return lhs.dateModified > rhs.dateModified
            }
            return cleanupWorkspaceSort(lhs, rhs)
        }.first
    }

    private nonisolated static func cleanupWorkspaceSort(_ lhs: WorkspaceModel, _ rhs: WorkspaceModel) -> Bool {
        let nameComparison = lhs.name.localizedStandardCompare(rhs.name)
        if nameComparison != .orderedSame {
            return nameComparison == .orderedAscending
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private nonisolated static func closeImpactHasActiveWork(_ impact: WindowCloseImpactSnapshot) -> Bool {
        impact.activeItems.contains { $0.count > 0 } || impact.mcp.activeExecutionCount > 0
    }

    private nonisolated static func duplicateDeletionDecision(
        duplicateWorkspaceIDs: Set<UUID>,
        protectedWorkspaceIDs: Set<UUID>,
        activeWorkspaceIDs: Set<UUID>
    ) -> WorkspaceDuplicateDeletionDecision {
        let skipped = duplicateWorkspaceIDs.intersection(protectedWorkspaceIDs.union(activeWorkspaceIDs))
        return WorkspaceDuplicateDeletionDecision(
            deletableWorkspaceIDs: duplicateWorkspaceIDs.subtracting(skipped),
            skippedWorkspaceIDs: skipped
        )
    }

    nonisolated static func mergedCanonicalWorkspace(
        canonical: WorkspaceModel,
        duplicates: [WorkspaceModel],
        now: Date = Date()
    ) -> WorkspaceModel {
        var merged = canonical
        let allWorkspaces = [canonical] + duplicates

        merged.isSystemWorkspace = false
        merged.isHiddenInMenus = canonical.isHiddenInMenus && duplicates.allSatisfy(\.isHiddenInMenus)
        merged.lastUsed = allWorkspaces.map(\.lastUsed).max() ?? canonical.lastUsed
        merged.dateModified = now

        var presetIDs = Set(merged.presets.map(\.id))
        for duplicate in duplicates {
            for preset in duplicate.presets where presetIDs.insert(preset.id).inserted {
                merged.presets.append(preset)
            }
        }
        if merged.activePresetID == nil {
            merged.activePresetID = duplicates.lazy.compactMap(\.activePresetID).first
        }

        if merged.color == nil {
            merged.color = duplicates.lazy.compactMap(\.color).first
        }

        var composeTabIDs = Set(merged.composeTabs.map(\.id))
        for duplicate in duplicates {
            for tab in duplicate.composeTabs where composeTabIDs.insert(tab.id).inserted {
                merged.composeTabs.append(tab)
            }
        }
        if merged.activeComposeTabID == nil {
            merged.activeComposeTabID = duplicates.lazy.compactMap(\.activeComposeTabID).first
        }

        var stashedTabIDs = Set(merged.stashedTabs.map(\.id))
        for duplicate in duplicates {
            for stashedTab in duplicate.stashedTabs where stashedTabIDs.insert(stashedTab.id).inserted {
                merged.stashedTabs.append(stashedTab)
            }
        }
        merged.normalizeComposeTabInvariants()

        merged.selectedMetaPromptIDs = Array(Set(allWorkspaces.flatMap(\.selectedMetaPromptIDs)))
            .sorted { $0.uuidString < $1.uuidString }

        if merged.copyPresetId == nil {
            merged.copyPresetId = duplicates.lazy.compactMap(\.copyPresetId).first
        }
        if merged.copyCustomizations == nil {
            merged.copyCustomizations = duplicates.lazy.compactMap(\.copyCustomizations).first
        }
        if merged.chatPresetId == nil {
            merged.chatPresetId = duplicates.lazy.compactMap(\.chatPresetId).first
        }

        return merged
    }

    private nonisolated static func writeDuplicateCleanupBackup(
        for plans: [WorkspaceDuplicateGroupPlan],
        directoryURL: URL? = nil
    ) throws -> URL {
        let backup = WorkspaceDuplicateCleanupBackup(
            createdAt: Date(),
            groups: plans.map { plan in
                WorkspaceDuplicateCleanupBackup.BackupGroup(
                    canonicalBeforeMerge: plan.canonical,
                    duplicatesBeforeDelete: plan.duplicates
                )
            }
        )

        let directory: URL
        if let directoryURL {
            try AppProfileLocations.current.validateMetadataFile(directoryURL)
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            directory = directoryURL
        } else {
            directory = try duplicateCleanupBackupDirectoryURL()
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let fileURL = directory.appendingPathComponent(
            "workspace-dedup-\(formatter.string(from: backup.createdAt))-\(UUID().uuidString).json"
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try WorkspaceFileWrite.atomicallyWithoutOverwriting(
            encoder.encode(backup),
            to: fileURL
        )
        return fileURL
    }

    private nonisolated static func duplicateCleanupBackupDirectoryURL() throws -> URL {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Application Support directory is unavailable."]
            )
        }
        let directory = appSupport
            .appendingPathComponent(MCPFilesystemIdentity.current.applicationStateDirectoryName, isDirectory: true)
            .appendingPathComponent("workspace-cleanup-backups", isDirectory: true)
        try AppProfileLocations.current.validateMetadataFile(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func preserveDuplicateWorkspaceStorage(_ workspace: WorkspaceModel) async {
        // Phase 2 removes duplicate records from the index, but intentionally keeps
        // the backing workspace directory/file in place. Rehomed session sidecars are copies;
        // retaining the originals keeps retirement recoverable without a destructive move.
        await workspaceDiskWriter.flush(url: workspaceFileURL(for: workspace))
    }

    /// Retires one duplicate through the authoritative document path without deleting its storage.
    /// The caller removes the local projection only after this awaited save succeeds.
    func persistDuplicateWorkspaceRetirement(
        _ duplicate: WorkspaceModel,
        into canonicalWorkspaceID: UUID
    ) async throws {
        guard let duplicateIndex = workspaceIndex(for: duplicate.id) else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Duplicate workspace disappeared before retirement."]
            )
        }
        let duplicateBeforeRetirement = workspaces[duplicateIndex]
        guard duplicateBeforeRetirement == duplicate,
              duplicateBeforeRetirement.consolidatedIntoWorkspaceID == nil,
              !duplicateBeforeRetirement.isSystemWorkspace,
              !duplicateBeforeRetirement.isEphemeral,
              let canonical = workspace(withID: canonicalWorkspaceID),
              WorkspaceRootSetKey(paths: duplicateBeforeRetirement.repoPaths)
              == WorkspaceRootSetKey(paths: canonical.repoPaths)
        else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Duplicate workspace changed before retirement."]
            )
        }
        var retired = duplicateBeforeRetirement
        retired.isHiddenInMenus = true
        retired.consolidatedIntoWorkspaceID = canonicalWorkspaceID
        retired.dateModified = Date()
        // Keep the local projection identical to the outbound document while the authority call is
        // awaited; the presentation bridge uses it to suppress the exact self-echo.
        workspaces[duplicateIndex] = retired
        do {
            let retiredURL = try await saveWorkspaceToFileAsync(
                retired,
                preserveDiskRepoPathsIfUnchangedSinceBaseline: false,
                source: .duplicateCleanupRetireDuplicate
            )
            await workspaceDiskWriter.flush(url: retiredURL)
        } catch {
            if domainWorkspaceAuthorityClient != nil {
                _ = await reconcileDuplicateCleanupAuthorityAfterFailedSave()
            } else if let rollbackIndex = workspaceIndex(for: duplicate.id),
                      workspaces[rollbackIndex] == retired
            {
                workspaces[rollbackIndex] = duplicateBeforeRetirement
            }
            throw error
        }
    }

    nonisolated static func test_duplicateWorkspaceGroups(
        workspaces: [WorkspaceModel],
        activeWindows: [(windowID: Int, workspaceID: UUID, hasActiveWork: Bool, isFocused: Bool)] = []
    ) -> [WorkspaceDuplicateGroupSummary] {
        let snapshots = activeWindows.map {
            WorkspaceDuplicateWindowSnapshot(
                windowID: $0.windowID,
                workspaceID: $0.workspaceID,
                hasActiveWork: $0.hasActiveWork,
                isFocused: $0.isFocused
            )
        }
        return duplicateWorkspaceGroupPlans(workspaces: workspaces, windowSnapshots: snapshots).map(\.summary)
    }

    nonisolated static func test_duplicateDeletionDecision(
        duplicateWorkspaceIDs: Set<UUID>,
        protectedWorkspaceIDs: Set<UUID>,
        activeWorkspaceIDs: Set<UUID>
    ) -> (deletableWorkspaceIDs: Set<UUID>, skippedWorkspaceIDs: Set<UUID>) {
        let decision = duplicateDeletionDecision(
            duplicateWorkspaceIDs: duplicateWorkspaceIDs,
            protectedWorkspaceIDs: protectedWorkspaceIDs,
            activeWorkspaceIDs: activeWorkspaceIDs
        )
        return (decision.deletableWorkspaceIDs, decision.skippedWorkspaceIDs)
    }

    private nonisolated static func deduplicatedSkippedItems(
        _ items: [WorkspaceDuplicateCleanupSkippedItem]
    ) -> [WorkspaceDuplicateCleanupSkippedItem] {
        var seen = Set<String>()
        return items.filter { item in
            let key = [
                item.workspaceID.uuidString,
                item.windowID.map(String.init) ?? "nil",
                item.reason
            ].joined(separator: "|")
            return seen.insert(key).inserted
        }
    }

    private nonisolated static func duplicateCleanupPersistenceFailureReason(
        _ error: Error
    ) -> String {
        let prefix = (error as? DomainWorkspaceAuthorityOperationError)?.workingCommitted == true
            ? "persist_incomplete_working_committed"
            : "persist_failed"
        return "\(prefix): \(error.localizedDescription)"
    }

    // MARK: - CRUD

    func previewLeakedTestWorkspaces(
        protectedWorkspaceIDs: Set<UUID>
    ) async -> WorkspaceLeakCleanupPreview {
        guard let domainWorkspaceAuthorityClient else { return .empty }
        let snapshot = await domainWorkspaceAuthorityClient.snapshot()
        let records = snapshot.workspaces.compactMap { authoritative -> WorkspaceLeakCleanupRecord? in
            let metadata = authoritative.document.metadata
            guard let fixtureIdentity = Self.leakedTestFixtureIdentity(metadata) else { return nil }
            guard let workspace = try? Self.decodeDomainWorkspaceProjection(
                documentBytes: authoritative.document.documentBytes,
                fileURL: authoritative.document.fileURL
            ) else { return nil }

            let blockReason: String? = if metadata.isSystemWorkspace {
                "System workspaces cannot be deleted."
            } else if protectedWorkspaceIDs.contains(metadata.workspaceID) {
                "Workspace is active in an open window."
            } else {
                nil
            }
            return WorkspaceLeakCleanupRecord(
                workspace: workspace,
                fileURL: authoritative.document.fileURL,
                evidence: fixtureIdentity.evidence,
                deletionBlockReason: blockReason
            )
        }.sorted {
            if $0.workspace.name != $1.workspace.name {
                return $0.workspace.name.localizedCaseInsensitiveCompare($1.workspace.name) == .orderedAscending
            }
            return $0.id.uuidString < $1.id.uuidString
        }
        return WorkspaceLeakCleanupPreview(catalogRevision: snapshot.catalogRevision, records: records)
    }

    func deleteWorkspacesAsync(
        workspaceIDs: Set<UUID>,
        closeOpenWorkspaces: Bool = false,
        leakedTestFixtureWorkspaceIDs: Set<UUID> = []
    ) async -> WorkspaceBulkDeleteResult {
        var result = WorkspaceBulkDeleteResult()
        guard let domainWorkspaceAuthorityClient else {
            result.requestFailureReason = "Authoritative workspace runtime is unavailable; no records were changed."
            return result
        }

        let deletionClaim: WorkspaceActivityCoordinator.DeletionClaim = if closeOpenWorkspaces {
            await workspaceActivityCoordinator.claimConfirmedDeletion(workspaceIDs: workspaceIDs)
        } else {
            workspaceActivityCoordinator.claimDeletion(workspaceIDs: workspaceIDs)
        }
        defer { workspaceActivityCoordinator.releaseDeletion(deletionClaim.lease) }
        result.skippedReasonsByWorkspaceID = deletionClaim.blockedReasonsByWorkspaceID

        var snapshot = await domainWorkspaceAuthorityClient.snapshot()
        var snapshotsByID = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
            ($0.document.workspaceID, $0)
        })
        for workspaceID in deletionClaim.lease.workspaceIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let authoritative = snapshotsByID[workspaceID] else {
                guard let localWorkspace = workspace(withID: workspaceID),
                      localWorkspace.isEphemeral
                else {
                    result.alreadyAbsentWorkspaceIDs.append(workspaceID)
                    continue
                }
                if leakedTestFixtureWorkspaceIDs.contains(workspaceID),
                   !Self.isLeakedTestFixture(localWorkspace)
                {
                    result.skippedReasonsByWorkspaceID[workspaceID] = "Workspace no longer matches the reviewed test-fixture evidence."
                    continue
                }
                if let blockReason = Self.localEphemeralDeletionBlockReason(localWorkspace) {
                    result.skippedReasonsByWorkspaceID[workspaceID] = blockReason
                    continue
                }
                let workspaceDirectory = workspaceDirectory(for: localWorkspace)
                await finalizeWorkspaceDeletion(
                    localWorkspace,
                    workspaceDirectory: workspaceDirectory,
                    saveLegacyIndex: false,
                    cleanupLocalArtifacts: true
                )
                result.deletedWorkspaceIDs.append(workspaceID)
                continue
            }
            let metadata = authoritative.document.metadata
            if leakedTestFixtureWorkspaceIDs.contains(workspaceID),
               !Self.isLeakedTestFixture(metadata)
            {
                result.skippedReasonsByWorkspaceID[workspaceID] = "Workspace no longer matches the reviewed test-fixture evidence."
                continue
            }
            if metadata.isSystemWorkspace {
                result.skippedReasonsByWorkspaceID[workspaceID] = "System workspaces cannot be deleted."
                continue
            }

            #if DEBUG
                await workspaceDeleteWillExecuteHandlerForTesting?(workspaceID)
            #endif
            // Confirmation authorizes deleting these identities, including their latest
            // saved history. Closing a window can publish a final save or update Default;
            // those revisions must not invalidate the user's deletion. The authority
            // captures current revisions under its mutation lock. Automatic cleanup
            // still requires the exact reviewed catalog and workspace revisions.
            let outcome = await domainWorkspaceAuthorityClient.delete(
                workspaceID: workspaceID,
                expectedCatalogRevision: closeOpenWorkspaces ? nil : snapshot.catalogRevision,
                expectedWorkspaceRevision: closeOpenWorkspaces ? nil : authoritative.revisions.workingRevision
            )
            if Self.isSuccessfulDomainOutcome(outcome) {
                result.deletedWorkspaceIDs.append(workspaceID)
                if let warning = Self.artifactCleanupWarning(from: outcome) {
                    result.artifactCleanupWarningsByWorkspaceID[workspaceID] = warning
                }
                snapshot = await domainWorkspaceAuthorityClient.snapshot()
                snapshotsByID = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
                    ($0.document.workspaceID, $0)
                })
            } else if outcome.errorCode == .workspaceUnavailable {
                result.alreadyAbsentWorkspaceIDs.append(workspaceID)
                snapshot = await domainWorkspaceAuthorityClient.snapshot()
                snapshotsByID = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
                    ($0.document.workspaceID, $0)
                })
            } else {
                result.failedReasonsByWorkspaceID[workspaceID] = Self.deleteFailureReason(from: outcome)
                snapshot = await domainWorkspaceAuthorityClient.snapshot()
                snapshotsByID = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
                    ($0.document.workspaceID, $0)
                })
            }
        }
        reloadWorkspacesFromDisk()
        return result
    }

    private static func leakedTestFixtureIdentity(
        _ metadata: DomainWorkspaceMetadata
    ) -> WorkspaceLeakedTestFixtureIdentity.Match? {
        WorkspaceLeakedTestFixtureIdentity.match(
            isEphemeral: metadata.isEphemeral,
            name: metadata.name,
            repoPaths: metadata.repoPaths
        )
    }

    private static func isLeakedTestFixture(_ metadata: DomainWorkspaceMetadata) -> Bool {
        leakedTestFixtureIdentity(metadata) != nil
    }

    private static func isLeakedTestFixture(_ workspace: WorkspaceModel) -> Bool {
        WorkspaceLeakedTestFixtureIdentity.matches(
            isEphemeral: workspace.isEphemeral,
            name: workspace.name,
            repoPaths: workspace.repoPaths
        )
    }

    private static func localEphemeralDeletionBlockReason(
        _ workspace: WorkspaceModel
    ) -> String? {
        guard workspace.isEphemeral else { return "Workspace is not a local temporary workspace." }
        if workspace.isSystemWorkspace {
            return "System workspaces cannot be deleted."
        }
        return nil
    }

    private static func artifactCleanupWarning(from outcome: DomainCommandOutcome) -> String? {
        let prefix = "artifact_cleanup_incomplete:"
        guard let diagnostic = outcome.diagnostic,
              diagnostic.hasPrefix(prefix)
        else { return nil }
        return String(diagnostic.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
    }

    private static func deleteFailureReason(from outcome: DomainCommandOutcome) -> String {
        if outcome.errorCode == .stateConflict {
            return "Workspace changed after review, possibly due to window or agent activity. Review and retry."
        }
        return outcome.diagnostic
            ?? outcome.errorCode?.rawValue
            ?? "Workspace deletion failed."
    }

    func deleteWorkspace(_ workspace: WorkspaceModel) {
        Task { @MainActor [weak self] in
            _ = await self?.deleteWorkspaceAsync(workspace)
        }
    }

    @discardableResult
    func deleteWorkspaceAsync(_ workspace: WorkspaceModel) async -> Bool {
        let deletionClaim = workspaceActivityCoordinator.claimDeletion(workspaceIDs: [workspace.id])
        guard deletionClaim.lease.workspaceIDs.contains(workspace.id) else { return false }
        defer { workspaceActivityCoordinator.releaseDeletion(deletionClaim.lease) }

        if let domainWorkspaceAuthorityClient {
            let snapshot = await domainWorkspaceAuthorityClient.snapshot()
            guard let authoritative = snapshot.workspaces.first(where: {
                $0.document.workspaceID == workspace.id
            }) else {
                guard Self.localEphemeralDeletionBlockReason(workspace) == nil else {
                    return false
                }
                await finalizeWorkspaceDeletion(
                    workspace,
                    workspaceDirectory: workspaceDirectory(for: workspace),
                    saveLegacyIndex: false,
                    cleanupLocalArtifacts: true
                )
                return true
            }
            let metadata = authoritative.document.metadata
            guard !metadata.isSystemWorkspace else { return false }

            let outcome = await domainWorkspaceAuthorityClient.delete(
                workspaceID: workspace.id,
                expectedCatalogRevision: snapshot.catalogRevision,
                expectedWorkspaceRevision: authoritative.revisions.workingRevision
            )
            applyDomainAuthorityOutcome(outcome, workspaceID: workspace.id)
            guard Self.isSuccessfulDomainOutcome(outcome) else {
                reportDomainAuthorityIssue(outcome, operation: "delete_workspace")
                return false
            }
            await finalizeWorkspaceDeletion(
                workspace,
                workspaceDirectory: authoritative.document.fileURL.deletingLastPathComponent(),
                saveLegacyIndex: false
            )
            return true
        }
        await finalizeWorkspaceDeletion(
            workspace,
            workspaceDirectory: workspaceDirectory(for: workspace),
            saveLegacyIndex: true
        )
        return true
    }

    private func finalizeWorkspaceDeletion(
        _ workspace: WorkspaceModel,
        workspaceDirectory: URL,
        saveLegacyIndex: Bool,
        cleanupLocalArtifacts: Bool = false
    ) async {
        workspaces.removeAll { $0.id == workspace.id }
        invalidateDomainReadRegistration(for: workspace.id)
        domainWorkspaceRevisionsByID.removeValue(forKey: workspace.id)
        domainWorkspaceDigestsByID.removeValue(forKey: workspace.id)
        invalidateFullDocumentAdoption(workspaceID: workspace.id)
        domainWorkspaceFileURLsByID.removeValue(forKey: workspace.id)
        forgetWorkingPublicationTracking(workspaceID: workspace.id)
        workspaceRenameIntentByID.removeValue(forKey: workspace.id)
        workspaceRenamePriorNamesByID.removeValue(forKey: workspace.id)
        workspaceHiddenIntentByID.removeValue(forKey: workspace.id)
        workspaceColorIntentByID.removeValue(forKey: workspace.id)
        failedWorkspaceColorByID.removeValue(forKey: workspace.id)
        workspaceColorPriorIDsByID.removeValue(forKey: workspace.id)
        removeConsolidatedRestoreTracking(workspaceID: workspace.id)
        if activeWorkspaceID == workspace.id {
            activeWorkspaceID = nil
        }
        if saveLegacyIndex || cleanupLocalArtifacts {
            await Task.detached(priority: .utility) {
                await GitDiffDataMaintenance.shared.deleteAllGitData(workspaceDirectory: workspaceDirectory)
                if workspace.customStoragePath == nil,
                   FileManager.default.fileExists(atPath: workspaceDirectory.path)
                {
                    try? FileManager.default.removeItem(at: workspaceDirectory)
                }
            }.value
        }
        if saveLegacyIndex {
            await rebuildAndSaveIndexAsync()
            await workspaceDiskWriter.flush(url: workspaceIndexFileURL)
        }
        NotificationCenter.default.post(
            name: .workspaceListDidChange,
            object: nil,
            userInfo: ["managerID": instanceID]
        )
    }

    func renameWorkspace(_ workspace: WorkspaceModel, newName: String) {
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }
        let finalName = newName.trimmingCharacters(in: .whitespaces)
        guard !finalName.isEmpty else { return }

        let previousName = workspaces[index].name
        workspaces[index].name = finalName
        workspaces[index].dateModified = Date()
        invalidateWorkspaceLocationLabels(workspaceID: workspace.id, previousName: previousName, name: finalName)

        // Schedule async save of the specific workspace and index update, with flushes before notify.
        // The intent token lets an authority projection replace the array element without
        // losing this request, while a newer rename supersedes the older task.
        let workspaceID = workspace.id
        let intentID = UUID()
        let intentDateModified = workspaces[index].dateModified
        let priorNames = (workspaceRenameIntentByID[workspaceID] == nil ? [] : workspaceRenamePriorNamesByID[workspaceID] ?? [])
            .union([previousName])
        workspaceRenameIntentByID[workspaceID] = intentID
        workspaceRenamePriorNamesByID[workspaceID] = priorNames.union([finalName])
        let intent = WorkspaceSaveFieldIntent { [weak self] workspace in
            guard self?.workspaceRenameIntentByID[workspaceID] == intentID,
                  priorNames.contains(workspace.name) || workspace.name == finalName
            else { return false }
            workspace.name = finalName
            workspace.dateModified = max(workspace.dateModified, intentDateModified)
            return true
        }
        Task { @MainActor [weak self] in
            guard let self,
                  workspaceRenameIntentByID[workspaceID] == intentID,
                  var workspaceToSave = workspaces.first(where: { $0.id == workspaceID })
            else { return }
            defer {
                if workspaceRenameIntentByID[workspaceID] == intentID {
                    workspaceRenameIntentByID.removeValue(forKey: workspaceID)
                    workspaceRenamePriorNamesByID.removeValue(forKey: workspaceID)
                }
            }
            guard intent.apply(&workspaceToSave) else { return }
            if let currentIndex = workspaces.firstIndex(where: { $0.id == workspaceID }) {
                workspaces[currentIndex].name = workspaceToSave.name
                workspaces[currentIndex].dateModified = workspaceToSave.dateModified
            }
            do {
                let finalURL = try await saveWorkspaceToFileAsync(
                    workspaceToSave, source: .renameWorkspace, fieldIntent: intent
                )
                await workspaceDiskWriter.flush(url: finalURL)

                await rebuildAndSaveIndexAsync()
                await workspaceDiskWriter.flush(url: workspaceIndexFileURL)

                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .workspaceListDidChange,
                        object: nil,
                        userInfo: ["managerID": instanceID]
                    )
                }
            } catch {
                print("Error saving renamed workspace: \(error)")
            }
        }
    }

    func setWorkspaceHidden(_ workspace: WorkspaceModel, hidden: Bool) {
        let current = self.workspace(withID: workspace.id) ?? workspace
        if !hidden,
           current.consolidatedIntoWorkspaceID != nil || pendingConsolidatedRestoreIDs.contains(current.id)
        {
            // The manager owns restore routing. Views and MCP callers can keep using the ordinary
            // hidden-state API without duplicating consolidation lifecycle policy.
            guard !activeConsolidatedRestoreIDs.contains(current.id) else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      let latest = self.workspace(withID: current.id)
                else { return }
                do {
                    _ = try await setWorkspaceHiddenFromSnapshot(latest, hidden: false)
                } catch {
                    print("Error restoring consolidated workspace: \(error)")
                }
            }
            return
        }
        setOrdinaryWorkspaceHidden(current, hidden: hidden)
    }

    /// Preserves the predecessor optimistic hidden-state flow for ordinary UI mutations.
    private func setOrdinaryWorkspaceHidden(_ workspace: WorkspaceModel, hidden: Bool) {
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }
        let lifecycle = workspaces[index].consolidatedIntoWorkspaceID
        workspaces[index].isHiddenInMenus = hidden
        workspaces[index].dateModified = Date()

        let workspaceID = workspace.id
        let intentID = UUID()
        let intentDateModified = workspaces[index].dateModified
        workspaceHiddenIntentByID[workspaceID] = intentID
        let intent = hiddenFieldIntent(
            workspaceID: workspaceID, intentID: intentID, hidden: hidden,
            lifecycle: lifecycle, intentDateModified: intentDateModified
        )
        Task { @MainActor [weak self] in
            guard let self,
                  workspaceHiddenIntentByID[workspaceID] == intentID,
                  var workspaceToSave = workspaces.first(where: { $0.id == workspaceID })
            else { return }
            defer {
                if workspaceHiddenIntentByID[workspaceID] == intentID {
                    workspaceHiddenIntentByID.removeValue(forKey: workspaceID)
                }
            }
            guard intent.apply(&workspaceToSave) else { return }
            if let currentIndex = workspaces.firstIndex(where: { $0.id == workspaceID }) {
                workspaces[currentIndex].isHiddenInMenus = workspaceToSave.isHiddenInMenus
                workspaces[currentIndex].dateModified = workspaceToSave.dateModified
            }
            do {
                let finalURL = try await saveWorkspaceToFileAsync(
                    workspaceToSave, source: .setWorkspaceHidden, fieldIntent: intent
                )
                await workspaceDiskWriter.flush(url: finalURL)

                await rebuildAndSaveIndexAsync()
                await workspaceDiskWriter.flush(url: workspaceIndexFileURL)

                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .workspaceListDidChange,
                        object: nil,
                        userInfo: ["managerID": instanceID]
                    )
                }
            } catch {
                print("Error saving hidden state for workspace: \(error)")
            }
        }
    }

    /// Sets or clears (`nil`) a workspace's colour. Mirrors the optimistic hidden-state flow: memory
    /// first, then one `workspace.json` save and a cross-window reload notice. The colour is not an
    /// index field, so the workspace index is not rebuilt. Ephemeral workspaces keep the colour in
    /// memory only; System workspaces and consolidated recovery copies are never coloured. Both are
    /// judged from the current record, not the caller's copy, so a retained row action cannot colour
    /// a workspace that has since become a recovery copy.
    func setWorkspaceColor(_ workspace: WorkspaceModel, color: WorkspaceColor?) {
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }),
              Self.acceptsWorkspaceColor(workspaces[index])
        else { return }
        let colorID = color?.rawValue
        let workspaceID = workspace.id
        let previousColorID = workspaces[index].color
        let hasPendingChoice = workspaceColorIntentByID[workspaceID] != nil
        // Choosing the shown colour again still replaces a pending save of a different choice.
        let fileURL = workspaceFileURL(for: workspaces[index])
        let fence = ownSaveFenceByWorkspaceID[workspaceID, default: 0]
        let failed = failedWorkspaceColorByID.removeValue(forKey: workspaceID).flatMap { failed in
            failed.fileURL == fileURL && failed.workspaceFence == fence && failed.colorID == previousColorID ? failed : nil
        }
        guard previousColorID != colorID || hasPendingChoice || failed != nil else { return }
        workspaces[index].color = colorID
        workspaces[index].dateModified = Date()
        guard !workspaces[index].isEphemeral else {
            // A memory-only choice also replaces a pending save of an earlier choice.
            workspaceColorIntentByID.removeValue(forKey: workspaceID)
            workspaceColorPriorIDsByID.removeValue(forKey: workspaceID)
            return
        }

        // The intent token lets an authority projection replace the array element without losing
        // this request, while a newer colour choice supersedes the older task.
        let intentID = UUID()
        let intentDateModified = workspaces[index].dateModified
        let priorColorIDs = (workspaceColorPriorIDsByID[workspaceID] ?? failed?.compatibleColorIDs ?? [])
            .union([previousColorID])
        let compatibleColorIDs = priorColorIDs.union([colorID])
        workspaceColorIntentByID[workspaceID] = intentID
        workspaceColorPriorIDsByID[workspaceID] = compatibleColorIDs
        let authorityCreation = pendingPersistentWorkspaceCreationsByWorkspaceID[workspaceID]
        let legacyCreation = workspaceCreationTasksByID[workspaceID]
        let intent = WorkspaceSaveFieldIntent { [weak self] workspace in
            guard self?.workspaceColorIntentByID[workspaceID] == intentID,
                  Self.acceptsWorkspaceColor(workspace),
                  priorColorIDs.contains(workspace.color) || workspace.color == colorID
            else { return false }
            workspace.color = colorID
            workspace.dateModified = max(workspace.dateModified, intentDateModified)
            return true
        }
        Task { @MainActor [weak self] in
            guard let self, workspaceColorIntentByID[workspaceID] == intentID else { return }
            defer {
                if workspaceColorIntentByID[workspaceID] == intentID {
                    workspaceColorIntentByID.removeValue(forKey: workspaceID)
                    workspaceColorPriorIDsByID.removeValue(forKey: workspaceID)
                }
            }
            do {
                await legacyCreation?.value
                _ = try await authorityCreation?.publishedWorkspace()
                // The creation receipt can arrive before its saved document is adopted.
                if domainWorkspaceAuthorityClient != nil, fullDocumentWriteBaseline(workspaceID: workspaceID) == nil,
                   let refresh = domainCatalogRefreshAwaiter
                {
                    _ = await refresh()
                }
                guard let index = workspaceIndex(for: workspaceID) else { return }
                var workspaceToSave = workspaces[index]
                guard intent.apply(&workspaceToSave) else { return }
                if workspaces[index] != workspaceToSave { workspaces[index] = workspaceToSave }
                let finalURL = try await saveWorkspaceToFileAsync(
                    workspaceToSave, source: .setWorkspaceColor, fieldIntent: intent
                )
                await workspaceDiskWriter.flush(url: finalURL)
                if domainWorkspaceAuthorityClient == nil {
                    try await verifyLegacyWorkspaceColor(workspaceID: workspaceID, colorID: colorID, fileURL: finalURL)
                }
                NotificationCenter.default.post(
                    name: .workspaceListDidChange,
                    object: nil,
                    userInfo: ["managerID": instanceID]
                )
            } catch let failure as WorkspacePersistenceFailure where failure.category == .cancelled {
                // The intent was superseded or no longer applies.
            } catch {
                if workspaceColorIntentByID[workspaceID] == intentID {
                    failedWorkspaceColorByID[workspaceID] = WorkspaceColorRetryWitness(
                        colorID: colorID, compatibleColorIDs: compatibleColorIDs, fileURL: fileURL, workspaceFence: fence
                    )
                }
                print("Error saving color for workspace: \(error)")
            }
        }
    }

    private func verifyLegacyWorkspaceColor(workspaceID: UUID, colorID: String?, fileURL: URL) async throws {
        // A coalesced legacy write can be replaced by a later payload before the flush.
        let persisted = try await Task.detached {
            let model = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: fileURL))
            return model.id == workspaceID && model.color == colorID
        }.value
        guard persisted else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }
    }

    private static func acceptsWorkspaceColor(_ workspace: WorkspaceModel) -> Bool {
        !workspace.isSystemWorkspace && workspace.consolidatedIntoWorkspaceID == nil
    }

    private func validateConsolidationLifecycle(_ workspace: WorkspaceModel) throws {
        guard !pendingConsolidatedRestoreIDs.contains(workspace.id),
              let current = self.workspace(withID: workspace.id),
              current.consolidatedIntoWorkspaceID == workspace.consolidatedIntoWorkspaceID
        else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 13,
                userInfo: [NSLocalizedDescriptionKey: "Workspace restoration state changed before its hidden state could be saved."]
            )
        }
    }

    /// The non-mutating half of `pollAndSaveStateWithOutcomeAsync`'s admission gates: every
    /// deterministic refusal a caller can check before the real save re-fences it. A passing answer
    /// is not a write guarantee; the write path still re-checks these conditions during capture.
    /// Must stay in sync with the admission sequence inside `pollAndSaveStateWithOutcomeAsync`.
    func canAdmitLifecycleWorkspaceSave(workspaceID: UUID) -> Bool {
        guard let workspace = workspace(withID: workspaceID) else { return false }
        guard !workspace.isEphemeral else { return true }
        guard !agentAdmissionRecoveryOwnsWorkspace(workspaceID) else { return false }
        #if DEBUG
            if let workspacePersistenceOutcomeOverrideForTesting {
                return workspacePersistenceOutcomeOverrideForTesting.acceptedForLifecycleAdmission
            }
        #endif
        return !pendingConsolidatedRestoreIDs.contains(workspaceID)
    }

    /// The hidden-state change of one request. Showing a recovery copy is a restore, which
    /// `setWorkspaceHidden` routes elsewhere; a consolidation or restore since the request ends it.
    private func hiddenFieldIntent(
        workspaceID: UUID,
        intentID: UUID,
        hidden: Bool,
        lifecycle: UUID?,
        intentDateModified: Date
    ) -> WorkspaceSaveFieldIntent {
        WorkspaceSaveFieldIntent { [weak self] workspace in
            guard self?.workspaceHiddenIntentByID[workspaceID] == intentID,
                  workspace.consolidatedIntoWorkspaceID == lifecycle,
                  hidden || workspace.consolidatedIntoWorkspaceID == nil
            else { return false }
            workspace.isHiddenInMenus = hidden
            workspace.dateModified = max(workspace.dateModified, intentDateModified)
            return true
        }
    }

    /// On success, returns the latest in-memory workspace. Concurrent changes may be newer than the
    /// document this call saved.
    func setWorkspaceHiddenFromSnapshot(_ workspace: WorkspaceModel, hidden: Bool) async throws -> WorkspaceModel {
        var current = self.workspace(withID: workspace.id)
        var isAuthorityIncompleteRestore = authorityIncompleteConsolidatedRestoreIDs.contains(workspace.id)
        let isDirtyAuthorityCandidate = domainWorkspaceRevisionsByID[workspace.id]?.dirtyRevision != nil
        if isAuthorityIncompleteRestore
            || (current?.consolidatedIntoWorkspaceID == nil && isDirtyAuthorityCandidate)
        {
            switch await refreshAuthorityConsolidatedRestoreClassification(workspaceID: workspace.id) {
            case let .incomplete(authoritativeState):
                isAuthorityIncompleteRestore = true
                domainWorkspaceFileURLsByID[workspace.id] = authoritativeState.fileURL
                applyDomainAuthorityBaseline(
                    workspaceID: workspace.id,
                    revisions: authoritativeState.revisions,
                    digest: authoritativeState.contentDigest,
                    health: authoritativeState.health,
                    catalogRevision: authoritativeState.catalogRevision
                )
                if let index = workspaces.firstIndex(where: { $0.id == workspace.id }) {
                    workspaces[index] = authoritativeState.workspace
                } else {
                    workspaces.append(authoritativeState.workspace)
                }
                invalidateFullDocumentAdoption(workspaceID: workspace.id)
                adoptFullDocumentBaseline(
                    workspaceID: workspace.id,
                    revisions: authoritativeState.revisions,
                    digest: authoritativeState.contentDigest,
                    fileURL: authoritativeState.fileURL
                )
            case .clear:
                isAuthorityIncompleteRestore = false
            case .retired:
                throw NSError(
                    domain: "WorkspaceDuplicateCleanup",
                    code: 11,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Workspace retirement changed while restoration was being prepared. Retry after the workspace list refreshes."
                    ]
                )
            case .unowned, .unavailable, .stale:
                throw NSError(
                    domain: "WorkspaceDuplicateCleanup",
                    code: 12,
                    userInfo: [NSLocalizedDescriptionKey: "Workspace restoration state could not be verified. Retry after the workspace list refreshes."]
                )
            }
            current = self.workspace(withID: workspace.id)
        }

        if !hidden {
            guard let current,
                  current.consolidatedIntoWorkspaceID == workspace.consolidatedIntoWorkspaceID
            else {
                throw NSError(
                    domain: "WorkspaceDuplicateCleanup",
                    code: 13,
                    userInfo: [NSLocalizedDescriptionKey: "Workspace restoration state changed before its hidden state could be saved."]
                )
            }
        }

        let isConsolidatedRestore = !hidden
            && (
                current?.consolidatedIntoWorkspaceID != nil
                    || isAuthorityIncompleteRestore
            )
        guard isConsolidatedRestore else {
            // Keep ordinary MCP hide/unhide on its established tolerant snapshot path. Exact
            // model equality and fail-closed CAS are feature-owned only by consolidation
            // restoration; only its lifecycle marker is fenced here.
            guard let current else {
                throw NSError(
                    domain: "WorkspaceDuplicateCleanup",
                    code: 13,
                    userInfo: [NSLocalizedDescriptionKey: "Workspace restoration state changed before its hidden state could be saved."]
                )
            }
            if hidden, current.consolidatedIntoWorkspaceID != nil {
                return current
            }
            try validateConsolidationLifecycle(workspace)
            var updated = current
            updated.isHiddenInMenus = hidden
            updated.dateModified = Date()

            if let index = workspaces.firstIndex(where: { $0.id == updated.id }) {
                workspaces[index].isHiddenInMenus = hidden
                workspaces[index].dateModified = updated.dateModified
            } else {
                workspaces.append(updated)
            }

            // Same intent as the UI setter, so another window's save during this one keeps it.
            let intentID = UUID()
            workspaceHiddenIntentByID[updated.id] = intentID
            defer {
                if workspaceHiddenIntentByID[updated.id] == intentID {
                    workspaceHiddenIntentByID.removeValue(forKey: updated.id)
                }
            }
            let finalURL = try await saveWorkspaceToFileAsync(
                updated,
                source: .setWorkspaceHiddenFromSnapshot,
                fieldIntent: hiddenFieldIntent(
                    workspaceID: updated.id, intentID: intentID, hidden: hidden,
                    lifecycle: current.consolidatedIntoWorkspaceID, intentDateModified: updated.dateModified
                )
            )
            await workspaceDiskWriter.flush(url: finalURL)

            await rebuildAndSaveIndexAsync()
            await workspaceDiskWriter.flush(url: workspaceIndexFileURL)

            NotificationCenter.default.post(
                name: .workspaceListDidChange,
                object: nil,
                userInfo: ["managerID": instanceID]
            )
            return self.workspace(withID: updated.id) ?? updated
        }

        guard !activeConsolidatedRestoreIDs.contains(workspace.id) else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "Workspace restoration is already in progress."]
            )
        }
        guard let current,
              let index = workspaces.firstIndex(where: { $0.id == current.id }),
              workspaces[index] == current
        else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 9,
                userInfo: [NSLocalizedDescriptionKey: "Workspace changed before its hidden state could be saved."]
            )
        }

        let original = current
        let isExactWorkingResume = isAuthorityIncompleteRestore
            && current.consolidatedIntoWorkspaceID == nil
        var updated = current
        if !isExactWorkingResume {
            updated.isHiddenInMenus = false
            updated.consolidatedIntoWorkspaceID = nil
            updated.dateModified = Date()
        }

        cancelAuthorityRestoreClassification()
        activeConsolidatedRestoreIDs.insert(updated.id)
        publishPendingConsolidatedRestoreIDs()
        defer {
            activeConsolidatedRestoreIDs.remove(updated.id)
            publishPendingConsolidatedRestoreIDs()
        }
        workspaces[index] = updated

        do {
            let finalURL = try await saveWorkspaceToFileAsync(
                updated,
                preserveDiskRepoPathsIfUnchangedSinceBaseline: false,
                source: .consolidatedWorkspaceRestore
            )
            await workspaceDiskWriter.flush(url: finalURL)

            await rebuildAndSaveIndexAsync()
            await workspaceDiskWriter.flush(url: workspaceIndexFileURL)

            if domainWorkspaceAuthorityClient != nil {
                switch await refreshAuthorityConsolidatedRestoreClassification(
                    workspaceID: updated.id
                ) {
                case .clear:
                    break
                case .unowned, .retired, .incomplete, .unavailable, .stale:
                    cancelAuthorityRestoreClassification()
                    authorityIncompleteConsolidatedRestoreIDs.insert(updated.id)
                    publishPendingConsolidatedRestoreIDs()
                }
            } else {
                authorityIncompleteConsolidatedRestoreIDs.remove(updated.id)
                publishPendingConsolidatedRestoreIDs()
            }
            NotificationCenter.default.post(
                name: .workspaceListDidChange,
                object: nil,
                userInfo: ["managerID": instanceID]
            )
            return updated
        } catch {
            if domainWorkspaceAuthorityClient != nil {
                let reconciled = await reconcileDuplicateCleanupAuthorityAfterFailedSave()
                if reconciled {
                    _ = await refreshAuthorityConsolidatedRestoreClassification(
                        workspaceID: original.id
                    )
                }
            } else if let rollbackIndex = workspaceIndex(for: original.id),
                      workspaces[rollbackIndex] == updated
            {
                workspaces[rollbackIndex] = original
            }
            throw error
        }
    }

    func applyWorkspaceHiddenStateInMemory(
        workspaceID: UUID,
        hidden: Bool,
        consolidatedIntoWorkspaceID: UUID?,
        dateModified: Date
    ) {
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        guard workspaces[index].consolidatedIntoWorkspaceID == consolidatedIntoWorkspaceID else { return }
        workspaces[index].isHiddenInMenus = hidden
        workspaces[index].dateModified = dateModified
    }

    // MARK: - FOLDER LOAD

    nonisolated static func loadableRepoPaths(for workspace: WorkspaceModel) -> [String] {
        guard workspace.isSystemWorkspace == false else { return [] }
        return workspace.repoPaths
    }

    nonisolated static func isSyntheticFallbackWorkspace(_ workspace: WorkspaceModel) -> Bool {
        workspace.isSystemWorkspace && workspace.repoPaths.isEmpty
    }

    nonisolated static func effectiveRestoreSaveState(
        requestedSaveState: Bool,
        reason: String,
        previousWorkspace: WorkspaceModel?
    ) -> Bool {
        guard requestedSaveState else { return false }
        guard reason == "restore", let previousWorkspace else { return true }
        return !isSyntheticFallbackWorkspace(previousWorkspace)
    }

    private struct WorkspaceRootLoadRequest {
        let rootIndex: Int
        let canonicalPath: String
        let rootName: String
    }

    /// After three catch-up passes, let the existing keep-fresh listener finish in the
    /// background. Continuous catalog churn must not hold workspace hydration forever.
    nonisolated static let maxSearchIndexConvergenceRebuilds = 3

    private nonisolated static var maxConcurrentWorkspaceRootLoads: Int {
        3
    }

    nonisolated static func boundedWorkspaceRootLoadLimit(forRootCount rootCount: Int) -> Int {
        guard rootCount > 0 else { return 0 }
        return min(rootCount, maxConcurrentWorkspaceRootLoads)
    }

    private func beginWorkspaceHydration(for workspace: WorkspaceModel) -> UInt64 {
        let generation = advanceWorkspaceHydrationGeneration()
        cancelPostCatalogRootWorkTasks()
        workspaceSearchReadinessState = .activating(workspaceID: workspace.id, generation: generation)
        return generation
    }

    private func invalidateWorkspaceSearchReadiness() {
        advanceWorkspaceHydrationGeneration()
        workspaceSearchReadinessState = .idle
        cancelPostCatalogRootWorkTasks()
    }

    @discardableResult
    private func advanceWorkspaceHydrationGeneration() -> UInt64 {
        workspaceSearchReadinessFence.publish(nil)
        workspaceHydrationGeneration &+= 1
        #if DEBUG
            workspaceHydrationGenerationDidAdvanceHandlerForTesting?()
        #endif
        return workspaceHydrationGeneration
    }

    private func isHydrationGenerationCurrent(_ generation: UInt64, workspaceID: UUID?) -> Bool {
        workspaceHydrationGeneration == generation && activeWorkspaceID == workspaceID && returnToSystemAfterSwitchCancellationOperationID == nil
    }

    private func cancelPostCatalogRootWorkTasks(generation: UInt64? = nil) {
        let keys: [UInt64] = if let generation {
            [generation]
        } else {
            Array(postCatalogRootWorkTasks.keys)
        }
        for key in keys {
            let tasks = postCatalogRootWorkTasks.removeValue(forKey: key) ?? []
            for task in tasks {
                task.cancel()
            }
        }
    }

    func refreshAfterCheckoutMutation(rootPath: String) async -> WorkspaceCheckoutRefreshResult {
        await checkoutRefreshService.refreshAfterCheckoutMutation(rootPath: rootPath)
    }

    private func schedulePostCatalogRootWork(
        for rootRecord: WorkspaceRootRecord,
        workspace: WorkspaceModel,
        generation: UInt64
    ) {
        let task: Task<WorkspaceRootLoadFailure?, Never> = Task { @MainActor [weak self] in
            guard let self,
                  isHydrationGenerationCurrent(generation, workspaceID: workspace.id) else { return nil }
            do {
                try await fileManager.performPostCatalogRootWork(
                    for: rootRecord,
                    workspace: workspace,
                    rootKind: .user
                )
                return nil
            } catch is CancellationError {
                return nil
            } catch {
                guard isHydrationGenerationCurrent(generation, workspaceID: workspace.id) else { return nil }
                return WorkspaceRootLoadFailure(
                    rootPath: rootRecord.standardizedFullPath,
                    kind: rootRecord.kind,
                    errorDescription: error.localizedDescription
                )
            }
        }
        postCatalogRootWorkTasks[generation, default: []].append(task)
    }

    private func awaitPostCatalogRootWorkFailures(generation: UInt64) async -> [WorkspaceRootLoadFailure] {
        let tasks = postCatalogRootWorkTasks.removeValue(forKey: generation) ?? []
        var failures: [WorkspaceRootLoadFailure] = []
        failures.reserveCapacity(tasks.count)
        for task in tasks {
            if let failure = await task.value {
                failures.append(failure)
            }
        }
        return failures
    }

    private func loadWorkspaceFolders(
        for workspace: WorkspaceModel,
        hydrationGeneration: UInt64,
        skipSecurityScope: Bool = false,
        gitDataRootLoadMode: GitDataRootLoadMode = .inline,
        initialUnloadMode: WorkspaceFolderInitialUnloadMode = .perform,
        onInitialRootUnloadCompleted: (() -> Void)? = nil,
        onAllPrimaryRootsVisible: (() -> Void)? = nil
    ) async {
        logWorkspaceSwitch("loadWorkspaceFolders BEGIN workspace=\"\(workspace.name)\" skipSecurityScope=\(skipSecurityScope) gitDataRootLoadMode=\(gitDataRootLoadMode)")
        #if DEBUG
            let loadWorkspaceFoldersStartMS = restorePerfRecorder.timestampMSIfEnabled()
            debugRecordLoadWorkspaceFoldersStart(for: workspace)
            restorePerfRecorder.event(
                "workspaceSwitch.loadWorkspaceFolders.begin",
                fields: debugWorkspaceOpenTraceFields().merging([
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "workspaceName": workspace.name,
                    "userRoots": "\(Self.loadableRepoPaths(for: workspace).count)",
                    "skipSecurityScope": "\(skipSecurityScope)",
                    "gitDataRootLoadMode": "\(gitDataRootLoadMode)"
                ], uniquingKeysWith: { _, new in new })
            )
        #endif
        guard !Task.isCancelled,
              isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id)
        else { return }
        switch initialUnloadMode {
        case .perform:
            #if DEBUG
                let initialUnloadStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            await fileManager.detachAllRootFolderPresentations()
            onInitialRootUnloadCompleted?()
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.loadWorkspaceFolders.initialUnload",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "mode": "performed",
                        "outcome": "completed",
                        "duration": initialUnloadStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
        case .skipPreviouslyCompleted:
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.loadWorkspaceFolders.initialUnload",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "mode": "skippedPreviouslyCompleted",
                        "outcome": "skipped",
                        "duration": "0.0ms"
                    ]
                )
            #endif
        }

        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        let pathsToLoad = Self.loadableRepoPaths(for: workspace)
        let rootLoadRequests = uniqueWorkspaceRootLoadRequests(for: pathsToLoad)
        let maxConcurrentLoads = Self.boundedWorkspaceRootLoadLimit(forRootCount: rootLoadRequests.count)
        var loadedRootCount = 0
        var failures: [WorkspaceRootLoadFailure] = []
        workspaceSearchReadinessState = .loadingCatalog(
            workspaceID: workspace.id,
            generation: hydrationGeneration,
            loadedRootCount: loadedRootCount,
            expectedRootCount: rootLoadRequests.count,
            failures: failures
        )
        logWorkspaceSwitch("loadWorkspaceFolders user roots BEGIN workspace=\"\(workspace.name)\" roots=\(rootLoadRequests.count) concurrency=\(maxConcurrentLoads)")
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.loadWorkspaceFolders.userRoots.begin",
                fields: debugWorkspaceOpenTraceFields().merging([
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "rootCount": "\(rootLoadRequests.count)",
                    "concurrency": "\(maxConcurrentLoads)"
                ], uniquingKeysWith: { _, new in new })
            )
        #endif
        #if DEBUG
            let hydrationBatchStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let hydrationResults = await hydrateWorkspaceUserRootsBounded(
            rootLoadRequests,
            workspace: workspace,
            hydrationGeneration: hydrationGeneration,
            maxConcurrentLoads: maxConcurrentLoads
        )
        #if DEBUG
            if let hydrationBatchStartMS {
                let hydrationCatalogDiagnostics = await fileManager.workspaceFileContextStore.catalogDiagnostics(rootScope: .visibleWorkspace)
                restorePerfRecorder.event(
                    "workspaceSwitch.loadWorkspaceFolders.userRoots.catalogHydration.end",
                    fields: debugWorkspaceOpenTraceFields().merging([
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "workspaceName": workspace.name,
                        "rootCount": "\(rootLoadRequests.count)",
                        "concurrency": "\(maxConcurrentLoads)",
                        "catalogGeneration": "\(hydrationCatalogDiagnostics.generation)",
                        "catalogRoots": "\(hydrationCatalogDiagnostics.rootCount)",
                        "catalogFolders": "\(hydrationCatalogDiagnostics.folderCount)",
                        "catalogFiles": "\(hydrationCatalogDiagnostics.fileCount)",
                        "duration": restorePerfRecorder.formatElapsedMS(since: hydrationBatchStartMS)
                    ], uniquingKeysWith: { _, new in new })
                )
            }
        #endif
        guard !Task.isCancelled,
              isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id)
        else {
            for presentation in hydrationResults.compactMap(\.presentation) {
                await fileManager.settleRootPresentation(presentation, attached: false)
            }
            return
        }
        #if DEBUG
            let rootAttachLoopStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let reorderChanged: Bool
        do {
            fileManager.beginRootShellProjectionChangeBatch()
            defer { fileManager.endRootShellProjectionChangeBatch() }
            for result in hydrationResults.sorted(by: { $0.request.rootIndex < $1.request.rootIndex }) {
                if result.wasCancelled {
                    continue
                }
                guard !Task.isCancelled, isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else {
                    if let presentation = result.presentation {
                        await fileManager.settleRootPresentation(presentation, attached: false)
                    }
                    continue
                }
                if let failure = result.failure {
                    failures.append(failure)
                }
                guard let presentation = result.presentation else {
                    workspaceSearchReadinessState = .loadingCatalog(
                        workspaceID: workspace.id,
                        generation: hydrationGeneration,
                        loadedRootCount: loadedRootCount,
                        expectedRootCount: rootLoadRequests.count,
                        failures: failures
                    )
                    continue
                }
                let rootRecord = presentation.root
                do {
                    #if DEBUG
                        let rootAttachStartMS = restorePerfRecorder.timestampMSIfEnabled()
                    #endif
                    try fileManager.attachRootShell(for: rootRecord, workspaceID: workspace.id)
                    loadedRootCount += 1
                    #if DEBUG
                        debugRecordRootShellAttach(
                            workspace: workspace,
                            rootRecord: rootRecord,
                            request: result.request,
                            attachedPrimaryRoots: loadedRootCount,
                            failureCount: failures.count,
                            attachDurationMS: rootAttachStartMS.map { restorePerfRecorder.elapsedMS(since: $0) },
                            outcome: "success"
                        )
                    #endif
                    workspaceSearchReadinessState = .loadingCatalog(
                        workspaceID: workspace.id,
                        generation: hydrationGeneration,
                        loadedRootCount: loadedRootCount,
                        expectedRootCount: rootLoadRequests.count,
                        failures: failures
                    )
                    schedulePostCatalogRootWork(for: rootRecord, workspace: workspace, generation: hydrationGeneration)
                    await fileManager.settleRootPresentation(presentation, attached: true)
                } catch {
                    failures.append(WorkspaceRootLoadFailure(
                        rootPath: result.request.canonicalPath,
                        kind: .primaryWorkspace,
                        errorDescription: String(describing: error)
                    ))
                    await fileManager.settleRootPresentation(presentation, attached: false)
                    #if DEBUG
                        debugRecordRootShellAttach(
                            workspace: workspace,
                            rootRecord: rootRecord,
                            request: result.request,
                            attachedPrimaryRoots: loadedRootCount,
                            failureCount: failures.count,
                            attachDurationMS: nil,
                            outcome: "error",
                            error: String(describing: error)
                        )
                    #endif
                }
            }
            guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
            reorderChanged = fileManager.reorderRootFolders(to: pathsToLoad)
        }
        let allPrimaryRootsVisibleSuccessfully = loadedRootCount == rootLoadRequests.count && failures.isEmpty
        #if DEBUG
            debugRecordAllPrimaryRootsVisible(
                workspace: workspace,
                hydrationGeneration: hydrationGeneration,
                attachedPrimaryRoots: loadedRootCount,
                expectedPrimaryRoots: rootLoadRequests.count,
                failureCount: failures.count,
                rootAttachLoopDurationMS: rootAttachLoopStartMS.map { restorePerfRecorder.elapsedMS(since: $0) },
                reorderChanged: reorderChanged
            )
        #endif

        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        if allPrimaryRootsVisibleSuccessfully, !Task.isCancelled {
            onAllPrimaryRootsVisible?()
        }
        #if DEBUG
            let postCatalogRootWorkTaskCount = postCatalogRootWorkTasks[hydrationGeneration]?.count ?? 0
            let postCatalogRootWorkStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let postCatalogRootWorkFailures = await awaitPostCatalogRootWorkFailures(generation: hydrationGeneration)
        failures.append(contentsOf: postCatalogRootWorkFailures)
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.loadWorkspaceFolders.postCatalogRootWorkAwait.end",
                fields: debugWorkspaceOpenTraceFields().merging([
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "generation": "\(hydrationGeneration)",
                    "taskCount": "\(postCatalogRootWorkTaskCount)",
                    "failureCount": "\(postCatalogRootWorkFailures.count)",
                    "duration": postCatalogRootWorkStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ], uniquingKeysWith: { _, new in new })
            )
        #endif
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        await workspaceSearchService.startKeepingFresh(with: fileManager.workspaceFileContextStore)
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        let searchCatalogRequirement: WorkspaceSearchCatalogAccessRequirement = .recordsAndPathIndexes
        #if DEBUG
            let searchIndexBuildStoreWorkBefore = await fileManager.workspaceFileContextStore.storeWorkDiagnosticsSnapshot()
            let searchIndexBuildSearchWorkBefore = await workspaceSearchService.workDiagnosticsSnapshot()
            let searchCatalogSnapshotStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        var snapshot = await fileManager.workspaceFileContextStore.searchCatalogSnapshot(
            rootScope: .visibleWorkspace,
            requirement: searchCatalogRequirement
        )
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        #if DEBUG
            let initialSearchCatalogSnapshotDurationMS = searchCatalogSnapshotStartMS.map { restorePerfRecorder.elapsedMS(since: $0) }
            if let initialSearchCatalogSnapshotDurationMS {
                restorePerfRecorder.event(
                    "workspaceSwitch.searchCatalogSnapshot.end",
                    fields: debugWorkspaceOpenTraceFields().merging([
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "generation": "\(hydrationGeneration)",
                        "catalogGeneration": "\(snapshot.generation)",
                        "catalogRoots": "\(snapshot.diagnostics.rootCount)",
                        "catalogFolders": "\(snapshot.diagnostics.folderCount)",
                        "catalogFiles": "\(snapshot.diagnostics.fileCount)",
                        "duration": restorePerfRecorder.formatMS(initialSearchCatalogSnapshotDurationMS)
                    ], uniquingKeysWith: { _, new in new })
                )
            }
        #endif
        workspaceSearchReadinessState = .buildingIndexes(
            workspaceID: workspace.id,
            generation: hydrationGeneration,
            catalogGeneration: snapshot.generation,
            failures: failures
        )
        let initialSearchSnapshot = snapshot
        #if DEBUG
            let searchIndexBuildStartMS = restorePerfRecorder.timestampMSIfEnabled()
            var searchIndexRebuildCount = 1
            var totalSearchCatalogSnapshotDurationMS = initialSearchCatalogSnapshotDurationMS ?? 0
            var totalSearchIndexRebuildDurationMS: Double = 0
            var totalPathLookupWarmDurationMS: Double = 0
        #endif
        #if DEBUG
            async let indexedResult = debugRebuildSearchIndex(
                from: initialSearchSnapshot,
                workspace: workspace,
                hydrationGeneration: hydrationGeneration
            )
            async let warmedResult = debugWarmPathLookupIndexes(
                workspace: workspace,
                hydrationGeneration: hydrationGeneration,
                catalogGeneration: initialSearchSnapshot.generation
            )
            let initialIndexedResult = await indexedResult
            let initialWarmedResult = await warmedResult
            var indexGeneration = initialIndexedResult.generation
            if let duration = initialIndexedResult.durationMS {
                totalSearchIndexRebuildDurationMS += duration
            }
            if let duration = initialWarmedResult.durationMS {
                totalPathLookupWarmDurationMS += duration
            }
        #else
            async let indexedGeneration = workspaceSearchService.rebuildIndex(from: initialSearchSnapshot)
            async let warmedGeneration = fileManager.workspaceFileContextStore.warmPathLookupIndexes(rootScope: .visibleWorkspace)
            var indexGeneration = await indexedGeneration
            _ = await warmedGeneration
        #endif
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        var convergenceRebuilds = 0
        while true {
            let currentCatalogGeneration = await fileManager.workspaceFileContextStore.catalogGeneration(rootScope: .visibleWorkspace)
            guard !Task.isCancelled,
                  isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id)
            else { return }
            guard currentCatalogGeneration != indexGeneration else { break }
            guard convergenceRebuilds < Self.maxSearchIndexConvergenceRebuilds else { break }
            convergenceRebuilds += 1
            #if DEBUG
                let loopSearchCatalogSnapshotStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            snapshot = await fileManager.workspaceFileContextStore.searchCatalogSnapshot(
                rootScope: .visibleWorkspace,
                requirement: searchCatalogRequirement
            )
            guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
            #if DEBUG
                if let loopSearchCatalogSnapshotStartMS {
                    let duration = restorePerfRecorder.elapsedMS(since: loopSearchCatalogSnapshotStartMS)
                    totalSearchCatalogSnapshotDurationMS += duration
                    restorePerfRecorder.event(
                        "workspaceSwitch.searchCatalogSnapshot.end",
                        fields: debugWorkspaceOpenTraceFields().merging([
                            "workspaceID": restorePerfRecorder.shortID(workspace.id),
                            "generation": "\(hydrationGeneration)",
                            "catalogGeneration": "\(snapshot.generation)",
                            "catalogRoots": "\(snapshot.diagnostics.rootCount)",
                            "catalogFolders": "\(snapshot.diagnostics.folderCount)",
                            "catalogFiles": "\(snapshot.diagnostics.fileCount)",
                            "duration": restorePerfRecorder.formatMS(duration)
                        ], uniquingKeysWith: { _, new in new })
                    )
                }
            #endif
            #if DEBUG
                searchIndexRebuildCount += 1
            #endif
            workspaceSearchReadinessState = .buildingIndexes(
                workspaceID: workspace.id,
                generation: hydrationGeneration,
                catalogGeneration: snapshot.generation,
                failures: failures
            )
            #if DEBUG
                let rebuildResult = await debugRebuildSearchIndex(
                    from: snapshot,
                    workspace: workspace,
                    hydrationGeneration: hydrationGeneration
                )
                indexGeneration = rebuildResult.generation
                if let duration = rebuildResult.durationMS {
                    totalSearchIndexRebuildDurationMS += duration
                }
            #else
                indexGeneration = await workspaceSearchService.rebuildIndex(from: snapshot)
            #endif
            guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        }
        #if DEBUG
            let searchIndexBuildStoreWorkAfter = await fileManager.workspaceFileContextStore.storeWorkDiagnosticsSnapshot()
            let searchIndexBuildSearchWorkAfter = await workspaceSearchService.workDiagnosticsSnapshot()
            var fields = [
                "workspaceID": restorePerfRecorder.shortID(workspace.id),
                "generation": "\(hydrationGeneration)",
                "catalogGeneration": "\(snapshot.generation)",
                "indexedGeneration": "\(indexGeneration)",
                "catalogRoots": "\(snapshot.diagnostics.rootCount)",
                "catalogFolders": "\(snapshot.diagnostics.folderCount)",
                "catalogFiles": "\(snapshot.diagnostics.fileCount)",
                "rebuildCount": "\(searchIndexRebuildCount)",
                "convergenceRebuilds": "\(convergenceRebuilds)",
                "failureCount": "\(failures.count)",
                "catalogSnapshotDuration": restorePerfRecorder.formatMS(totalSearchCatalogSnapshotDurationMS),
                "searchRebuildDuration": restorePerfRecorder.formatMS(totalSearchIndexRebuildDurationMS),
                "pathLookupWarmDuration": restorePerfRecorder.formatMS(totalPathLookupWarmDurationMS),
                "barrierDuration": searchIndexBuildStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured",
                "duration": searchIndexBuildStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
            ].merging(debugWorkspaceOpenTraceFields(), uniquingKeysWith: { current, _ in current })
            fields.merge(WorkspaceSwitchSearchIndexDiagnostics.fields(
                storeBefore: searchIndexBuildStoreWorkBefore,
                storeAfter: searchIndexBuildStoreWorkAfter,
                searchBefore: searchIndexBuildSearchWorkBefore,
                searchAfter: searchIndexBuildSearchWorkAfter,
                snapshot: snapshot,
                requestedCapability: searchCatalogRequirement
            ), uniquingKeysWith: { current, _ in current })
            restorePerfRecorder.event("workspaceSwitch.searchIndexBuild.end", fields: fields)
        #endif
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        if failures.isEmpty {
            workspaceSearchReadinessState = .ready(
                workspaceID: workspace.id,
                generation: hydrationGeneration,
                catalogGeneration: snapshot.generation,
                indexedGeneration: indexGeneration,
                diagnostics: snapshot.diagnostics
            )
        } else {
            workspaceSearchReadinessState = .degraded(
                workspaceID: workspace.id,
                generation: hydrationGeneration,
                catalogGeneration: snapshot.generation,
                indexedGeneration: indexGeneration,
                failures: failures,
                diagnostics: snapshot.diagnostics
            )
        }

        switch gitDataRootLoadMode {
        case .inline:
            let gitDataStart = Date()
            #if DEBUG
                let gitDataStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            logWorkspaceSwitch("ensureGitDataRootLoaded BEGIN workspace=\"\(workspace.name)\" mode=inline")
            var gitDataOutcome = "success"
            do {
                _ = try await fileManager.ensureGitDataRootLoaded(
                    workspace: workspace,
                    workspaceManager: self,
                    refreshRootFolderStateAfterLoad: false
                )
            } catch {
                gitDataOutcome = error is CancellationError ? "cancelled" : "error"
                logWorkspaceSwitch(
                    "ensureGitDataRootLoaded FAILED workspace=\"\(workspace.name)\" " +
                        "mode=inline error=\(error.localizedDescription)"
                )
            }
            let gitDataDuration = Date().timeIntervalSince(gitDataStart)
            logWorkspaceSwitch("ensureGitDataRootLoaded END workspace=\"\(workspace.name)\" mode=inline duration=\(String(format: "%.3f", gitDataDuration))s outcome=\(gitDataOutcome)")
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.gitDataLoad",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "isSystemWorkspace": "\(workspace.isSystemWorkspace)",
                        "mode": "inline",
                        "outcome": gitDataOutcome,
                        "duration": gitDataStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
        case .deferredAfterSwitch:
            logWorkspaceSwitch("ensureGitDataRootLoaded SKIP workspace=\"\(workspace.name)\" mode=deferredAfterSwitch")
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.gitDataLoad",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "isSystemWorkspace": "\(workspace.isSystemWorkspace)",
                        "mode": "deferredAfterSwitch",
                        "outcome": "skippedInline",
                        "duration": "0.0ms"
                    ]
                )
            #endif
        }

        logWorkspaceSwitch("loadWorkspaceFolders END workspace=\"\(workspace.name)\"")
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.loadWorkspaceFolders.end",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "userRoots": "\(pathsToLoad.count)",
                    "duration": loadWorkspaceFoldersStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
    }

    private func uniqueWorkspaceRootLoadRequests(for paths: [String]) -> [WorkspaceRootLoadRequest] {
        var seen = Set<String>()
        var requests: [WorkspaceRootLoadRequest] = []
        requests.reserveCapacity(paths.count)
        for (rootIndex, path) in paths.enumerated() {
            let stdURL = fileManager.canonicalURL(for: path, assumingDirectory: true)
            let canonicalPath = stdURL.path
            guard seen.insert(canonicalPath).inserted else { continue }
            requests.append(WorkspaceRootLoadRequest(
                rootIndex: rootIndex,
                canonicalPath: canonicalPath,
                rootName: stdURL.lastPathComponent
            ))
        }
        return requests
    }

    private func hydrateWorkspaceUserRootsBounded(
        _ requests: [WorkspaceRootLoadRequest],
        workspace: WorkspaceModel,
        hydrationGeneration: UInt64,
        maxConcurrentLoads: Int
    ) async -> [WorkspaceRootHydrationResult] {
        guard !requests.isEmpty, maxConcurrentLoads > 0 else { return [] }

        var nextRequestIndex = 0
        var results: [WorkspaceRootHydrationResult] = []
        results.reserveCapacity(requests.count)
        await withTaskGroup(of: WorkspaceRootHydrationResult.self) { group in
            func enqueueNext() {
                guard !Task.isCancelled, nextRequestIndex < requests.count else { return }
                let request = requests[nextRequestIndex]
                nextRequestIndex += 1
                group.addTask { @MainActor in
                    await self.hydrateWorkspaceUserRoot(
                        request,
                        workspace: workspace,
                        hydrationGeneration: hydrationGeneration
                    )
                }
            }

            let initialCount = min(maxConcurrentLoads, requests.count)
            for _ in 0 ..< initialCount {
                enqueueNext()
            }

            while let result = await group.next() {
                results.append(result)
                #if DEBUG
                    if let presentation = result.presentation, let workspaceRootHydrationDidReceiveRootForTesting {
                        await workspaceRootHydrationDidReceiveRootForTesting(workspace.id, presentation.root.id)
                    }
                #endif
                // Drain completed child receipts even after cancellation so the caller can abandon them.
                if Task.isCancelled {
                    group.cancelAll()
                } else {
                    enqueueNext()
                }
            }
        }
        return results
    }

    @MainActor
    private func hydrateWorkspaceUserRoot(
        _ request: WorkspaceRootLoadRequest,
        workspace: WorkspaceModel,
        hydrationGeneration: UInt64
    ) async -> WorkspaceRootHydrationResult {
        let perRootStart = Date()
        #if DEBUG
            let perRootStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        logWorkspaceSwitch("hydrateRoot BEGIN root=\"\(request.canonicalPath)\"")

        do {
            try Task.checkCancellation()
            #if DEBUG
                debugRecordUserRootLoadStart(workspace: workspace, hydrationGeneration: hydrationGeneration, request: request)
                let rootLoadDebugContext = debugRootLoadContext(
                    workspace: workspace,
                    hydrationGeneration: hydrationGeneration,
                    request: request
                )
                let presentation = try await WorkspaceRootLoadDiagnostics.withContext(
                    rootLoadDebugContext,
                    path: request.canonicalPath
                ) {
                    try await fileManager.workspaceFileContextStore.loadRootForPresentation(
                        path: request.canonicalPath,
                        isSystemRoot: false,
                        kind: .primaryWorkspace,
                        respectRepoIgnore: fileManager.respectRepoIgnore,
                        respectCursorignore: fileManager.respectCursorignore,
                        skipSymlinks: fileManager.skipSymlinks,
                        enableHierarchicalIgnores: fileManager.enableHierarchicalIgnores
                    )
                }
            #else
                let presentation = try await fileManager.workspaceFileContextStore.loadRootForPresentation(
                    path: request.canonicalPath,
                    isSystemRoot: false,
                    kind: .primaryWorkspace,
                    respectRepoIgnore: fileManager.respectRepoIgnore,
                    respectCursorignore: fileManager.respectCursorignore,
                    skipSymlinks: fileManager.skipSymlinks,
                    enableHierarchicalIgnores: fileManager.enableHierarchicalIgnores
                )
            #endif
            if Task.isCancelled || !isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) {
                await fileManager.settleRootPresentation(presentation, attached: false)
                throw CancellationError()
            }
            let rootRecord = presentation.root
            #if DEBUG
                debugRecordRootShellPossible(
                    workspace: workspace,
                    hydrationGeneration: hydrationGeneration,
                    request: request,
                    rootRecord: rootRecord
                )
            #endif
            let perRootDuration = Date().timeIntervalSince(perRootStart)
            logWorkspaceSwitch("hydrateRoot END root=\"\(request.canonicalPath)\" duration=\(String(format: "%.3f", perRootDuration))s")
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.loadWorkspaceFolders.userRootCatalogHydration",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "rootIndex": "\(request.rootIndex)",
                        "rootName": request.rootName,
                        "rootID": restorePerfRecorder.shortID(rootRecord.id),
                        "outcome": "success",
                        "duration": perRootStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return WorkspaceRootHydrationResult(
                request: request,
                presentation: presentation,
                failure: nil,
                wasCancelled: false
            )
        } catch is CancellationError {
            let perRootDuration = Date().timeIntervalSince(perRootStart)
            logWorkspaceSwitch("hydrateRoot CANCELLED root=\"\(request.canonicalPath)\" duration=\(String(format: "%.3f", perRootDuration))s")
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.loadWorkspaceFolders.userRootCatalogHydration",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "rootIndex": "\(request.rootIndex)",
                        "rootName": request.rootName,
                        "outcome": "cancelled",
                        "duration": perRootStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return WorkspaceRootHydrationResult(
                request: request,
                presentation: nil,
                failure: nil,
                wasCancelled: true
            )
        } catch {
            let perRootDuration = Date().timeIntervalSince(perRootStart)
            Self.logger.error("hydrateRoot ERROR root=\"\(request.canonicalPath)\" duration=\(String(format: "%.3f", perRootDuration))s error=\(error)")
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.loadWorkspaceFolders.userRootCatalogHydration",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "rootIndex": "\(request.rootIndex)",
                        "rootName": request.rootName,
                        "outcome": "error",
                        "duration": perRootStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return WorkspaceRootHydrationResult(
                request: request,
                presentation: nil,
                failure: WorkspaceRootLoadFailure(
                    rootPath: request.canonicalPath,
                    kind: .primaryWorkspace,
                    errorDescription: String(describing: error)
                ),
                wasCancelled: false
            )
        }
    }

    nonisolated static func workspaceByApplyingSelection(
        _ selection: StoredSelection,
        toActiveTab activeTabID: UUID,
        in workspace: WorkspaceModel
    ) -> (workspace: WorkspaceModel, applied: Bool) {
        guard let tabIndex = workspace.composeTabs.firstIndex(where: { $0.id == activeTabID }) else {
            return (workspace, false)
        }
        var updated = workspace
        updated.composeTabs[tabIndex].selection = selection
        return (updated, true)
    }

    // MARK: - Global disk-writer

    // Shared actor for serialized workspace disk writes across all windows

    // MARK: - Save/Load Single Workspace

    @discardableResult
    private func saveWorkspaceAsync(
        workspaceID: UUID,
        fileURL: URL,
        source: WorkspaceSaveSource = .saveWorkspaceAsync,
        remainingRetryCount: Int = 1,
        ownSaveFence: OwnSaveFence? = nil,
        recaptureActivationGeneration: UInt64? = nil
    ) async -> Result<Int, WorkspacePersistenceFailure> {
        guard !Task.isCancelled,
              isOwnSaveFenceCurrent(ownSaveFence, workspaceID: workspaceID)
        else {
            return .failure(WorkspacePersistenceFailure(category: .cancelled))
        }
        guard let initialIndex = workspaceIndex(for: workspaceID) else {
            return .failure(WorkspacePersistenceFailure(category: .workspaceChanged))
        }
        guard !workspaces[initialIndex].isEphemeral else {
            return .success(stateVersionByWorkspaceID[workspaceID, default: 0])
        }
        guard !agentAdmissionRecoveryOwnsWorkspace(workspaceID) else {
            return .failure(WorkspacePersistenceFailure(category: .durabilityUncertain))
        }
        // Publications at or before this point are included in the model this save persists.
        let publicationGenerationAtStart = workingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
        if domainWorkspaceAuthorityClient != nil {
            do {
                let result = try await persistWorkspaceThroughDomainAuthority(
                    workspaces[initialIndex],
                    targetURL: fileURL,
                    preserveDiskRepoPathsIfUnchangedSinceBaseline: true,
                    source: source,
                    remainingRetryCount: remainingRetryCount,
                    ownedPublicationGeneration: publicationGenerationAtStart,
                    ownSaveFence: ownSaveFence,
                    recaptureActivationGeneration: recaptureActivationGeneration
                )
                lastSavedVersionByWorkspaceID[workspaceID] = result.savedStateVersion
                markWorkingPublicationSaved(
                    workspaceID: workspaceID,
                    generation: result.ownedPublicationGeneration ?? publicationGenerationAtStart
                )
                return .success(result.savedStateVersion)
            } catch let failure as WorkspacePersistenceFailure {
                return .failure(failure)
            } catch is CancellationError {
                return .failure(WorkspacePersistenceFailure(category: .cancelled))
            } catch WorkspaceDirectWriteError.ephemeralWorkspace {
                return .failure(WorkspacePersistenceFailure(category: .workspaceChanged))
            } catch let error as DomainWorkspaceAuthorityOperationError {
                reportDomainAuthorityIssue(error.outcome, operation: "save_workspace")
                return .failure(WorkspacePersistenceFailure(outcome: error.outcome, workingCommitted: error.workingCommitted))
            } catch {
                reportDomainAuthorityFailure(
                    error,
                    workspaceID: workspaceID,
                    operation: "save_workspace"
                )
                return .failure(WorkspacePersistenceFailure(
                    category: .durabilityUncertain,
                    authorityStarted: true
                ))
            }
        }
        await workspaceDiskWriter.flush(url: fileURL)
        guard !Task.isCancelled,
              isOwnSaveFenceCurrent(ownSaveFence, workspaceID: workspaceID)
        else {
            return .failure(WorkspacePersistenceFailure(category: .cancelled))
        }
        guard let currentIndex = workspaceIndex(for: workspaceID),
              !workspaces[currentIndex].isEphemeral
        else {
            return .failure(WorkspacePersistenceFailure(category: .workspaceChanged))
        }

        let current = workspaces[currentIndex]
        let capturedStateVersion = stateVersionByWorkspaceID[workspaceID, default: 0]
        let lastSyncedRepoPaths = lastSyncedRepoPathsByWorkspaceID[workspaceID]
        #if DEBUG
            workspaceSaveAttemptCountByWorkspaceIDForTesting[workspaceID, default: 0] += 1
        #endif

        do {
            let (merged, data, indexFieldsChanged, preservedDiskRepoPaths) = try await Task.detached(priority: .utility) {
                try AppProfileLocations.current.validateMetadataFile(fileURL)
                let workspaceDir = fileURL.deletingLastPathComponent()
                let chatsDir = workspaceDir.appendingPathComponent("Chats", isDirectory: true)
                let fm = FileManager.default

                if !fm.fileExists(atPath: workspaceDir.path) {
                    do {
                        try fm.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
                    } catch CocoaError.fileWriteFileExists {
                        // Directory was created concurrently; safe to ignore
                    }
                }

                if !fm.fileExists(atPath: chatsDir.path) {
                    do {
                        try fm.createDirectory(at: chatsDir, withIntermediateDirectories: true)
                    } catch CocoaError.fileWriteFileExists {
                        // Directory was created concurrently; safe to ignore
                    }
                }

                let diskWorkspace: WorkspaceModel? = if fm.fileExists(atPath: fileURL.path) {
                    try? Self.loadWorkspaceFromFile(at: fileURL, scheduleNormalizationWriteback: false)
                } else {
                    nil
                }

                let mergeResult = Self.workspaceForSavePreservingDiskRepoPaths(
                    current: current,
                    diskWorkspace: diskWorkspace,
                    lastSyncedRepoPaths: lastSyncedRepoPaths
                )
                let merged = mergeResult.workspace
                let data = try JSONEncoder().encode(merged)
                let indexFieldsChanged =
                    (merged.name != current.name) ||
                    (merged.customStoragePath != current.customStoragePath) ||
                    (merged.isSystemWorkspace != current.isSystemWorkspace) ||
                    (merged.isHiddenInMenus != current.isHiddenInMenus)

                return (merged, data, indexFieldsChanged, mergeResult.preservedDiskRepoPaths)
            }.value

            #if DEBUG
                await workspaceSavePreparationDidFinishHandlerForTesting?(
                    workspaceID,
                    fileURL,
                    remainingRetryCount
                )
            #endif
            guard !Task.isCancelled,
                  isOwnSaveFenceCurrent(ownSaveFence, workspaceID: workspaceID)
            else {
                return .failure(WorkspacePersistenceFailure(category: .cancelled))
            }
            guard let latestIndex = workspaceIndex(for: workspaceID),
                  !workspaces[latestIndex].isEphemeral
            else {
                return .failure(WorkspacePersistenceFailure(category: .workspaceChanged))
            }
            let latestStateVersion = stateVersionByWorkspaceID[workspaceID, default: 0]
            let preparationDecision = workspaceSavePreparationDecision(
                capturedStateVersion: capturedStateVersion,
                latestStateVersion: latestStateVersion,
                remainingRetryCount: remainingRetryCount
            )
            if preparationDecision != .current {
                recordAgentAdmissionLocalRetry(
                    workspaceID: workspaceID,
                    capturedStateVersion: capturedStateVersion,
                    latestStateVersion: latestStateVersion,
                    remainingRetryCount: remainingRetryCount,
                    source: source
                )
                #if DEBUG
                    restorePerfRecorder.event(
                        "workspaceSave.stalePayload.retry",
                        fields: [
                            "workspaceID": restorePerfRecorder.shortID(workspaceID),
                            "capturedVersion": "\(capturedStateVersion)",
                            "latestVersion": "\(latestStateVersion)"
                        ]
                    )
                #endif
            }
            switch preparationDecision {
            case .current:
                break
            case let .retry(nextRemainingCount):
                if workspaces[latestIndex] == current {
                    _ = try recaptureWorkspaceForSaveRetry(
                        workspaceID: workspaceID, activationGeneration: recaptureActivationGeneration,
                        fileURL: fileURL, source: source
                    )
                }
                return await saveWorkspaceAsync(
                    workspaceID: workspaceID,
                    fileURL: fileURL,
                    source: source,
                    remainingRetryCount: nextRemainingCount,
                    ownSaveFence: ownSaveFence,
                    recaptureActivationGeneration: recaptureActivationGeneration
                )
            case .exhausted:
                return .failure(WorkspacePersistenceFailure(
                    category: .localSavePreparationRetryExhausted
                ))
            }

            var publishedWorkspace = workspaces[latestIndex]
            if indexFieldsChanged {
                publishedWorkspace.name = merged.name
                publishedWorkspace.customStoragePath = merged.customStoragePath
                publishedWorkspace.isSystemWorkspace = merged.isSystemWorkspace
                publishedWorkspace.isHiddenInMenus = merged.isHiddenInMenus
            }
            if preservedDiskRepoPaths {
                publishedWorkspace.repoPaths = merged.repoPaths
            }
            if publishedWorkspace != workspaces[latestIndex] {
                workspaces[latestIndex] = publishedWorkspace
            }
            recordRepoPathBaseline(for: merged)

            let metadata = workspaceSaveMetadata(for: merged, source: source)
            WorkspaceFileDecodeCache.shared.invalidate(url: fileURL)
            let receipt = await workspaceDiskWriter.enqueueWorkspaceAwaitingReceipt(data: data, url: fileURL, metadata: metadata)
            switch receipt {
            case .written:
                clearRecoveryBackupBlock(workspaceID: workspaceID, durableStateVersion: capturedStateVersion, committedPhase: .saved)
            case .skipped:
                break
            case let .failed(failure):
                if let blocked = failure.error as? WorkspaceRecoveryBackupBlockedError {
                    recordRecoveryBackupBlock(
                        workspaceID: workspaceID,
                        draft: merged,
                        stateVersion: capturedStateVersion,
                        reason: blocked.reason,
                        phase: .saved
                    )
                    return .failure(WorkspacePersistenceFailure(
                        category: .recoveryBackupBlocked,
                        domainDiagnostic: blocked.reason
                    ))
                }
                // Any other write failure (ENOSPC, EACCES, ...) is a failed save, not a success.
                return .failure(WorkspacePersistenceFailure(
                    category: .persistenceFailure,
                    domainDiagnostic: String(describing: failure.error)
                ))
            }

            if indexFieldsChanged, workspaceIndex(for: workspaceID) != nil {
                await rebuildAndSaveIndexAsync()
            }
            return .success(capturedStateVersion)
        } catch let failure as WorkspacePersistenceFailure {
            return .failure(failure)
        } catch {
            print("💾 Failed to serialize workspace: \(error)")
            return .failure(WorkspacePersistenceFailure(category: .persistenceFailure))
        }
    }

    private func scheduleSave(
        workspaceID: UUID, fileURL: URL, source: WorkspaceSaveSource,
        recaptureActivationGeneration: UInt64? = nil
    ) {
        guard workspace(withID: workspaceID)?.isEphemeral != true,
              !agentAdmissionRecoveryOwnsWorkspace(workspaceID)
        else { return }
        abandonAgentAdmissionRecoveryWorkingCommits(workspaceID: workspaceID)
        let taskID = UUID()
        let fence = currentOwnSaveFence(workspaceID: workspaceID)
        // Own saves of one workspace run in order, so each starts from the previous one's authority
        // outcome instead of racing it with a stale CAS baseline (e.g. the window-close capture
        // following a still-running tab-creation save).
        // An in-flight poll save of this workspace is a predecessor too.
        let predecessors = ownTrackedSaveTasks(workspaceID: workspaceID)
        let task = Task { @MainActor [weak self] in
            defer {
                self?.scheduledWorkspaceSaveTasks[workspaceID]?.removeValue(forKey: taskID)
                if self?.scheduledWorkspaceSaveTasks[workspaceID]?.isEmpty == true {
                    self?.scheduledWorkspaceSaveTasks.removeValue(forKey: workspaceID)
                }
            }
            for predecessor in predecessors {
                await predecessor.value
            }
            await self?.saveWorkspaceAsync(
                workspaceID: workspaceID,
                fileURL: fileURL,
                source: source,
                ownSaveFence: fence,
                recaptureActivationGeneration: recaptureActivationGeneration
            )
        }
        scheduledWorkspaceSaveTasks[workspaceID, default: [:]][taskID] = task
        #if DEBUG
            ownSaveDidRegisterHandlerForTesting?(workspaceID, predecessors.count)
        #endif
    }

    private struct DomainAuthoritySaveResult {
        let savedStateVersion: Int
        let fileURL: URL
        let outcome: DomainCommandOutcome
        let ownedPublicationGeneration: UInt64?
    }

    /// The name or visibility change an optimistic setter is saving. Another window's
    /// save can replace this window's copy while the save is suspended, or win the authority's
    /// revision check first; the save then applies the change again to that window's adopted save
    /// instead of saving the replacement as if it carried the change, or dropping it.
    struct WorkspaceSaveFieldIntent {
        /// Applies the change and returns true while the requesting setter still owns it and the
        /// workspace still accepts it. A rename requires a name observed or requested by this
        /// window's pending choices, so it cannot replace an unrelated peer rename.
        let apply: @MainActor (inout WorkspaceModel) -> Bool
    }

    /// Extra attempts a field save may spend applying its change again to another window's save,
    /// whether that save won the revision check or was reinstalled over the change in memory,
    /// before the failure is returned to the setter. Other saves get none.
    private static let fieldIntentRebaseLimit = 7

    /// The proposal may differ from the local model for an explicit direct save. Both it and
    /// the observed model must keep the revision under which the save began across suspensions.
    private struct DomainAuthoritySaveCapture {
        let localWorkspace: WorkspaceModel
        let stateVersion: Int
        let revisions: DomainRevisionState?
        let digest: String?
        let fileURL: URL
        let rootEditGeneration: UInt64
        let adoptionGeneration: UInt64
        let writeBaseline: FullDocumentWriteBaseline?
    }

    private func domainAuthoritySaveCaptureIsCurrent(_ capture: DomainAuthoritySaveCapture) -> Bool {
        let id = capture.localWorkspace.id
        return workspace(withID: id) == capture.localWorkspace
            && stateVersionByWorkspaceID[id, default: 0] == capture.stateVersion
            && domainWorkspaceRevisionsByID[id]?.workingRevision == capture.revisions?.workingRevision
            && domainWorkspaceDigestsByID[id] == capture.digest
            && rootEditGenerationByWorkspaceID[id, default: 0] == capture.rootEditGeneration
            && fullDocumentAdoptionGenerations[id, default: 0] == capture.adoptionGeneration
            && workspaceFileURL(for: capture.localWorkspace) == capture.fileURL
    }

    #if DEBUG
        /// Value-only conflict evidence: names of differing stored properties, never their contents.
        static func workspaceModelDiffLabelsForTesting(_ current: WorkspaceModel?, _ captured: WorkspaceModel) -> String {
            guard let current else { return "missing" }
            func differing(_ lhs: Any, _ rhs: Any) -> [(String, Any, Any)] {
                zip(Mirror(reflecting: lhs).children, Mirror(reflecting: rhs).children).compactMap { left, right in
                    String(reflecting: left.value) == String(reflecting: right.value)
                        ? nil : (left.label ?? "?", left.value, right.value)
                }
            }
            var labels: [String] = []
            for (label, left, right) in differing(current, captured) {
                if let leftTabs = left as? [ComposeTabState], let rightTabs = right as? [ComposeTabState],
                   leftTabs.count == rightTabs.count
                {
                    for (index, pair) in zip(leftTabs, rightTabs).enumerated() {
                        labels += differing(pair.0, pair.1).map { "\(label)[\(index)].\($0.0)" }
                    }
                } else {
                    labels.append(label)
                }
            }
            return labels.isEmpty ? "none" : labels.joined(separator: ",")
        }
    #endif

    private func invalidateWorkspaceLocationLabels(workspaceID: UUID, previousName: String, name: String) {
        if AgentMonitorLocationLabelFormatter.label(worktreeLabel: nil, workspaceName: previousName)
            != AgentMonitorLocationLabelFormatter.label(worktreeLabel: nil, workspaceName: name)
        {
            AgentSessionLinkLocationInvalidationSink.locationLabelsChanged(inWorkspace: workspaceID)
        }
    }

    private func publishRebasedWorkspace(_ workspace: WorkspaceModel) {
        guard let index = workspaceIndex(for: workspace.id), workspaces[index] != workspace else { return }
        let previousName = workspaces[index].name
        workspaces[index] = workspace
        invalidateWorkspaceLocationLabels(workspaceID: workspace.id, previousName: previousName, name: workspace.name)
    }

    private func retryStaleDomainAuthoritySave(
        proposal: WorkspaceModel,
        capture: DomainAuthoritySaveCapture,
        targetURL: URL,
        preserveDiskRepoPathsIfUnchangedSinceBaseline: Bool,
        source: WorkspaceSaveSource,
        remainingRetryCount: Int,
        creationOperationID: UUID?,
        issueClearance: DomainAuthorityIssueClearance,
        ownedPublicationGeneration: UInt64?,
        ownSaveFence: OwnSaveFence?,
        recaptureActivationGeneration: UInt64?,
        fieldIntent: WorkspaceSaveFieldIntent?,
        remainingFieldIntentRebases: Int
    ) async throws -> DomainAuthoritySaveResult {
        try Task.checkCancellation()
        #if DEBUG
            // Value-only conflict evidence: no document, path, prompt or selection contents.
            workspaceSaveConflictHandlerForTesting?([
                "workspace": String(proposal.id.uuidString.prefix(8)),
                "writerManager": String(instanceID.uuidString.prefix(8)),
                "writerWindow": domainWorkspaceAuthorityClient.map { String($0.windowID) } ?? "none",
                "source": source.description,
                "stateWriter": lastStateVersionWriterForTesting[proposal.id] ?? "none",
                "capturedState": String(capture.stateVersion),
                "currentState": String(stateVersionByWorkspaceID[proposal.id, default: 0]),
                "modelEqual": String(workspace(withID: proposal.id) == capture.localWorkspace),
                "modelDiff": Self.workspaceModelDiffLabelsForTesting(workspace(withID: proposal.id), capture.localWorkspace),
                "capturedWorking": capture.revisions.map { String($0.workingRevision) } ?? "none",
                "currentWorking": domainWorkspaceRevisionsByID[proposal.id].map { String($0.workingRevision) } ?? "none",
                "capturedSaved": capture.revisions.map { String($0.savedRevision) } ?? "none",
                "currentSaved": domainWorkspaceRevisionsByID[proposal.id].map { String($0.savedRevision) } ?? "none",
                "capturedAdoption": String(capture.adoptionGeneration),
                "currentAdoption": String(fullDocumentAdoptionGenerations[proposal.id, default: 0]),
                "capturedRoot": String(capture.rootEditGeneration),
                "currentRoot": String(rootEditGenerationByWorkspaceID[proposal.id, default: 0]),
                "remainingRetries": String(remainingRetryCount),
                "recaptureActivation": recaptureActivationGeneration.map(String.init) ?? "none",
                "currentActivation": String(rootActivationGeneration),
                "activeOwner": String(activeWorkspaceID == proposal.id),
                "switching": String(isSwitchingWorkspace),
                "refreshing": String(isRefreshing),
                "closing": String(isPreparingForWindowClose)
            ])
        #endif
        guard var current = workspace(withID: proposal.id) else { throw WorkspaceDirectWriteError.workspaceUnavailable }
        guard !current.isEphemeral else { throw WorkspaceDirectWriteError.ephemeralWorkspace }
        guard isOwnSaveFenceCurrent(ownSaveFence, workspaceID: proposal.id) else {
            throw WorkspacePersistenceFailure(category: .cancelled)
        }
        guard workspaceFileURL(for: current) == capture.fileURL,
              proposal == capture.localWorkspace,
              source != .duplicateCleanupCanonicalMerge,
              source != .duplicateCleanupRetireDuplicate,
              source != .consolidatedWorkspaceRestore
        else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }

        let currentGeneration = fullDocumentAdoptionGenerations[proposal.id, default: 0]
        if source == .agentSessionLifecycleAdmission, currentGeneration != capture.adoptionGeneration {
            // Only the initiating admission can carry its exact unpublished tab across a
            // peer adoption. An ordinary retry would otherwise save the peer projection and
            // report success without ever writing that tab.
            throw WorkspacePersistenceFailure(category: .workspaceChanged)
        }
        if currentGeneration != capture.adoptionGeneration,
           domainWorkspaceDigestsByID[proposal.id] == capture.digest,
           fieldIntent == nil || fullDocumentWriteBaseline(workspaceID: proposal.id) == nil
        {
            // Reinstalling the same canonical bytes can still discard a local proposal. It is
            // not the committed predecessor handoff for which this retry preserves descendants.
            // A field save applies its change to the reinstalled bytes below, so it continues.
            throw WorkspacePersistenceFailure(category: .workspaceChanged)
        }
        // A joined own publisher may have committed while the newer local model was captured.
        // Its accepted receipt preserves that model's ancestry within the same adoption. A
        // refreshed peer baseline alone cannot provide this evidence.
        let retainedWriteLineage = capture.writeBaseline != nil
            && currentGeneration == capture.adoptionGeneration
            && fullDocumentWriteBaseline(workspaceID: proposal.id)?.adoptionGeneration == capture.adoptionGeneration
        if !retainedWriteLineage,
           domainWorkspaceRevisionsByID[proposal.id]?.workingRevision != capture.revisions?.workingRevision
           || domainWorkspaceDigestsByID[proposal.id] != capture.digest
        {
            // A field save writes only its own field onto `current`, which may already carry this
            // window's other field replays made since adoption. It needs proof that `current`
            // descends from the adopted document, not that it equals it.
            let descendsFromAdoptedDocument = fieldIntent != nil
                && fullDocumentWriteBaseline(workspaceID: proposal.id) != nil
            if !descendsFromAdoptedDocument {
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                let digest = try DomainContentDigest.sha256(encoder.encode(current))
                guard digest == domainWorkspaceDigestsByID[proposal.id] else {
                    throw WorkspacePersistenceFailure(category: .workspaceChanged)
                }
            }
        }
        // A field save re-applies its change below, so once its ordinary retry is spent it may
        // keep rebasing on its own bounded allowance.
        var nextRetryCount = remainingRetryCount - 1
        var nextFieldIntentRebases = remainingFieldIntentRebases
        if remainingRetryCount <= 0 {
            guard fieldIntent != nil, remainingFieldIntentRebases > 0 else {
                throw WorkspacePersistenceFailure(category: .localSavePreparationRetryExhausted)
            }
            nextRetryCount = 0
            nextFieldIntentRebases -= 1
        }
        recordAgentAdmissionLocalRetry(
            workspaceID: proposal.id,
            capturedStateVersion: capture.stateVersion,
            latestStateVersion: stateVersionByWorkspaceID[proposal.id, default: 0],
            remainingRetryCount: remainingRetryCount,
            source: source
        )
        var retryPublicationGeneration = ownedPublicationGeneration
        if current == capture.localWorkspace,
           stateVersionByWorkspaceID[proposal.id, default: 0] != capture.stateVersion,
           let generation = try recaptureWorkspaceForSaveRetry(
               workspaceID: proposal.id, activationGeneration: recaptureActivationGeneration,
               fileURL: capture.fileURL, source: source
           )
        {
            // Do not stamp old stored bytes with a newer UI version and then reject the
            // deferred publication of the same edit. Already-mutated models retain their
            // existing stored authority; only an unmaterialized active UI edit is recaptured.
            guard let recaptured = workspace(withID: proposal.id) else { throw WorkspaceDirectWriteError.workspaceUnavailable }
            current = recaptured
            retryPublicationGeneration = generation
        }
        if let fieldIntent {
            // `current` may be another window's adopted save, which lacks this change. Apply it
            // on top so that window's edits survive too, and show it here: this window's own
            // committed save is not echoed back to it.
            try validateConsolidationLifecycle(proposal)
            guard fieldIntent.apply(&current) else {
                throw WorkspacePersistenceFailure(category: .cancelled)
            }
            publishRebasedWorkspace(current)
        }
        return try await persistWorkspaceThroughDomainAuthority(
            current,
            targetURL: targetURL,
            preserveDiskRepoPathsIfUnchangedSinceBaseline: preserveDiskRepoPathsIfUnchangedSinceBaseline,
            source: source,
            remainingRetryCount: nextRetryCount,
            creationOperationID: creationOperationID,
            issueClearance: issueClearance,
            ownedPublicationGeneration: retryPublicationGeneration,
            ownSaveFence: ownSaveFence,
            recaptureActivationGeneration: recaptureActivationGeneration,
            fieldIntent: fieldIntent,
            remainingFieldIntentRebases: nextFieldIntentRebases
        )
    }

    /// Waits, through the bridge's existing catalog refresh, until this window has adopted the save
    /// that won the revision check, then applies `fieldIntent` to that adopted copy and shows it.
    /// Returns nil when the change no longer applies or no adopted copy is writable after two
    /// refreshes; the caller then returns the conflict.
    private func workspaceRebasingFieldIntentAfterConflict(
        proposal: WorkspaceModel,
        fileURL: URL,
        fieldIntent: WorkspaceSaveFieldIntent,
        ownSaveFence: OwnSaveFence?
    ) async throws -> WorkspaceModel? {
        let workspaceID = proposal.id
        guard let refresh = domainCatalogRefreshAwaiter else { return nil }
        for _ in 0 ..< 2 {
            // Stop if the refresh did not complete for the current bridge run; adoption itself is
            // proven separately by the write baseline below.
            guard await refresh() else { return nil }
            try Task.checkCancellation()
            guard !isPreparingForWindowClose,
                  isOwnSaveFenceCurrent(ownSaveFence, workspaceID: workspaceID),
                  var current = workspace(withID: workspaceID), !current.isEphemeral,
                  workspaceFileURL(for: current) == fileURL
            else { return nil }
            guard fullDocumentWriteBaseline(workspaceID: workspaceID) != nil else { continue }
            guard !pendingConsolidatedRestoreIDs.contains(workspaceID),
                  current.consolidatedIntoWorkspaceID == proposal.consolidatedIntoWorkspaceID,
                  fieldIntent.apply(&current)
            else { return nil }
            publishRebasedWorkspace(current)
            return current
        }
        return nil
    }

    private func persistWorkspaceThroughDomainAuthority(
        _ workspace: WorkspaceModel,
        targetURL: URL,
        preserveDiskRepoPathsIfUnchangedSinceBaseline: Bool,
        source: WorkspaceSaveSource,
        remainingRetryCount: Int,
        creationOperationID: UUID? = nil,
        issueClearance: DomainAuthorityIssueClearance? = nil,
        ownedPublicationGeneration: UInt64? = nil,
        ownSaveFence: OwnSaveFence? = nil,
        recaptureActivationGeneration: UInt64? = nil,
        fieldIntent: WorkspaceSaveFieldIntent? = nil,
        remainingFieldIntentRebases: Int = 0
    ) async throws -> DomainAuthoritySaveResult {
        let issueClearance = issueClearance ?? DomainAuthorityIssueClearance(issueID: domainWorkspaceAuthorityIssue?.id)
        guard !workspace.isEphemeral else {
            throw WorkspaceDirectWriteError.ephemeralWorkspace
        }
        guard let domainWorkspaceAuthorityClient else {
            throw NSError(
                domain: "RepoPrompt.DomainWorkspaceAuthority",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Runtime workspace authority is unavailable"]
            )
        }
        try Task.checkCancellation()

        guard let localWorkspace = self.workspace(withID: workspace.id) else {
            throw WorkspaceDirectWriteError.workspaceUnavailable
        }
        guard catalogApplicationDepth == 0, !requiresFullCatalogReconciliation else {
            throw WorkspacePersistenceFailure(category: .workspaceChanged)
        }
        let writeBaseline = fullDocumentWriteBaseline(workspaceID: workspace.id)
        if domainWorkspaceRevisionsByID[workspace.id] != nil, writeBaseline == nil {
            requestFullDocumentAdoption(workspaceID: workspace.id)
            throw WorkspacePersistenceFailure(category: .workspaceChanged)
        }
        let capture = DomainAuthoritySaveCapture(
            localWorkspace: localWorkspace,
            stateVersion: stateVersionByWorkspaceID[workspace.id, default: 0],
            revisions: domainWorkspaceRevisionsByID[workspace.id],
            digest: domainWorkspaceDigestsByID[workspace.id],
            fileURL: workspaceFileURL(for: localWorkspace),
            rootEditGeneration: rootEditGenerationByWorkspaceID[workspace.id, default: 0],
            adoptionGeneration: fullDocumentAdoptionGenerations[workspace.id, default: 0],
            writeBaseline: writeBaseline
        )

        // An explicit save supersedes a queued presentation capture. Await cancellation so a
        // delayed working commit cannot land after the saved revision.
        if let pending = domainWorkingCommitTasks.removeValue(forKey: workspace.id) {
            pending.cancel()
            await pending.value
        }
        try Task.checkCancellation()
        guard domainAuthoritySaveCaptureIsCurrent(capture) else {
            return try await retryStaleDomainAuthoritySave(
                proposal: workspace, capture: capture, targetURL: targetURL,
                preserveDiskRepoPathsIfUnchangedSinceBaseline: preserveDiskRepoPathsIfUnchangedSinceBaseline,
                source: source, remainingRetryCount: remainingRetryCount,
                creationOperationID: creationOperationID, issueClearance: issueClearance,
                ownedPublicationGeneration: ownedPublicationGeneration, ownSaveFence: ownSaveFence,
                recaptureActivationGeneration: recaptureActivationGeneration, fieldIntent: fieldIntent,
                remainingFieldIntentRebases: remainingFieldIntentRebases
            )
        }

        let requiresExactSnapshotAttempt = source == .duplicateCleanupCanonicalMerge
            || source == .duplicateCleanupRetireDuplicate
            || source == .consolidatedWorkspaceRestore
        let staleCleanupAttemptError = NSError(
            domain: "WorkspaceDuplicateCleanup",
            code: 8,
            userInfo: [NSLocalizedDescriptionKey: "Workspace changed before the exact cleanup save could begin."]
        )
        if requiresExactSnapshotAttempt {
            // Feature-owned consolidation writes pin their exact model and CAS baseline before any
            // later suspension. Ordinary saves retain their predecessor payload and CAS flow.
            guard let current = self.workspace(withID: workspace.id),
                  current == workspace,
                  domainWorkspaceRevisionsByID[workspace.id]?.workingRevision != nil,
                  domainWorkspaceDigestsByID[workspace.id] != nil
            else {
                throw staleCleanupAttemptError
            }
        }
        let exactExpectedRevisionState = requiresExactSnapshotAttempt
            ? domainWorkspaceRevisionsByID[workspace.id]
            : nil
        let exactExpectedWorkspaceRevision = exactExpectedRevisionState?.workingRevision
        let exactExpectedContentDigest = requiresExactSnapshotAttempt
            ? domainWorkspaceDigestsByID[workspace.id]
            : nil

        let capturedStateVersion = capture.stateVersion
        let capturedRootEditGeneration = capture.rootEditGeneration
        let lastSyncedRepoPaths = lastSyncedRepoPathsByWorkspaceID[workspace.id]
        // Runtime working roots can intentionally differ from saved bytes after a
        // partial save. Root preservation follows observed authority, never stale disk.
        let canonicalRepoPaths = canonicalRootStateByWorkspaceID[workspace.id]?.repoPaths
        #if DEBUG
            workspaceSaveAttemptCountByWorkspaceIDForTesting[workspace.id, default: 0] += 1
        #endif

        let mergeResult: (workspace: WorkspaceModel, preservedDiskRepoPaths: Bool) = if requiresExactSnapshotAttempt,
                                                                                        !preserveDiskRepoPathsIfUnchangedSinceBaseline
        {
            (workspace, false)
        } else {
            // Preserve the ordinary merge/retry chronology. Only its root-source input
            // changes under runtime authority; legacy saves still read the saved file.
            await Task.detached(priority: .utility) {
                let diskWorkspace: WorkspaceModel? = if FileManager.default.fileExists(atPath: targetURL.path) {
                    try? Self.loadWorkspaceFromFile(at: targetURL, scheduleNormalizationWriteback: false)
                } else {
                    nil
                }
                var rootAuthorityWorkspace = diskWorkspace
                if let canonicalRepoPaths {
                    rootAuthorityWorkspace = workspace
                    rootAuthorityWorkspace?.repoPaths = canonicalRepoPaths
                }
                return Self.workspaceForSavePreservingDiskRepoPaths(
                    current: workspace,
                    diskWorkspace: rootAuthorityWorkspace,
                    lastSyncedRepoPaths: lastSyncedRepoPaths,
                    modificationDate: workspace.dateModified
                )
            }.value
        }
        let workspaceToSave = mergeResult.workspace
        guard let currentWorkspace = self.workspace(withID: workspaceToSave.id) else {
            throw WorkspaceDirectWriteError.workspaceUnavailable
        }
        guard !currentWorkspace.isEphemeral else {
            throw WorkspaceDirectWriteError.ephemeralWorkspace
        }

        // Encode/hash once off main. The existing post-preparation capture, lifecycle and own-save
        // fences below also cover this suspension; no prepared bytes authorize a later stale write.
        let preparedDocument = try await WorkspaceFileDecodeCache.shared.documentPreparation.document(for: workspaceToSave, fileURL: targetURL)
        #if DEBUG
            await workspaceSavePreparationDidFinishHandlerForTesting?(
                workspace.id,
                targetURL,
                remainingRetryCount
            )
        #endif
        try Task.checkCancellation()
        if !requiresExactSnapshotAttempt {
            try validateConsolidationLifecycle(workspaceToSave)
        }
        guard self.workspace(withID: workspace.id) != nil else {
            throw WorkspaceDirectWriteError.workspaceUnavailable
        }
        guard self.workspace(withID: workspace.id)?.isEphemeral != true else {
            throw WorkspaceDirectWriteError.ephemeralWorkspace
        }
        if requiresExactSnapshotAttempt {
            guard let current = self.workspace(withID: workspace.id), current == workspace else {
                throw staleCleanupAttemptError
            }
        }
        guard domainAuthoritySaveCaptureIsCurrent(capture) else {
            return try await retryStaleDomainAuthoritySave(
                proposal: workspace, capture: capture, targetURL: targetURL,
                preserveDiskRepoPathsIfUnchangedSinceBaseline: preserveDiskRepoPathsIfUnchangedSinceBaseline,
                source: source, remainingRetryCount: remainingRetryCount,
                creationOperationID: creationOperationID, issueClearance: issueClearance,
                ownedPublicationGeneration: ownedPublicationGeneration, ownSaveFence: ownSaveFence,
                recaptureActivationGeneration: recaptureActivationGeneration, fieldIntent: fieldIntent,
                remainingFieldIntentRebases: remainingFieldIntentRebases
            )
        }
        guard isOwnSaveFenceCurrent(ownSaveFence, workspaceID: workspace.id) else {
            throw WorkspacePersistenceFailure(category: .cancelled)
        }

        let outcome: DomainCommandOutcome
        var workingCommitted = false
        var pendingOperationIDs: [UUID] = []
        defer { pendingOperationIDs.forEach { pendingFullDocumentWrites.removeValue(forKey: $0) } }
        if requiresExactSnapshotAttempt {
            // Exact cleanup attempts established presence and pinned CAS above. Avoid the ordinary
            // create-or-save discovery suspension: a local edit could land during it, and a
            // concurrent deletion must conflict rather than recreate the retired record.
            guard let exactExpectedWorkspaceRevision,
                  let exactExpectedContentDigest
            else {
                throw staleCleanupAttemptError
            }
            guard let writeBaseline = capture.writeBaseline else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }
            let operationIDs = DomainWorkspaceSaveOperationIDs()
            pendingOperationIDs = [operationIDs.working, operationIDs.saved]
            try registerPendingFullDocumentWrite(
                workspaceToSave,
                baseline: writeBaseline,
                operationIDs: pendingOperationIDs,
                permitsLocalDescendants: workspaceToSave == capture.localWorkspace,
                preparedDigest: preparedDocument.contentDigest
            )
            let phasedOutcome = try await domainWorkspaceAuthorityClient.saveFailClosed(
                preparedDocument,
                expectedWorkspaceRevision: exactExpectedWorkspaceRevision,
                expectedContentDigest: exactExpectedContentDigest,
                operationIDs: operationIDs
            )
            if let working = phasedOutcome.working {
                applyDomainAuthorityOutcome(working, workspaceID: workspaceToSave.id, issueClearance: issueClearance)
            }
            if let saved = phasedOutcome.saved {
                applyDomainAuthorityOutcome(saved, workspaceID: workspaceToSave.id, issueClearance: issueClearance)
            }
            guard let finalOutcome = phasedOutcome.finalOutcome else {
                throw NSError(
                    domain: "RepoPrompt.DomainWorkspaceAuthority",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "Fail-closed save produced no persistence outcome."]
                )
            }
            outcome = finalOutcome
            workingCommitted = phasedOutcome.workingCommitted
                || (phasedOutcome.working == nil && exactExpectedRevisionState?.dirtyRevision != nil)
        } else {
            let existing = await domainWorkspaceAuthorityClient.canonicalWorkspaceSnapshot(workspaceToSave.id)
            #if DEBUG
                await workspaceSaveAfterAuthoritySnapshotHandlerForTesting?(workspaceToSave.id)
            #endif
            try Task.checkCancellation()
            guard self.workspace(withID: workspaceToSave.id) != nil else {
                throw WorkspaceDirectWriteError.workspaceUnavailable
            }
            guard self.workspace(withID: workspaceToSave.id)?.isEphemeral != true else {
                throw WorkspaceDirectWriteError.ephemeralWorkspace
            }
            try validateConsolidationLifecycle(workspaceToSave)
            guard domainAuthoritySaveCaptureIsCurrent(capture) else {
                return try await retryStaleDomainAuthoritySave(
                    proposal: workspace, capture: capture, targetURL: targetURL,
                    preserveDiskRepoPathsIfUnchangedSinceBaseline: preserveDiskRepoPathsIfUnchangedSinceBaseline,
                    source: source, remainingRetryCount: remainingRetryCount,
                    creationOperationID: creationOperationID, issueClearance: issueClearance,
                    ownedPublicationGeneration: ownedPublicationGeneration, ownSaveFence: ownSaveFence,
                    recaptureActivationGeneration: recaptureActivationGeneration, fieldIntent: fieldIntent,
                    remainingFieldIntentRebases: remainingFieldIntentRebases
                )
            }
            // Last point before this save writes to the authority. A superseded own save bails
            // here; past this point it is never interrupted by its superseding owner.
            guard isOwnSaveFenceCurrent(ownSaveFence, workspaceID: workspaceToSave.id) else {
                throw WorkspacePersistenceFailure(category: .cancelled)
            }
            if let fieldIntent {
                var validated = workspaceToSave
                guard fieldIntent.apply(&validated), validated == workspaceToSave else {
                    throw WorkspacePersistenceFailure(category: .cancelled)
                }
            }
            if let existing {
                // A manager without an accepted authority baseline may save only when its
                // observed local model is exactly the canonical model it just read. Otherwise
                // adopting this revision would rebase an unproven old payload onto newer data.
                if capture.revisions == nil || capture.digest == nil {
                    let canonical = try Self.decodeDomainWorkspaceProjection(
                        documentBytes: existing.document.documentBytes,
                        fileURL: existing.document.fileURL
                    )
                    guard canonical == capture.localWorkspace else {
                        throw WorkspacePersistenceFailure(category: .workspaceChanged)
                    }
                }
                if capture.writeBaseline == nil {
                    applyDomainAuthorityBaseline(
                        workspaceID: workspaceToSave.id,
                        revisions: existing.revisions,
                        digest: existing.document.contentDigest,
                        health: existing.health,
                        catalogRevision: domainWorkspaceCatalogRevision
                    )
                    adoptFullDocumentBaseline(
                        workspaceID: workspaceToSave.id,
                        revisions: existing.revisions,
                        digest: existing.document.contentDigest,
                        fileURL: existing.document.fileURL
                    )
                }
                guard let writeBaseline = fullDocumentWriteBaseline(workspaceID: workspaceToSave.id) else {
                    throw WorkspacePersistenceFailure(category: .workspaceChanged)
                }
                let operationIDs = DomainWorkspaceSaveOperationIDs()
                pendingOperationIDs = [operationIDs.working, operationIDs.saved]
                try registerPendingFullDocumentWrite(
                    workspaceToSave,
                    baseline: writeBaseline,
                    operationIDs: pendingOperationIDs,
                    permitsLocalDescendants: workspaceToSave == capture.localWorkspace,
                    preparedDigest: preparedDocument.contentDigest
                )
                let phased = try await domainWorkspaceAuthorityClient.saveFailClosed(
                    preparedDocument,
                    expectedWorkspaceRevision: writeBaseline.workingRevision,
                    expectedContentDigest: writeBaseline.contentDigest,
                    operationIDs: operationIDs
                )
                // If the save phase is interrupted after this commit, these bytes are this
                // window's own unsaved working state and admission may finish persisting them.
                if let working = phased.working {
                    applyDomainAuthorityOutcome(working, workspaceID: workspaceToSave.id, issueClearance: issueClearance)
                    recordOwnWorkingCommit(
                        working,
                        workspaceID: workspaceToSave.id,
                        publicationGeneration: ownedPublicationGeneration
                    )
                }
                guard let finalOutcome = phased.finalOutcome else {
                    throw WorkspacePersistenceFailure(category: .persistenceFailure)
                }
                outcome = finalOutcome
                workingCommitted = phased.workingCommitted
                    || (phased.working == nil && (capture.revisions ?? existing.revisions).dirtyRevision != nil)
            } else if source == .createWorkspace {
                // Only the explicit new-workspace path may create an authority record. Every
                // ordinary save must fail closed when its UUID is absent; otherwise a stale save
                // that resumes after confirmed deletion would recreate the tombstoned identity.
                outcome = try await domainWorkspaceAuthorityClient.create(
                    workspaceToSave,
                    fileURL: targetURL,
                    operationID: creationOperationID ?? UUID()
                )
            } else {
                throw WorkspaceDirectWriteError.workspaceUnavailable
            }
        }
        if !requiresExactSnapshotAttempt {
            applyDomainAuthorityOutcome(outcome, workspaceID: workspaceToSave.id, issueClearance: issueClearance)
        }
        if source == .createWorkspace, Self.isSuccessfulDomainOutcome(outcome),
           capture.localWorkspace == workspaceToSave,
           fullDocumentAdoptionGenerations[workspaceToSave.id, default: 0] == capture.adoptionGeneration,
           let revisions = outcome.workspace?.revisions ?? outcome.after,
           let digest = outcome.workspace?.document.contentDigest ?? outcome.resultingDigest,
           digest == preparedDocument.contentDigest
        {
            // Explicit creation owns the first full document. No existing record's CAS is borrowed.
            adoptFullDocumentBaseline(workspaceID: workspaceToSave.id, revisions: revisions, digest: digest, fileURL: targetURL)
        }
        updateRecoveryBackupBlock(
            after: outcome,
            workspaceID: workspaceToSave.id,
            draft: capture.localWorkspace,
            stateVersion: capturedStateVersion,
            committedPhase: .saved
        )
        guard Self.isSuccessfulDomainOutcome(outcome) else {
            await refreshCanonicalRootState(workspaceID: workspaceToSave.id)
            let failure = DomainWorkspaceAuthorityOperationError(
                outcome: outcome,
                workingCommitted: workingCommitted
            )
            // Another window's save won the revision check. A field save rebases onto that save,
            // once this window has adopted it, instead of dropping the change.
            guard let fieldIntent, remainingFieldIntentRebases > 0, !requiresExactSnapshotAttempt,
                  outcome.errorCode == .stateConflict, outcome.diagnostic == "workspace_revision_mismatch"
            else { throw failure }
            pendingOperationIDs.forEach { pendingFullDocumentWrites.removeValue(forKey: $0) }
            pendingOperationIDs = []
            do {
                guard let rebased = try await workspaceRebasingFieldIntentAfterConflict(
                    proposal: workspaceToSave, fileURL: targetURL,
                    fieldIntent: fieldIntent, ownSaveFence: ownSaveFence
                ) else { throw failure }
                return try await persistWorkspaceThroughDomainAuthority(
                    rebased,
                    targetURL: targetURL,
                    preserveDiskRepoPathsIfUnchangedSinceBaseline: preserveDiskRepoPathsIfUnchangedSinceBaseline,
                    source: source,
                    remainingRetryCount: 1,
                    issueClearance: issueClearance,
                    ownedPublicationGeneration: ownedPublicationGeneration,
                    ownSaveFence: ownSaveFence,
                    recaptureActivationGeneration: recaptureActivationGeneration,
                    fieldIntent: fieldIntent,
                    remainingFieldIntentRebases: remainingFieldIntentRebases - 1
                )
            } catch let later as DomainWorkspaceAuthorityOperationError where workingCommitted {
                throw DomainWorkspaceAuthorityOperationError(outcome: later.outcome, workingCommitted: true)
            } catch where workingCommitted {
                // A local refusal after the working phase must not hide that it committed.
                throw failure
            }
        }

        if let index = workspaceIndex(for: workspaceToSave.id),
           workspaces[index] == capture.localWorkspace,
           stateVersionByWorkspaceID[workspaceToSave.id, default: 0] == capturedStateVersion
        {
            var published = workspaces[index]
            published.name = workspaceToSave.name
            published.customStoragePath = workspaceToSave.customStoragePath
            published.isSystemWorkspace = workspaceToSave.isSystemWorkspace
            published.isHiddenInMenus = workspaceToSave.isHiddenInMenus
            if fieldIntent != nil {
                published.dateModified = workspaceToSave.dateModified
            }
            if mergeResult.preservedDiskRepoPaths,
               rootEditGenerationByWorkspaceID[workspace.id, default: 0] == capturedRootEditGeneration
            {
                published.repoPaths = workspaceToSave.repoPaths
            }
            if published != workspaces[index] {
                let previousName = workspaces[index].name
                workspaces[index] = published
                if source == .renameWorkspace {
                    invalidateWorkspaceLocationLabels(workspaceID: workspaceToSave.id, previousName: previousName, name: published.name)
                }
            }
        }
        acknowledgePendingFullDocumentWrite(outcome, workspaceID: workspaceToSave.id)
        WorkspaceFileDecodeCache.shared.invalidate(url: targetURL)
        await refreshCanonicalRootState(workspaceID: workspaceToSave.id)
        workspaceSaveTracer.event(
            "workspaceSave.domain.committed",
            metadata: workspaceSaveMetadata(for: workspaceToSave, source: source),
            url: targetURL
        )
        return DomainAuthoritySaveResult(
            savedStateVersion: capturedStateVersion,
            fileURL: targetURL,
            outcome: outcome,
            ownedPublicationGeneration: ownedPublicationGeneration
        )
    }

    /// Explicit root intent pins bytes and CAS together. It never uses ordinary disk-root merge
    /// or durable replay, and never borrows the cleanup feature's errors or validation policy.
    private func persistRootEditThroughDomainAuthority(
        _ context: RootEditSaveContext,
        source: WorkspaceSaveSource,
        remainingRetryCount: Int = 1
    ) async throws -> (savedStateVersion: Int?, fileURL: URL) {
        guard let client = domainWorkspaceAuthorityClient else { throw rootFailure(.workspaceUnavailable) }
        try Task.checkCancellation()
        guard rootEditIsCurrent(context) else { throw rootFailure(workspace(withID: context.workspaceID) == nil ? .workspaceUnavailable : .staleInvocation) }
        if let pending = domainWorkingCommitTasks.removeValue(forKey: context.workspaceID) {
            pending.cancel()
            await pending.value
            try Task.checkCancellation()
            guard rootEditIsCurrent(context) else { throw rootFailure(workspace(withID: context.workspaceID) == nil ? .workspaceUnavailable : .staleInvocation) }
        }
        guard let snapshot = await client.canonicalWorkspaceSnapshot(context.workspaceID) else { throw rootFailure(.workspaceUnavailable) }
        try Task.checkCancellation()
        guard rootEditIsCurrent(context) else { throw rootFailure(.staleInvocation) }
        guard !isOlderDomainRevision(snapshot.revisions, workspaceID: context.workspaceID) else {
            guard remainingRetryCount > 0 else { throw rootFailure(.rootsChanging) }
            return try await persistRootEditThroughDomainAuthority(context, source: source, remainingRetryCount: remainingRetryCount - 1)
        }
        let canonical = try Self.decodeDomainWorkspaceProjection(documentBytes: snapshot.document.documentBytes, fileURL: snapshot.document.fileURL)
        let rootWriteBaseline = fullDocumentWriteBaseline(workspaceID: context.workspaceID).flatMap { baseline in
            baseline.workingRevision == snapshot.revisions.workingRevision && baseline.contentDigest == snapshot.document.contentDigest ? baseline : nil
        }
        applyDomainAuthorityBaseline(workspaceID: context.workspaceID, revisions: snapshot.revisions, digest: snapshot.document.contentDigest, health: snapshot.health, catalogRevision: domainWorkspaceCatalogRevision)
        observeCanonicalRoots(canonical, revisions: snapshot.revisions)
        guard rootEditIsCurrent(context), let current = workspace(withID: context.workspaceID) else { throw rootFailure(.staleInvocation) }
        guard !current.isEphemeral else { throw WorkspaceDirectWriteError.ephemeralWorkspace }
        // This action owns roots and its modification date, not unprojected canonical
        // prompt/tab fields or unrelated local edits still owned by ordinary saves.
        var prepared = canonical
        prepared.repoPaths = context.proposedPaths
        prepared.dateModified = current.dateModified
        let revision = snapshot.revisions
        let digest = snapshot.document.contentDigest
        let targetURL = snapshot.document.fileURL
        let version = stateVersionByWorkspaceID[context.workspaceID, default: 0]
        #if DEBUG
            workspaceSaveAttemptCountByWorkspaceIDForTesting[context.workspaceID, default: 0] += 1
            await workspaceSavePreparationDidFinishHandlerForTesting?(context.workspaceID, targetURL, remainingRetryCount)
        #endif
        try Task.checkCancellation()
        guard rootEditIsCurrent(context) else { throw rootFailure(workspace(withID: context.workspaceID) == nil ? .workspaceUnavailable : .staleInvocation) }
        guard workspace(withID: context.workspaceID) == current,
              stateVersionByWorkspaceID[context.workspaceID, default: 0] == version,
              domainWorkspaceRevisionsByID[context.workspaceID] == revision,
              domainWorkspaceDigestsByID[context.workspaceID] == digest
        else {
            guard remainingRetryCount > 0 else { throw rootFailure(.rootsChanging) }
            return try await persistRootEditThroughDomainAuthority(context, source: source, remainingRetryCount: remainingRetryCount - 1)
        }
        try validateConsolidationLifecycle(prepared)
        let operationIDs = DomainWorkspaceSaveOperationIDs()
        if let rootWriteBaseline {
            // A root patch may advance already-adopted whole-model ancestry while retaining a
            // legitimate local draft. A fresh but unadopted peer snapshot cannot receive credit.
            try registerPendingFullDocumentWrite(prepared, baseline: rootWriteBaseline, operationIDs: [operationIDs.working, operationIDs.saved], permitsLocalDescendants: true)
        }
        defer {
            pendingFullDocumentWrites.removeValue(forKey: operationIDs.working)
            pendingFullDocumentWrites.removeValue(forKey: operationIDs.saved)
        }
        let phased = try await client.saveFailClosed(
            prepared,
            fileURL: targetURL,
            expectedWorkspaceRevision: revision.workingRevision,
            expectedContentDigest: digest,
            operationIDs: operationIDs
        )
        let issueClearance = DomainAuthorityIssueClearance(issueID: context.issueIDAtStart)
        if let working = phased.working {
            applyDomainAuthorityOutcome(working, workspaceID: context.workspaceID, issueClearance: issueClearance)
        }
        if let saved = phased.saved {
            applyDomainAuthorityOutcome(saved, workspaceID: context.workspaceID, issueClearance: issueClearance)
        }
        guard let outcome = phased.finalOutcome else { throw rootFailure(.workspaceUnavailable) }
        guard Self.isSuccessfulDomainOutcome(outcome) else {
            throw DomainWorkspaceAuthorityOperationError(
                outcome: outcome,
                workingCommitted: phased.workingCommitted || (phased.working == nil && revision.dirtyRevision != nil)
            )
        }
        // The caller resolves canonical roots even on cancellation/failure. Never publish the
        // captured proposal or its baseline here after an inter-actor command suspension.
        WorkspaceFileDecodeCache.shared.invalidate(url: targetURL)
        workspaceSaveTracer.event("workspaceSave.domain.committed", metadata: workspaceSaveMetadata(for: prepared, source: source), url: targetURL)
        // Only a fully represented local model can acknowledge its whole-state version.
        return (savedStateVersion: prepared == current ? version : nil, fileURL: targetURL)
    }

    // File I/O queue removed - now using async/await for non-blocking operations

    /// Persists a workspace to disk and returns the final file URL.
    /// Async version for non-blocking disk I/O using shared disk writer
    ///
    /// - Throws: `JSONEncoder` / `FileManager` errors.
    /// Async version for non-blocking disk I/O using shared disk writer
    func saveWorkspaceToFileAsync(
        _ workspace: WorkspaceModel,
        preserveDiskRepoPathsIfUnchangedSinceBaseline: Bool = true,
        source: WorkspaceSaveSource = .directUnknown,
        rootEditContext: RootEditSaveContext? = nil,
        fieldIntent: WorkspaceSaveFieldIntent? = nil
    ) async throws -> URL {
        let targetURL = workspaceFileURL(for: workspace)
        guard !workspace.isEphemeral else { throw WorkspaceDirectWriteError.ephemeralWorkspace }
        guard !agentAdmissionRecoveryOwnsWorkspace(workspace.id) else {
            throw WorkspacePersistenceFailure(category: .durabilityUncertain)
        }
        if domainWorkspaceAuthorityClient != nil {
            if let rootEditContext {
                let result = try await persistRootEditThroughDomainAuthority(rootEditContext, source: source)
                if let savedVersion = result.savedStateVersion {
                    lastSavedVersionByWorkspaceID[workspace.id] = max(lastSavedVersionByWorkspaceID[workspace.id, default: -1], savedVersion)
                }
                return result.fileURL
            }
            let result = try await persistWorkspaceThroughDomainAuthority(
                workspace,
                targetURL: targetURL,
                preserveDiskRepoPathsIfUnchangedSinceBaseline: preserveDiskRepoPathsIfUnchangedSinceBaseline,
                source: source,
                remainingRetryCount: 1,
                fieldIntent: fieldIntent,
                remainingFieldIntentRebases: fieldIntent == nil ? 0 : Self.fieldIntentRebaseLimit
            )
            lastSavedVersionByWorkspaceID[workspace.id] = result.savedStateVersion
            return result.fileURL
        }
        let capturedStateVersion = stateVersionByWorkspaceID[workspace.id, default: 0]
        await workspaceDiskWriter.flush(url: targetURL)
        if let rootEditContext {
            try Task.checkCancellation()
            guard rootEditIsCurrent(rootEditContext) else { throw rootFailure(.staleInvocation) }
        }

        var workspaceToSave = workspace
        if preserveDiskRepoPathsIfUnchangedSinceBaseline,
           FileManager.default.fileExists(atPath: targetURL.path)
        {
            let diskWorkspace = try? Self.loadWorkspaceFromFile(at: targetURL, scheduleNormalizationWriteback: false)
            let mergeResult = Self.workspaceForSavePreservingDiskRepoPaths(
                current: workspace,
                diskWorkspace: diskWorkspace,
                lastSyncedRepoPaths: lastSyncedRepoPathsByWorkspaceID[workspace.id],
                modificationDate: workspace.dateModified
            )
            workspaceToSave = mergeResult.workspace
            if mergeResult.preservedDiskRepoPaths,
               let index = workspaceIndex(for: workspace.id),
               !hasLocalRepoPathEdit(for: workspaces[index])
            {
                workspaces[index].repoPaths = workspaceToSave.repoPaths
            }
        }

        let latestStateVersion = stateVersionByWorkspaceID[workspace.id, default: 0]
        if latestStateVersion != capturedStateVersion,
           let index = workspaceIndex(for: workspace.id)
        {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSave.direct.stalePayload.retry",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "capturedVersion": "\(capturedStateVersion)",
                        "latestVersion": "\(latestStateVersion)"
                    ]
                )
            #endif
            return try await saveWorkspaceToFileAsync(workspaces[index], preserveDiskRepoPathsIfUnchangedSinceBaseline: preserveDiskRepoPathsIfUnchangedSinceBaseline, source: source, rootEditContext: rootEditContext)
        }

        let changesConsolidationLifecycle = source == .duplicateCleanupCanonicalMerge
            || source == .duplicateCleanupRetireDuplicate
            || source == .consolidatedWorkspaceRestore
        if !changesConsolidationLifecycle {
            try validateConsolidationLifecycle(workspaceToSave)
        }

        let metadata = workspaceSaveMetadata(for: workspaceToSave, source: source)
        workspaceSaveTracer.event("workspaceSave.direct.enqueue", metadata: metadata, url: targetURL)
        let finalURL = try await saveWorkspaceToFileAsync(workspaceToSave, baseRoot: currentBaseRoot, metadata: metadata)
        if let rootEditContext, !rootEditIsCurrent(rootEditContext) {
            throw rootFailure(.staleInvocation)
        }
        recordRepoPathBaseline(for: workspaceToSave)
        return finalURL
    }

    func saveWorkspaceToFileAsync(
        _ workspace: WorkspaceModel,
        baseRoot: URL,
        metadata: WorkspaceSavePayloadMetadata? = nil
    ) async throws -> URL {
        let finalURL = workspaceFileURL(for: workspace, baseRoot: baseRoot)
        guard !workspace.isEphemeral else { throw WorkspaceDirectWriteError.ephemeralWorkspace }
        guard domainWorkspaceAuthorityClient == nil else {
            workspaceSaveTracer.event(
                "workspaceSave.direct.denied",
                metadata: metadata ?? workspaceSaveMetadata(for: workspace, source: .directUnknown),
                url: finalURL,
                extra: ["reason": "domain_authority_required"]
            )
            throw WorkspaceDirectWriteError.domainAuthorityRequired
        }

        // Encode JSON only after the authority check so a denied writer has no side effects.
        let encoded = try JSONEncoder().encode(workspace)
        _ = try ensureWorkspaceDirectoryExists(for: workspace, baseRoot: baseRoot)

        // Enqueue write to shared disk writer for serialization; the receipt carries a refusal to
        // discard an unreadable original without a recovery backup back to this caller (#335).
        WorkspaceFileDecodeCache.shared.invalidate(url: finalURL)
        let receipt = await workspaceDiskWriter.enqueueWorkspaceAwaitingReceipt(
            data: encoded,
            url: finalURL,
            metadata: metadata
        )
        if case let .failed(failure) = receipt {
            if let blocked = failure.error as? WorkspaceRecoveryBackupBlockedError {
                recordRecoveryBackupBlock(
                    workspaceID: workspace.id,
                    draft: workspace,
                    stateVersion: stateVersionByWorkspaceID[workspace.id, default: 0],
                    reason: blocked.reason,
                    phase: .saved
                )
                throw blocked
            }
            throw failure.error
        }

        return finalURL
    }

    /// Synchronous workspace write used by focused tests and direct save paths.
    func saveWorkspaceToFile(_ workspace: WorkspaceModel, source: WorkspaceSaveSource = .directUnknown) throws -> URL {
        let finalURL = workspaceFileURL(for: workspace)
        guard !workspace.isEphemeral else { throw WorkspaceDirectWriteError.ephemeralWorkspace }
        guard domainWorkspaceAuthorityClient == nil else {
            throw NSError(
                domain: "RepoPrompt.DomainWorkspaceAuthority",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Synchronous workspace writes are disabled for runtime-owned managers"]
            )
        }
        // Encode JSON and prepare file path
        let encoded = try JSONEncoder().encode(workspace)
        _ = try ensureWorkspaceDirectoryExists(for: workspace)
        let metadata = workspaceSaveMetadata(for: workspace, source: source)

        // Write synchronously for direct save paths. The replacement refuses to discard an
        // unreadable original that has no verified recovery backup (#335).
        WorkspaceFileDecodeCache.shared.invalidate(url: finalURL)
        workspaceSaveTracer.event("workspaceSave.syncWrite.begin", metadata: metadata, url: finalURL)
        do {
            try WorkspaceUnreadableDocumentBackup.replaceDocument(encoded, at: finalURL)
            workspaceSaveTracer.event("workspaceSave.syncWrite.success", metadata: metadata, url: finalURL)
        } catch {
            workspaceSaveTracer.event("workspaceSave.syncWrite.failure", metadata: metadata, url: finalURL, extra: ["error": error.localizedDescription])
            throw error
        }

        return finalURL
    }

    /// The recovery-backup refusal carried by a disk-writer receipt, if that is why it failed.
    /// Other write failures keep their existing handling.
    nonisolated static func recoveryBackupBlock(in receipt: WorkspaceDiskWriteOutcome) -> WorkspaceRecoveryBackupBlockedError? {
        guard case let .failed(failure) = receipt else { return nil }
        return failure.error as? WorkspaceRecoveryBackupBlockedError
    }

    /// True when this build cannot represent every compose tab in `documentBytes`, or cannot
    /// decode the document at all. Used by the recovery-backup guard (#335); not main-actor bound.
    nonisolated static func workspaceDocumentDecodesLossily(documentBytes: Data) -> Bool {
        guard let decoded = try? WorkspaceFileDecodeCache.decodeWorkspace(documentBytes: documentBytes) else {
            return true
        }
        return decoded.workspace.composeTabsDecodeWasLossy
    }

    nonisolated static func decodeDomainWorkspaceProjection(
        documentBytes: Data,
        fileURL: URL,
        preserveUnreadableDocument: Bool = true
    ) throws -> WorkspaceModel {
        #if DEBUG
            let workspace = try WorkspaceProjectionDecodeDiagnostics.measure(inputBytes: documentBytes.count) {
                try WorkspaceFileDecodeCache.decodeWorkspace(documentBytes: documentBytes).workspace
            }
        #else
            let workspace = try WorkspaceFileDecodeCache.decodeWorkspace(documentBytes: documentBytes).workspace
        #endif
        // The domain authority re-writes this document from the projected value, so the original
        // bytes must be preserved here, before any projection consumer can commit a lossy copy.
        if preserveUnreadableDocument {
            WorkspaceUnreadableDocumentBackup.preserveIfNeeded(
                documentBytes: documentBytes,
                documentURL: fileURL,
                droppedComposeTabCount: workspace.composeTabsDroppedDuringDecode
            )
        }
        return workspace
    }

    nonisolated static func loadWorkspaceFromFileResult(
        at fileURL: URL,
        scheduleNormalizationWriteback: Bool,
        workspaceDiskWriter: WorkspaceDiskWriter<WorkspaceAppDiskWritePolicy> = WorkspaceDiskWriterComposition.processWriter
    ) throws -> WorkspaceFileLoadResult {
        try AppProfileLocations.current.validateMetadataFile(fileURL)
        let cachedResult = try WorkspaceFileDecodeCache.shared.loadWorkspace(at: fileURL)
        if let customRoot = cachedResult.workspace.customStoragePath {
            try AppProfileLocations.current.validateCustomWorkspaceDirectory(customRoot)
        }
        let normalizationSaveTask: Task<Void, Never>?
        // A lossy decode never writes itself back on its own: the normalized value would replace
        // tabs this build could not read. The original bytes were preserved at decode time, and
        // an explicit user save remains possible.
        if scheduleNormalizationWriteback,
           !cachedResult.workspace.isEphemeral,
           !cachedResult.workspace.composeTabsDecodeWasLossy,
           cachedResult.normalizationRequiresSave,
           WorkspaceFileDecodeCache.shared.claimNormalizationSave(for: cachedResult.cacheKey)
        {
            let workspaceToSave = cachedResult.workspace
            let saveURL = URL(fileURLWithPath: cachedResult.cacheKey.standardizedPath)
            let cacheKey = cachedResult.cacheKey
            normalizationSaveTask = Task.detached(priority: .utility) {
                do {
                    guard WorkspaceFileDecodeCache.shared.isNormalizationSaveClaimed(for: cacheKey),
                          let currentKey = try? WorkspaceFileDecodeCache.shared.metadataKey(for: saveURL),
                          currentKey == cacheKey
                    else {
                        WorkspaceFileDecodeCache.shared.finishNormalizationSave(for: cacheKey)
                        return
                    }
                    let encoded = try JSONEncoder().encode(workspaceToSave)
                    let metadata = WorkspaceManagerViewModel.metadata(for: workspaceToSave, source: .normalizationWriteback)
                    _ = await workspaceDiskWriter.writeNormalizationIfUnchanged(
                        data: encoded,
                        url: saveURL,
                        expectedFileSize: cacheKey.fileSize,
                        expectedModificationDate: cacheKey.modificationDate,
                        metadata: metadata
                    )
                } catch {
                    print("💾 Failed to persist normalized workspace \(saveURL.lastPathComponent): \(error)")
                }
                WorkspaceFileDecodeCache.shared.finishNormalizationSave(for: cacheKey)
            }
        } else {
            normalizationSaveTask = nil
        }

        return WorkspaceFileLoadResult(
            workspace: cachedResult.workspace,
            cacheHit: cachedResult.cacheHit,
            composeTabsNormalized: cachedResult.composeTabsNormalized,
            normalizationSaveTask: normalizationSaveTask
        )
    }

    nonisolated static func loadPersistedWorkspaceFromFileResult(
        at fileURL: URL,
        scheduleNormalizationWriteback: Bool,
        workspaceDiskWriter: WorkspaceDiskWriter<WorkspaceAppDiskWritePolicy> = WorkspaceDiskWriterComposition.processWriter
    ) throws -> WorkspaceFileLoadResult? {
        let result = try loadWorkspaceFromFileResult(
            at: fileURL,
            scheduleNormalizationWriteback: scheduleNormalizationWriteback,
            workspaceDiskWriter: workspaceDiskWriter
        )
        return result.workspace.isEphemeral ? nil : result
    }

    nonisolated static func loadPersistedWorkspaceFromFile(
        at fileURL: URL,
        scheduleNormalizationWriteback: Bool,
        workspaceDiskWriter: WorkspaceDiskWriter<WorkspaceAppDiskWritePolicy> = WorkspaceDiskWriterComposition.processWriter
    ) throws -> WorkspaceModel? {
        try loadPersistedWorkspaceFromFileResult(
            at: fileURL,
            scheduleNormalizationWriteback: scheduleNormalizationWriteback,
            workspaceDiskWriter: workspaceDiskWriter
        )?.workspace
    }

    nonisolated static func loadWorkspaceFromFile(
        at fileURL: URL,
        scheduleNormalizationWriteback: Bool,
        workspaceDiskWriter: WorkspaceDiskWriter<WorkspaceAppDiskWritePolicy> = WorkspaceDiskWriterComposition.processWriter
    ) throws -> WorkspaceModel {
        try loadWorkspaceFromFileResult(
            at: fileURL,
            scheduleNormalizationWriteback: scheduleNormalizationWriteback,
            workspaceDiskWriter: workspaceDiskWriter
        ).workspace
    }

    nonisolated static func loadWorkspaceFromFileAsync(
        at fileURL: URL,
        scheduleNormalizationWriteback: Bool,
        workspaceDiskWriter: WorkspaceDiskWriter<WorkspaceAppDiskWritePolicy> = WorkspaceDiskWriterComposition.processWriter
    ) async throws -> WorkspaceModel {
        try await Task.detached(priority: .utility) {
            try Self.loadWorkspaceFromFile(
                at: fileURL,
                scheduleNormalizationWriteback: scheduleNormalizationWriteback,
                workspaceDiskWriter: workspaceDiskWriter
            )
        }.value
    }

    /// Async version for directory creation with race condition handling
    func ensureWorkspaceDirectoryExists(for workspace: WorkspaceModel) throws -> URL {
        try ensureWorkspaceDirectoryExists(for: workspace, baseRoot: currentBaseRoot)
    }

    nonisolated func ensureWorkspaceDirectoryExists(for workspace: WorkspaceModel, baseRoot: URL) throws -> URL {
        let dir = workspaceDirectory(for: workspace, baseRoot: baseRoot)
        try AppProfileLocations.current.validateMetadataFile(dir)
        let chats = chatsFolder(for: workspace, baseRoot: baseRoot)
        let fm = FileManager.default

        // Create the main directory if missing
        if !fm.fileExists(atPath: dir.path) {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch CocoaError.fileWriteFileExists {
                // Directory was created concurrently; safe to ignore
            }
        }

        // Create the Chats sub-directory if missing
        if !fm.fileExists(atPath: chats.path) {
            do {
                try fm.createDirectory(at: chats, withIntermediateDirectories: true)
            } catch CocoaError.fileWriteFileExists {
                // Directory was created concurrently; safe to ignore
            }
        }

        return dir
    }

    // MARK: - Reset to Default

    func resetGlobalStorageToDefault(migrate: Bool = true) throws {
        guard let currentGlobal = globalCustomStorageURL else {
            print("Already using default storage.")
            return
        }

        try AppProfileLocations.current.validateMetadataFile(currentGlobal)
        try AppProfileLocations.current.validateMetadataFile(defaultWorkspaceRoot())
        for ws in workspaces {
            let oldFolder = currentGlobal.appendingPathComponent(directoryName(for: ws))
            let newFolder = defaultWorkspaceRoot().appendingPathComponent(directoryName(for: ws))

            if !FileManager.default.fileExists(atPath: newFolder.path) {
                try FileManager.default.createDirectory(
                    at: newFolder,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
            }

            if FileManager.default.fileExists(atPath: oldFolder.path) {
                if migrate {
                    try moveFolderContents(from: oldFolder, to: newFolder)
                }
                try? FileManager.default.removeItem(at: oldFolder)
            }

            if let idx = workspaces.firstIndex(where: { $0.id == ws.id }) {
                workspaces[idx].customStoragePath = nil
            }
        }
        globalCustomStorageURL = nil

        // Schedule async index save
        Task {
            await rebuildAndSaveIndexAsync()
        }
    }

    private func moveFolderContents(from oldFolder: URL, to newFolder: URL) throws {
        try AppProfileLocations.current.validateMetadataFile(oldFolder)
        try AppProfileLocations.current.validateMetadataFile(newFolder)
        let fm = FileManager.default
        let items = try fm.contentsOfDirectory(atPath: oldFolder.path)
        for item in items {
            let srcURL = oldFolder.appendingPathComponent(item)
            let dstURL = newFolder.appendingPathComponent(item)
            try AppProfileLocations.current.validateMetadataFile(srcURL)
            try AppProfileLocations.current.validateMetadataFile(dstURL)
            if fm.fileExists(atPath: dstURL.path) {
                try fm.removeItem(at: dstURL)
            }
            try fm.moveItem(at: srcURL, to: dstURL)
        }
    }

    // MARK: - Folder Management

    func unloadAllFolders(from workspace: WorkspaceModel) async {
        if workspace.id == activeWorkspace?.id {
            await fileManager.unloadAllRootFolders()
        }
    }

    func updateGlobalStoragePath(_ selectedURL: URL) throws {
        let locations = AppProfileLocations.current
        let newURL = locations.identity.buildFlavor == .debug
            ? try locations.customWorkspaceRoot(selectedDirectory: selectedURL) : selectedURL
        let oldBase = currentBaseRoot
        try locations.validateMetadataFile(oldBase)
        try locations.validateMetadataFile(newURL)
        try domainWorkspaceAuthorityClient?.admitStorageRoot(newURL)
        try FileManager.default.createDirectory(at: newURL, withIntermediateDirectories: true)
        for ws in workspaces {
            let oldFolder = oldBase.appendingPathComponent(directoryName(for: ws))
            let newFolder = newURL.appendingPathComponent(directoryName(for: ws))
            try locations.validateMetadataFile(oldFolder)
            try locations.validateMetadataFile(newFolder)
            if FileManager.default.fileExists(atPath: oldFolder.path) {
                try FileManager.default.moveItem(at: oldFolder, to: newFolder)
            }
        }

        globalCustomStorageURL = newURL

        // Schedule async index save
        Task {
            await rebuildAndSaveIndexAsync()
        }
    }

    @MainActor
    func refreshWorkspace(soft: Bool, for workspace: WorkspaceModel) async {
        let wsID = workspace.id
        guard wsID == activeWorkspaceID else { return }
        guard !isRefreshing, !isSwitchingWorkspace else { return }

        stopPollTimer()
        let operationID = UUID()
        rootRefreshOperationID = operationID
        isRefreshing = true
        cancelRootReconciliationForLifecycleTransition()
        let activationGeneration = rootActivationGeneration

        // Track which tab we suspended so we can ALWAYS resume even if we early-return.
        var suspendedTabID: UUID?

        defer {
            if let tabID = suspendedTabID {
                setSnapshotsSuspended(false, forTabID: tabID)
            }
            if rootRefreshOperationID == operationID {
                rootRefreshOperationID = nil
                isRefreshing = false
                drainPendingRepoPathSyncIfNeeded()
                startPollTimer()
                promptViewModel.startTokenCountUpdateTimer()
            }
        }

        await awaitRootReconciliationShutdown()
        guard rootRefreshOperationID == operationID, activeWorkspaceID == wsID,
              rootActivationGeneration == activationGeneration, !Task.isCancelled,
              !rootReconciliationClosing else { return }
        await promptViewModel.stopTokenCountUpdateTimer()

        // Helper: refetch workspace after each await to avoid stale indices.
        func currentWorkspaceForRefresh() -> WorkspaceModel? {
            guard rootRefreshOperationID == operationID, !Task.isCancelled, !rootReconciliationClosing,
                  rootActivationGeneration == activationGeneration, !isSwitchingWorkspace else { return nil }
            guard activeWorkspaceID == wsID else { return nil } // deleted or switched
            guard let idx = workspaceIndex(for: wsID) else { return nil }
            return workspaces[idx]
        }

        // Capture snapshot with a fresh index (workspace could be deleted during the await above).
        guard let snapIdx = workspaceIndex(for: wsID) else { return }
        captureActiveTabSnapshotForWorkspaceIndex(snapIdx)
        guard let capturedWorkspace = currentWorkspaceForRefresh() else { return }
        let saveFileURL = workspaceFileURL(for: capturedWorkspace)

        // An unchanged capture does not publish a snapshot, but refresh must still protect
        // the exact active tab from temporary selection clears while roots reload. Only
        // release a suspension acquired here; another owner may already hold the tab.
        if let tabID = capturedWorkspace.activeComposeTabID,
           capturedWorkspace.composeTabs.contains(where: { $0.id == tabID }),
           !isSnapshotCommitSuspended(forTabID: tabID)
        {
            setSnapshotsSuspended(true, forTabID: tabID)
            suspendedTabID = tabID
        }

        // Reconcile loaded roots with desired workspace repoPaths
        guard let ws0 = currentWorkspaceForRefresh() else { return }
        guard await syncLoadedRootsWithWorkspace(ws0, allowsRefresh: true) else { return }

        // Refresh watchers/filters for roots that are already loaded
        guard let ws1 = currentWorkspaceForRefresh() else { return }
        await fileManager.refreshContents(model: ws1, forceRefresh: !soft)

        // Enforce final order after any reloads
        guard let ws2 = currentWorkspaceForRefresh() else { return }
        guard await syncLoadedRootsWithWorkspace(ws2, allowsRefresh: true) else { return }

        // Restore UI state (selection, expanded folders, presets, etc)
        guard let ws3 = currentWorkspaceForRefresh() else { return }
        await restoreWorkspaceState(ws3)

        // Final save only if still the same active workspace.
        guard currentWorkspaceForRefresh() != nil else { return }
        await saveWorkspaceAsync(
            workspaceID: wsID,
            fileURL: saveFileURL,
            source: .refreshWorkspace
        )
    }

    @MainActor
    @discardableResult
    private func syncLoadedRootsWithWorkspace(_ workspace: WorkspaceModel, allowsRefresh: Bool = false) async -> Bool {
        let wsID = workspace.id
        guard activeWorkspaceID == wsID, workspaceIndex(for: wsID) != nil, !Task.isCancelled else { return false }
        if domainWorkspaceAuthorityClient != nil {
            await refreshCanonicalRootState(workspaceID: wsID)
        } else if let baseline = lastSyncedRepoPathsByWorkspaceID[wsID] {
            acceptRootReconciliationTarget(workspaceID: wsID, repoPaths: baseline)
        }
        guard activeWorkspaceID == wsID, !Task.isCancelled,
              let ticket = requestRootReconciliation(workspaceID: wsID, allowsRefresh: allowsRefresh) else { return false }
        do {
            _ = try await awaitRootReconciliationCompletion(ticket: ticket)
            return true
        } catch {
            // A superseded waiter can settle before its worker's cooperative cleanup.
            // Refresh retains lifecycle ownership until that cleanup has joined.
            if allowsRefresh {
                await awaitRootReconciliationShutdown()
            }
            if !Task.isCancelled, !rootReconciliationClosing, activeWorkspaceID == wsID {
                reportRootEditFailure(error, workspaceID: wsID, source: allowsRefresh ? .refreshWorkspace : .directUnknown)
            }
            return false
        }
    }

    private func handleAllFoldersUnloaded() {
        guard let active = activeWorkspace, !isRefreshing, !isSwitchingWorkspace else { return }

        if active.repoPaths.isEmpty {
            Task {
                // Switch teardown also unloads roots; a delayed publication must not replace
                // a workspace the user activated while the fallback was being prepared.
                guard let fallback = await findOrCreatePublishedDefaultWorkspace(),
                      activeWorkspaceID == active.id,
                      activeWorkspace?.repoPaths.isEmpty == true,
                      !isSwitchingWorkspace,
                      fallback.id != active.id
                else { return }
                await switchWorkspace(to: fallback, saveState: false)
            }
        }
    }

    @MainActor
    func removeActiveWorkspaceRoot(path: String) async {
        if isRefreshing {
            return
        }
        await removeFolder(path)
    }

    @MainActor
    func moveActiveWorkspaceRoot(
        path: String,
        direction: WorkspaceRootMoveDirection,
        visibleRootOrder: [String]
    ) async {
        guard !Task.isCancelled, !isRefreshing,
              let activeWS = activeWorkspace,
              let index = workspaces.firstIndex(where: { $0.id == activeWS.id }) else { return }

        let reorderedRepoPaths = WorkspaceRootActions.movedRepoPaths(
            repoPaths: workspaces[index].repoPaths,
            movingRootPath: path,
            direction: direction,
            visibleRootPaths: visibleRootOrder
        )
        guard !Self.repoPathsEquivalent(workspaces[index].repoPaths, reorderedRepoPaths) else { return }

        do {
            try await performExplicitRootEdit(
                proposedPaths: reorderedRepoPaths,
                workspaceID: activeWS.id,
                source: .rootReorder
            )
        } catch {
            reportRootEditFailure(error, workspaceID: activeWS.id, source: .rootReorder)
        }
    }

    private func performExplicitRootEdit(
        proposedPaths: [String],
        workspaceID: UUID,
        source: WorkspaceSaveSource
    ) async throws {
        guard let index = workspaceIndex(for: workspaceID) else {
            throw rootFailure(.workspaceUnavailable)
        }

        let edit = beginExplicitRootEdit(workspaces[index], proposedPaths: proposedPaths)
        defer { endExplicitRootEdit(edit) }
        workspaces[index].repoPaths = proposedPaths
        workspaces[index].dateModified = Date()
        bumpStateVersion(for: workspaceID)
        #if DEBUG
            await rootEditDidApplyHandlerForTesting?(workspaceID, source)
        #endif
        try await persistAndReconcileRootEdit(edit, source: source)
    }

    private func persistAndReconcileRootEdit(_ context: RootEditSaveContext, source: WorkspaceSaveSource) async throws {
        defer { endExplicitRootEdit(context) }
        var persistenceError: Error?
        do {
            try Task.checkCancellation()
            guard rootEditIsCurrent(context), let current = workspace(withID: context.workspaceID) else {
                throw rootFailure(workspace(withID: context.workspaceID) == nil ? .workspaceUnavailable : .staleInvocation)
            }
            let finalURL = try await saveWorkspaceToFileAsync(current, preserveDiskRepoPathsIfUnchangedSinceBaseline: false, source: source, rootEditContext: context)
            await workspaceDiskWriter.flush(url: finalURL)
            if source == .rootAdd {
                await rebuildAndSaveIndexAsync()
                await workspaceDiskWriter.flush(url: workspaceIndexFileURL)
            }
            postWorkspaceRepoPathsDidChange(for: context.workspaceID)
        } catch { persistenceError = error }

        // Cancellation after submission does not imply rollback. Read canonical working state.
        if domainWorkspaceAuthorityClient != nil {
            await refreshCanonicalRootState(workspaceID: context.workspaceID)
        } else if let index = workspaceIndex(for: context.workspaceID), rootEditIsCurrent(context) {
            if persistenceError != nil {
                workspaces[index].repoPaths = context.previousPaths
            }
            recordRepoPathBaseline(for: workspaces[index])
            acceptRootReconciliationTarget(workspaceID: context.workspaceID, repoPaths: workspaces[index].repoPaths)
        }
        let remainedCurrent = rootEditIsCurrent(context)
        endExplicitRootEdit(context)
        if Task.isCancelled, let persistenceError {
            reportRootEditFailure(persistenceError, workspaceID: context.workspaceID, source: source)
        }
        let completionError: Error? = Task.isCancelled ? CancellationError() : persistenceError
        // Release the edit blocker before immediately registering the operation-owned waiter.
        if context.activationGeneration != nil {
            guard activeWorkspaceID == context.workspaceID,
                  rootActivationGeneration == context.activationGeneration
            else {
                throw completionError ?? rootFailure(workspace(withID: context.workspaceID) == nil ? .workspaceUnavailable : .staleInvocation)
            }
            guard let ticket = requestRootReconciliation(workspaceID: context.workspaceID) else {
                throw completionError ?? rootFailure(.workspaceUnavailable)
            }
            do { _ = try await awaitRootReconciliationCompletion(ticket: ticket) }
            catch {
                if Task.isCancelled {
                    if let persistenceError {
                        reportRootEditFailure(persistenceError, workspaceID: context.workspaceID, source: source)
                    }
                    throw CancellationError()
                }
                throw completionError ?? error
            }
        } else {
            pendingRepoPathSyncWorkspaceIDs.insert(context.workspaceID)
        }
        try Task.checkCancellation()
        if let completionError {
            throw completionError
        }
        guard remainedCurrent, rootEditGenerationByWorkspaceID[context.workspaceID] == context.generation else { throw rootFailure(.staleInvocation) }
    }

    private func reportRootEditFailure(_ error: Error, workspaceID: UUID, source: WorkspaceSaveSource) {
        if let authorityError = error as? DomainWorkspaceAuthorityOperationError {
            reportDomainAuthorityIssue(authorityError.outcome, operation: source.rawValue)
        } else if domainWorkspaceAuthorityIssue == nil {
            reportDomainAuthorityFailure(error, workspaceID: workspaceID, operation: source.rawValue)
        }
    }

    func removeFolder(_ folderPath: String) async {
        guard let activeWS = activeWorkspace else { return }
        await removeFolder(folderPath, from: activeWS)
    }

    func removeFolder(_ folderPath: String, from workspace: WorkspaceModel) async {
        guard !Task.isCancelled, let target = fileManager.workspaceRootIdentity(for: folderPath),
              let current = self.workspace(withID: workspace.id) else { return }
        let remainingPaths = current.repoPaths.filter { fileManager.workspaceRootIdentity(for: $0) != target }
        guard remainingPaths.count != current.repoPaths.count else { return }
        if remainingPaths.isEmpty {
            await removeFinalFolder(folderPath, from: workspace)
            return
        }

        if activeWorkspaceID == workspace.id {
            // The explicit root edit below owns this removal's persistence. Scheduling
            // another ordinary save here would let the same root intent bypass fail-closed CAS.
            _ = captureActiveWorkspaceForSave(source: .rootRemove)
        }
        // Capture/listeners can update the manager. Never apply the caller's stale value.
        guard let index = workspaceIndex(for: workspace.id) else { return }
        let newPaths = workspaces[index].repoPaths.filter { fileManager.workspaceRootIdentity(for: $0) != target }
        guard newPaths.count != workspaces[index].repoPaths.count else { return }
        if newPaths.isEmpty {
            await removeFinalFolder(folderPath, from: workspace)
            return
        }
        do {
            try await performExplicitRootEdit(
                proposedPaths: newPaths,
                workspaceID: workspace.id,
                source: .rootRemove
            )
        } catch {
            reportRootEditFailure(error, workspaceID: workspace.id, source: .rootRemove)
        }
    }

    private func removeFinalFolder(_ folderPath: String, from workspace: WorkspaceModel) async {
        guard activeWorkspaceID == workspace.id else { return }
        let activationGeneration = rootActivationGeneration
        guard let fallback = await findOrCreatePublishedDefaultWorkspace(),
              !Task.isCancelled, activeWorkspaceID == workspace.id,
              rootActivationGeneration == activationGeneration,
              let current = self.workspace(withID: workspace.id),
              let target = fileManager.workspaceRootIdentity(for: folderPath) else { return }
        let remainingPaths = current.repoPaths.filter { fileManager.workspaceRootIdentity(for: $0) != target }
        guard remainingPaths.count != current.repoPaths.count else { return }
        if remainingPaths.isEmpty {
            await switchWorkspace(to: fallback)
        } else {
            // Publishing Default can suspend while a root edit changes this workspace.
            // Re-enter the normal removal path so capture and persistence use that new state.
            await removeFolder(folderPath, from: current)
        }
    }

    @MainActor
    func addFolder(_ folderURL: URL, to workspace: WorkspaceModel) async throws {
        try Task.checkCancellation()
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }

        let path = (folderURL.path as NSString).standardizingPath
        try validateNewRootPath(path, against: workspaces[index].repoPaths)
        let alreadyHas = workspaces[index].repoPaths.contains {
            let normalized = ($0 as NSString).standardizingPath
            return normalized.caseInsensitiveCompare(path) == .orderedSame
        }
        if !alreadyHas {
            let proposedPaths = workspaces[index].repoPaths + [path]
            do {
                try await performExplicitRootEdit(
                    proposedPaths: proposedPaths,
                    workspaceID: workspace.id,
                    source: .rootAdd
                )
            } catch {
                reportRootEditFailure(error, workspaceID: workspace.id, source: .rootAdd)
                throw error
            }
        } else if workspace.id == activeWorkspaceID {
            // Duplicate add is a no-write explicit attachment/readiness retry.
            guard let ticket = requestRootReconciliation(workspaceID: workspace.id) else { throw rootFailure(.workspaceUnavailable) }
            _ = try await awaitRootReconciliationCompletion(ticket: ticket)
        }
    }

    enum AddFolderError: LocalizedError {
        case nestedWithinExisting(candidate: String, existing: String)
        case containsExisting(candidate: String, existing: String)

        var agentMessage: String {
            switch self {
            case let .nestedWithinExisting(candidate, existing):
                "Cannot add folder. Candidate '\(candidate)' is inside existing workspace root '\(existing)'. Remove the existing root or choose a different folder."
            case let .containsExisting(candidate, existing):
                "Cannot add folder. Candidate '\(candidate)' contains existing workspace root '\(existing)'. Remove the existing root or choose a different folder."
            }
        }

        var errorDescription: String? {
            switch self {
            case let .nestedWithinExisting(candidate, existing):
                "Folder \"\(candidate)\" is inside existing workspace root \"\(existing)\". Choose a different folder or remove the existing root first."
            case let .containsExisting(candidate, existing):
                "Folder \"\(candidate)\" contains existing workspace root \"\(existing)\". Remove the existing root first or choose a different folder."
            }
        }
    }

    private func validateNewRootPath(_ path: String, against existingPaths: [String]) throws {
        let candidate = normalizedRootPath(path)
        for existing in existingPaths {
            let normalizedExisting = normalizedRootPath(existing)
            if candidate.caseInsensitiveCompare(normalizedExisting) == .orderedSame {
                continue
            }
            if isDescendantPath(candidate, of: normalizedExisting) {
                throw AddFolderError.nestedWithinExisting(candidate: candidate, existing: normalizedExisting)
            }
            if isDescendantPath(normalizedExisting, of: candidate) {
                throw AddFolderError.containsExisting(candidate: candidate, existing: normalizedExisting)
            }
        }
    }

    private func normalizedRootPath(_ path: String) -> String {
        var normalized = (path as NSString).standardizingPath
        while normalized.count > 1, normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    private func isDescendantPath(_ path: String, of ancestor: String) -> Bool {
        let normalizedPath = normalizedRootPath(path)
        let normalizedAncestor = normalizedRootPath(ancestor)
        if normalizedPath.caseInsensitiveCompare(normalizedAncestor) == .orderedSame {
            return false
        }
        let ancestorPrefix = normalizedAncestor.hasSuffix("/") ? normalizedAncestor : normalizedAncestor + "/"
        return normalizedPath.lowercased().hasPrefix(ancestorPrefix.lowercased())
    }

    @MainActor
    func addFolder(_ folderURL: URL) async throws {
        if activeWorkspace == nil ||
            (activeWorkspace?.name == "Default" && activeWorkspace?.repoPaths.isEmpty == true)
        {
            let folderName = folderURL.lastPathComponent
            let finalName = uniqueWorkspaceName(baseName: folderName)
            let normalizedPath = (folderURL.path as NSString).standardizingPath
            let newWS = createWorkspace(name: finalName, repoPaths: [normalizedPath])
            let pendingCreation = pendingPersistentWorkspaceCreationsByWorkspaceID[newWS.id]
            let switchResult = await switchWorkspace(to: newWS, saveState: false)
            switch switchResult {
            case .switched:
                return
            case let .cancelled(reason):
                throw await WorkspaceOpenError.activationCancelled(
                    workspaceID: newWS.id,
                    creationCommitted: persistentCreationCommitted(pendingCreation),
                    reason: reason
                )
            case let .blocked(reason):
                throw await WorkspaceOpenError.activationBlocked(
                    workspaceID: newWS.id,
                    creationCommitted: persistentCreationCommitted(pendingCreation),
                    reason: reason
                )
            }
        }

        guard let activeWS = activeWorkspace else { return }
        try await addFolder(folderURL, to: activeWS)
    }

    private func persistentCreationCommitted(
        _ creation: PendingPersistentWorkspaceCreation?
    ) async -> Bool {
        guard let creation else { return false }
        do {
            return try await Self.isSuccessfulDomainOutcome(creation.join())
        } catch {
            return false
        }
    }

    @MainActor
    func workspacesForMenu(_ query: WorkspaceMenuQuery = .init()) -> [WorkspaceModel] {
        guard case let .ready(catalog, _) = workspaceChooserPresentation else { return [] }
        return WorkspaceMenuPolicy.items(in: catalog.selectableWorkspaces, query: query)
    }

    /// Only explicit UI opens advance library recency; autosave and MCP activity do not.
    @discardableResult
    func openWorkspaceFromLibrary(_ workspace: WorkspaceModel) async -> WorkspaceSwitchResult {
        let unavailable = WorkspaceOpeningAvailability.documentUnavailable
        func refuse(_ reason: WorkspaceOpeningAvailability) -> WorkspaceSwitchResult {
            refreshWorkspaceOpeningAvailability()
            return userVisibleWorkspaceSwitchResult(.blocked(reason.errorDescription ?? "This workspace is unavailable."))
        }

        guard acceptedCatalogMembership?.unavailable.contains(workspace.id) != true,
              let current = self.workspace(withID: workspace.id)
        else { return refuse(unavailable) }
        var target = openingTarget(for: current, checkingDocument: true)
        if let authority = domainWorkspaceAuthorityClient, !current.isEphemeral {
            guard let snapshot = await authority.canonicalWorkspaceSnapshot(current.id),
                  snapshot.health.acceptsMutations else { return refuse(unavailable) }
            target = .init(snapshot)
        }
        do {
            let availability = try await WorkspaceOpeningAvailability.inspect(target)
            if availability != .available { return refuse(availability) }
        } catch {
            return .cancelled("Workspace opening was cancelled.")
        }
        guard let latest = self.workspace(withID: workspace.id),
              openingTarget(for: latest).folders == target.folders,
              !isPreparingForWindowClose else { return refuse(unavailable) }

        let result = await requestWorkspaceSwitch(to: latest, reason: "user")
        if result.didSwitch, let index = workspaceIndex(for: workspace.id) {
            workspaces[index].lastUsed = Date()
            bumpStateVersion(for: workspace.id)
            await saveWorkspaceAsync(workspaceID: workspace.id, fileURL: workspaceFileURL(for: workspaces[index]), source: "libraryOpen")
        }
        return result
    }

    func setWorkspaceLibraryMembership(_ workspace: WorkspaceModel, saved: Bool) async {
        guard let index = workspaceIndex(for: workspace.id), !workspaces[index].isEphemeral else { return }
        workspaces[index].isSavedWorkspace = saved
        bumpStateVersion(for: workspace.id)
        await saveWorkspaceAsync(workspaceID: workspace.id, fileURL: workspaceFileURL(for: workspaces[index]), source: "libraryMembership")
    }

    @MainActor
    func resolveOrCreatePersistentWorkspace(
        fromFolderURL url: URL
    ) async throws -> PersistentFolderOpenResolution {
        let resolution = try await resolveOrCreatePersistentWorkspaceWithProvenance(
            fromFolderURL: url
        )
        return switch resolution.provenance {
        case .reused:
            .reused(resolution.workspace)
        case .created:
            .created(resolution.workspace)
        }
    }

    @MainActor
    func resolveOrCreatePersistentWorkspaceWithProvenance(
        fromFolderURL url: URL
    ) async throws -> PersistentFolderOpenResolutionDetails {
        let activationState = captureFolderOpenActivationState()
        let folderURL = url.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            throw PersistentFolderOpenError.invalidFolder
        }

        let operationID = UUID()
        guard let domainWorkspaceAuthorityClient else {
            if let existing = WorkspaceFolderOpenResolver.bestEligibleMatch(
                forFolderPath: folderURL.path,
                in: workspaces
            ) {
                return PersistentFolderOpenResolutionDetails(
                    workspace: existing,
                    provenance: .reused,
                    operationID: operationID,
                    creationCommitted: false,
                    activationState: activationState
                )
            }
            let workspace = createWorkspace(
                name: uniqueWorkspaceName(baseName: folderURL.lastPathComponent),
                repoPaths: [folderURL.path]
            )
            return PersistentFolderOpenResolutionDetails(
                workspace: workspace,
                provenance: .created,
                operationID: operationID,
                creationCommitted: false,
                activationState: activationState
            )
        }

        let resolved: PersistentFolderWorkspaceResolver.Resolution
        do {
            resolved = try await PersistentFolderWorkspaceResolver.resolve(
                folderURL: folderURL, client: domainWorkspaceAuthorityClient,
                fileURL: { self.workspaceFileURL(for: $0) },
                afterSnapshot: {
                    #if DEBUG
                        await self.persistentFolderOpenDidSnapshotHandlerForTesting?()
                    #endif
                }, operationID: operationID
            )
        } catch let failure as PersistentFolderWorkspaceResolver.Failure {
            switch failure {
            case let .snapshot(error), let .projection(error): reportDomainProjectionFailure(error)
            case let .command(id, error): reportDomainAuthorityFailure(error, workspaceID: id, operation: "open_folder_resolve_or_create")
            case let .outcome(id, outcome):
                if !Self.isSuccessfulDomainOutcome(outcome) || outcome.workspace == nil { applyDomainAuthorityOutcome(outcome, workspaceID: id) }
                reportDomainAuthorityIssue(outcome, operation: "open_folder_resolve_or_create")
            }
            throw failure.underlying
        }
        let outcome = resolved.outcome
        let outcomeWorkspace = resolved.snapshot
        let canonical = resolved.workspace
        let provenance = resolved.provenance
        applyDomainAuthorityOutcome(outcome, workspaceID: canonical.id)
        domainWorkspaceFileURLsByID[canonical.id] = outcomeWorkspace.document.fileURL
        var projected = canonical
        projected.activeComposeTabID = projectedComposeTabSelection(in: canonical)
        if let index = workspaceIndex(for: canonical.id) {
            workspaces[index] = projected
        } else {
            workspaces.append(projected)
        }
        recordRepoPathBaseline(for: canonical)

        if provenance == .created {
            NotificationCenter.default.post(
                name: .workspaceDidCreate,
                object: nil,
                userInfo: ["workspaceID": canonical.id]
            )
        }
        return PersistentFolderOpenResolutionDetails(
            workspace: projected,
            provenance: provenance,
            operationID: operationID,
            creationCommitted: provenance == .created,
            activationState: activationState
        )
    }

    private func persistentFolderOpenCandidates(
        from snapshot: DomainWorkspaceCatalogSnapshot
    ) throws -> [WorkspaceModel] {
        guard let candidates = decodeDomainWorkspaceRoutingSnapshot(snapshot) else {
            let error = PersistentFolderOpenError.authoritySnapshotUnavailable
            reportDomainProjectionFailure(error)
            throw error
        }
        return candidates
    }

    @MainActor
    func pickFolderAndOpenWorkspace(
        title: String,
        message: String,
        behavior: WorkspaceOpenBehavior = .addToActiveOrCreateNew
    ) async throws {
        guard let url = await OpenPanelService.shared.pickFolder(title: title, message: message) else { return }
        try await openWorkspace(fromFolderURL: url, behavior: behavior)
    }

    @MainActor
    func openWorkspace(
        fromFolderURL url: URL,
        behavior: WorkspaceOpenBehavior
    ) async throws {
        let isFallback = (activeWorkspace == nil || activeWorkspace?.isSystemWorkspace == true)

        switch behavior {
        case .addToActiveOrCreateNew:
            if isFallback {
                let resolution = try await resolveOrCreatePersistentWorkspaceWithProvenance(
                    fromFolderURL: url
                )
                try await activatePersistentFolderOpenResolution(
                    resolution,
                    folderPath: url.path
                )
            } else {
                try await addFolder(url)
            }
        case .createNewWorkspace:
            let resolution = try await resolveOrCreatePersistentWorkspaceWithProvenance(
                fromFolderURL: url
            )
            try await activatePersistentFolderOpenResolution(
                resolution,
                folderPath: url.path
            )
        case .addToActiveOnly:
            guard !isFallback else { throw WorkspaceOpenError.noActiveWorkspace }
            try await addFolder(url)
        }
    }

    func captureFolderOpenActivationState() -> FolderOpenActivationState {
        FolderOpenActivationState(
            workspaceID: activeWorkspaceID,
            declaredRoots: WorkspaceRootSetKey(paths: activeWorkspace?.repoPaths ?? []),
            loadedRoots: WorkspaceRootSetKey(paths: fileManager.rootFolders.map(\.standardizedFullPath))
        )
    }

    func activateFolderOpenWorkspace(
        _ workspace: WorkspaceModel,
        expectedRoot: WorkspaceRootSetKey,
        activationState: FolderOpenActivationState,
        policy: FolderOpenActivationPolicy
    ) async -> WorkspaceSwitchResult {
        guard !Task.isCancelled else {
            return .cancelled("Folder workspace activation was cancelled.")
        }
        let currentState = captureFolderOpenActivationState()
        if currentState.workspaceID == workspace.id {
            // Canonical publication must not erase evidence of stale active roots.
            let wasStale = activationState.workspaceID == workspace.id && !activationState.contains(expectedRoot)
            if !wasStale, currentState.contains(expectedRoot) {
                return .switched
            }
            return await reactivateWorkspaceAfterReplacement(
                workspace,
                reason: policy == .appCommand
                    ? "appCommandFolderOpenAuthorityProjection"
                    : "openFolderReuseAuthorityProjection"
            )
        }
        switch policy {
        case .interactiveCreate:
            return await switchWorkspace(to: workspace, saveState: false, reason: "openFolderCreate")
        case .interactiveReuse, .appCommand:
            return await requestWorkspaceSwitch(
                to: workspace,
                saveState: true,
                reason: policy == .appCommand ? "appCommandFolderOpen" : "openFolderReuse"
            )
        }
    }

    private func activatePersistentFolderOpenResolution(
        _ resolution: PersistentFolderOpenResolutionDetails,
        folderPath: String
    ) async throws {
        let workspace = resolution.workspace
        let switchResult = await activateFolderOpenWorkspace(
            workspace,
            expectedRoot: WorkspaceRootSetKey(paths: [folderPath]),
            activationState: resolution.activationState,
            policy: resolution.provenance == .created ? .interactiveCreate : .interactiveReuse
        )

        switch switchResult {
        case .switched:
            return
        case let .cancelled(reason):
            throw WorkspaceOpenError.activationCancelled(
                workspaceID: workspace.id,
                creationCommitted: resolution.creationCommitted,
                reason: reason
            )
        case let .blocked(reason):
            throw WorkspaceOpenError.activationBlocked(
                workspaceID: workspace.id,
                creationCommitted: resolution.creationCommitted,
                reason: reason
            )
        }
    }

    func uniqueWorkspaceName(baseName: String) -> String {
        uniqueWorkspaceName(baseName: baseName, in: workspaces)
    }

    private func uniqueWorkspaceName(
        baseName: String,
        in candidates: [WorkspaceModel]
    ) -> String {
        if !candidates.contains(where: { $0.name == baseName }) {
            return baseName
        }
        var counter = 1
        var attempt = "\(baseName) (\(counter))"
        while candidates.contains(where: { $0.name == attempt }) {
            counter += 1
            attempt = "\(baseName) (\(counter))"
        }
        return attempt
    }

    private func waitForSystemWorkspaceCreation(workspaceID: UUID) async throws {
        if systemWorkspaceCreationWaiters[workspaceID] != nil {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled, !isPreparingForWindowClose, systemWorkspaceCreationWaiters[workspaceID] != nil else {
                        continuation.resume()
                        return
                    }
                    systemWorkspaceCreationWaiters[workspaceID]?[waiterID] = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.systemWorkspaceCreationWaiters[workspaceID]?.removeValue(forKey: waiterID)?.resume()
                }
            }
        }
        try Task.checkCancellation()
        guard !isPreparingForWindowClose else { throw CancellationError() }
    }

    private func systemWorkspaceActivationSnapshot(
        for workspace: WorkspaceModel, using client: DomainWorkspaceAuthorityClient
    ) async throws -> DomainWorkspaceActivationSnapshot {
        try await waitForSystemWorkspaceCreation(workspaceID: workspace.id)
        return await client.activationSnapshot(workspaceID: workspace.id, fileURL: workspaceFileURL(for: workspace))
    }

    private func findOrCreatePublishedDefaultWorkspace() async -> WorkspaceModel? {
        let fallback = getOrCreateSystemWorkspace()
        guard let domainWorkspaceAuthorityClient else { return fallback }
        let authorityWaitSpan = StartupPhaseLog.begin(
            .authorityBootstrapWait,
            window: domainWorkspaceAuthorityClient.windowID
        )
        defer { authorityWaitSpan.end() }

        guard let snapshot = try? await systemWorkspaceActivationSnapshot(for: fallback, using: domainWorkspaceAuthorityClient),
              let authoritative = snapshot.workspace,
              workspace(withID: fallback.id)?.isSystemWorkspace == true
        else { return nil }
        let canonical: WorkspaceModel
        do {
            canonical = try Self.decodeDomainWorkspaceProjection(
                documentBytes: authoritative.document.documentBytes,
                fileURL: authoritative.document.fileURL
            )
        } catch {
            reportDomainProjectionFailure(error)
            return nil
        }
        applyDomainAuthorityBaseline(
            workspaceID: canonical.id,
            revisions: authoritative.revisions,
            digest: authoritative.document.contentDigest,
            health: authoritative.health,
            catalogRevision: snapshot.catalogRevision
        )
        guard let index = workspaceIndex(for: canonical.id) else { return nil }
        domainWorkspaceFileURLsByID[canonical.id] = authoritative.document.fileURL
        workspaces[index] = canonical
        invalidateFullDocumentAdoption(workspaceID: canonical.id)
        adoptFullDocumentBaseline(
            workspaceID: canonical.id,
            revisions: authoritative.revisions,
            digest: authoritative.document.contentDigest,
            fileURL: authoritative.document.fileURL
        )
        return canonical
    }

    @MainActor
    func getOrCreateSystemWorkspace() -> WorkspaceModel {
        if let existing = workspaces.first(where: { $0.isSystemWorkspace }) {
            return existing
        }
        var ws = WorkspaceModel(name: "Default", repoPaths: [])
        ws.isSystemWorkspace = true
        workspaces.append(ws)

        if let domainWorkspaceAuthorityClient {
            let fileURL = workspaceFileURL(for: ws)
            let operationID = UUID()
            systemWorkspaceCreationWaiters[ws.id] = [:]
            Task { @MainActor [self] in
                defer {
                    if let waiters = systemWorkspaceCreationWaiters.removeValue(forKey: ws.id) {
                        waiters.values.forEach { $0.resume() }
                    }
                }
                do {
                    #if DEBUG
                        await systemWorkspaceCreationWillPublishHandlerForTesting?(ws.id)
                    #endif
                    let outcome = try await domainWorkspaceAuthorityClient.create(
                        ws,
                        fileURL: fileURL,
                        operationID: operationID
                    )
                    guard !isPreparingForWindowClose else { return }
                    applyDomainAuthorityOutcome(outcome, workspaceID: ws.id)
                    if Self.isSuccessfulDomainOutcome(outcome) { return }
                    reportDomainAuthorityIssue(outcome, operation: "create_default")
                } catch {
                    guard !isPreparingForWindowClose else { return }
                    reportDomainAuthorityFailure(
                        error,
                        workspaceID: ws.id,
                        operation: "create_default"
                    )
                }
                // A failed command may still have a canonical record from the presentation bridge.
                if await domainWorkspaceAuthorityClient.canonicalWorkspaceSnapshot(ws.id) == nil {
                    guard !isPreparingForWindowClose else { return }
                    workspaces.removeAll { $0.id == ws.id }
                }
            }
            return ws
        }

        do {
            _ = try ensureWorkspaceDirectoryExists(for: ws)
            _ = try saveWorkspaceToFile(ws, source: .createDefaultWorkspace)
        } catch {
            Self.logger.error("Error while creating default workspace: \(error.localizedDescription, privacy: .public)")
        }
        rebuildAndSaveIndex()
        return ws
    }

    // MARK: - Preset Operations

    func createPreset(for workspace: WorkspaceModel, name: String) async {
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }

        let selectedPaths = fileManager.selectedFiles.map(\.fullPath)
        let newPreset = WorkspacePreset(
            name: name,
            capturesFileSelection: true,
            capturesFileTreeExpansion: false,
            capturesSelectedPrompts: false,
            selectedFilePaths: selectedPaths,
            expandedFolders: [],
            selectedPromptIDs: [],
            lastUpdated: Date()
        )

        workspaces[index].presets.append(newPreset)
        workspaces[index].activePresetID = newPreset.id
        workspaces[index].dateModified = Date()

        // Save asynchronously and notify after disk commit
        do {
            let finalURL = try await saveWorkspaceToFileAsync(workspaces[index], source: .createPreset)
            await workspaceDiskWriter.flush(url: finalURL)

            // The selection now matches the preset; not dirty.
            activePresetIsDirty = false

            NotificationCenter.default.post(
                name: .workspacePresetsDidChange,
                object: nil,
                userInfo: ["managerID": instanceID]
            )
        } catch {
            print("Error saving workspace after creating preset: \(error)")
        }
    }

    func createPreset(for workspace: WorkspaceModel, name: String, selectedPaths: [String]) async {
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }

        let newPreset = WorkspacePreset(
            name: name,
            capturesFileSelection: true,
            capturesFileTreeExpansion: false,
            capturesSelectedPrompts: false,
            selectedFilePaths: selectedPaths,
            expandedFolders: [],
            selectedPromptIDs: [],
            lastUpdated: Date()
        )

        workspaces[index].presets.append(newPreset)
        workspaces[index].activePresetID = newPreset.id
        workspaces[index].dateModified = Date()

        // Save this workspace (not only the active one), flush, then notify
        do {
            let finalURL = try await saveWorkspaceToFileAsync(workspaces[index], source: .createPresetWithPaths)
            await workspaceDiskWriter.flush(url: finalURL)

            // The selection now matches the preset; not dirty.
            activePresetIsDirty = false

            NotificationCenter.default.post(
                name: .workspacePresetsDidChange,
                object: nil,
                userInfo: ["managerID": instanceID]
            )
        } catch {
            print("Error saving workspace after creating preset: \(error)")
        }
    }

    /// Creates a new preset with auto-numbered name (Preset #1, #2, etc.)
    func createNumericPreset(for workspace: WorkspaceModel) async {
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }

        // Find the next available number
        var highestNumber = 0
        for preset in workspaces[index].presets {
            if preset.name.hasPrefix("Preset #") {
                let numStr = preset.name.dropFirst(8).description
                if let num = Int(numStr) {
                    highestNumber = max(highestNumber, num)
                }
            }
        }

        let nextNumber = highestNumber + 1
        let presetName = "Preset #\(nextNumber)"

        await createPreset(for: workspace, name: presetName)
        // Notification is already sent by createPreset after disk write
    }

    func applyPreset(_ presetID: UUID) async {
        guard let active = activeWorkspace,
              let wsIndex = workspaces.firstIndex(where: { $0.id == active.id }),
              let preset = workspaces[wsIndex].presets.first(where: { $0.id == presetID })
        else {
            print("No such preset or no active workspace")
            return
        }

        workspaces[wsIndex].activePresetID = presetID
        let workspaceID = active.id
        let fileURL = workspaceFileURL(for: workspaces[wsIndex])

        if preset.capturesFileSelection {
            await fileManager.selectFiles(withPaths: preset.selectedFilePaths, allowEmpty: true)
        }

        // Save the workspace state
        await saveWorkspaceAsync(
            workspaceID: workspaceID,
            fileURL: fileURL,
            source: .applyPreset
        )

        // Reset the dirty flag since we just applied exactly this preset
        activePresetIsDirty = false
    }

    func saveCurrentPreset() async {
        guard let active = activeWorkspace,
              let wsIndex = workspaces.firstIndex(where: { $0.id == active.id }),
              let pid = workspaces[wsIndex].activePresetID,
              let presetIdx = workspaces[wsIndex].presets.firstIndex(where: { $0.id == pid })
        else {
            return
        }

        // Always save full, absolute paths
        let selectedPaths = fileManager.selectedFiles.map(\.fullPath)
        workspaces[wsIndex].presets[presetIdx].selectedFilePaths = selectedPaths
        workspaces[wsIndex].presets[presetIdx].lastUpdated = Date()

        // Save, flush, and notify other windows so they reload presets immediately
        do {
            let finalURL = try await saveWorkspaceToFileAsync(workspaces[wsIndex], source: .saveCurrentPreset)
            await workspaceDiskWriter.flush(url: finalURL)

            // The selection now matches the preset; not dirty
            activePresetIsDirty = false
            NotificationCenter.default.post(
                name: .workspacePresetsDidChange,
                object: nil,
                userInfo: ["managerID": instanceID]
            )
        } catch {
            print("Error saving preset: \(error)")
        }
    }

    func updatePromptText(_ newText: String) {
        guard let active = activeWorkspace,
              let index = workspaces.firstIndex(where: { $0.id == active.id })
        else {
            return
        }
        workspaces[index].currentPromptText = newText
        bumpStateVersion(for: active.id)
        scheduleSave(
            workspaceID: active.id,
            fileURL: workspaceFileURL(for: workspaces[index]),
            source: .updatePromptText
        )
    }

    func updateSelectedMetaPromptIDs(_ newIDs: [UUID]) {
        guard let active = activeWorkspace,
              let index = workspaces.firstIndex(where: { $0.id == active.id })
        else {
            return
        }
        workspaces[index].selectedMetaPromptIDs = newIDs
        bumpStateVersion(for: active.id)
        scheduleSave(
            workspaceID: active.id,
            fileURL: workspaceFileURL(for: workspaces[index]),
            source: .updateSelectedMetaPromptIDs
        )
    }

    /// Sets a workspace's ephemeral property by ID
    func setWorkspaceEphemeral(_ workspaceID: UUID, _ value: Bool) {
        if let idx = workspaces.firstIndex(where: { $0.id == workspaceID }) {
            workspaces[idx].isEphemeral = value
        }
    }

    // MARK: - Workspace and Preset Convenience Methods

    /// Creates a new workspace from a name and repo paths, then immediately switches to it.
    /// Optionally performs a closure (e.g., close a sheet) before switching.
    @MainActor
    func createAndActivateWorkspace(
        name: String,
        repoPaths: [String],
        beforeSwitch: (() -> Void)? = nil
    ) async {
        // (Optional) do something UI-related before switching, e.g. close a sheet
        beforeSwitch?()

        let newWS = createWorkspace(name: name, repoPaths: repoPaths)
        _ = await requestWorkspaceSwitch(to: newWS, saveState: false)
    }

    /// Switches to a preset by index (1-based).
    /// This was moved from ContentView so the UI only calls this in one place.
    @MainActor
    func switchToPreset(_ index: Int, isWindowFocused: Bool) async {
        guard isWindowFocused else { return }
        guard let ws = activeWorkspace,
              index > 0,
              index <= ws.presets.count
        else { return }

        let preset = ws.presets[index - 1]
        await applyPreset(preset.id)
    }

    /// Saves the current selection to a preset by index (1-based).
    /// Previously in ContentView; now resides in the manager.
    @MainActor
    func saveToPreset(_ index: Int, isWindowFocused: Bool) {
        guard isWindowFocused else { return }
        guard let ws = activeWorkspace else { return }

        let presets = ws.presets
        if index <= presets.count, index > 0 {
            // Overwrite existing preset
            let oldPreset = presets[index - 1]
            // Store absolute full paths to avoid cross-root ambiguity
            let selection = fileManager.selectedFiles.map(\.fullPath)

            guard let i = ws.presets.firstIndex(where: { $0.id == oldPreset.id }),
                  let wsIndex = workspaces.firstIndex(where: { $0.id == ws.id }) else { return }

            workspaces[wsIndex].presets[i].selectedFilePaths = selection
            workspaces[wsIndex].presets[i].lastUpdated = Date()

            // Save, flush, and notify other windows so they reload presets
            Task {
                do {
                    let finalURL = try await saveWorkspaceToFileAsync(workspaces[wsIndex], source: .savePresetShortcut)
                    await self.workspaceDiskWriter.flush(url: finalURL)
                    await MainActor.run {
                        NotificationCenter.default.post(
                            name: .workspacePresetsDidChange,
                            object: nil,
                            userInfo: ["managerID": instanceID]
                        )
                    }
                } catch {
                    print("Error saving workspace after updating preset: \(error)")
                }
            }
        } else {
            // Create a new preset if there's no preset at this index
            Task {
                await createNumericPreset(for: ws)
            }
        }
    }

    /// Creates an ephemeral workspace (non-persisted)
    func createEphemeralWorkspace(name: String, repoPaths: [String]) -> WorkspaceModel {
        createWorkspace(name: name, repoPaths: repoPaths, ephemeral: true)
    }

    @MainActor
    @discardableResult
    func saveAndExitToFallback() async -> WorkspaceSwitchResult {
        let signpost = WorkspaceExitPerf.begin("saveAndExitToFallback")
        defer { WorkspaceExitPerf.end("saveAndExitToFallback", signpost) }
        guard !isPreparingForWindowClose else { return .cancelled("The window is closing.") }
        let fallback = getOrCreateSystemWorkspace()
        return await requestWorkspaceSwitch(to: fallback, reason: "saveAndExitToFallback")
    }

    func checkIfActivePresetIsDirty(with newSelection: [FileViewModel]) {
        guard let ws = activeWorkspace,
              let pid = ws.activePresetID,
              let preset = ws.presets.first(where: { $0.id == pid })
        else {
            activePresetIsDirty = false
            return
        }

        let selectionPaths = newSelection.map {
            (absolute: $0.standardizedFullPath, relative: $0.standardizedRelativePath)
        }
        activePresetIsDirty = Self.isPresetSelectionDirty(
            presetPaths: preset.selectedFilePaths,
            selectionPaths: selectionPaths
        )
    }

    func restoreChatSessionState(_ session: ChatSession, restoreSelection: Bool = true) async {
        // File selection is gated by restoreSelection flag
        if restoreSelection {
            await fileManager.selectFiles(
                withPaths: session.selectedFilePaths,
                allowEmpty: true, // tolerate empty selections
                clear: true // start from a clean slate
            )
        }

        // Restore per-session chat preset (overrides workspace-level selection)
        if let selectedChatPreset = session.selectedChatPresetID {
            promptViewModel.selectChatPreset(selectedChatPreset)
        }

        promptViewModel.restorePreferredModelForSession(session.preferredAIModel)

        // Always restore per-session prompt selection (independent of file restore)
        // This ensures the Prompts button and UI reflect the correct session state
        promptViewModel.restoreChatPromptSelectionFromSession(session.selectedPromptIDs)
    }

    func deletePreset(_ preset: WorkspacePreset, from workspace: WorkspaceModel) {
        guard let widx = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }
        workspaces[widx].presets.removeAll { $0.id == preset.id }

        // Schedule async save of the mutated workspace and notify after flush
        Task {
            do {
                let finalURL = try await saveWorkspaceToFileAsync(workspaces[widx], source: .deletePreset)
                await self.workspaceDiskWriter.flush(url: finalURL)
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .workspacePresetsDidChange,
                        object: nil,
                        userInfo: ["managerID": instanceID]
                    )
                }
            } catch {
                print("Error saving workspace after deleting preset: \(error)")
            }
        }
    }

    func renamePreset(_ preset: WorkspacePreset, newName: String, in workspace: WorkspaceModel) {
        guard let widx = workspaces.firstIndex(where: { $0.id == workspace.id }),
              let pidx = workspaces[widx].presets.firstIndex(where: { $0.id == preset.id })
        else {
            return
        }
        workspaces[widx].presets[pidx].name = newName
        workspaces[widx].presets[pidx].lastUpdated = Date()

        // Schedule async save of the mutated workspace and notify after flush
        Task {
            do {
                let finalURL = try await saveWorkspaceToFileAsync(workspaces[widx], source: .renamePreset)
                await self.workspaceDiskWriter.flush(url: finalURL)
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .workspacePresetsDidChange,
                        object: nil,
                        userInfo: ["managerID": instanceID]
                    )
                }
            } catch {
                print("Error saving workspace after renaming preset: \(error)")
            }
        }
    }

    /// Reorders presets in a workspace
    func reorderPresets(for workspace: WorkspaceModel, newPresets: [WorkspacePreset]) {
        // Find the workspace in our array
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else {
            return
        }

        // Update presets and modify timestamp in place
        workspaces[index].presets = newPresets
        workspaces[index].dateModified = Date()

        // Persist this workspace and notify other windows to reload presets
        Task {
            do {
                let finalURL = try await saveWorkspaceToFileAsync(workspaces[index], source: .reorderPresets)
                await self.workspaceDiskWriter.flush(url: finalURL)
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .workspacePresetsDidChange,
                        object: nil,
                        userInfo: ["managerID": instanceID]
                    )
                }
            } catch {
                print("Error saving workspace after preset reorder: \(error)")
            }
        }
    }

    // MARK: - Public API to handle user data migration

    /// =========================================================================
    /// Called by AppDelegate *after* security checks, etc.
    /// Loads prompts into memory, then runs export + optional restore if user toggled it.
    @MainActor
    func handleUserDataExportAndRestore() async {
        /*
         // 1) Ensure we have the latest stored prompts in memory.
         promptViewModel.loadStoredPrompts()

         // 2) Perform the export
         do {
         try await exportUserDataToDownloadsFolderIfNeeded()
         print("Data exported to ~/Downloads/RepoPrompt-Backup successfully.")
         } catch {
         print("Warning: Failed to export user data to Downloads folder: \(error)")
         }
         */

        // 3) Check if user toggled "shouldAutoRestoreFromDownloads"; if so, restore
        if shouldAutoRestoreFromDownloads {
            do {
                try await restoreUserDataFromDownloadsFolder()
                print("Auto-restore from ~/Downloads/RepoPrompt-Backup completed.")

                // Reload prompts if they were overwritten
                promptViewModel.loadStoredPrompts()

                // Set to false after successful restore to skip in the future
                shouldAutoRestoreFromDownloads = false
            } catch {
                print("Warning: Auto-restore from ~/Downloads/RepoPrompt-Backup failed: \(error)")
            }
        }
    }

    // MARK: - Exports

    @MainActor
    func exportUserDataToDownloadsFolderIfNeeded() async throws {
        // 1) Check if we have any workspaces
        guard !workspaces.isEmpty else {
            print("No workspaces found; skipping export.")
            return
        }
        // 2) Check if we have stored prompts
        guard let promptData = UserDefaults.standard.data(forKey: "StoredPrompts"),
              !promptData.isEmpty
        else {
            print("No stored prompts found; skipping export.")
            return
        }

        let localWorkspaceIndexFileURL = workspaceIndexFileURL
        let localWorkspaces = Array(workspaces)

        let localWorkspaceDirs: [(wsId: UUID, workspaceDir: URL)] = localWorkspaces.map { ws in
            (ws.id, self.workspaceDirectory(for: ws))
        }

        try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first else {
                throw NSError(domain: "WorkspaceManager", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Could not find the user's Downloads folder."
                ])
            }
            let exportFolder = downloads.appendingPathComponent(WorkspaceStoragePaths.userDataBackupDirectoryName, isDirectory: true)

            if !fm.fileExists(atPath: exportFolder.path) {
                try fm.createDirectory(
                    at: exportFolder,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
            }

            // 1) Export stored prompts
            let promptsDest = exportFolder.appendingPathComponent("StoredPrompts.json")
            try promptData.write(to: promptsDest)

            // 2) Export workspace index
            let workspaceIndexDest = exportFolder.appendingPathComponent("workspacesIndex.json")
            if fm.fileExists(atPath: localWorkspaceIndexFileURL.path) {
                if fm.fileExists(atPath: workspaceIndexDest.path) {
                    try fm.removeItem(at: workspaceIndexDest)
                }
                try fm.copyItem(at: localWorkspaceIndexFileURL, to: workspaceIndexDest)
            }

            // 3) Export each workspace folder
            for info in localWorkspaceDirs {
                let backupDir = exportFolder.appendingPathComponent("Workspace-\(info.wsId)")
                if fm.fileExists(atPath: info.workspaceDir.path) {
                    if fm.fileExists(atPath: backupDir.path) {
                        try fm.removeItem(at: backupDir)
                    }
                    try fm.copyItem(at: info.workspaceDir, to: backupDir)
                }
            }

        }.value
    }

    // MARK: - RESTORE LOGIC

    // =========================================================================
    // CHANGED: Always restore from backup; remove skip logic. Then reload workspaces,
    // and re-activate whichever was active (if still present). Finally, remove the backup folder.
    @MainActor
    func restoreUserDataFromDownloadsFolder() async throws {
        let fm = FileManager.default
        guard let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first else {
            throw NSError(
                domain: "WorkspaceManager",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Could not find the user's Downloads folder."]
            )
        }
        let exportFolder = downloads.appendingPathComponent(WorkspaceStoragePaths.userDataBackupDirectoryName, isDirectory: true)
        guard fm.fileExists(atPath: exportFolder.path) else {
            print("No RepoPrompt-Backup folder found in ~/Downloads. Nothing to restore.")
            return
        }

        try ensureBaseRootExists(at: currentBaseRoot)

        // 1) Always restore StoredPrompts if found
        let promptsFile = exportFolder.appendingPathComponent("StoredPrompts.json")
        if fm.fileExists(atPath: promptsFile.path) {
            let data = try Data(contentsOf: promptsFile)
            UserDefaults.standard.set(data, forKey: "StoredPrompts")
            print("Restored stored prompts from backup.")
        }

        // 2) Attempt to restore workspace index if it exists
        let indexSource = exportFolder.appendingPathComponent("workspacesIndex.json")
        if fm.fileExists(atPath: indexSource.path) {
            try AppProfileLocations.current.validateMetadataFile(workspaceIndexFileURL)
            if fm.fileExists(atPath: workspaceIndexFileURL.path) {
                try fm.removeItem(at: workspaceIndexFileURL)
            }
            try fm.copyItem(at: indexSource, to: workspaceIndexFileURL)
            print("Restored workspace index from backup.")

            // Validate that the restored index file can be parsed
            do {
                let data = try Data(contentsOf: workspaceIndexFileURL)
                _ = try JSONDecoder().decode([WorkspaceIndexEntry].self, from: data)
            } catch {
                print("Warning: Could not parse newly restored index file. \(error)")
            }
        } else {
            print("No workspacesIndex.json found in backup; skipping workspace index restore.")
        }

        // 3) Keep track of old active so we can attempt to restore that
        let oldActiveID = activeWorkspaceID

        // 4) In parallel, copy each "Workspace-<Name>-<UUID>" subfolder from the backup folder into local storage
        //    Also parse them into memory.
        let workspaceDirectories = try fm.contentsOfDirectory(at: exportFolder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("Workspace-") && $0.hasDirectoryPath }

        // We'll hold onto newly loaded workspaces in memory
        var newlyLoadedWorkspaces: [WorkspaceModel] = []

        for backupWsDir in workspaceDirectories {
            // Inside this folder, we expect a "workspace.json"
            let potentialWorkspaceFile = backupWsDir.appendingPathComponent("workspace.json")
            guard fm.fileExists(atPath: potentialWorkspaceFile.path) else {
                print("No workspace.json in \(backupWsDir.path). Skipping.")
                continue
            }

            // We read workspace.json to figure out the workspace's ID, name, etc.
            let data = try Data(contentsOf: potentialWorkspaceFile)
            let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: data)

            // Build the local folder path, e.g. ~/Library/Application Support/RepoPrompt CE/Workspaces/Workspace-Name-UUID
            let localWsDir: URL = if let customURL = workspace.customStoragePath {
                customURL
            } else {
                defaultWorkspaceRoot()
                    .appendingPathComponent("Workspace-\(workspace.name)-\(workspace.id)")
            }

            // Imported metadata must not direct debug cleanup into release state.
            if workspace.customStoragePath != nil {
                try AppProfileLocations.current.validateCustomWorkspaceDirectory(localWsDir)
            }
            try AppProfileLocations.current.validateMetadataFile(localWsDir)
            // If it already exists, remove it to avoid partial merges
            if fm.fileExists(atPath: localWsDir.path) {
                try fm.removeItem(at: localWsDir)
            }

            // Copy the entire folder from backup into local
            try fm.copyItem(at: backupWsDir, to: localWsDir)

            // Now load the final workspace from disk again
            // (We do this so we confirm it's in the correct location + we store it with local paths).
            let finalWorkspaceFile = localWsDir.appendingPathComponent("workspace.json")
            let finalData = try Data(contentsOf: finalWorkspaceFile)
            let finalWorkspace = try JSONDecoder().decode(WorkspaceModel.self, from: finalData)

            newlyLoadedWorkspaces.append(finalWorkspace)
        }

        // 5) Replace your in-memory array with newly loaded (or appended) ones
        //    or you can union them if you want to keep older existing ones.
        replaceWorkspacesFromUnacceptedImport(newlyLoadedWorkspaces)

        // Rebuild and save the index to reflect the newly loaded sets
        await rebuildAndSaveIndexAsync()
        print("Finished restoring and reloading workspace list from backup.")

        // Notify that workspace list has changed
        NotificationCenter.default.post(
            name: .workspaceListDidChange,
            object: nil,
            userInfo: ["managerID": instanceID]
        )

        // 6) Restore a usable active workspace. Replacing the active model with the same
        // ID must still unload and hydrate its restored root/model state.
        let workspaceToActivate: WorkspaceModel
        let shouldReloadSameID: Bool
        if let oldID = oldActiveID,
           let restoredActive = workspaces.first(where: { $0.id == oldID })
        {
            workspaceToActivate = restoredActive
            shouldReloadSameID = activeWorkspaceID == restoredActive.id
        } else if let firstWorkspace = workspaces.first {
            workspaceToActivate = firstWorkspace
            shouldReloadSameID = activeWorkspaceID == firstWorkspace.id
        } else {
            let fallback = getOrCreateSystemWorkspace()
            workspaceToActivate = fallback
            shouldReloadSameID = activeWorkspaceID == fallback.id
        }

        let activationResult = if shouldReloadSameID {
            await reactivateWorkspaceAfterReplacement(
                workspaceToActivate,
                reason: "backupRestoreSameIDReload"
            )
        } else {
            await switchWorkspace(
                to: workspaceToActivate,
                saveState: false,
                reason: "backupRestoreActivation"
            )
        }
        guard activationResult.didSwitch,
              activeWorkspaceID == workspaceToActivate.id
        else {
            throw NSError(
                domain: "WorkspaceManager.BackupRestore",
                code: 3,
                userInfo: [
                    NSLocalizedDescriptionKey: activationResult.message
                        ?? "The restored workspace could not be activated."
                ]
            )
        }

        // 7) If you have chat sessions you want to restore, do it now per workspace
        // e.g.: for ws in self.workspaces {
        //          chatManager.loadChats(for: ws)
        //      }

        // 8) Finally, remove the entire backup folder if you want
        do {
            try fm.removeItem(at: exportFolder)
            print("Removed RepoPrompt-Backup folder after successful restore.")

            // Mark restoration as complete by setting flag to false
            // This prevents auto-restoring in future launches
            shouldAutoRestoreFromDownloads = false
        } catch {
            print("Warning: Could not remove RepoPrompt-Backup folder: \(error)")
        }
    }
}

@MainActor
extension WorkspaceManagerViewModel: WorkspaceSelectionHost {
    var activeSelectionWorkspace: WorkspaceSelectionWorkspace? {
        activeWorkspace.map { workspace in
            WorkspaceSelectionWorkspace(
                id: workspace.id,
                activeComposeTabID: workspace.activeComposeTabID,
                firstComposeTabID: workspace.composeTabs.first?.id
            )
        }
    }

    func selectionTab(for identity: WorkspaceSelectionIdentity) -> WorkspaceSelectionTab? {
        composeTab(for: identity).map { WorkspaceSelectionTab(id: $0.id, selection: $0.selection) }
    }

    func storeSelection(
        _ selection: StoredSelection,
        modifiedAt: Date,
        for identity: WorkspaceSelectionIdentity
    ) -> Bool {
        guard var tab = composeTab(for: identity) else { return false }
        tab.selection = selection
        tab.lastModified = modifiedAt
        return updateComposeTabStoredOnly(tab, inWorkspaceID: identity.workspaceID)
    }

    func committedSelectionRevision(for identity: WorkspaceSelectionIdentity) -> UInt64 {
        selectionRevisionForMCP(workspaceID: identity.workspaceID, tabID: identity.tabID)
    }
}

@MainActor
extension WorkspaceManagerViewModel: WorkspaceSearchReadinessProviding {
    func waitForSearchReadiness(timeout: Duration) async throws -> WorkspaceSearchReadinessTicket {
        try await awaitWorkspaceSearchReadiness(timeout: timeout)
    }

    nonisolated func validateSearchReadiness(_ ticket: WorkspaceSearchReadinessTicket) throws {
        try validateWorkspaceSearchReadinessSnapshot(ticket)
    }
}
