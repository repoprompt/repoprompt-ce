import Combine
import CryptoKit
import Foundation
import Observation
import os
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

struct WorkspaceSessionCarrierPosition: Hashable {
    let workspace: Int
    let tab: Int
    let isStashed: Bool
}

enum WorkspacePublicationKind {
    case presentation(tabIDs: Set<UUID>)
    case carriers
}

struct WorkspacePublication {
    let kind: WorkspacePublicationKind
    let index: Int
    let count: Int
    let previous: WorkspaceModel
    let replacement: WorkspaceModel
}

struct WorkspacePublicationFrame {
    let serial: UInt64
    let publication: WorkspacePublication?
}

/// The main WorkspaceManager, refactored to store each WorkspaceModel
/// in its own folder + workspace.json, and maintain an index file for all known workspaces.
@MainActor
@Observable
class WorkspaceManagerViewModel {
    @ObservationIgnored private(set) lazy var events = WorkspaceManagerEventBus(manager: self)
    let restorePerfRecorder: any WorkspaceRestorePerfRecording
    let workspaceSaveTracer: WorkspaceSaveTracer
    var workspaces: [WorkspaceModel] = [] {
        willSet {
            beginWorkspacePublication(newValue)
            events.sendWorkspaces(newValue)
        }
        didSet {
            finishWorkspacePublication(previous: oldValue)
        }
    }

    /// The chooser's coherent rows (#1142). Authority-backed managers start loading; constructor
    /// rows are internal only until an accepted catalog reconciliation publishes.
    var workspaceChooserPresentation: WorkspaceChooserPresentation {
        events.chooserPublication.current
    }

    /// Metadata for the first paint only. These rows cannot establish catalog
    /// membership, populate an active workspace, or advance a restore checkpoint.
    struct InitialChooser {
        let entries: [DomainWorkspaceCatalogEntry]
        let resolve: @MainActor (DomainWorkspaceCatalogEntry) async -> WorkspaceModel?
    }

    var initialChooser: InitialChooser?
    /// Installed by composition with weak Bridge captures; the manager owns no refresh task.
    @ObservationIgnored var domainCatalogRefreshRequest: ((_ isRetry: Bool) -> Void)?
    @ObservationIgnored var domainCatalogRefreshCancellation: (() -> Void)?
    @ObservationIgnored var domainCatalogRefreshAwaiter: (() async -> Bool)?

    #if DEBUG
        @ObservationIgnored var workspaceChooserConsumptionHandlerForTesting: ((WorkspaceChooserConsumption) -> Void)?
    #endif

    @ObservationIgnored var agentCreatorNameSource: [UUID: AgentSessionCreatorNames.Source] = [:]
    typealias SessionCarrierPosition = WorkspaceSessionCarrierPosition
    @ObservationIgnored var sessionCarrierPositionsByTabID: [UUID: [SessionCarrierPosition]] = [:]
    @ObservationIgnored var sessionCarrierPositionsBySessionID: [UUID: [SessionCarrierPosition]] = [:]
    @ObservationIgnored var composeTabPresentationPublication: (workspaceID: UUID, tabIDs: Set<UUID>)?
    @ObservationIgnored var composeTabCarrierPublication: WorkspacePublication?
    @ObservationIgnored var workspacePublicationSerial: UInt64 = 0
    @ObservationIgnored var workspacePublicationFrames: [WorkspacePublicationFrame] = []

    #if DEBUG
        @ObservationIgnored var test_sessionCarrierRowsVisited = 0
        @ObservationIgnored var test_sessionCarrierIndexRebuildCount = 0
        /// Actual carrier/position visits in each pass of full rebuilds and structural delta updates.
        @ObservationIgnored var test_sessionCarrierIndexMaintenanceRowsVisited = 0
    #endif

    struct LifecycleBindingKey: Hashable {
        let tabID: UUID
        let sessionID: UUID
    }

    @ObservationIgnored var lifecycleBindingPositions: [LifecycleBindingKey: (workspace: Int, tab: Int)] = [:]

    #if DEBUG
        /// Counts actual model-tab validations inside lifecycle reads, not outer candidate calls.
        @ObservationIgnored var test_lifecycleBindingTabValidationCount = 0
    #endif

    /// Complementary UUID addresses in the lifecycle index. Preserve every metadata occurrence,
    /// including duplicate workspace/tab IDs: the full lifecycle census retains that multiplicity.
    /// Generations and runtime eligibility are still read live by the lifecycle adapter.
    @ObservationIgnored var lifecycleSessionPositions: [UUID: [UUID: [(workspace: Int, tab: Int)]]] = [:]
    @ObservationIgnored var modelRoutingTabIndexes: [UUID: [UUID: Int]] = [:]
    private(set) var domainWorkspaceAuthorityIssue: DomainWorkspaceAuthorityIssue?
    /// Workspaces whose saves are refused until a recovery backup of unreadable tabs succeeds
    /// (#335), keyed by workspace. Each keeps its latest local draft in this window.
    private(set) var recoveryBackupBlocks: [UUID: WorkspaceRecoveryBackupBlock] = [:]
    /// Presentation union of restores owned by this manager and incomplete two-phase restores
    /// recovered from the runtime authority. The component sets remain separate so a projection
    /// can never clear an operation that this manager still owns.
    private(set) var pendingConsolidatedRestoreIDs: Set<UUID> = []
    @ObservationIgnored var activeConsolidatedRestoreIDs: Set<UUID> = []
    @ObservationIgnored var authorityIncompleteConsolidatedRestoreIDs: Set<UUID> = []
    enum AuthorityRestoreClassificationResult {
        case completed(attemptID: UUID, publicationSequence: UInt64)
        case superseded
    }

    @ObservationIgnored var authorityIncompleteRestoreClassificationTask: Task<AuthorityRestoreClassificationResult, Never>?
    /// Sequence equality is valid, but a superseded local classification may not publish.
    @ObservationIgnored var authorityRestoreClassificationAttemptID: UUID?
    @ObservationIgnored var authorityRestoreClassificationCoverage: (protectedIDs: Set<UUID>, pendingScopedAttemptID: UUID?) = ([], nil)
    @ObservationIgnored var lastAuthorityRecoveryClassificationSequence: UInt64 = 0
    /// A new menu activation starts only on an ID change. Refreshing the same workspace
    /// invalidates root reconciliation, but must leave its displayed colour actions usable.
    @ObservationIgnored private(set) var workspaceColorMenuGeneration: UInt64 = 0
    private(set) var activeWorkspaceID: UUID? {
        willSet {
            events.sendActiveWorkspaceID(newValue)
        }
        didSet {
            // Latched before the unchanged-ID return so a previously dangling ID that now
            // resolves still establishes history. Clearing never resets it.
            latchEstablishedWorkspaceSelectionIfValid()
            guard oldValue != activeWorkspaceID else { return }
            workspaceColorMenuGeneration &+= 1
            rootActivationDidChange()
            workspaceSearchReadinessFence.publish(nil)
            refreshSelectionMirrorContextRevision()
            synchronizeDomainAuthorityIssueForActiveWorkspace(operation: "workspace_selection")
            refreshAgentCreatorNameSource(leavingWorkspaceID: oldValue)
        }
    }

