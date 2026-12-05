import Foundation
import os
import RepoPromptDomainRuntime
import RepoPromptShared
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Free helper function not tied to any actor
func defaultWorkspaceRoot() -> URL {
    WorkspaceStoragePaths.defaultRoot
}

final class WorkspaceSearchReadinessFence: @unchecked Sendable {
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

enum WorkspaceManagerExitPerf {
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

typealias FolderOpenActivationState = RepoPromptWorkspaceCore.FolderOpenActivationState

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

    init(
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

    init(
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

enum PersistentWorkspaceCreationError: LocalizedError {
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
final class OwnSaveWaitGate: Sendable {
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

enum WorkspaceDirectWriteError: LocalizedError {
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

struct WorkspaceTabIdentityEnvelope: Decodable {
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
    struct DomainWorkspaceSnapshotEncoding: Encodable {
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

struct WorkspacePersistenceFailure: Error, Equatable {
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

enum InitialDefaultSelectionError: LocalizedError {
    case nonSystemCandidate(workspaceID: UUID)

    var errorDescription: String? {
        switch self {
        case .nonSystemCandidate:
            "The workspace named \"Default\" is not a System workspace, so it was not activated automatically."
        }
    }
}

enum WorkspaceSavePreparationDecision: Equatable {
    case current
    case retry(nextRemainingCount: Int)
    case exhausted
}

func workspaceSavePreparationDecision(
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
