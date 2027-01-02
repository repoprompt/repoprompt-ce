import CoreServices
import Dispatch
import Foundation
import RepoPromptCodeMapCore
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceCore
#if DEBUG
    import CryptoKit
#endif

package actor WorkspaceFileContextStore {
    let restorePerfRecorder: any WorkspaceRestorePerfRecording
    /// Immutable, Sendable per-store dependency; synchronous callers do not access actor state.
    package nonisolated let perfRecorder: any AgentModePerfRecording

    #if DEBUG
        var rootLoadWillStartHandler: (@Sendable (String) async -> Void)?
        var rootLoadWillReturnHandlerForTesting: (@Sendable (String, UUID) async -> Void)?
        var rootLoadWaiterDidEnterHandlerForTesting: (@Sendable (String, Bool) -> Void)?
        var observeRepositoryExcludesWillBeginHandlerForTesting: (@Sendable (UUID, String) async -> Void)?
        var rootLoadCleanupTaskDidLaunchHandlerForTesting: (@Sendable (Task<Void, Never>) -> Void)?
        enum RootLoadSettlementPhase: Equatable {
            case flightCleanup
            case sharedDelivery
        }

        var rootLoadSettlementHandlerForTesting: (@Sendable (String, RootLoadSettlementPhase) async -> Void)?
        var sessionWorktreeDrainDidEnterLoadFlightWaitHandler: (@Sendable () -> Void)?
        var sessionWorktreeDrainLoadFlightWaiterCount = 0
        var rootLoadDidJoinInFlightHandler: (@Sendable (String) async -> Void)?
        var rootUnloadDidDetachHandler: (@Sendable ([String]) async -> Void)?
        var ensureIndexedFilesEligibilityDidResolveHandler: (@Sendable (UUID, String) async -> Void)?
        var contextBuilderSelectionCandidateEligibilityDidResolveHandler: (@Sendable (UUID) async -> Void)?
        var contextBuilderSelectionCandidateDidRegisterHandler: (@Sendable (UUID, String) async -> Void)?
        var publishedGitArtifactIngressDidRegisterHandler: (@Sendable (UUID, String) async -> Void)?
        var interactiveReadFingerprintDidResolveHandler: (@Sendable () async -> Void)?
        var explicitMaterializationDidAcquireCodemapFenceHandler: (@Sendable (FileSystemService) async -> Void)?
        var postWriteCatalogRegistrationDidBeginHandler: (@Sendable (UUID, String) async -> Void)?
        var watcherSinkWillApplyHandler: (@Sendable (UUID) async -> Void)?
        var storeEditDeferredPublicationDidRegisterHandler: (@Sendable (UUID, String) async -> Void)?
        var createFilePostDiskWriteHandlerForTesting: (@Sendable (UUID, String) async throws -> Void)?
        var publisherIngressWillWaitHandler: (@Sendable (Set<UUID>) async -> Void)?
        var watcherPublisherIngressDidOpenHandler: (@Sendable (UUID, UUID) async -> Void)?
        var watcherInfrastructureDidJoinFlightHandler: (@Sendable (UUID, UUID) async -> Void)?
        var watcherServiceStateWillReconcileHandler: (@Sendable (UUID, Bool) async -> Void)?
        var watcherStopWillBeginHandler: (@Sendable (UUID) async -> Void)?
        var wrappedWatcherRecoveryDidSnapshotManagedOnlyIgnoredFilePathsHandler: (@Sendable (UUID) async -> Void)?
        var wrappedWatcherRecoveryWillRestoreLatestManagedOnlyIgnoredFilePathsHandler: (@Sendable (UUID) async -> Void)?
        var postWriteCatalogRegistrationDidReturnHandler: (@Sendable (UUID, String) async -> Void)?
        var rootUnloadTerminationDidCompleteHandler: (@Sendable (WorkspaceRootUnloadTerminationDiagnostics) async -> Void)?
        var appliedIngressDidCaptureWatermarksHandler: (@Sendable ([UUID: UInt64]) async -> Void)?
        var scopedIngressBarrierWillFlushHandler: (@Sendable (UUID) async -> Void)?
        enum ExactFileGateTargetForTesting {
            case candidateProbe(
                purpose: ExactFileCandidatePurpose,
                rootID: UUID,
                serialPosition: Int
            )
            case suspension(point: ExactFileSuspensionPoint, rootID: UUID)
        }

        struct ExactFileGateForTesting {
            let target: ExactFileGateTargetForTesting
            let wait: @Sendable () async -> Void
        }

        var exactFileGateForTesting: ExactFileGateForTesting?
        var codemapPresentationRenderHookForTesting: (
            @Sendable (WorkspaceCodemapFrozenPresentationBundleID) async -> Void
        )?
        var watcherActivationFailurePointForNewServicesForTesting: FileSystemService.WatcherActivationFailurePoint?
        var seededShardPreparationShouldFailForTesting = false
        var pendingSeededRootDidBecomeReadyHandler: (@Sendable (String) async -> Void)?
        var pendingSeededRootDidActivateHandler: (@Sendable (String) async -> Void)?
        var seededPublicationActivationShouldFailForTesting = false
        var publishedSeededAuthorityFullCrawlCountsByRootID: [UUID: Int] = [:]
        var scopedIngressBarrierLaunchCountsByRootID: [UUID: Int] = [:]
        var scopedIngressBarrierJoinCountsByRootID: [UUID: Int] = [:]
        var scopedIngressBarrierSuccessorCountsByRootID: [UUID: Int] = [:]
        var scopedIngressBarrierCoalescedSuccessorCountsByRootID: [UUID: Int] = [:]
        var scopedIngressBarrierCompletionCountsByRootID: [UUID: Int] = [:]
        var scopedIngressBarrierNoopCountsByRootID: [UUID: Int] = [:]
        var scopedIngressBarrierTotalWaitMillisecondsByRootID: [UUID: UInt64] = [:]
        var scopedIngressBarrierMaxWaitMillisecondsByRootID: [UUID: UInt64] = [:]
        var lastCompletedScopedIngressBarrierByRootID: [UUID: ScopedIngressBarrierDebugSnapshot.Completed] = [:]
        var publicationInvalidationHistoryByRootID: [UUID: PublicationInvalidationHistoryState] = [:]
        var rootCrawlCountsByRootID: [UUID: Int] = [:]
        var nextCatalogInvalidationSequence: UInt64 = 0
        var catalogInvalidationHistory: [CatalogInvalidationDebugEvent] = []
        var catalogRebuildCount = 0
        var catalogRebuildFilterMicroseconds: UInt64 = 0
        var catalogRebuildSortMicroseconds: UInt64 = 0
        var catalogRebuildFileSortMicroseconds: UInt64 = 0
        var catalogRebuildFolderSortMicroseconds: UInt64 = 0
        var catalogRebuildSortResidualMicroseconds: UInt64 = 0
        var catalogRebuildSortReconciliationDeltaMicroseconds: Int64 = 0
        var catalogRebuildSortInvocationCount = 0
        var catalogRebuildSortFileInputCount = 0
        var catalogRebuildSortFolderInputCount = 0
        var catalogRebuildMaterializationMicroseconds: UInt64 = 0
        var catalogRebuildPathIndexKeyMicroseconds: UInt64 = 0
        var catalogRebuildPathIndexConstructionMicroseconds: UInt64 = 0
        var catalogRebuildCompositionCacheResidualMicroseconds: UInt64 = 0
        var catalogRebuildTotalMicroseconds: UInt64 = 0
        var catalogRebuildLastFileCount = 0
        var catalogRebuildLastRootCount = 0
        var rootCatalogShardBuildCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardFullPathIndexBuildCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardOverlayPathIndexBuildCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardPatchCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardAuthoritativeRebuildCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardFallbackCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardFallbackReasonCountsByRootID: [UUID: [RootCatalogShardFallbackReason: Int]] = [:]
        var rootCatalogShardFallbackLifetimeIDsByRootID: [UUID: UUID] = [:]
        var rootCatalogShardBackstopCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardMaxLiveGenerationCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardSingleShardCompositionReuseCount = 0
        var rootCatalogShardGenericMergeElementVisitCount = 0
        var rootCatalogShardShadowComparisonCount = 0
        var rootCatalogShardShadowMismatchCount = 0
        var rootCatalogShardLastShadowByteCount = 0
        var primaryRootQueryabilityFailuresForTesting: [UUID: PrimaryRootQueryabilityFailureForTesting] = [:]
        var rootLifetimeTokenWillRevokeHandlerForTesting: (@Sendable (UUID, Bool) -> Void)?
    #endif

    var rootLifetimeTokensByID: [UUID: WorkspaceContextRootLifetimeToken] = [:]
    var rootStatesByID: [UUID: RootState] = [:]

    package struct RootRetention {
        let id: UUID
        let lifetimeTokens: [WorkspaceContextRootLifetimeToken]

        /// Synchronous revocation of the exact roots retained by this receipt. This does not
        /// prove receipt ownership or workspace admission; the lease must still be unreleased.
        package var rootLifetimesAreCurrent: Bool {
            lifetimeTokens.allSatisfy(\.isCurrent)
        }
    }

    struct RetainedRootLifetime: Hashable {
        let rootID: UUID
        let lifetimeID: UUID
    }

    var rootRetentions: [UUID: Set<RetainedRootLifetime>] = [:]
    var rootRetentionCounts: [RetainedRootLifetime: Int] = [:]
    var deferredRootUnloads: Set<RetainedRootLifetime> = []

    package struct RootPresentationHandoff {
        package let store: WorkspaceFileContextStore
        package let root: WorkspaceRootRecord
        let id: UUID
        let lifetimeID: UUID
        let attachmentGeneration: UInt64
    }

    struct RootPresentationState {
        var deliveryGeneration: UInt64 = 0
        var attachmentGeneration: UInt64 = 0
        var pendingHandoffs = Set<UUID>()
        var attachedViewports = Set<DomainWorkspaceViewportID>()
        var runtimePresentationRetentions = Set<UUID>()

        var isPresented: Bool {
            !attachedViewports.isEmpty || !runtimePresentationRetentions.isEmpty
        }

        var deliveryWaiters: RootLoadFlightWaiterTracker?

        var blocksRemoval: Bool {
            isPresented || !pendingHandoffs.isEmpty || deliveryWaiters?.hasActiveWaiters() == true
        }
    }

    var rootPresentations: [RetainedRootLifetime: RootPresentationState] = [:]
    var rootIDsByStandardizedPath: [String: UUID] = [:]
    var foldersByID: [UUID: WorkspaceFolderRecord] = [:]
    var filesByID: [UUID: WorkspaceFileRecord] = [:]
    var folderIDsByStandardizedFullPath: [String: UUID] = [:]
    var fileIDsByStandardizedFullPath: [String: UUID] = [:]
    var managedOnlyFileIDs = Set<UUID>()
    var managedOnlyFolderIDs = Set<UUID>()
    var rootLoadOrder: [UUID] = []
    var unloadingRootPaths: Set<String> = []
    var unloadWaitersByRootPath: [String: [UUID: CheckedContinuation<Void, Error>]] = [:]
    var rootLoadFlightsByPath: [String: RootLoadFlight] = [:]
    var rootLoadConfigurationsByPath: [String: RootLoadConfiguration] = [:]
    var unfinalizedLoadedRootIDs = Set<UUID>()
    var catalogGenerationsByScope: [WorkspaceLookupRootScope: UInt64] = [
        .visibleWorkspace: 0,
        .visibleWorkspacePlusGitData: 0,
        .allLoaded: 0
    ]
    var catalogGenerationsByRootID: [UUID: UInt64] = [:]
    var fileExtensionSummariesByRootID: [UUID: FileExtensionCatalogSummary] = [:]
    var sessionCatalogGenerationStatesByScope: [WorkspaceLookupRootScope: SessionCatalogGenerationState] = [:]
    var nextSessionCatalogGeneration: UInt64 = 0
    var nextSessionCatalogGenerationAccessSequence: UInt64 = 0
    var searchCatalogSnapshotsByScope: [WorkspaceLookupRootScope: SearchCatalogSnapshotCacheEntry] = [:]
    var nextSearchCatalogSnapshotAccessSequence: UInt64 = 0
    var publishedRootCatalogShardsByRootID: [UUID: RootCatalogShard] = [:]
    var inFlightCodemapGraphIndexCatalogShardBuilds: [CodemapGraphIndexCatalogShardFlightKey: CodemapGraphIndexCatalogShardFlight] = [:]
    struct RootSeedSearchShadow {
        let scope: WorkspaceRootSeedShadowScope
        let control: WorkspaceProjectedPathSearchShadowControl
    }

    var rootSeedSearchShadowsByRootID: [UUID: RootSeedSearchShadow] = [:]
    var rootCatalogShardWeakReferencesByRootID: [UUID: [WeakRootCatalogShardReference]] = [:]
    var rootCatalogShardDeltaStatesByRootID: [UUID: RootCatalogShardDeltaState] = [:]
    var pathMatchSnapshotIdentitiesByScope: [WorkspaceLookupRootScope: PathMatchCacheIdentity] = [:]
    var staticPathMatchSnapshotsByScope: [WorkspaceLookupRootScope: StaticPathMatchSnapshotCacheEntry] = [:]
    var nextStaticPathMatchSnapshotAccessSequence: UInt64 = 0
    let storeBackedSearchLane: StoreBackedWorkspaceSearchLane
    let rootReusableSnapshotCoordinator: WorkspaceRootReusableSnapshotCoordinator
    let rootMaterializationHintEvaluator: WorkspaceRootMaterializationHintEvaluator
    let rootSeedPlanner: WorkspaceRootSeedPlanner
    let workspaceStateAuthority: GitWorkspaceStateAuthority
    let worktreeSeedGitService: any WorkspaceGitClient
    let fileSystemFactory: WorkspaceFileSystemServiceFactory
    let searchDecodedContentCache = WorkspaceSearchDecodedContentCache()
    let interactiveReadCache = WorkspaceInteractiveReadCache()
    let searchContentSchedulerOwnerID = UUID()
    let interactiveReadSchedulerOwnerID = UUID()
    #if os(macOS)
        let searchContentMemoryPressureSource: DispatchSourceMemoryPressure
    #endif
    var searchContentInvalidationEpochsByFileID: [UUID: UInt64] = [:]
    var nextSearchContentInvalidationEpoch: UInt64 = 0
    var activePublicationInvalidationBatch: PublicationInvalidationBatch?
    static let maxCachedSearchCatalogSnapshotScopes = 16
    static let maxCachedStaticPathMatchSnapshotScopes = 16
    static let maxCachedSessionCatalogGenerationStates = 32
    /// Bounds tracked shard objects across overlapping readers/index builds, not independent
    /// array/index storage. Reclaim old cache-owned leases first; at the remaining reader cap,
    /// callers receive an authoritative uncached rebuild until those ARC leases drain.
    static let maxLiveRootCatalogShardGenerationsPerRoot = 8
    // The checked-in WI-3 baseline (`docs/investigations/mcp-tool-throughput-wi3-baseline-2026-06-11.md`)
    // records authoritative catalog rebuild work in roots/files, and its fixture
    // proves a three-file/two-root rebuild, but it does not establish a multi-record crossover.
    // Patch exactly one logical catalog record—the common single-file watcher case—and rebuild for
    // every broader batch until measured evidence supports increasing this deliberately conservative cap.
    static let maxRootCatalogShardPatchLogicalMutationCount = 1
    let pathMatchWorker = PathMatchWorker()
    let codemapRuntimeProvider: CodeMapArtifactRuntimeProvider.Factory
    let codemapLocalGitClassificationProbe: WorkspaceCodemapLocalGitClassificationProbe
    let codemapGitEligibilityProbe: WorkspaceCodemapGitEligibilityProbe
    let codemapGraphIndexBuildRetryPolicy: CodemapGraphIndexBuildRetryPolicy
    package var nonGitCodeMapsEnabled: Bool
    package var codeMapsGloballyDisabled: Bool
    var codeMapsGlobalSettingRevision: UInt64 = 0
    var nonGitSettingRevision: UInt64 = 0
    var codeMapsGlobalTransitionID = UUID()
    let selectionGraphFactory: WorkspaceCodemapSelectionGraphFactory
    let selectionGraphQueryBudgetPolicy: WorkspaceCodemapAutomaticSelectionBudgetPolicy
    let automaticSelectionAccountingMaximum: Int
    let codemapDemandRequestHook: @Sendable (WorkspaceCodemapArtifactDemandTicket) async -> Void
    let codemapCancellationCleanupHook: @Sendable (WorkspaceCodemapArtifactDemandTicket) async -> Void
    let codemapReadyPublicationHook: @Sendable (WorkspaceCodemapArtifactDemandTicket) async -> Void
    let codemapGraphPublicationWaiter: @Sendable (WorkspaceCodemapRootEpoch) async -> Void
    let codemapDemandResultHook: @Sendable (
        WorkspaceCodemapArtifactDemandTicket,
        WorkspaceCodemapBindingDemandResult
    ) async -> WorkspaceCodemapBindingDemandResult
    let codemapAutomaticSelectionQueryHook: @Sendable (WorkspaceCodemapRootEpoch) async -> Void
    /// Positive filesystem admission evidence for one root epoch. It is revalidated before use,
    /// including for ready sessions, so a cached proof never bypasses root currentness.
    struct FilesystemCodemapEvidenceCacheEntry {
        let standardizedRootPath: String
        let proof: WorkspaceCodemapNonGitFilesystemProof
    }

    var codemapSessionsByRootEpoch: [WorkspaceCodemapRootEpoch: CodemapRootSession] = [:]
    var codemapEligibilityFlightsByRootEpoch: [
        WorkspaceCodemapRootEpoch: CodemapEligibilityFlight
    ] = [:]
    var codemapCompletedEligibilityByRootEpoch: [
        WorkspaceCodemapRootEpoch: CodemapCompletedEligibility
    ] = [:]
    var codemapGraphIndexBuildLaunchesByRootEpoch: [
        WorkspaceCodemapRootEpoch: CodemapGraphIndexBuildLaunch
    ] = [:]
    var codemapGraphIndexBuildRetriesByRootEpoch: [
        WorkspaceCodemapRootEpoch: CodemapGraphIndexBuildRetry
    ] = [:]
    var codemapGraphIndexRetryExhaustionByRootEpoch: [
        WorkspaceCodemapRootEpoch: CodemapGraphIndexRetryExhaustion
    ] = [:]
    var codemapRootAuthorityRecoveryFlightsByRootEpoch: [
        WorkspaceCodemapRootEpoch: CodemapRootAuthorityRecoveryFlight
    ] = [:]
    var codemapCatalogRecoveryRequirementsByRootEpoch: [
        WorkspaceCodemapRootEpoch: CodemapCatalogRecoveryRequirement
    ] = [:]
    /// Written when a detach takes an epoch's engine handle out of the live records without
    /// terminalizing it, read back by the unload that discharges it, and retired when a live
    /// session takes the epoch again. Not an admission fence: it records a handle the store still
    /// owes a release for, not outstanding work, so it must never gate setup, demand or builds.
    var codemapRetainedTerminalReleasesByRootEpoch: [
        WorkspaceCodemapRootEpoch: CodemapRetainedTerminalRelease
    ] = [:]
    var filesystemCodemapEvidenceByRootEpoch: [
        WorkspaceCodemapRootEpoch: FilesystemCodemapEvidenceCacheEntry
    ] = [:]
    #if DEBUG
        let codemapGraphIndexBuildLaunchPolicyForTesting: CodemapGraphIndexBuildLaunchPolicyForTesting
        var debugCodemapGraphIndexHoldOwners: [
            UUID: (rootEpoch: WorkspaceCodemapRootEpoch, engine: WorkspaceCodemapBindingEngine)
        ] = [:]
        var debugCodemapGraphIndexHoldExpiryTasks: [UUID: Task<Void, Never>] = [:]
        var codemapGraphIndexBuildStoreEvents: [CodemapGraphIndexBuildStoreEvent] = []
        var nextCodemapGraphIndexBuildStoreEventOrdinal: UInt64 = 0
        var codemapGraphIndexBuildStartHandler: (@Sendable (WorkspaceCodemapRootEpoch) async -> Void)?
        var codemapGraphIndexCatalogBuildHandler: (@Sendable (WorkspaceCodemapRootEpoch) async -> Void)?
        var codemapGraphIndexCatalogBuildSnapshotCountForTesting = 0
        var codeStructureSelectedMetadataResolutionRequestCountForTesting = 0
        var codemapPresentationCandidateRequestCountForTesting = 0
        var codemapArtifactDemandRequestCountForTesting = 0
        var codemapPresentationFreezeRequestCountForTesting = 0
        var codemapSetupTaskCreationCountForTesting = 0
        var codemapDemandTaskCreationCountForTesting = 0
        var codemapTargetedReadyFreezeCountForTesting = 0
        var codemapFullRootGraphFreezeCountForTesting = 0
        var filesInRootRequestCountForTesting = 0
        var fileTreeFolderSnapshotVisitCountForTesting = 0
        var indexDeltaPathsExistForTesting = false
        struct IndexDeltaPublicationWork {
            var ancestorMembershipProbes = 0
            var indexedFileVisits = 0
            var parentFolderProbes = 0
            var eventSortComparisons = 0
            var sharedRootInventoryRecords = 0
        }

        var indexDeltaPublicationWorkForTesting: IndexDeltaPublicationWork?
        var appliedIndexRecordLookupRequestCountForTesting = 0
        var appliedIndexRecordLookupRequestedRecordCountForTesting = 0
        var appliedIndexRootSnapshotRequestCountForTesting = 0
        var codemapPathInvalidationStageHandlerForTesting:
            (@Sendable (WorkspaceCodemapRootEpoch, UUID, CodemapPathInvalidationStage) async -> Void)?
        var discardedCodemapPathFenceReleaseCounterForTesting = 0
    #endif
    var codemapCleanupFlightsByRootID: [UUID: CodemapCleanupFlight] = [:]
    var codemapCleanupWaitersByCleanupID: [
        UUID: [UUID: CheckedContinuation<Void, Error>]
    ] = [:]
    var codemapPathInvalidationFlightsByRootEpoch: [
        WorkspaceCodemapRootEpoch: CodemapPathInvalidationFlight
    ] = [:]
    var activeCodemapPathInvalidationFlightIDs: Set<UUID> = []
    var codemapPathInvalidationWaitersByFlightID: [
        UUID: [UUID: CheckedContinuation<Void, Error>]
    ] = [:]
    var codemapPathFenceTokensByID: [UUID: CodemapPathFenceToken] = [:]
    var codemapRootMutationFenceTokensByRootEpoch: [
        WorkspaceCodemapRootEpoch: CodemapRootMutationFenceToken
    ] = [:]
    var codemapRootMutationFenceWaitersByRootEpoch: [
        WorkspaceCodemapRootEpoch: [UUID: CheckedContinuation<Void, Never>]
    ] = [:]
    var codemapPathQuiescenceWaitersByRootEpoch: [
        WorkspaceCodemapRootEpoch: [UUID: CheckedContinuation<Void, Never>]
    ] = [:]
    var codemapGraphIndexBuildReschedulePendingRootEpochs: Set<WorkspaceCodemapRootEpoch> = []
    let codemapRootPausePolicy: WorkspaceCodemapRootPausePolicy
    var codemapSuspendedRootEpochs: Set<WorkspaceCodemapRootEpoch> = []
    var codemapPauseRestoredRootEpochs: Set<WorkspaceCodemapRootEpoch> = []
    var codemapResumeTransitionIDsByRootEpoch: [WorkspaceCodemapRootEpoch: UUID] = [:]
    var codemapGraphAccountingByRootEpoch: [
        WorkspaceCodemapRootEpoch: WorkspaceCodemapGraphIncrementalAccounting
    ] = [:]
    var codemapGraphIndexExecutionStatesByRootEpoch: [
        WorkspaceCodemapRootEpoch: WorkspaceCodemapGraphIndexExecutionState
    ] = [:]
    var codemapRootStatusCoverageBaselinesByRootEpoch: [
        WorkspaceCodemapRootEpoch: CodemapRootStatusCoverageBaseline
    ] = [:]
    var codemapRootStatusContinuations: [
        UUID: AsyncStream<WorkspaceCodemapRootStatusUpdate>.Continuation
    ] = [:]
    var codemapRootStatusRevision: UInt64 = 0
    var lastPublishedCodemapRootStatuses: [WorkspaceCodemapRootStatusSnapshot] = []
    var codemapPathLocalCatalogMutationDepthByRootID: [UUID: Int] = [:]
    var codemapAuthorityGenerationsByRootEpoch: [WorkspaceCodemapRootEpoch: UInt64] = [:]
    var codemapGraphIndexInvalidationGenerationsByRootEpoch: [
        WorkspaceCodemapRootEpoch: UInt64
    ] = [:]
    var codemapMarkerReadinessContinuations: [
        UUID: AsyncStream<WorkspaceCodemapMarkerReadinessEvent>.Continuation
    ] = [:]
    var fileSystemDeltaContinuations: [UUID: AsyncStream<WorkspaceFileSystemDeltaEvent>.Continuation] = [:]
    var appliedIndexContinuations: [UUID: AsyncStream<WorkspaceAppliedIndexBatchEvent>.Continuation] = [:]
    var searchCatalogChangeContinuations: [
        UUID: (
            rootScope: WorkspaceLookupRootScope,
            continuation: AsyncStream<WorkspaceSearchCatalogChangeEvent>.Continuation
        )
    ] = [:]
    var appliedIndexGenerationsByRootID: [UUID: UInt64] = [:]
    var sliceRebaseSourceCache = WorkspaceSliceRebaseSourceCache()
    var watcherPublisherAttachmentsByKey: [WatcherInfrastructureKey: WatcherPublisherAttachment] = [:]
    var watcherInfrastructureFlightsByKey: [WatcherInfrastructureKey: WatcherInfrastructureFlight] = [:]
    var explicitWatcherDemandRootIDs = Set<UUID>()
    var explicitWatcherDemandGenerationByKey: [WatcherInfrastructureKey: UInt64] = [:]
    var latestSessionWorktreeOwnershipGenerationByOwnerID: [UUID: UInt64] = [:]
    var installedSessionWorktreeOwnershipTokenByOwnerID: [UUID: WorkspaceSessionWorktreeOwnershipToken] = [:]
    var sessionWorktreeOwnershipRecordsByToken: [WorkspaceSessionWorktreeOwnershipToken: SessionWorktreeOwnershipRecord] = [:]
    var sessionWorktreeOwnershipTokensByRootLifetime: [SessionWorktreeRootLifetimeKey: Set<WorkspaceSessionWorktreeOwnershipToken>] = [:]
    var sessionWorktreeReservationTokensByStandardizedPath: [String: Set<WorkspaceSessionWorktreeOwnershipToken>] = [:]
    var sessionWorktreeReservedPathsByToken: [WorkspaceSessionWorktreeOwnershipToken: Set<String>] = [:]
    var sessionWorktreeReservationLoadFlightsByToken: [WorkspaceSessionWorktreeOwnershipToken: [String: RootLoadFlight]] = [:]
    #if DEBUG
        var sessionWorktreeOrphanLoadCleanupsByID: [UUID: SessionWorktreeOrphanLoadCleanup] = [:]
        var sessionWorktreeOrphanLoadCleanupOverflowCount = 0
        static let maximumSessionWorktreeOrphanLoadCleanupRecords = 64
    #endif
    var pendingSeededRootsByID: [WorkspacePendingSeededRootID: PendingSeededRoot] = [:]
    var pendingSeededRootIDsByStandardizedPath: [String: WorkspacePendingSeededRootID] = [:]
    #if DEBUG
        var pendingReceiptConsumptionDecisionByToken: [
            WorkspaceSessionWorktreeOwnershipToken:
                (correlationID: UUID, decision: WorkspaceContextStartupInstrumentation.ReceiptConsumptionDecision)
        ] = [:]
    #endif
    var pendingSeededRootVisibilityWaitersByPath: [
        String: [UUID: CheckedContinuation<Void, Error>]
    ] = [:]
    struct RepositoryExcludeObservation {
        let lifetimeID: UUID
        let repositoryKey: GitWorkspaceAuthorityRepositoryKey
        let token: GitWorkspaceMetadataMonitor.RetainToken
        var appliedDigest: String?
        var invalidationGeneration: UInt64 = 0
        var isBlocked = false
    }

    enum RepositoryExcludeReconciliationError: Error {
        case unstableIgnorePolicy
    }

    #if DEBUG
        var repositoryExcludeWillPublishHandlerForTesting: (@Sendable () async -> Void)?
    #endif
    var repositoryExcludeObservations: [UUID: RepositoryExcludeObservation] = [:]
    var repositoryExcludeRootsByRepository: [GitWorkspaceAuthorityRepositoryKey: Set<UUID>] = [:]
    var repositoryExcludeReconciliationTasks: [UUID: Task<Void, Never>] = [:]
    var repositoryExcludeDirtyRoots: Set<UUID> = []
    var seededAuthorityInvalidationListenerTask: Task<Void, Never>?
    var publishedSeededAuthorityFencesByRootID: [UUID: GitWorkspacePendingInitializationAuthorityFence] = [:]
    var publishedSeededAuthorityClaimsByRootID: [UUID: WorkspaceRootSeedServingAuthorityClaim] = [:]
    var publishedSeededAuthorityStatesByRootID: [UUID: PublishedSeededAuthorityState] = [:]
    var publishedSeededAuthorityWaitersByRootID: [
        UUID: [UUID: CheckedContinuation<Void, Error>]
    ] = [:]
    var seededAuthorityPendingGenerationByRootID: [UUID: UInt64] = [:]
    var seededAuthorityReconciliationTasksByRootID: [UUID: Task<Void, Never>] = [:]
    let publisherIngressCoordinator: WorkspaceFileSystemIngressCoordinator
    let unloadTerminationPolicy: WorkspaceRootUnloadTerminationPolicy
    let startupFeatureFlags: WorktreeStartupFeatureFlags
    #if DEBUG
        var automaticReusableSnapshotAdmissionResultsByRootIDForTesting: [
            UUID: WorkspaceRootReusableSnapshotCoordinator.ObservationResult
        ] = [:]
    #endif
    var scopedIngressBarrierFlightStatesByRootID: [UUID: ScopedIngressBarrierRootFlightState] = [:]
    var completedScopedIngressBarrierCutsByRootID: [UUID: ScopedIngressBarrierCompletedCut] = [:]
    var nextScopedIngressBarrierToken: UInt64 = 0
    /// Coordination fan-out only: barriers await producers and must never hold a host-work lease.
    static let maxConcurrentScopedIngressBarriers = ContentReadConcurrencyCapacity.maximumConcurrentReads
    #if DEBUG
        let debugNowNanoseconds: @Sendable () -> UInt64
        let isCatalogShardShadowValidationEnabled: Bool
        let pathSearchCompactionPolicyForTesting: WorkspacePathSearchCompactionPolicy
    #endif

    #if DEBUG
        package init(
            host: WorkspaceFileContextHost,
            searchLaneConfiguration: StoreBackedWorkspaceSearchLane.Configuration = .production,
            debugNowNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
            unloadTerminationPolicy: WorkspaceRootUnloadTerminationPolicy = .production,
            startupFeatureFlags: WorktreeStartupFeatureFlags = .standaloneOperationalDefault(),
            enableCatalogShardShadowValidation: Bool = true,
            pathSearchCompactionPolicyForTesting: WorkspacePathSearchCompactionPolicy = .production,
            codemapRuntimeProvider: @escaping CodeMapArtifactRuntimeProvider.Factory,
            codemapLocalGitClassificationProbe: WorkspaceCodemapLocalGitClassificationProbe = .production,
            codemapGitEligibilityProbe: WorkspaceCodemapGitEligibilityProbe,
            codemapGraphIndexBuildRetryPolicy: CodemapGraphIndexBuildRetryPolicy = .production,
            nonGitCodeMapsEnabled: Bool = true,
            codeMapsGloballyDisabled: Bool = false,
            nonGitSettingRevision: UInt64 = 0,
            codeMapsGlobalSettingRevision: UInt64 = 0,
            codemapRootPausePolicy: WorkspaceCodemapRootPausePolicy = WorkspaceCodemapRootPausePolicy(),
            codemapGraphIndexBuildLaunchPolicyForTesting: CodemapGraphIndexBuildLaunchPolicyForTesting = .enabled,
            selectionGraphFactory: WorkspaceCodemapSelectionGraphFactory = .production,
            selectionGraphQueryBudgetPolicy: WorkspaceCodemapAutomaticSelectionBudgetPolicy = .initial,
            automaticSelectionAccountingMaximum: Int = .max,
            codemapDemandRequestHook: @escaping @Sendable (
                WorkspaceCodemapArtifactDemandTicket
            ) async -> Void = { _ in },
            codemapCancellationCleanupHook: @escaping @Sendable (
                WorkspaceCodemapArtifactDemandTicket
            ) async -> Void = { _ in },
            codemapReadyPublicationHook: @escaping @Sendable (
                WorkspaceCodemapArtifactDemandTicket
            ) async -> Void = { _ in },
            codemapGraphPublicationWaiter: @escaping @Sendable (
                WorkspaceCodemapRootEpoch
            ) async -> Void = { _ in
                try? await Task.sleep(for: .milliseconds(10))
            },
            codemapDemandResultHook: @escaping @Sendable (
                WorkspaceCodemapArtifactDemandTicket,
                WorkspaceCodemapBindingDemandResult
            ) async -> WorkspaceCodemapBindingDemandResult = { _, result in result },
            codemapAutomaticSelectionQueryHook: @escaping @Sendable (
                WorkspaceCodemapRootEpoch
            ) async -> Void = { _ in },
            restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
            perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
        ) {
            rootReusableSnapshotCoordinator = host.rootReusableSnapshotCoordinator
            rootMaterializationHintEvaluator = host.rootMaterializationHintEvaluator
            rootSeedPlanner = host.rootSeedPlanner
            workspaceStateAuthority = host.workspaceStateAuthority
            worktreeSeedGitService = host.worktreeSeedGitService
            fileSystemFactory = host.fileSystemFactory
            storeBackedSearchLane = StoreBackedWorkspaceSearchLane(
                configuration: searchLaneConfiguration,
                candidateFilter: host.searchCandidateFilter
            )
            self.debugNowNanoseconds = debugNowNanoseconds
            self.unloadTerminationPolicy = unloadTerminationPolicy
            self.startupFeatureFlags = startupFeatureFlags
            self.codemapRuntimeProvider = codemapRuntimeProvider
            self.codemapLocalGitClassificationProbe = codemapLocalGitClassificationProbe
            self.codemapGitEligibilityProbe = codemapGitEligibilityProbe
            self.codemapGraphIndexBuildRetryPolicy = codemapGraphIndexBuildRetryPolicy
            self.nonGitCodeMapsEnabled = nonGitCodeMapsEnabled
            self.codeMapsGloballyDisabled = codeMapsGloballyDisabled
            self.nonGitSettingRevision = nonGitSettingRevision
            self.codeMapsGlobalSettingRevision = codeMapsGlobalSettingRevision
            self.codemapRootPausePolicy = codemapRootPausePolicy
            self.codemapGraphIndexBuildLaunchPolicyForTesting = codemapGraphIndexBuildLaunchPolicyForTesting
            self.selectionGraphFactory = selectionGraphFactory
            self.selectionGraphQueryBudgetPolicy = selectionGraphQueryBudgetPolicy
            precondition(automaticSelectionAccountingMaximum >= 0)
            self.automaticSelectionAccountingMaximum = automaticSelectionAccountingMaximum
            self.codemapDemandRequestHook = codemapDemandRequestHook
            self.codemapCancellationCleanupHook = codemapCancellationCleanupHook
            self.codemapReadyPublicationHook = codemapReadyPublicationHook
            self.codemapGraphPublicationWaiter = codemapGraphPublicationWaiter
            self.codemapDemandResultHook = codemapDemandResultHook
            self.codemapAutomaticSelectionQueryHook = codemapAutomaticSelectionQueryHook
            self.restorePerfRecorder = restorePerfRecorder
            self.perfRecorder = perfRecorder
            isCatalogShardShadowValidationEnabled = enableCatalogShardShadowValidation
            self.pathSearchCompactionPolicyForTesting = pathSearchCompactionPolicyForTesting
            publisherIngressCoordinator = WorkspaceFileSystemIngressCoordinator(debugNowNanoseconds: debugNowNanoseconds)
            #if os(macOS)
                let source = DispatchSource.makeMemoryPressureSource(
                    eventMask: [.warning, .critical],
                    queue: .global(qos: .utility)
                )
                searchContentMemoryPressureSource = source
                source.setEventHandler { [weak self] in
                    Task { await self?.clearSearchDecodedContentCache() }
                }
                source.activate()
            #endif
        }
    #else
        package init(
            host: WorkspaceFileContextHost,
            searchLaneConfiguration: StoreBackedWorkspaceSearchLane.Configuration = .production,
            unloadTerminationPolicy: WorkspaceRootUnloadTerminationPolicy = .production,
            startupFeatureFlags: WorktreeStartupFeatureFlags = .standaloneOperationalDefault(),
            codemapRuntimeProvider: @escaping CodeMapArtifactRuntimeProvider.Factory,
            codemapLocalGitClassificationProbe: WorkspaceCodemapLocalGitClassificationProbe = .production,
            codemapGitEligibilityProbe: WorkspaceCodemapGitEligibilityProbe,
            codemapGraphIndexBuildRetryPolicy: CodemapGraphIndexBuildRetryPolicy = .production,
            nonGitCodeMapsEnabled: Bool = false,
            codeMapsGloballyDisabled: Bool = false,
            nonGitSettingRevision: UInt64 = 0,
            codeMapsGlobalSettingRevision: UInt64 = 0,
            codemapRootPausePolicy: WorkspaceCodemapRootPausePolicy = WorkspaceCodemapRootPausePolicy(),
            selectionGraphFactory: WorkspaceCodemapSelectionGraphFactory = .production,
            selectionGraphQueryBudgetPolicy: WorkspaceCodemapAutomaticSelectionBudgetPolicy = .initial,
            automaticSelectionAccountingMaximum: Int = .max,
            codemapDemandRequestHook: @escaping @Sendable (
                WorkspaceCodemapArtifactDemandTicket
            ) async -> Void = { _ in },
            codemapCancellationCleanupHook: @escaping @Sendable (
                WorkspaceCodemapArtifactDemandTicket
            ) async -> Void = { _ in },
            codemapReadyPublicationHook: @escaping @Sendable (
                WorkspaceCodemapArtifactDemandTicket
            ) async -> Void = { _ in },
            codemapGraphPublicationWaiter: @escaping @Sendable (
                WorkspaceCodemapRootEpoch
            ) async -> Void = { _ in
                try? await Task.sleep(for: .milliseconds(10))
            },
            codemapDemandResultHook: @escaping @Sendable (
                WorkspaceCodemapArtifactDemandTicket,
                WorkspaceCodemapBindingDemandResult
            ) async -> WorkspaceCodemapBindingDemandResult = { _, result in result },
            codemapAutomaticSelectionQueryHook: @escaping @Sendable (
                WorkspaceCodemapRootEpoch
            ) async -> Void = { _ in },
            restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
            perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
        ) {
            rootReusableSnapshotCoordinator = host.rootReusableSnapshotCoordinator
            rootMaterializationHintEvaluator = host.rootMaterializationHintEvaluator
            rootSeedPlanner = host.rootSeedPlanner
            workspaceStateAuthority = host.workspaceStateAuthority
            worktreeSeedGitService = host.worktreeSeedGitService
            fileSystemFactory = host.fileSystemFactory
            storeBackedSearchLane = StoreBackedWorkspaceSearchLane(
                configuration: searchLaneConfiguration,
                candidateFilter: host.searchCandidateFilter
            )
            self.unloadTerminationPolicy = unloadTerminationPolicy
            self.startupFeatureFlags = startupFeatureFlags
            self.codemapRuntimeProvider = codemapRuntimeProvider
            self.codemapLocalGitClassificationProbe = codemapLocalGitClassificationProbe
            self.codemapGitEligibilityProbe = codemapGitEligibilityProbe
            self.codemapGraphIndexBuildRetryPolicy = codemapGraphIndexBuildRetryPolicy
            self.nonGitCodeMapsEnabled = nonGitCodeMapsEnabled
            self.codeMapsGloballyDisabled = codeMapsGloballyDisabled
            self.nonGitSettingRevision = nonGitSettingRevision
            self.codeMapsGlobalSettingRevision = codeMapsGlobalSettingRevision
            self.codemapRootPausePolicy = codemapRootPausePolicy
            self.selectionGraphFactory = selectionGraphFactory
            self.selectionGraphQueryBudgetPolicy = selectionGraphQueryBudgetPolicy
            precondition(automaticSelectionAccountingMaximum >= 0)
            self.automaticSelectionAccountingMaximum = automaticSelectionAccountingMaximum
            self.codemapDemandRequestHook = codemapDemandRequestHook
            self.codemapCancellationCleanupHook = codemapCancellationCleanupHook
            self.codemapReadyPublicationHook = codemapReadyPublicationHook
            self.codemapGraphPublicationWaiter = codemapGraphPublicationWaiter
            self.codemapDemandResultHook = codemapDemandResultHook
            self.codemapAutomaticSelectionQueryHook = codemapAutomaticSelectionQueryHook
            self.restorePerfRecorder = restorePerfRecorder
            self.perfRecorder = perfRecorder
            publisherIngressCoordinator = WorkspaceFileSystemIngressCoordinator()
            #if os(macOS)
                let source = DispatchSource.makeMemoryPressureSource(
                    eventMask: [.warning, .critical],
                    queue: .global(qos: .utility)
                )
                searchContentMemoryPressureSource = source
                source.setEventHandler { [weak self] in
                    Task { await self?.clearSearchDecodedContentCache() }
                }
                source.activate()
            #endif
        }
    #endif

    deinit {
        seededAuthorityInvalidationListenerTask?.cancel()
        for task in repositoryExcludeReconciliationTasks.values {
            task.cancel()
        }
        let excludeTokens = repositoryExcludeObservations.values.map(\.token)
        let authority = workspaceStateAuthority
        Task { for token in excludeTokens {
            await authority.releaseMetadataObservation(token)
        } }
        for token in rootLifetimeTokensByID.values {
            token.revoke()
        }
        #if os(macOS)
            searchContentMemoryPressureSource.cancel()
        #endif
        for session in codemapSessionsByRootEpoch.values {
            session.setupTask?.cancel()
            for demand in session.demandsByFileID.values {
                demand.task?.cancel()
            }
            session.graphStatusTask?.cancel()
            session.graphExecutionStatusTask?.cancel()
            for bundle in session.bundlesByRequestID.values {
                bundle.close()
            }
        }
        for flight in codemapCleanupFlightsByRootID.values {
            flight.task.cancel()
        }
        for flight in codemapPathInvalidationFlightsByRootEpoch.values {
            flight.task.cancel()
        }
        for attachment in watcherPublisherAttachmentsByKey.values {
            attachment.cancel()
        }
        for flight in watcherInfrastructureFlightsByKey.values {
            flight.task.cancel()
        }
        for continuation in codemapMarkerReadinessContinuations.values {
            continuation.finish()
        }
        for continuation in codemapRootStatusContinuations.values {
            continuation.finish()
        }
        for continuation in fileSystemDeltaContinuations.values {
            continuation.finish()
        }
        for continuation in appliedIndexContinuations.values {
            continuation.finish()
        }
        for subscription in searchCatalogChangeContinuations.values {
            subscription.continuation.finish()
        }
    }
}