    #if DEBUG
        @ObservationIgnored var restoreTokenRecountWatchdogIDs: Set<UUID> = []
    #endif

    /// Per-tab suspension of snapshot commits during UI apply to prevent transient overwrites
    var suspendedSnapshotCommitTabIDs: Set<UUID> = []
    @ObservationIgnored var activationSnapshotSuspendedTabIDs: Set<UUID> = []
    // Guard to suppress cross-tab snapshot emissions during MCP tab-context apply
    var applyingTabContextID: UUID?
    @ObservationIgnored var applyingTabContextDepthByTabID: [UUID: Int] = [:]

    // MARK: - Versioned dirty-tracking (no equality needed)

    @ObservationIgnored var stateVersionByWorkspaceID: [UUID: Int] = [:]
    @ObservationIgnored var lastSavedVersionByWorkspaceID: [UUID: Int] = [:]
    @ObservationIgnored var domainWorkingCommitTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var domainWorkingCommitGeneration: [UUID: UInt64] = [:]
    /// Save captures publish working documents without bumping `stateVersionByWorkspaceID`, so a
    /// publication whose save is cancelled (or never scheduled) would otherwise look clean locally
    /// while canonical authority stays dirty with no live save (#1089). These generations track
    /// this presentation's own publications so the next save converges them.
    @ObservationIgnored var workingPublicationGenerationByWorkspaceID: [UUID: UInt64] = [:]
    @ObservationIgnored var savedWorkingPublicationGenerationByWorkspaceID: [UUID: UInt64] = [:]
    /// The exact canonical working state produced by this presentation's latest successful working
    /// commit. Dirty canonical state is "owned" by this window only while revision and digest both
    /// still match; anything else (another window, a tool, an earlier app session) stays foreign.
    struct OwnWorkingCommitProvenance: Equatable {
        let workingRevision: UInt64
        let contentDigest: String
        /// Highest publication generation included in the committed bytes, when known.
        let publicationGeneration: UInt64?
    }

    @ObservationIgnored var ownWorkingCommitProvenanceByWorkspaceID: [UUID: OwnWorkingCommitProvenance] = [:]
    @ObservationIgnored var scheduledWorkspaceSaveTasks: [UUID: [UUID: Task<Void, Never>]] = [:]
    /// This presentation's own background saves are never Task-cancelled by recovery or window
    /// close (#1089): cancelling an authority save after its working commit leaves canonical dirty
    /// with no live save. A superseding owner bumps a fence instead. A fenced save that has not yet
    /// reached its authority write bails before writing (what cancellation achieved); one already
    /// inside the authority runs to completion and is awaited by the superseding owner.
    struct OwnSaveFence: Equatable {
        let global: UInt64
        let workspace: UInt64
    }

    @ObservationIgnored var ownSaveFenceGeneration: UInt64 = 0
    @ObservationIgnored var ownSaveFenceByWorkspaceID: [UUID: UInt64] = [:]
    /// Poll-timer stops (switch, refresh, close) supersede a poll save that has not captured yet.
    @ObservationIgnored var pollTimerSaveGeneration: UInt64 = 0
    @ObservationIgnored private var pollTimerSaveTaskID: UUID?
    /// The workspace the running poll save was scheduled for (it may no longer be active).
    @ObservationIgnored var pollTimerSaveWorkspaceID: UUID?
    typealias AgentAdmissionRecoveryMutation = AgentProvisionalAdmissionClaim.RecoveryMutation
    struct AgentAdmissionRecoveryKey: Hashable {
        let identity: AgentProvisionalAdmissionIdentity
        let mutation: AgentAdmissionRecoveryMutation
    }

    @ObservationIgnored var agentAdmissionRecoveryTasks: [AgentAdmissionRecoveryKey: (
        token: UUID,
        task: Task<AgentAdmissionRecoveryOutcome, Never>
    )] = [:]
    @ObservationIgnored var agentAdmissionRecoveryWorkingCommits: [
        AgentAdmissionRecoveryKey: AgentAdmissionRecoveryWorkingCommit
    ] = [:]
    @ObservationIgnored var agentAdmissionRecoveryOwners: Set<AgentProvisionalAdmissionIdentity> = []
    struct PendingPersistentWorkspacePublicationKey: Hashable {
        let workspaceID: UUID
        let exactRoot: WorkspaceRootSetKey
    }

    @ObservationIgnored var pendingPersistentWorkspacePublications:
        [PendingPersistentWorkspacePublicationKey: PendingPersistentWorkspacePublication] = [:]
    @ObservationIgnored var pendingPersistentWorkspaceCreationsByWorkspaceID:
        [UUID: PendingPersistentWorkspaceCreation] = [:]
    @ObservationIgnored var domainWorkspaceFileURLsByID: [UUID: URL] = [:]
    @ObservationIgnored var domainWorkspaceRevisionsByID: [UUID: DomainRevisionState] = [:]
    @ObservationIgnored var domainWorkspaceDigestsByID: [UUID: String] = [:]
    @ObservationIgnored var domainWorkspaceHealthByID: [UUID: DomainAuthorityHealth] = [:]
    @ObservationIgnored private(set) var domainAuthorityHealthGeneration: UInt64 = 0
    @ObservationIgnored var domainWorkspaceHealthGenerations: [UUID: UInt64] = [:]
    /// Observed authority metadata also comes from health, conflict and root-only reads. Only
    /// this derived witness proves the ancestry from which a whole local document may be written.
    struct FullDocumentWriteBaseline: Equatable {
        let workingRevision: UInt64
        let contentDigest: String
        let adoptionGeneration: UInt64
        let fileURL: URL
    }

    struct PendingFullDocumentWrite {
        let workspaceID: UUID
        let baseline: FullDocumentWriteBaseline
        let resultingRevision: UInt64
        let contentDigest: String
        /// An unpublished explicit proposal is not an ancestor of unrelated local edits.
        let requiredLocalProposal: WorkspaceModel?
        let acknowledgedComposeTabEdits: [UUID: ComposeTabState]
        let acknowledgedLocalUnpublishedComposeTabIDs: Set<UUID>
        let acknowledgedDraftPresentations: [UUID: UUID]
    }

    struct PendingMetadataPatchWrite {
        let workspaceID: UUID
        let baseline: FullDocumentWriteBaseline
    }

    @ObservationIgnored var fullDocumentWriteBaselines: [UUID: FullDocumentWriteBaseline] = [:]
    @ObservationIgnored var fullDocumentAdoptionGenerations: [UUID: UInt64] = [:]
    @ObservationIgnored var pendingFullDocumentWrites: [UUID: PendingFullDocumentWrite] = [:]
    @ObservationIgnored var pendingMetadataPatchWrites: [UUID: PendingMetadataPatchWrite] = [:]
    /// In-flight metadata patch tasks tracked so subsequent `scheduleSave` calls serialize after
    /// them without racing CAS baselines, while window close never cancels in-flight metadata patches.
    @ObservationIgnored var inFlightMetadataPatchTasksByWorkspaceID: [UUID: [UUID: Task<Void, Never>]] = [:]
    @ObservationIgnored var unpublishedComposeTabEdits: [WorkspaceSelectionIdentity: ComposeTabState] = [:]
    /// Unbound compose tabs created locally in this window that have not yet been acknowledged in
    /// canonical storage, keyed by workspace ID.
    @ObservationIgnored var localUnpublishedComposeTabIDs: [UUID: Set<UUID>] = [:]
    @ObservationIgnored var pendingDraftPresentations: [WorkspaceSelectionIdentity: DraftPresentationEdit] = [:]
    @ObservationIgnored var workspaceRenameIntentByID: [UUID: UUID] = [:]
    @ObservationIgnored var workspaceHiddenIntentByID: [UUID: UUID] = [:]
    /// For each field with a pending choice in this window: the values observed before each of
    /// those choices, plus every choice's requested value. A newer choice re-applies only over one
    /// of these values, so an earlier choice of this window, even one already sent to the authority
    /// that commits later, does not stop it. These are values, not authorship: another window that
    /// saves one of them is treated the same way.
    @ObservationIgnored var workspaceRenamePriorNamesByID: [UUID: Set<String>] = [:]
    struct WorkspaceColorRetryWitness {
        let colorID: String?
        let compatibleColorIDs: Set<String?>
        let fileURL: URL
        let workspaceFence: UInt64
    }

    @ObservationIgnored var failedWorkspaceColorByID: [UUID: WorkspaceColorRetryWitness] = [:]
    @ObservationIgnored var workspaceColorIntentByID: [UUID: UUID] = [:]
    @ObservationIgnored var workspaceColorPriorIDsByID: [UUID: Set<String?>] = [:]
    @ObservationIgnored var workspaceCreationTasksByID: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var domainWorkspaceCatalogRevision: UInt64 = 0

    #if DEBUG
        /// Runs after ownership is proven and immediately before the pinned convergence save.
        @ObservationIgnored var ownedWorkingConvergenceWillSaveHandlerForTesting: (@MainActor (UUID) async -> Void)?
        /// Observes recovery draining this window's own saves (workspace, own save task count).
        @ObservationIgnored var agentAdmissionRecoveryWillDrainOwnSavesHandlerForTesting: (@MainActor (UUID, Int) -> Void)?
        /// Observes admission awaiting this window's own saves (workspace, own save task count).
        @ObservationIgnored var agentAdmissionWillAwaitOwnSavesHandlerForTesting: (@MainActor (UUID, Int) -> Void)?
        /// Supplies the clock/report sink at the real fresh/existing admission entry points.
        @ObservationIgnored var agentAdmissionTimingFactoryForTesting: (@MainActor () -> WorkspaceAgentAdmissionTiming)?
        /// Observes actual scheduled/awaited save registration and captured predecessor count.
        @ObservationIgnored var ownSaveDidRegisterHandlerForTesting: (@MainActor (UUID, Int) -> Void)?
        /// Replaces `WindowStatesManager`'s count of windows showing the active workspace.
        @ObservationIgnored var pollTimerWindowCountOverrideForTesting: Int?
        /// Observes explicit root assignment before persistence or lifecycle work can suspend.
        @ObservationIgnored var rootEditDidApplyHandlerForTesting: (@MainActor (UUID, WorkspaceSaveSource) async -> Void)?
        /// Per-instance creation fault/suspension seam; never replaces a successful authority outcome.
        @ObservationIgnored var persistentWorkspaceCreationWillExecuteHandlerForTesting:
            (@MainActor (UUID, UUID) async throws -> Void)?
        @ObservationIgnored var workspaceSavePreparationDidFinishHandlerForTesting:
            (@Sendable (UUID, URL, Int) async -> Void)?
        @ObservationIgnored var workspaceSaveAfterAuthoritySnapshotHandlerForTesting:
            (@Sendable (UUID) async -> Void)?
        @ObservationIgnored var workspaceSaveAttemptCountByWorkspaceIDForTesting: [UUID: Int] = [:]
        @ObservationIgnored var workspaceSaveCapturePublicationCountByWorkspaceIDForTesting: [UUID: Int] = [:]
        /// Passive completion of the real debounced prompt observation, including no-op observations.
        @ObservationIgnored var deferredPromptObservationDidFinishForTesting: ((String) -> Void)?
        @ObservationIgnored var cancelWorkingCommitAfterOutcomeWorkspaceIDsForTesting: Set<UUID> = []
        @ObservationIgnored var savePathComposeTabReloadCountForTesting = 0
        @ObservationIgnored var workspaceDeleteWillExecuteHandlerForTesting:
            (@MainActor (UUID) async -> Void)?
        @ObservationIgnored var workspaceActivationLeaseDidAcquireHandlerForTesting:
            (@MainActor (UUID) async -> Void)?
        @ObservationIgnored var composeTabFastStateDidApplyHandlerForTesting:
            (@MainActor (UUID) async -> Void)?
        @ObservationIgnored var agentAdmissionRecoveryWorkingCommitHandlerForTesting:
            (@MainActor (UUID, AgentAdmissionRecoveryWorkingCommit) async -> Bool)?
        @ObservationIgnored var agentAdmissionRecoverySaveResponseHandlerForTesting:
            (@MainActor (UUID, DomainCommandOutcome) async -> Bool)?
        @ObservationIgnored var agentAdmissionRecoveryDidCoalesceHandlerForTesting:
            (@MainActor (AgentProvisionalAdmissionIdentity) async -> Void)?
        @ObservationIgnored var agentAdmissionRecoveryReplacementPreparationHandlerForTesting:
            (@MainActor (UUID) -> Bool)?
        @ObservationIgnored var agentAdmissionRecoveryReplacementResponseHandlerForTesting:
            (@MainActor (UUID, DomainCommandOutcome) async -> Bool)?
        @ObservationIgnored var agentAdmissionRecoveryReplacementDispatchHandlerForTesting:
            (@MainActor (UUID, UInt64) async -> DomainCommandOutcome?)?
        @ObservationIgnored var agentAdmissionRecoveryPostReplacementCanonicalReadHandlerForTesting:
            (@MainActor (UUID) async -> Bool)?
        @ObservationIgnored var agentAdmissionRecoveryFailureCategoryHandlerForTesting:
            (@MainActor (UUID) -> WorkspacePersistenceFailureCategory?)?
        @ObservationIgnored var agentAdmissionPersistenceVerificationHandlerForTesting:
            (@MainActor (UUID) async -> Bool)?
        @ObservationIgnored var agentAdmissionCanonicalSnapshotHandlerForTesting:
            (@MainActor (UUID) async -> DomainWorkspaceSnapshot?)?
        @ObservationIgnored var workspaceRoutingAuthorityDidSnapshotHandlerForTesting:
            (@MainActor () async -> Void)?
        @ObservationIgnored var persistentFolderOpenDidSnapshotHandlerForTesting:
            (@MainActor () async -> Void)?
    #endif

    let mcpSelectionPropagationHostID = UUID()
    @ObservationIgnored var selectionRevisionByWorkspaceTab: [WorkspaceTabSelectionKey: UInt64] = [:]
    @ObservationIgnored var revisedSelectionByWorkspaceTab: [WorkspaceTabSelectionKey: StoredSelection] = [:]
    @ObservationIgnored var latestMCPSelectionRevisionByWorkspaceTab: [WorkspaceTabSelectionKey: UInt64] = [:]
    struct SelectionMirrorContext: Equatable {
        let workspaceID: UUID
        let tabID: UUID
    }

    struct DeferredWorkspaceObservation<Value> {
        let value: Value
        let workspaceID: UUID?
        let wasSwitchingWorkspace: Bool
    }

    @ObservationIgnored var lastSelectionMirrorContext: SelectionMirrorContext?
    @ObservationIgnored private(set) var selectionMirrorContextRevision: UInt64 = 0

    #if DEBUG
        @ObservationIgnored var lastStateVersionWriterForTesting: [UUID: String] = [:]
        @ObservationIgnored var workspaceSaveConflictHandlerForTesting: (([String: String]) -> Void)?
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

    @ObservationIgnored var confirmedDomainReadRegistrationsByWorkspaceID: [UUID: DomainReadRegistrationToken] = [:]
    /// Pending attempts exist only while an awaited `registerForRead` is outstanding for a
    /// workspace. Projection invalidation removes the pending entry, so a token issued before the
    /// projection can never be confirmed after it — without any per-workspace tombstone state:
    /// an invalidated or removed workspace leaves no residue in either dictionary.
    @ObservationIgnored var pendingDomainReadRegistrationsByWorkspaceID: [UUID: DomainReadRegistrationToken] = [:]
    /// Wrapping scalar minting attempt identities; uniqueness only matters within the bounded
    /// pending window, so wraparound is harmless.
    @ObservationIgnored var nextDomainReadRegistrationAttemptID: UInt64 = 0

    #if DEBUG
        /// Pauses a real captured coalesced publication before its debounce and admission.
        @ObservationIgnored var workingPublicationDidCaptureForTesting: (@MainActor (UUID) async -> Void)?
    #endif

    /// Quick lookup cache replaced with index-based lookup
    @ObservationIgnored var workspaceIndexMap: [UUID: Int] = [:]
    /// Last accepted root order: canonical working roots with runtime authority, disk roots in legacy managers.
    /// Never an unresolved optimistic proposal; ordinary saves use it to identify local root edits.
    @ObservationIgnored var lastSyncedRepoPathsByWorkspaceID: [UUID: [String]] = [:]
    @ObservationIgnored var pendingRepoPathSyncWorkspaceIDs: Set<UUID> = []
    @ObservationIgnored var rootNotificationTasks: [UUID: Task<Void, Never>] = [:]
    struct CanonicalRootState {
        let repoPaths: [String]
        let manifest: WorkspacePrimaryRootManifest
        let revisions: DomainRevisionState
    }

    /// Runtime observation, never an optimistic window proposal.
    @ObservationIgnored var canonicalRootStateByWorkspaceID: [UUID: CanonicalRootState] = [:]
    struct RootEditSaveContext {
        let operationID: UUID
        let workspaceID: UUID
        let generation: UInt64
        let previousPaths: [String]
        let proposedPaths: [String]
        let activationGeneration: UInt64?
        let issueIDAtStart: UUID?
    }

    struct PendingRootProposal {
        let context: RootEditSaveContext
        var superseded = false
    }

    @ObservationIgnored var rootEditGenerationByWorkspaceID: [UUID: UInt64] = [:]
    @ObservationIgnored var pendingRootProposals: [UUID: [UUID: PendingRootProposal]] = [:]

    // MARK: - Accepted primary-root reconciliation

    struct RootTarget {
        let manifest: WorkspacePrimaryRootManifest
        let generation: UInt64
    }

    struct RootRequest {
        let ticket: WorkspaceRootReconciliationTicket
        let manifest: WorkspacePrimaryRootManifest
        let reconcile: Bool
        var capturedRoots: [WorkspaceRootRef]?
        var additionalDirectoryPaths: [String] = []
        var allowsRefresh = false
        var attemptID = UUID()
    }

    struct RootFlight {
        let id: UUID
        let request: RootRequest
        let task: Task<Void, Never>
        var retiring = false
    }

    struct RootWaiter {
        var attemptID: UUID
        let ticket: WorkspaceRootReconciliationTicket
        let continuation: CheckedContinuation<WorkspacePrimaryRootSnapshot, Error>
        let timer: Task<Void, Never>?
    }

    @ObservationIgnored var rootTargets: [UUID: RootTarget] = [:]
    @ObservationIgnored var rootIntentSequence: UInt64 = 0
    @ObservationIgnored var rootEditBlocks: [UUID: Set<UUID>] = [:]
    @ObservationIgnored var rootActivationGeneration: UInt64 = 0
    @ObservationIgnored var rootReconciliationClosing = false
    #if DEBUG
        @ObservationIgnored var agentOpenPublicationBoundaryForTesting: (@MainActor (UUID, Bool) async -> Void)?
    #endif

    let rootDirectoryProbe = WorkspaceRootDirectoryProbe()
    @ObservationIgnored var rootFlight: RootFlight?
    @ObservationIgnored var pendingRootRequests: [RootRequest] = []
    @ObservationIgnored var rootCompleted: (attemptID: UUID, ticket: WorkspaceRootReconciliationTicket, result: Result<WorkspacePrimaryRootSnapshot, Error>)?
    @ObservationIgnored var rootWaiters: [UUID: RootWaiter] = [:]
    @ObservationIgnored var rootOperationAttempt: (ticket: WorkspaceRootReconciliationTicket, id: UUID)?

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

        @ObservationIgnored var rootPreloadGateForTesting: RootPreloadGateForTesting?
        @ObservationIgnored var rootNotificationDidFinishForTesting: (@MainActor (UUID) -> Void)?
        @ObservationIgnored var rootReconciliationGateForTesting: (@MainActor (RootReconciliationTestEvent) async -> Void)?
        @ObservationIgnored var rootDirectoryProbeCheckpointForTesting: WorkspaceRootDirectoryProbe.Checkpoint?
        @ObservationIgnored var rootReconciliationWaiterCountDidChangeForTesting: (@MainActor (Int) -> Void)?
        @ObservationIgnored var rootProbeFailureForTesting: WorkspaceRootReadinessFailure.Availability?
        @ObservationIgnored var rootAttemptStartsForTesting = 0
        @ObservationIgnored var rootProbeBatchesForTesting = 0
    #endif

    /// Track if the active preset has diverged from its stored file selection
    var activePresetIsDirty: Bool = false
    /// When true, the app will attempt to restore from ~/Downloads/RepoPrompt-Backup folder
    /// Gets set to false after successful restore to prevent future restores
    var shouldAutoRestoreFromDownloads: Bool {
        get { UserDefaults.standard.object(forKey: "shouldAutoRestoreFromDownloadsV2") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "shouldAutoRestoreFromDownloadsV2") }
    }

    // Tracks whether initialization is complete
    @ObservationIgnored private(set) var isInitialized = false
    @ObservationIgnored var initializationCallbacks: [() -> Void] = []
    @ObservationIgnored var switchingCompletionCallbacks: [() -> Void] = []
    /// Monotonic, per-manager history: true once any valid selection was assigned. It is not a
    /// second selection authority and never resets, so a later loss of selection is recoverable
    /// while an untouched window never has a first selection invented by catalog projection.
    @ObservationIgnored var hasEstablishedWorkspaceSelection = false
    /// Set as the first statement of `prepareForWindowClose`; never reset.
    @ObservationIgnored private(set) var isPreparingForWindowClose = false
    /// Synchronous Window hook fired when a non-startup activation is requested, before any
    /// await, so a not-yet-dispatched restore can be retired in favor of explicit intent.
    @ObservationIgnored var onNonStartupWorkspaceActivationRequested: (@MainActor () -> Void)?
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

    /// A small sub-view-model (draft) for capturing "in-progress" workspace creation data
    var creationDraft = WorkspaceCreationDraft()
    var globalCustomStorageURL: URL? {
        didSet {
            if let url = globalCustomStorageURL {
                UserDefaults.standard.set(url.path, forKey: "GlobalCustomStorageURL")
            } else {
                UserDefaults.standard.removeObject(forKey: "GlobalCustomStorageURL")
            }
        }
    }

    var currentBaseRoot: URL {
        globalCustomStorageURL ?? defaultWorkspaceRoot()
    }

    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    let composeTabSnapshotSubject = PassthroughSubject<ComposeTabState, Never>()
    let fileManager: WorkspaceFilesViewModel
    let promptViewModel: PromptViewModel
    @ObservationIgnored var workspaceSearchService: WorkspaceSearchService
    @ObservationIgnored var awaitWorkspaceFileResources: (@MainActor (UUID) async -> Bool)?
    /// Non-nil only in production composition; nil is the isolated legacy test owner.
    let domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient?
    /// Process-owned lightweight workspace catalog shared across windows bound to the same runtime.
    let workspaceCatalogStore: WorkspaceCatalogStore?
    /// Local storage owns temporary workspaces and standalone managers without a domain client.
    func ownsLocalPersistence(forActiveWorkspace workspaceID: UUID) -> Bool {
        guard activeWorkspaceID == workspaceID, let workspace = activeWorkspace, workspace.id == workspaceID else { return false }
        return workspace.isEphemeral || domainWorkspaceAuthorityClient == nil
    }

    let workspaceActivityCoordinator: WorkspaceActivityCoordinator
    @ObservationIgnored private weak var windowRegistry: (any WorkspaceWindowRegistry)?

    var resolvedWindowRegistry: (any WorkspaceWindowRegistry)? {
        windowRegistry ?? WorkspaceWindowRegistryAccess.current
    }

    let workspaceAgentAdmissionCoordinator: WorkspaceAgentAdmissionCoordinator
    @ObservationIgnored var agentSessionProjectionReconciler: ((
        _ projectedWorkspaces: [WorkspaceModel],
        _ currentWorkspaces: [WorkspaceModel],
        _ repairBaselines: [UUID: AgentSessionLifecycleAuthority.ProjectionRepairBaseline]
    ) -> AgentSessionLifecycleAuthority.ProjectionOutcome)?
    /// Returns true when an unbound compose tab in the active workspace is an active unsent
    /// Agent foreground composer owned by this window and must survive canonical projections.
    @ObservationIgnored var isLocalForegroundDraftComposeTab: ((_ workspaceID: UUID, _ tabID: UUID) -> Bool)?
    @ObservationIgnored var lastDomainProjectionSequence: UInt64 = 0
    @ObservationIgnored lazy var checkoutRefreshService = WorkspaceCheckoutRefreshService(
        store: fileManager.workspaceFileContextStore,
        searchService: workspaceSearchService
    )
    @ObservationIgnored weak var selectionCoordinator: WorkspaceSelectionCoordinator?

    #if DEBUG
        @ObservationIgnored var workspacePersistenceOutcomeOverrideForTesting: WorkspacePersistenceOutcome?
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

    func setLocalForegroundDraftComposeTabPredicate(
        _ predicate: @escaping (_ workspaceID: UUID, _ tabID: UUID) -> Bool
    ) {
        isLocalForegroundDraftComposeTab = predicate
    }

    var liveUISelectionRevision: UInt64 {
        fileManager.selectionStateRevision
    }

    var isChatBusy: Bool = false
    private(set) var tabsWithActiveChat: Set<UUID> = []
    private(set) var pendingSwitchConfirmation: WorkspaceSwitchConfirmation?
    private(set) var workspaceSwitchOverlayState: WorkspaceSwitchOverlayState?
    private(set) var isWorkspaceSwitchOverlayVisible: Bool = false
    private(set) var activeWorkspaceSwitch: WorkspaceSwitchActivity?
    private(set) var lastWorkspaceSwitchBlockageReport: WorkspaceSwitchBlockageReport?
    private(set) var pendingWorkspaceSwitchBlockedNotice: WorkspaceSwitchBlockedNotice?
    let instanceID = UUID()
    struct PendingSwitchConfirmationRequest {
        let operationID: UUID
        let confirmationID: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    struct WorkspaceSearchReadinessWaiter {
        let ticket: WorkspaceSearchReadinessTicket
        let admission: WorkspaceReadinessAdmission
        let continuation: CheckedContinuation<WorkspaceSearchReadinessTicket, any Error>
        let timeoutTask: Task<Void, Never>
    }

    @ObservationIgnored var pendingSwitchConfirmationRequest: PendingSwitchConfirmationRequest?
    let switchSessionRegistry = WorkspaceSwitchSessionRegistry()
    @ObservationIgnored private(set) weak var agentSwitchSessionProvider: AgentModeWorkspaceSwitchSessionProvider?
    let switchTimingPolicy: WorkspaceSwitchTimingPolicy

    #if DEBUG
        @ObservationIgnored var workspaceSwitchPhaseDidChangeHandlerForTesting: ((WorkspaceSwitchPhase) -> Void)?
        @ObservationIgnored var workspaceSwitchRecoveryWillBeginHandlerForTesting: (@MainActor () async -> Void)?
        @ObservationIgnored var workspaceSwitchReadinessDidInvalidateHandlerForTesting: (@MainActor () async -> Void)?
        @ObservationIgnored var workspaceHydrationGenerationDidAdvanceHandlerForTesting: (@MainActor () -> Void)?
        @ObservationIgnored var workspaceRootHydrationWillSpawnHandlerForTesting: (@MainActor (UUID) async -> Void)?
        @ObservationIgnored var workspaceRootCatalogDidCaptureRootsHandlerForTesting: (@MainActor () async -> Void)?
        @ObservationIgnored var workspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting: (@MainActor (UUID) async -> Void)?
        @ObservationIgnored var workspaceSwitchDidFinishHandlerForTesting: (@MainActor (UUID?) -> Void)?
    #endif

    struct WorkspaceDidSwitchListener {
        let token: UUID
        let label: String
        let listener: (WorkspaceModel?) -> Void
    }

    struct BeforeSaveListener {
        let token: UUID
        let listener: (WorkspaceModel) -> Void
    }

    struct WorkspaceRootHydrationResult {
        let request: WorkspaceRootLoadRequest
        let presentation: WorkspaceFileContextStore.RootPresentationHandoff?
        let failure: WorkspaceRootLoadFailure?
        let wasCancelled: Bool
    }

    #if DEBUG
        struct WorkspaceOpenTrace {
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

        @ObservationIgnored var currentWorkspaceOpenTrace: WorkspaceOpenTrace?
        @ObservationIgnored var lastWorkspaceOpenTrace: WorkspaceOpenTrace?
        @ObservationIgnored var codemapFullLoadCorrelation: CodemapFullLoadCorrelation?
    #endif

    @ObservationIgnored var workspaceDidSwitchListeners: [WorkspaceDidSwitchListener] = []
    /// A settled authority selection needs numbering, but is not a completed workspace switch.
    /// Delivered synchronously after installation to the registered window's numbering owner.
    @ObservationIgnored var onSettledProjectedWorkspaceSelection: ((WorkspaceModel?) -> Void)?
    /// Multiple callbacks that will be triggered before saving the active workspace.
    @ObservationIgnored var beforeSaveListeners: [BeforeSaveListener] = []
    @ObservationIgnored var composeTabApplyTask: Task<Void, Never>?
    @ObservationIgnored var composeTabApplyTaskID = UUID()
    @ObservationIgnored var composeTabApplyTaskTabID: UUID?
    @ObservationIgnored var inFlightComposeTabPresentations: [UUID: WorkspaceSelectionIdentity] = [:]
    func composeTabSnapshotPublisher() -> AnyPublisher<ComposeTabState, Never> {
        composeTabSnapshotSubject.eraseToAnyPublisher()
    }

    /// Returns a publisher that only emits snapshots for the specified tab ID
    func composeTabSnapshotPublisher(for tabID: UUID) -> AnyPublisher<ComposeTabState, Never> {
        composeTabSnapshotSubject
            .filter { $0.id == tabID }
            .eraseToAnyPublisher()
    }

    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var pollTimerSaveTask: Task<Void, Never>?
    let pollInterval: TimeInterval = 30.0
    enum GitDataRootLoadMode {
        case inline
        case deferredAfterSwitch
    }

    enum WorkspaceFolderInitialUnloadMode {
        case perform
        case skipPreviouslyCompleted
    }

    @ObservationIgnored private(set) var isSwitchingWorkspace = false
    nonisolated let workspaceSearchReadinessFence = WorkspaceSearchReadinessFence()
    private(set) var workspaceSearchReadinessState: WorkspaceSearchReadinessState = .idle {
        didSet {
            let ticket = workspaceSearchReadinessState.isSearchAdmissible
                ? workspaceSearchReadinessState.ticket
                : nil
            workspaceSearchReadinessFence.publish(ticket)
            reconcileWorkspaceSearchReadinessWaiters()
        }
    }

    @ObservationIgnored var workspaceHydrationGeneration: UInt64 = 0
    @ObservationIgnored var workspaceSearchReadinessWaiters: [UUID: WorkspaceSearchReadinessWaiter] = [:]
    @ObservationIgnored var postCatalogRootWorkTasks: [UInt64: [Task<WorkspaceRootLoadFailure?, Never>]] = [:]
    @ObservationIgnored var returnToEmptyAfterSwitchCancellationOperationID: UUID?
    @ObservationIgnored var deletionCancellationTokenByWorkspaceSwitchOperationID: [UUID: WorkspaceDeletionCancellationToken] = [:]
    @ObservationIgnored var committedWorkspaceSwitchOperationID: UUID?
    @ObservationIgnored var recoveringWorkspaceSwitchOperationID: UUID?
    @ObservationIgnored var rootsUnloadedWorkspaceSwitchOperationID: UUID?
    /// Cancelled loads remain owned until their exact root cleanup completes.
    @ObservationIgnored var postSwitchGitDataLoadTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var isRefreshing: Bool = false
    @ObservationIgnored var rootRefreshOperationID: UUID?
    // Tracked reload tasks and tokens
    @ObservationIgnored var reloadWorkspacesTask: Task<Void, Never>?
    @ObservationIgnored var reloadPresetsTask: Task<Void, Never>?
    @ObservationIgnored var reloadWorkspacesToken: UUID?
    @ObservationIgnored var reloadPresetsToken: UUID?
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
        workspaceCatalogStore: WorkspaceCatalogStore? = nil,
        windowRegistry: (any WorkspaceWindowRegistry)? = nil,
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
        self.workspaceCatalogStore = workspaceCatalogStore
        self.windowRegistry = windowRegistry
        self.workspaceActivityCoordinator = workspaceActivityCoordinator
            ?? (windowRegistry ?? WorkspaceWindowRegistryAccess.current)?.workspaceActivityCoordinator
            ?? WorkspaceActivityCoordinator()
        self.workspaceAgentAdmissionCoordinator = workspaceAgentAdmissionCoordinator
        self.switchTimingPolicy = switchTimingPolicy
        self.promptViewModel.attachWorkspaceManager(self)
        self.fileManager.setWorkspaceManager(self)

        if let path = WorkspaceStoragePreference.customStoragePath() {
            globalCustomStorageURL = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: URL(fileURLWithPath: path))
        }

        // Track when the file selection changes to detect if active preset is dirty
        fileManager.events.selectedFilesChanges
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

        fileManager.events.codemapAutoEnabledChanges
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self, !self.isSwitchingWorkspace else { return }
                bumpStateVersion(for: activeWorkspaceID)
                // No disk save here - publish in-memory snapshot for mirroring
                publishActiveComposeTabSnapshot(commitToMemory: true)
            }
            .store(in: &cancellables)

        promptViewModel.promptTextChanges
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
        fileManager.events.selectionSlicesByFileIDChanges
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

        let corpusLoadSpan = StartupPhaseLog.begin(
            .workspaceCorpusLoad,
            window: domainWorkspaceAuthorityClient?.windowID
        )
        if domainWorkspaceAuthorityClient != nil {
            // Authority-backed windows receive their catalog asynchronously from the shared
            // process authority via DomainWorkspacePresentationBridge; never traverse the legacy
            // workspace index or decode every workspace.json synchronously on MainActor per window.
            workspaces = []
            #if DEBUG
                if let initStartMS {
                    restorePerfRecorder.log(
                        "workspaceManager.init managerID=\(instanceID.uuidString.prefix(8)) authorityBacked=true skippedLegacyCorpus=true totalBeforeDefaultSwitch=\(restorePerfRecorder.formatElapsedMS(since: initStartMS))"
                    )
                }
            #endif
            corpusLoadSpan.end(extraFields: ["entries": 0, "loaded": 0, "skipped_authority": 1])
        } else {
            #if DEBUG
                let indexLoadStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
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
                            scheduleNormalizationWriteback: true,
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
            publishChooserRows(.init(workspaces: loaded, source: .local), refresh: .current)
            corpusLoadSpan.end(extraFields: ["entries": indexEntries.count, "loaded": loaded.count])
            recordRepoPathBaselines(for: loaded)
        }

        startPollTimer()

        fileManager.allFoldersUnloadedPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.handleAllFoldersUnloaded()
            }
            .store(in: &cancellables)

        // Listen for workspace list changes from other windows (legacy/bridgeless fallback only:
        // authority-backed windows with a presentation bridge receive incremental updates from
        // DomainWorkspaceContextAuthority and WorkspaceCatalogStore without full-disk reload storms).
        NotificationCenter.default.publisher(for: .workspaceListDidChange)
            .sink { [weak self] notification in
                guard
                    let self,
                    domainWorkspaceAuthorityClient == nil || domainCatalogRefreshRequest == nil,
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

        // Listen for preset changes from other windows (legacy/bridgeless fallback only:
        // authority-backed windows already receive preset updates via the authority stream).
        NotificationCenter.default.publisher(for: .workspacePresetsDidChange)
            .sink { [weak self] notification in
                guard
                    let self,
                    domainWorkspaceAuthorityClient == nil || domainCatalogRefreshRequest == nil,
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

        _ = performInitialWorkspaceActivation
        completeInitialization()
    }

    deinit {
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

    func startPollTimer() {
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

    func performPollTimerSave(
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
            let liveWindowCount = resolvedWindowRegistry?.countWindowsShowing(workspaceId: activeWorkspaceID) ?? 0
            #if DEBUG
                let windowCount = pollTimerWindowCountOverrideForTesting ?? liveWindowCount
            #else
                let windowCount = liveWindowCount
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
    func stopPollTimer() {
        pollTimer?.invalidate()
        pollTimer = nil
        pollTimerSaveGeneration &+= 1
    }

    func currentOwnSaveFence(workspaceID: UUID) -> OwnSaveFence {
        OwnSaveFence(
            global: ownSaveFenceGeneration,
            workspace: ownSaveFenceByWorkspaceID[workspaceID, default: 0]
        )
    }

    func isOwnSaveFenceCurrent(_ fence: OwnSaveFence?, workspaceID: UUID) -> Bool {
        guard let fence else { return true }
        return fence == currentOwnSaveFence(workspaceID: workspaceID)
    }

    /// Waits for an own save to finish without cancelling it. If the waiting caller is cancelled
    /// first, only the wait ends (the save keeps running under its owner) and this throws
    /// `CancellationError`, so a cancelled admission never holds its lease on another task's write.
    static func awaitOwnSaveCompletion(_ task: Task<Void, Never>) async throws {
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
    func ownTrackedSaveTasks(workspaceID: UUID) -> [Task<Void, Never>] {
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

    #if DEBUG
        @ObservationIgnored var workspaceRootHydrationDidReceiveRootForTesting: (@MainActor (UUID, UUID) async -> Void)?
        @ObservationIgnored var postSwitchGitDataLoadShutdownWillJoinForTesting: ((Int) -> Void)?
    #endif

    @ObservationIgnored var domainAuthorityIssuePublicationGeneration: UInt64 = 0
    @ObservationIgnored var latestDomainAuthorityIssuePublication: DomainWorkspaceAuthorityIssue?

    #if DEBUG
        /// Awaited before the base capture reads the authority, so tests can order it.
        @ObservationIgnored var recoveryBackupBaseCaptureGateForTesting: (@MainActor () async -> Void)?
    #endif

    // MARK: Accepted catalog application (#1142)

    /// Last accepted reconciliation (full or metadata); zero means none. This is internal membership
    /// evidence for caches and metadata eligibility, never chooser readiness by itself.
    @ObservationIgnored private(set) var domainCatalogReconciliationGeneration: UInt64 = 0
    @ObservationIgnored var acceptedCatalogMembership: (available: Set<UUID>, unavailable: Set<UUID>)?
    @ObservationIgnored var catalogApplicationDepth = 0
    @ObservationIgnored var hasAcceptedCompleteChooserCatalog = false
    /// Incomplete accepted row sets (last-complete when available) receive only local deltas.
    @ObservationIgnored var chooserRetainsLastCompleteRows = false
    @ObservationIgnored var chooserOpeningCheck: (
        id: UUID, targets: Set<WorkspaceOpeningAvailability.Target>, task: Task<Void, Never>
    )?
    /// Set by unaccepted bulk replacement or an uncertain save; only an accepted complete full
    /// reconciliation clears it, so metadata/self-echo cannot certify unresolved retained state.
    private(set) var requiresFullCatalogReconciliation = false

    #if DEBUG
        @ObservationIgnored var didPrepareFullCatalogForTesting: ((Bool) async -> Void)?
        @ObservationIgnored var catalogRecordDecodeFailureForTesting: ((UUID) -> Error?)?
        @ObservationIgnored var beforeAuthorityRestoreSavedReadForTesting: ((UUID?) async -> Void)?
    #endif

    // MARK: Catalog failure identity (#1142)

    @ObservationIgnored var domainCatalogAttemptGeneration: UInt64 = 0
    @ObservationIgnored var domainCatalogFailureReportVersion: UInt64 = 0
    /// Latest resolved (accepted or reported) attempt and latest accepted catalog, for ordering/coverage.
    @ObservationIgnored var lastResolvedDomainCatalogAttempt: (sequence: UInt64, generation: UInt64) = (0, 0)
    @ObservationIgnored var lastAcceptedDomainCatalog: (sequence: UInt64, catalogRevision: UInt64)?
    /// Advances on every `reportDomainProjectionFailure`, even when the publisher deduplicates content.
    @ObservationIgnored var domainProjectionReportGeneration: UInt64 = 0

    #if DEBUG
        @ObservationIgnored var beforeFailedSaveCatalogApplicationForTesting: ((DomainWorkspaceCatalogSnapshot) -> Void)?
    #endif

    // MARK: - Encapsulated State Mutators (preserving private(set) boundaries)

    func setWorkspaceChooserPresentation(_ presentation: WorkspaceChooserPresentation) {
        events.chooserPublication.current = presentation
    }

    func setDomainWorkspaceAuthorityIssue(_ issue: DomainWorkspaceAuthorityIssue?) {
        events.sendDomainWorkspaceAuthorityIssue(issue)
        domainWorkspaceAuthorityIssue = issue
    }

    func setRecoveryBackupBlock(_ block: WorkspaceRecoveryBackupBlock, for workspaceID: UUID) {
        guard recoveryBackupBlocks[workspaceID] != block else { return }
        recoveryBackupBlocks[workspaceID] = block
    }

    @discardableResult
    func removeRecoveryBackupBlock(for workspaceID: UUID) -> WorkspaceRecoveryBackupBlock? {
        recoveryBackupBlocks.removeValue(forKey: workspaceID)
    }

    func replaceRecoveryBackupBlocks(_ blocks: [UUID: WorkspaceRecoveryBackupBlock]) {
        recoveryBackupBlocks = blocks
    }

    func setPendingConsolidatedRestoreIDs(_ ids: Set<UUID>) {
        pendingConsolidatedRestoreIDs = ids
    }

    func setActiveWorkspaceID(_ id: UUID?) {
        activeWorkspaceID = id
    }

    func incrementDomainAuthorityHealthGeneration() {
        domainAuthorityHealthGeneration += 1
    }

    func incrementSelectionMirrorContextRevision() {
        selectionMirrorContextRevision &+= 1
    }

    func markInitialized() {
        isInitialized = true
    }

    func setTabsWithActiveChat(_ tabIDs: Set<UUID>) {
        tabsWithActiveChat = tabIDs
    }

    func setPendingSwitchConfirmation(_ confirmation: WorkspaceSwitchConfirmation?) {
        pendingSwitchConfirmation = confirmation
    }

    func setWorkspaceSwitchOverlay(state: WorkspaceSwitchOverlayState?, visible: Bool) {
        workspaceSwitchOverlayState = state
        isWorkspaceSwitchOverlayVisible = visible
    }

    func setActiveWorkspaceSwitch(_ activity: WorkspaceSwitchActivity?) {
        events.sendActiveWorkspaceSwitch(activity)
        activeWorkspaceSwitch = activity
    }

    func setLastWorkspaceSwitchBlockageReport(_ report: WorkspaceSwitchBlockageReport?) {
        lastWorkspaceSwitchBlockageReport = report
    }

    func setPendingWorkspaceSwitchBlockedNotice(_ notice: WorkspaceSwitchBlockedNotice?) {
        pendingWorkspaceSwitchBlockedNotice = notice
    }

    func setAgentSwitchSessionProvider(_ provider: AgentModeWorkspaceSwitchSessionProvider?) {
        agentSwitchSessionProvider = provider
    }

    func setIsSwitchingWorkspace(_ switching: Bool) {
        isSwitchingWorkspace = switching
    }

    func setWorkspaceSearchReadinessState(_ state: WorkspaceSearchReadinessState) {
        workspaceSearchReadinessState = state
    }

    func incrementDomainCatalogReconciliationGeneration() {
        domainCatalogReconciliationGeneration += 1
    }

    func setRequiresFullCatalogReconciliation(_ required: Bool) {
        requiresFullCatalogReconciliation = required
    }

    // MARK: - Subclass-Overridable Entry Points

    @discardableResult
    func requestRootReconciliation(workspaceID: UUID, allowsRefresh: Bool = false) -> WorkspaceRootReconciliationTicket? {
        performRequestRootReconciliation(workspaceID: workspaceID, allowsRefresh: allowsRefresh)
    }

    func markWorkspaceDirty() {
        bumpStateVersion(for: activeWorkspaceID)
    }

    func checkIfActivePresetIsDirty(with newSelection: [FileViewModel]) {
        performCheckIfActivePresetIsDirty(with: newSelection)
    }

    /// Performs one selection mirror attempt. The coordinator owns identity fencing and repair.
    @MainActor
    func applySelectionMirrorAttempt(
        _ selection: StoredSelection,
        forTabID tabID: UUID,
        workspaceID: UUID
    ) async {
        await performApplySelectionMirrorAttempt(selection, forTabID: tabID, workspaceID: workspaceID)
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
