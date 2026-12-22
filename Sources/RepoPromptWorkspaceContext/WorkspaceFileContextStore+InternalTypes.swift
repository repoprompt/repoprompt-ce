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

extension WorkspaceFileContextStore {
    enum CodemapGraphIndexBuildStoreEventKind: String, Hashable {
        case rootInventoryAndSearchReady
        case scheduled
        case started
        case eligibilityEligible
        case eligibilityTerminal
        case eligibilityTransient
        case setupJoining
        case engineScheduling
        case handedOff
        case cancelled
        case superseded
        case retryScheduled
        case retryStarted
        case retryExhausted
        case prioritizeNow
        case repositoryAuthorityDetached
    }

    #if DEBUG
        package enum CodemapGraphIndexBuildLaunchPolicyForTesting: Equatable {
            case enabled
            case disabled
        }

        struct CodemapGraphIndexBuildStoreEvent: Hashable {
            let ordinal: UInt64
            let rootEpoch: WorkspaceCodemapRootEpoch
            let kind: CodemapGraphIndexBuildStoreEventKind
            let launchPhase: WorkspaceCodemapGraphIndexLaunchPhase
            let uptimeNanoseconds: UInt64
        }

        package enum RootCatalogShardFallbackReason: String, CaseIterable, Hashable {
            case missingReusableShard
            case generationGap
            case fullResync
            case unsafeOrAmbiguousBatch
            case retentionBoundary
            case patchThresholdExceeded
            case patchApplicationBackstop
            case shadowValidationMismatch
        }

        package struct RootCatalogShardGenerationDebugSnapshot: Equatable {
            package let rootID: UUID
            package let lifetimeID: UUID?
            package let publishedTopologyGeneration: UInt64?
            package let liveTopologyGenerations: [UInt64]
            package let retainedTopologyGenerations: [UInt64]
            package let buildCount: Int
            package let pathIndexBuildCount: Int
            package let overlayPathIndexBuildCount: Int
            package let patchCount: Int
            package let authoritativeRebuildCount: Int
            package let fallbackCount: Int
            package let fallbackReasonCounts: [RootCatalogShardFallbackReason: Int]
            package let lastAppliedIndexGeneration: UInt64?
            package let deltaStateDirty: Bool
            package let backstopCount: Int
            package let maxLiveGenerationCount: Int
        }

        package struct RootCatalogShardDebugSnapshot: Equatable {
            package let liveGenerationCapPerRoot: Int
            package let maxPatchLogicalMutationCount: Int
            package let publishedShardCount: Int
            package let totalBuildCount: Int
            package let totalBackstopCount: Int
            let singleShardCompositionReuseCount: Int
            let genericMergeElementVisitCount: Int
            package let shadowComparisonCount: Int
            package let shadowMismatchCount: Int
            package let lastShadowByteCount: Int
            package let roots: [RootCatalogShardGenerationDebugSnapshot]
        }

        package struct StoreWorkDiagnosticsSnapshot: Equatable {
            package let invalidations: [CatalogInvalidationDebugEvent]
            package let catalogRebuild: CatalogRebuildDebugSnapshot
            package let rootCatalogShards: RootCatalogShardDebugSnapshot
        }

        struct PublishedSeededAuthorityDebugSnapshot: Equatable {
            let epoch: UInt64
            let isBlocked: Bool
            let activeMutationDepth: Int
            let isReconciling: Bool
            let reconciliationFailed: Bool
            let waiterCount: Int
            let fullCrawlCount: Int
        }

        package struct ReadSearchRootDiagnosticsSnapshot: Equatable {
            package let rootID: UUID
            package let rootToken: UUID
            package let rootPath: String
            package let rootKind: String
            package let crawlCount: Int
            package let watcherActive: Bool
            package let explicitWatcherDemand: Bool
            package let sessionWorktreeOwnerCount: Int
            package let ingress: WorkspaceFileSystemIngressCoordinator.DebugSnapshot
            package let barrier: ScopedIngressBarrierDebugSnapshot
            package let freshness: FileSystemService.FreshnessWorkDiagnosticsSnapshot
            package let invalidation: PublicationInvalidationHistoryDebugSnapshot
            package let producedAppliedIndexGeneration: UInt64
        }

        package struct ApplyEditsRebaseProbePathSnapshot: Equatable {
            package let rootID: UUID
            package let rootLifetimeID: UUID
            package let rootToken: UUID
            package let rootPath: String
            package let fileID: UUID
            package let fullPath: String
            package let relativePath: String
            package let isSessionWorktree: Bool
            package let producedAppliedIndexGeneration: UInt64
        }

        final class PublicationInvalidationRecorder: @unchecked Sendable {
            let preparedDeltaCount: Int
            var topologyInvalidationCount = 0
            var catalogGenerationAdvanceCount = 0
            var searchCatalogCacheClearCount = 0
            var pathWorkerInvalidationRequestCount = 0
            var contentInvalidationCount = 0
            var decodedCacheInvalidationRequestCount = 0
            var codemapInvalidationRequestCount = 0
            var appliedIndexEventYieldCount = 0
            var distinctContentKeys = Set<WorkspaceSearchContentCacheKey>()

            init(preparedDeltaCount: Int) {
                self.preparedDeltaCount = preparedDeltaCount
            }
        }

        struct PublicationInvalidationHistoryState {
            var totalObservedPublicationCount = 0
            var samples: [PublicationInvalidationDebugSample] = []
        }

        @TaskLocal static var activePublicationInvalidationRecorder: PublicationInvalidationRecorder?
        static let publicationInvalidationSampleLimit = 32
    #endif

    package struct CodemapGraphIndexBuildRetryPolicy: @unchecked Sendable {
        let maximumRetryCount: Int
        let initialBackoffNanoseconds: UInt64
        let maximumBackoffNanoseconds: UInt64
        let nowNanoseconds: @Sendable () -> UInt64
        let sleep: @Sendable (UInt64) async throws -> Void
        /// Takes over once `maximumRetryCount` fast retries have failed.
        var slowRetry: WorkspaceCodemapSlowRetrySchedule = .production

        package static let production = Self(
            maximumRetryCount: 3,
            initialBackoffNanoseconds: 250_000_000,
            maximumBackoffNanoseconds: 2_000_000_000,
            nowNanoseconds: { DispatchTime.now().uptimeNanoseconds },
            sleep: { nanoseconds in
                try await Task.sleep(nanoseconds: nanoseconds)
            }
        )

        func backoffNanoseconds(forAttempt attempt: Int) -> UInt64 {
            guard attempt > 1 else { return min(initialBackoffNanoseconds, maximumBackoffNanoseconds) }
            var delay = min(initialBackoffNanoseconds, maximumBackoffNanoseconds)
            for _ in 1 ..< attempt {
                if delay >= maximumBackoffNanoseconds { return maximumBackoffNanoseconds }
                let (doubled, overflow) = delay.multipliedReportingOverflow(by: 2)
                delay = overflow ? maximumBackoffNanoseconds : min(doubled, maximumBackoffNanoseconds)
            }
            return delay
        }
    }

    static let maximumRetainedCodemapPresentationRecordsPerRoot = 64
    static let maximumCodemapPresentationRequestsPerBundle = 4096

    #if DEBUG
        /// Follows value copies of a root without changing its canonical indexes.
        final class RootMutationOwnership: Sendable {}
    #endif

    struct RootState {
        let lifetimeID: UUID
        let root: WorkspaceRootRecord
        var service: FileSystemService
        var folderIDsByRelativePath: [String: UUID]
        var fileIDsByRelativePath: [String: UUID]
        var childFolderIDsByFolderID: [UUID: [UUID]]
        var childFileIDsByFolderID: [UUID: [UUID]]
        var fileExtensionCounts: [String: Int] = [:]
        #if DEBUG
            var mutationOwnership = RootMutationOwnership()
        #endif
    }

    struct FileExtensionCatalogSummary {
        let generation: UInt64
        let extensions: Set<String>
    }

    struct PendingSeededRoot {
        let id: WorkspacePendingSeededRootID
        let token: WorkspaceSessionWorktreeOwnershipToken
        let bindingFingerprint: String
        let standardizedPath: String
        let initializationID: FileSystemSeedInitializationID
        let loadConfiguration: RootLoadConfiguration
        let startupContext: WorktreeStartupContext
        var phase: WorkspacePendingSeededRootPhase
        var state: RootState
        var indexes: RootIndexBuffers
        var captureIdentity: FileSystemSeedCaptureIdentity?
        var authorityFence: GitWorkspacePendingInitializationAuthorityFence?
        var authorityInvalidationGeneration: UInt64
        var authorityAcceptedMetadataWatermark: UInt64
        var authorityMutationDepth: Int
        var snapshot: WorkspaceRootReusableSnapshot?
        var targetPlanHandle: WorkspaceRootTargetSeedPlanHandle?
        var authorityClaim: WorkspaceRootSeedServingAuthorityClaim?
        var attachment: WatcherPublisherAttachment?
        var preparedShard: RootCatalogShard?
        var lastAppliedServicePublicationSequence: UInt64
        var lastAppliedWatcherWatermark: FileSystemWatcherIngressMailbox.Watermark
        var activationProof: FileSystemSeedPublicationActivationProof?
        var terminalFallbackReason: WorkspaceRootSeedFallbackReason?
    }

    struct PublishedSeededAuthorityState {
        var epoch: UInt64
        var pendingInvalidationGeneration: UInt64?
        var pendingAcceptedMetadataWatermark: UInt64
        var activeMutationDepth: Int
        var isBlocked: Bool
        var isReconciling: Bool
        var reconciliationFailed: Bool
        var fullCrawlAttemptedGeneration: UInt64?
        var fullCrawlCompletedGeneration: UInt64?
    }

    enum PendingSeededRootAttempt {
        case prepared(WorkspacePendingSeededRootPreparation)
        case fallback(WorkspaceRootSeedFallbackReason)
    }

    struct CodemapRootAuthority: Equatable {
        let rootEpoch: WorkspaceCodemapRootEpoch
        let standardizedRootPath: String
        let catalogGeneration: UInt64
        let ingressGeneration: UInt64
    }

    enum CodemapEligibilityResolution {
        /// Positive admission evidence: either Git preflight passed or this root is a positively
        /// proven safe non-Git folder. Cache presence never means "terminally unavailable".
        case eligible(WorkspaceCodemapRootEligibilityEvidence)
        case terminal(WorkspaceCodemapRootTerminalUnavailableReason)
        case transient(WorkspaceCodemapRootTransientUnavailableReason)
        case stale
        case cancelled

        var evidence: WorkspaceCodemapRootEligibilityEvidence? {
            guard case let .eligible(evidence) = self else { return nil }
            return evidence
        }
    }

    struct CodemapEligibilityFlight {
        let id: UUID
        let authority: CodemapRootAuthority
        let task: Task<CodemapEligibilityResolution, Never>
    }

    struct CodemapCompletedEligibility {
        let authority: CodemapRootAuthority
        let result: CodemapEligibilityResolution
    }

    struct CodemapGraphIndexBuildLaunch {
        let id: UUID
        let authority: CodemapRootAuthority
        let retryAttempt: Int
        /// Slow retries already made for this setup; zero while fast retries are still running.
        let slowRetryAttempt: Int
        var phase: WorkspaceCodemapGraphIndexLaunchPhase
        var task: Task<Void, Never>?
        let createdUptimeNanoseconds: UInt64
        var phaseEnteredUptimeNanoseconds: UInt64
    }

    /// A setup that ran out of fast retries, together with the timer that will try it again.
    ///
    /// The timer is not kept with the fast retries: artifact demands answer "busy" while one of
    /// those is pending, which is right for two seconds and wrong for half an hour.
    struct CodemapGraphIndexRetryExhaustion {
        let id: UUID
        let attempt: Int
        let slowRetryAttempt: Int
        let uptimeNanoseconds: UInt64
        let nextRetryUptimeNanoseconds: UInt64
        let failure: WorkspaceCodemapGraphIndexFailure
        let slowRetryTask: Task<Void, Never>
    }

    struct CodemapGraphIndexBuildRetry {
        let id: UUID
        let authority: CodemapRootAuthority
        let attempt: Int
        let deadlineNanoseconds: UInt64
        let task: Task<Void, Never>
    }

    /// Identifies one authority-recovery reconciliation while its deltas are being applied.
    ///
    /// Carried as a task local so it names *this* application, not "any application for this root":
    /// the store suspends during the disk scan, so unrelated watcher or explicit-mutation ingress
    /// for the same root can interleave and must keep its normal fencing.
    struct CodemapRecoveryApplication {
        let rootEpoch: WorkspaceCodemapRootEpoch
        let flightID: UUID
    }

    // Boxed: runtime-sized payloads must not use `@TaskLocal` directly (#1039).
    nonisolated static let activeCodemapRecoveryApplicationTaskLocal = BoxedTaskLocal<CodemapRecoveryApplication?>(nil)
    nonisolated static var activeCodemapRecoveryApplication: CodemapRecoveryApplication? {
        activeCodemapRecoveryApplicationTaskLocal.get()
    }

    /// Physical-catalog recovery owned by one root epoch after its root authority was revoked.
    ///
    /// It retains the revoked authority because during the recovery interval no session, launch or
    /// eligibility record remains, and without one a detach could not recognise the root as having
    /// outstanding work. It deliberately does not also retain the engine: the detach that precedes
    /// this recovery already retained that epoch's terminal release, and a second copy here would
    /// be a second owner of one obligation.
    struct CodemapRootAuthorityRecoveryFlight {
        let id: UUID
        let rootEpoch: WorkspaceCodemapRootEpoch
        let authority: CodemapRootAuthority
        let task: Task<Void, Never>
    }

    /// A root epoch whose physical catalog has to be reconciled before replacement work may run.
    ///
    /// The recovery flight above is the task; this is the requirement that task exists for. Every
    /// non-terminal detach — suspension, a catalog fence, a further authority change — cancels the
    /// task, and bounded retries can exhaust it, but neither event makes the retired inventory safe
    /// to enumerate. The requirement therefore outlives the task and is discharged only by a scan
    /// that actually succeeds, or dropped by the unload that ends the epoch. It is conditional by
    /// construction: it exists only between an accepted authority invalidation and that scan.
    struct CodemapCatalogRecoveryRequirement {
        let authority: CodemapRootAuthority
        var retryExhausted = false
        var nextRetryUptimeNanoseconds: UInt64?
    }

    /// UI-status lower bound for coverage that remains valid while a path-level
    /// invalidation replaces the current projection job.
    struct CodemapRootStatusCoverageBaseline {
        var retainedCandidateCount: UInt64
        var invalidatedCandidateFileIDs: Set<UUID>
    }

    enum CodemapSetupDisposition {
        case ready
        case unavailable(WorkspaceCodemapArtifactDemandUnavailableReason)
    }

    enum CodemapInvalidationCommand {
        case modified(Set<String>)
        case deleted(Set<String>)
        case renamed(from: String, to: String)
        case securityExcluded(Set<String>)
        case watcherGap
        case checkout
        case repositoryAuthority
        case catalogAdvanced
        case unload

        /// True for the one command that terminalizes the engine's root epoch rather than
        /// invalidating it. Every other command leaves the epoch loaded and still owed a release.
        var unloadsRoot: Bool {
            if case .unload = self { return true }
            return false
        }
    }

    final class CodemapDemandCompletion: @unchecked Sendable {
        private struct Waiter {
            let continuation: CheckedContinuation<Void, Never>
            var deadlineTask: Task<Void, Never>?
        }

        private let lock = NSLock()
        private var didComplete = false
        private var waitersByID: [UUID: Waiter] = [:]

        var waiterCount: Int {
            lock.withLock { waitersByID.count }
        }

        func wait(until deadline: ContinuousClock.Instant) async {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled, ContinuousClock.now < deadline else {
                        continuation.resume()
                        return
                    }

                    lock.lock()
                    guard !didComplete else {
                        lock.unlock()
                        continuation.resume()
                        return
                    }
                    waitersByID[waiterID] = Waiter(
                        continuation: continuation,
                        deadlineTask: nil
                    )
                    lock.unlock()

                    let deadlineTask = Task { [weak self] in
                        try? await Task.sleep(until: deadline, clock: .continuous)
                        guard !Task.isCancelled else { return }
                        self?.resume(waiterID)
                    }
                    lock.lock()
                    if waitersByID[waiterID] != nil {
                        waitersByID[waiterID]?.deadlineTask = deadlineTask
                        lock.unlock()
                    } else {
                        lock.unlock()
                        deadlineTask.cancel()
                    }
                    if Task.isCancelled {
                        resume(waiterID)
                    }
                }
            } onCancel: {
                self.resume(waiterID)
            }
        }

        func wait() async {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled else {
                        continuation.resume()
                        return
                    }

                    lock.lock()
                    guard !didComplete else {
                        lock.unlock()
                        continuation.resume()
                        return
                    }
                    waitersByID[waiterID] = Waiter(
                        continuation: continuation,
                        deadlineTask: nil
                    )
                    lock.unlock()

                    if Task.isCancelled {
                        resume(waiterID)
                    }
                }
            } onCancel: {
                self.resume(waiterID)
            }
        }

        func resolve() {
            lock.lock()
            guard !didComplete else {
                lock.unlock()
                return
            }
            didComplete = true
            let waiters = Array(waitersByID.values)
            waitersByID.removeAll()
            lock.unlock()

            for waiter in waiters {
                waiter.deadlineTask?.cancel()
                waiter.continuation.resume()
            }
        }

        private func resume(_ waiterID: UUID) {
            lock.lock()
            let waiter = waitersByID.removeValue(forKey: waiterID)
            lock.unlock()
            waiter?.deadlineTask?.cancel()
            waiter?.continuation.resume()
        }
    }

    struct CodemapDemandRecord {
        let ticket: WorkspaceCodemapArtifactDemandTicket
        let identity: WorkspaceCodemapArtifactBindingIdentity
        let language: LanguageType
        let owner: WorkspaceCodemapLiveDemandOwner
        let completion: CodemapDemandCompletion
        var retainIDs: Set<UUID>
        var result: WorkspaceCodemapArtifactDemandResult
        var task: Task<Void, Never>?
    }

    struct CodemapPublishedStructureCapture {
        let request: WorkspaceCodemapPublishedArtifactLookupRequest
        let rootEpoch: WorkspaceCodemapRootEpoch
        let authority: CodemapRootAuthority
        let engine: WorkspaceCodemapBindingEngine
        let logicalPath: WorkspaceCodemapLogicalPresentationPath
    }

    enum CodemapWarmPublishedMarkerReplayDisposition {
        case applied
        case alreadyCurrent
        case stale
    }

    struct CodemapPresentationRecord {
        let id: WorkspaceCodemapFrozenPresentationBundleID
        let rootEpoch: WorkspaceCodemapRootEpoch
        let entries: [WorkspaceCodemapFrozenPresentationEntry]
        let handles: [WorkspaceCodemapLiveFrozenArtifactHandle]
        let requestIDs: Set<UUID>
    }

    final class CodemapSharedTaskDeadlineRace: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?

        init(_ continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = continuation
        }

        func resolve(_ value: Bool) {
            lock.lock()
            let continuation = continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: value)
        }
    }

    struct CodemapRootSession {
        let authority: CodemapRootAuthority
        /// Admission evidence this session was set up with. Kept separately from the registration
        /// value so a proof refresh never breaks duplicate-registration equality.
        var eligibilityEvidence: WorkspaceCodemapRootEligibilityEvidence?
        var endpoint: WorkspaceCodemapBindingIntegrationEndpoint?
        var routeToken: WorkspaceCodemapBindingIntegrationRouteToken?
        var runtime: CodeMapArtifactRuntime?
        var engine: WorkspaceCodemapBindingEngine?
        var setupTask: Task<CodemapSetupDisposition, Never>?
        var setupDisposition: CodemapSetupDisposition?
        var pathGenerationsByRelativePath: [String: UInt64] = [:]
        var markerReadinessByFileID: [UUID: WorkspaceCodemapMarkerReadinessChange] = [:]
        var markerReadinessRevision: UInt64 = 0
        var demandsByFileID: [UUID: CodemapDemandRecord] = [:]
        var bundlesByRequestID: [UUID: WorkspaceCodemapLiveOverlayBundle] = [:]
        var presentationRecordsByID: [
            WorkspaceCodemapFrozenPresentationBundleID: CodemapPresentationRecord
        ] = [:]
        var graphStatusTask: Task<Void, Never>?
        var graphExecutionStatusTask: Task<Void, Never>?
        var selectionGraph: WorkspaceCodemapSelectionGraph?
        /// The search shard can be replaced without invalidating this session's file projection.
        var graphCatalogToken: WorkspaceCodemapGraphIndexCatalogToken?
    }

    struct DetachedCodemapSession: @unchecked Sendable {
        let authority: CodemapRootAuthority
        let registry: WorkspaceCodemapBindingIntegrationRegistry?
        let routeToken: WorkspaceCodemapBindingIntegrationRouteToken?
        let engine: WorkspaceCodemapBindingEngine?
        let owners: [WorkspaceCodemapLiveDemandOwner]
        let setupTask: Task<CodemapSetupDisposition, Never>?
        let demandTasks: [Task<Void, Never>]
        let graphStatusTask: Task<Void, Never>?
        let graphExecutionStatusTask: Task<Void, Never>?
        let selectionGraph: WorkspaceCodemapSelectionGraph?
        let preloadLaunchTask: Task<Void, Never>?
        let eligibilityTask: Task<CodemapEligibilityResolution, Never>?
        let graphIndexRetryTask: Task<Void, Never>?
        let predecessorTasks: [Task<Void, Never>]
        let invalidationCommands: [CodemapInvalidationCommand]
        let graphInvalidationReason: WorkspaceCodemapGraphRevocationReason
    }

    struct CodemapPathFenceToken: Hashable {
        let id: UUID
        let rootEpoch: WorkspaceCodemapRootEpoch
        let standardizedRelativePaths: Set<String>
        let shouldRescheduleGraphIndex: Bool
    }

    struct CodemapRootMutationFenceToken: Hashable {
        let id: UUID
        let rootEpoch: WorkspaceCodemapRootEpoch
    }

    enum CodemapPathInvalidationStage: String, CaseIterable {
        case rootMutationFence = "root_mutation_fence"
        case cleanupFlight = "cleanup_flight"
        case predecessorFlight = "predecessor_flight"
        case graphContributionFence = "graph_contribution_fence"
        case setup
        case engineInvalidation = "engine_invalidation"
        case completionPublication = "completion_publication"
    }

    struct CodemapPathInvalidationFlight {
        let id: UUID
        let rootEpoch: WorkspaceCodemapRootEpoch
        let task: Task<Void, Never>
    }

    /// The engine epoch a root still owes a terminal release for while no live session holds it.
    ///
    /// A registered root leaves per-epoch engine and capability state behind — including the
    /// retained replacement generation an authority change installs, which only
    /// `WorkspaceCodemapRootCapabilityService.release` drops together with its tombstone. Nothing
    /// but `engine.unloadRoot` reaches that release, and every non-terminal detach takes the engine
    /// handle out of the live records while the state survives. The handle is therefore retained
    /// here across that interval. Exactly one owner holds this obligation at any time: the live
    /// session's engine handle while a session exists, otherwise this record.
    struct CodemapRetainedTerminalRelease {
        let authority: CodemapRootAuthority
        let engine: WorkspaceCodemapBindingEngine
    }

    struct CodemapCleanupFlight {
        let id: UUID
        let rootEpoch: WorkspaceCodemapRootEpoch
        let task: Task<Void, Never>
    }

    struct DetachedWatcherStop {
        let index: Int
        let rootID: UUID
        let rootPath: String
        let completionLatch: WorkspaceRootUnloadCompletionLatch
        let task: Task<Void, Never>
    }

    struct RootLoadConfiguration: Hashable {
        let kind: WorkspaceRootKind
        let gitignorePolicyIdentity: WorkspaceGitignorePolicyIdentity
        let respectRepoIgnore: Bool
        let respectCursorignore: Bool
        let skipSymlinks: Bool
        let enableHierarchicalIgnores: Bool
    }

    struct RootLoadCompletionIdentity {
        let rootID: UUID
        let lifetimeID: UUID
        let presentationDelivery: UInt64
    }

    final class RootLoadFlightCompletion: @unchecked Sendable {
        private let lock = NSLock()
        private var completionIdentity: RootLoadCompletionIdentity?

        func record(rootID: UUID, lifetimeID: UUID, presentationDelivery: UInt64) {
            lock.lock()
            completionIdentity = RootLoadCompletionIdentity(
                rootID: rootID,
                lifetimeID: lifetimeID,
                presentationDelivery: presentationDelivery
            )
            lock.unlock()
        }

        func identity() -> RootLoadCompletionIdentity? {
            lock.lock()
            let identity = completionIdentity
            lock.unlock()
            return identity
        }
    }

    final class RootLoadFlightWaiterTracker: @unchecked Sendable {
        enum WaiterKind {
            case owning
            case shared
        }

        enum CancellationAction {
            case cancelUnderlyingTask
            case cancelWaiterOnly
        }

        private let lock = NSLock()
        private var owningWaiterIDs = Set<UUID>()
        private var sharedWaiterIDs = Set<UUID>()
        private var ownerIDByWaiterID: [UUID: UUID] = [:]
        private var cancellationOwnerCounts: [UUID: Int] = [:]
        private var hadOwningWaiter = false
        private var deferredCancelRequested = false
        private var deliveredRootToSharedCaller = false

        func enter(kind: WaiterKind, cancellationOwnerID: UUID? = nil) -> UUID {
            let waiterID = UUID()
            lock.lock()
            switch kind {
            case .owning:
                hadOwningWaiter = true
                owningWaiterIDs.insert(waiterID)
            case .shared:
                sharedWaiterIDs.insert(waiterID)
            }
            if let cancellationOwnerID {
                ownerIDByWaiterID[waiterID] = cancellationOwnerID
                cancellationOwnerCounts[cancellationOwnerID, default: 0] += 1
            }
            lock.unlock()
            return waiterID
        }

        private func removeOwnerLocked(for waiterID: UUID) {
            guard let ownerID = ownerIDByWaiterID.removeValue(forKey: waiterID) else { return }
            let remaining = (cancellationOwnerCounts[ownerID] ?? 1) - 1
            if remaining > 0 {
                cancellationOwnerCounts[ownerID] = remaining
            } else {
                cancellationOwnerCounts.removeValue(forKey: ownerID)
            }
        }

        func cancelWaiter(_ waiterID: UUID, kind: WaiterKind) -> CancellationAction {
            lock.lock()
            defer { lock.unlock() }
            switch kind {
            case .owning:
                guard owningWaiterIDs.remove(waiterID) != nil else {
                    return .cancelWaiterOnly
                }
                if sharedWaiterIDs.isEmpty, owningWaiterIDs.isEmpty {
                    return .cancelUnderlyingTask
                }
                deferredCancelRequested = true
                return .cancelWaiterOnly
            case .shared:
                guard sharedWaiterIDs.remove(waiterID) != nil else {
                    return .cancelWaiterOnly
                }
                if sharedWaiterIDs.isEmpty, owningWaiterIDs.isEmpty, deferredCancelRequested {
                    return .cancelUnderlyingTask
                }
                return .cancelWaiterOnly
            }
        }

        func exit(_ waiterID: UUID, kind: WaiterKind) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            removeOwnerLocked(for: waiterID)
            let removed: Bool = switch kind {
            case .owning:
                owningWaiterIDs.remove(waiterID) != nil
            case .shared:
                sharedWaiterIDs.remove(waiterID) != nil
            }
            guard removed else { return false }
            return sharedWaiterIDs.isEmpty && owningWaiterIDs.isEmpty && deferredCancelRequested
        }

        func requestPathCancellation(ownerID: UUID?) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if let ownerID {
                guard cancellationOwnerCounts[ownerID, default: 0] > 0 else {
                    return false
                }
                let hasOtherOwningWaiters = owningWaiterIDs.contains { ownerIDByWaiterID[$0] != ownerID }
                if !sharedWaiterIDs.isEmpty || hasOtherOwningWaiters {
                    deferredCancelRequested = true
                    return false
                }
                return true
            }
            if sharedWaiterIDs.isEmpty {
                return true
            }
            deferredCancelRequested = true
            return false
        }

        func hasDepartedOwningPresentation() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return hadOwningWaiter && owningWaiterIDs.isEmpty && deferredCancelRequested
        }

        func hasActiveWaiters() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return !owningWaiterIDs.isEmpty || !sharedWaiterIDs.isEmpty
        }

        func markSharedDelivery() {
            lock.lock()
            deliveredRootToSharedCaller = true
            lock.unlock()
        }

        func hasDeliveredSharedRoot() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return deliveredRootToSharedCaller
        }
    }

    struct RootLoadFlight {
        let id: UUID
        let task: Task<WorkspaceRootRecord, Error>
        let completion: RootLoadFlightCompletion
        let waiterTracker: RootLoadFlightWaiterTracker
    }

    struct SessionWorktreeRootLifetimeKey: Hashable {
        let rootID: UUID
        let lifetimeID: UUID
    }

    struct WatcherInfrastructureKey: Hashable {
        let rootID: UUID
        let lifetimeID: UUID
    }

    struct WatcherPublisherAttachment {
        let subscription: WorkspaceFileSystemIngressCoordinator.Subscription
        private let changeSubscription: FileSystemChangeSubscription

        init(subscription: WorkspaceFileSystemIngressCoordinator.Subscription, changeSubscription: FileSystemChangeSubscription) {
            self.subscription = subscription
            self.changeSubscription = changeSubscription
        }

        func cancel() {
            changeSubscription.cancel()
        }
    }

    struct WatcherInfrastructureFlight {
        let id: UUID
        let task: Task<Void, Error>
    }

    struct SessionWorktreeOwnershipRecord {
        let bindingFingerprint: String
        let roots: [WorkspaceSessionWorktreeOwnedRoot]
        let pendingSeededRootIDs: [WorkspacePendingSeededRootID]
    }

    struct SessionWorktreeReservedLoadFlight {
        let ownerID: UUID
        let standardizedPath: String
        let flight: RootLoadFlight
    }

    #if DEBUG
        struct SessionWorktreeOrphanLoadCleanup {
            let ownerID: UUID
            let standardizedPath: String
            let task: Task<Void, Never>
        }
    #endif

    struct SessionWorktreeOwnershipRemoval {
        var ownedRoots: [WorkspaceSessionWorktreeOwnedRoot] = []
        var reservedLoadFlights: [SessionWorktreeReservedLoadFlight] = []
        var pendingSeededRootIDs: [WorkspacePendingSeededRootID] = []

        mutating func append(_ other: SessionWorktreeOwnershipRemoval) {
            ownedRoots.append(contentsOf: other.ownedRoots)
            reservedLoadFlights.append(contentsOf: other.reservedLoadFlights)
            pendingSeededRootIDs.append(contentsOf: other.pendingSeededRootIDs)
        }
    }

    final class RootLoadTaskWaitRace: @unchecked Sendable {
        private let lock = NSLock()
        private var resolution: Result<WorkspaceRootRecord, Error>?
        private var continuation: CheckedContinuation<WorkspaceRootRecord, Error>?

        func value() async throws -> WorkspaceRootRecord {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let resolution {
                    lock.unlock()
                    continuation.resume(with: resolution)
                } else {
                    precondition(self.continuation == nil)
                    self.continuation = continuation
                    lock.unlock()
                }
            }
        }

        func resolve(_ resolution: Result<WorkspaceRootRecord, Error>) {
            let continuation: CheckedContinuation<WorkspaceRootRecord, Error>?
            lock.lock()
            guard self.resolution == nil else {
                lock.unlock()
                return
            }
            self.resolution = resolution
            continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: resolution)
        }

        func cancel() {
            resolve(.failure(CancellationError()))
        }
    }

    final class WatcherInfrastructureTaskWaitRace: @unchecked Sendable {
        private let lock = NSLock()
        private var resolution: Result<Void, Error>?
        private var continuation: CheckedContinuation<Void, Error>?

        func value() async throws {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let resolution {
                    lock.unlock()
                    continuation.resume(with: resolution)
                } else {
                    precondition(self.continuation == nil)
                    self.continuation = continuation
                    lock.unlock()
                }
            }
        }

        func resolve(_ resolution: Result<Void, Error>) {
            let continuation: CheckedContinuation<Void, Error>?
            lock.lock()
            guard self.resolution == nil else {
                lock.unlock()
                return
            }
            self.resolution = resolution
            continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: resolution)
        }

        func cancel() {
            resolve(.failure(CancellationError()))
        }
    }

    enum CatalogInvalidationReason: String, Hashable {
        case fileSystemPublication = "file_system_publication"
        case rootLoad = "root_load"
        case rootUnload = "root_unload"
        case explicitMaterialization = "explicit_materialization"
        case managedFilePromotion = "managed_file_promotion"
        case catalogMutation = "catalog_mutation"
        case cacheCapacity = "cache_capacity"
        case shardRetentionReclaim = "shard_retention_reclaim"
    }

    final class PublicationInvalidationBatch {
        var topologyInvalidationRequested = false
        var affectedRootKinds = Set<WorkspaceRootKind>()
        var affectedRootIDs = Set<UUID>()
        var reasons = Set<CatalogInvalidationReason>()
        var searchContentInvalidations = WorkspaceSearchContentInvalidationBatch()
    }

    struct ScopedIngressBarrierTarget {
        let watcherAcceptedWatermark: FileSystemWatcherIngressMailbox.Watermark
        let acceptedServicePublicationSequence: UInt64

        func covers(_ other: ScopedIngressBarrierTarget) -> Bool {
            watcherAcceptedWatermark >= other.watcherAcceptedWatermark
                && acceptedServicePublicationSequence >= other.acceptedServicePublicationSequence
        }

        func merging(_ other: ScopedIngressBarrierTarget) -> ScopedIngressBarrierTarget {
            ScopedIngressBarrierTarget(
                watcherAcceptedWatermark: max(watcherAcceptedWatermark, other.watcherAcceptedWatermark),
                acceptedServicePublicationSequence: max(
                    acceptedServicePublicationSequence,
                    other.acceptedServicePublicationSequence
                )
            )
        }
    }

    struct ScopedIngressBarrierCompletedCut {
        let target: ScopedIngressBarrierTarget
        let sample: WorkspaceIngressBarrierSample
    }

    #if DEBUG
        struct ScopedIngressBarrierTaskOutput {
            let sample: WorkspaceIngressBarrierSample
            let completedAtNanoseconds: UInt64
        }
    #else
        typealias ScopedIngressBarrierTaskOutput = WorkspaceIngressBarrierSample
    #endif

    final class ScopedIngressBarrierJoin: @unchecked Sendable {
        private let lock = NSLock()
        private var isCompleted = false
        private var completedOutput: ScopedIngressBarrierTaskOutput?
        private var waiters: [UUID: CheckedContinuation<ScopedIngressBarrierTaskOutput?, Never>] = [:]

        func value() async -> ScopedIngressBarrierTaskOutput? {
            let waiterID = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    lock.lock()
                    if Task.isCancelled {
                        lock.unlock()
                        continuation.resume(returning: nil)
                    } else if isCompleted {
                        let output = completedOutput
                        lock.unlock()
                        continuation.resume(returning: output)
                    } else {
                        waiters[waiterID] = continuation
                        lock.unlock()
                    }
                }
            } onCancel: {
                cancelWaiter(id: waiterID)
            }
        }

        func complete(with output: ScopedIngressBarrierTaskOutput?) {
            let continuations: [CheckedContinuation<ScopedIngressBarrierTaskOutput?, Never>]
            lock.lock()
            guard !isCompleted else {
                lock.unlock()
                return
            }
            isCompleted = true
            completedOutput = output
            continuations = Array(waiters.values)
            waiters.removeAll(keepingCapacity: false)
            lock.unlock()
            continuations.forEach { $0.resume(returning: output) }
        }

        private func cancelWaiter(id waiterID: UUID) {
            let continuation: CheckedContinuation<ScopedIngressBarrierTaskOutput?, Never>?
            lock.lock()
            continuation = waiters.removeValue(forKey: waiterID)
            lock.unlock()
            continuation?.resume(returning: nil)
        }
    }

    final class AppliedIngressTimeoutRace: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<[WorkspaceIngressBarrierSample], Error>?
        private var pendingResult: Result<[WorkspaceIngressBarrierSample], Error>?
        private var operationTask: Task<Void, Never>?
        private var timeoutTask: Task<Void, Never>?
        private var isResolved = false

        func install(continuation: CheckedContinuation<[WorkspaceIngressBarrierSample], Error>) {
            lock.lock()
            if let pendingResult {
                self.pendingResult = nil
                lock.unlock()
                continuation.resume(with: pendingResult)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func install(operationTask: Task<Void, Never>, timeoutTask: Task<Void, Never>) {
            lock.lock()
            if isResolved {
                lock.unlock()
                operationTask.cancel()
                timeoutTask.cancel()
                return
            }
            self.operationTask = operationTask
            self.timeoutTask = timeoutTask
            lock.unlock()
        }

        func resolve(_ result: Result<[WorkspaceIngressBarrierSample], Error>) {
            lock.lock()
            guard !isResolved else {
                lock.unlock()
                return
            }
            isResolved = true
            let continuation = continuation
            self.continuation = nil
            if continuation == nil {
                pendingResult = result
            }
            let operationTask = operationTask
            let timeoutTask = timeoutTask
            self.operationTask = nil
            self.timeoutTask = nil
            lock.unlock()

            operationTask?.cancel()
            timeoutTask?.cancel()
            continuation?.resume(with: result)
        }
    }

    final class ScopedIngressBarrierFlight {
        let token: UInt64
        let target: ScopedIngressBarrierTarget
        let join: ScopedIngressBarrierJoin
        var task: Task<Void, Never>?
        #if DEBUG
            let startedAtNanoseconds: UInt64
        #endif

        init(
            token: UInt64,
            target: ScopedIngressBarrierTarget,
            join: ScopedIngressBarrierJoin,
            startedAtNanoseconds: UInt64 = 0
        ) {
            self.token = token
            self.target = target
            self.join = join
            #if DEBUG
                self.startedAtNanoseconds = startedAtNanoseconds
            #endif
        }
    }

    final class ScopedIngressBarrierPendingFlight {
        var target: ScopedIngressBarrierTarget
        let join: ScopedIngressBarrierJoin
        #if DEBUG
            let enqueuedAtNanoseconds: UInt64
        #endif

        init(
            target: ScopedIngressBarrierTarget,
            join: ScopedIngressBarrierJoin,
            enqueuedAtNanoseconds: UInt64 = 0
        ) {
            self.target = target
            self.join = join
            #if DEBUG
                self.enqueuedAtNanoseconds = enqueuedAtNanoseconds
            #endif
        }
    }

    final class ScopedIngressBarrierRootFlightState {
        var active: ScopedIngressBarrierFlight?
        var pending: ScopedIngressBarrierPendingFlight?

        init(
            active: ScopedIngressBarrierFlight? = nil,
            pending: ScopedIngressBarrierPendingFlight? = nil
        ) {
            self.active = active
            self.pending = pending
        }
    }

    #if DEBUG
        struct ScopedIngressBarrierStats: Equatable {
            package let launchCount: Int
            package let joinCount: Int
            package let successorCount: Int
            package let coalescedSuccessorCount: Int
            package let noopCount: Int
        }

        package struct ScopedIngressBarrierDebugSnapshot: Equatable {
            package struct Active: Equatable {
                package let targetWatcherWatermark: UInt64
                package let targetServicePublicationSequence: UInt64
                package let ageMilliseconds: UInt64
            }

            package struct Pending: Equatable {
                package let targetWatcherWatermark: UInt64
                package let targetServicePublicationSequence: UInt64
                package let ageMilliseconds: UInt64
            }

            package struct Completed: Equatable {
                package let token: UInt64
                package let targetWatcherWatermark: UInt64
                package let targetServicePublicationSequence: UInt64
                package let publishedServicePublicationSequence: UInt64
                package let appliedServicePublicationSequence: UInt64
                package let appliedWatcherWatermark: UInt64
                package let durationMilliseconds: UInt64
            }

            package let launchCount: Int
            package let joinCount: Int
            package let successorCount: Int
            package let coalescedSuccessorCount: Int
            package let completionCount: Int
            package let noopCount: Int
            package let totalWaitMilliseconds: UInt64
            package let maxWaitMilliseconds: UInt64
            package let active: Active?
            package let pending: Pending?
            package let lastCompleted: Completed?
        }

        package struct PublicationInvalidationDebugSample: Equatable {
            package let servicePublicationSequence: UInt64
            package let watcherAcceptedWatermark: UInt64?
            package let preparedDeltaCount: Int
            package let topologyInvalidationCount: Int
            package let catalogGenerationAdvanceCount: Int
            package let searchCatalogCacheClearCount: Int
            package let pathWorkerInvalidationRequestCount: Int
            package let contentInvalidationCount: Int
            package let distinctContentKeyCount: Int
            package let decodedCacheInvalidationRequestCount: Int
            package let codemapInvalidationRequestCount: Int
            package let appliedIndexEventYieldCount: Int
        }

        package struct PublicationInvalidationHistoryDebugSnapshot: Equatable {
            package let retainedSampleLimit: Int
            package let totalObservedPublicationCount: Int
            package let droppedPublicationSampleCount: Int
            package let samples: [PublicationInvalidationDebugSample]
        }

        package struct CatalogInvalidationDebugEvent: Equatable {
            package let sequence: UInt64
            package let reasons: [String]
            package let affectedRootIDs: [UUID]
            package let affectedRootKinds: [String]
            package let evictedScopes: [String]
        }

        package struct CatalogRebuildDebugSnapshot: Equatable {
            package let rebuildCount: Int
            package let filterMicroseconds: UInt64
            package let sortMicroseconds: UInt64
            let fileSortMicroseconds: UInt64
            let folderSortMicroseconds: UInt64
            let sortResidualMicroseconds: UInt64
            let sortReconciliationDeltaMicroseconds: Int64
            let sortInvocationCount: Int
            let sortFileInputCount: Int
            let sortFolderInputCount: Int
            package let materializationMicroseconds: UInt64
            let pathIndexKeyMicroseconds: UInt64
            let pathIndexConstructionMicroseconds: UInt64
            let compositionCacheResidualMicroseconds: UInt64
            package let totalMicroseconds: UInt64
            package let lastFileCount: Int
            package let lastRootCount: Int
        }

    #endif

    enum ExplicitDiskLookupCandidatesResult {
        case candidates([(rootID: UUID, relativePath: String)])
        case ambiguousAlias
    }

    struct RootIndexBuffers {
        var foldersByID: [UUID: WorkspaceFolderRecord] = [:]
        var filesByID: [UUID: WorkspaceFileRecord] = [:]
        var folderIDsByStandardizedFullPath: [String: UUID] = [:]
        var fileIDsByStandardizedFullPath: [String: UUID] = [:]
    }

    struct RootCatalogCanonicalConfigurationIdentity: Hashable {
        let canonicalPath: String
        let loadConfiguration: RootLoadConfiguration
    }

    struct RootCatalogShardKey: Hashable {
        let canonicalConfigurationIdentity: RootCatalogCanonicalConfigurationIdentity
        let rootID: UUID
        let lifetimeID: UUID
        let topologyGeneration: UInt64
    }

    struct RootCatalogProjectionFile {
        let file: WorkspaceFileRecord
        let language: LanguageType
    }

    final class RootCatalogShard: @unchecked Sendable {
        let key: RootCatalogShardKey
        let root: WorkspaceRootRecord
        let files: [WorkspaceFileRecord]
        let projectionFiles: [RootCatalogProjectionFile]
        let projectionFileIndexByID: [UUID: Int]
        let folders: [WorkspaceFolderRecord]
        let entries: [WorkspaceSearchCatalogEntry]
        let pathSearchIndex: WorkspaceSearchRootPathIndex?
        let appliedIndexGeneration: UInt64

        var folderCount: Int {
            folders.count
        }

        init(
            key: RootCatalogShardKey,
            root: WorkspaceRootRecord,
            files: [WorkspaceFileRecord],
            precomputedProjectionFiles: [RootCatalogProjectionFile]? = nil,
            precomputedProjectionFileIndexByID: [UUID: Int]? = nil,
            folders: [WorkspaceFolderRecord],
            entries: [WorkspaceSearchCatalogEntry],
            pathSearchIndex: WorkspaceSearchRootPathIndex?,
            appliedIndexGeneration: UInt64
        ) {
            self.key = key
            self.root = root
            self.files = files
            let projectionFiles = precomputedProjectionFiles ?? files
                .compactMap { file in
                    let fileExtension = (file.name as NSString).pathExtension
                    guard SyntaxManager.supportsCodeMap(fileExtension: fileExtension),
                          let language = SyntaxManager.shared.language(forFileExtension: fileExtension)
                    else { return nil }
                    return RootCatalogProjectionFile(file: file, language: language)
                }
                .sorted { lhs, rhs in
                    WorkspaceFileContextStore.searchRootCatalogFilePrecedes(lhs.file, rhs.file)
                }
            self.projectionFiles = projectionFiles
            projectionFileIndexByID = precomputedProjectionFileIndexByID ?? Dictionary(
                uniqueKeysWithValues: projectionFiles.enumerated().map { ($0.element.file.id, $0.offset) }
            )
            self.folders = folders
            self.entries = entries
            self.pathSearchIndex = pathSearchIndex
            self.appliedIndexGeneration = appliedIndexGeneration
        }

        init(
            projectionNeutralRetagging source: RootCatalogShard,
            key: RootCatalogShardKey,
            root: WorkspaceRootRecord
        ) {
            precondition(key.rootID == source.key.rootID)
            precondition(key.lifetimeID == source.key.lifetimeID)
            precondition(key.canonicalConfigurationIdentity == source.key.canonicalConfigurationIdentity)
            precondition(source.key.topologyGeneration != UInt64.max)
            precondition(key.topologyGeneration == source.key.topologyGeneration + 1)
            precondition(root.id == key.rootID)
            precondition(root.standardizedFullPath == key.canonicalConfigurationIdentity.canonicalPath)

            self.key = key
            self.root = root
            files = source.files
            projectionFiles = source.projectionFiles
            projectionFileIndexByID = source.projectionFileIndexByID
            folders = source.folders
            entries = source.entries
            pathSearchIndex = source.pathSearchIndex?.applyingPatch(
                identity: WorkspaceSearchRootPathIndexIdentity(
                    rootID: key.rootID,
                    lifetimeID: key.lifetimeID,
                    topologyGeneration: key.topologyGeneration
                ),
                entries: source.entries,
                changedFileIDs: []
            )
            appliedIndexGeneration = source.appliedIndexGeneration
        }

        /// Reuses all full-root array/index buffers via Swift COW when an applied-index
        /// batch produces zero logical mutations (empty or byte-identical records).
        init(
            zeroMutationRetagging source: RootCatalogShard,
            key: RootCatalogShardKey,
            root: WorkspaceRootRecord,
            appliedIndexGeneration: UInt64
        ) {
            precondition(key.rootID == source.key.rootID)
            precondition(key.lifetimeID == source.key.lifetimeID)
            precondition(key.canonicalConfigurationIdentity == source.key.canonicalConfigurationIdentity)
            precondition(root.id == key.rootID)
            precondition(root.standardizedFullPath == key.canonicalConfigurationIdentity.canonicalPath)

            self.key = key
            self.root = root
            files = source.files
            projectionFiles = source.projectionFiles
            projectionFileIndexByID = source.projectionFileIndexByID
            folders = source.folders
            entries = source.entries
            if key.topologyGeneration == source.key.topologyGeneration {
                pathSearchIndex = source.pathSearchIndex
            } else {
                pathSearchIndex = source.pathSearchIndex?.applyingPatch(
                    identity: WorkspaceSearchRootPathIndexIdentity(
                        rootID: key.rootID,
                        lifetimeID: key.lifetimeID,
                        topologyGeneration: key.topologyGeneration
                    ),
                    entries: source.entries,
                    changedFileIDs: []
                )
            }
            self.appliedIndexGeneration = appliedIndexGeneration
        }
    }

    struct PreparedRootCatalogShardBatch {
        let shards: [RootCatalogShard]
        let isFullyPublished: Bool
    }

    struct CodemapGraphIndexCatalogShardFlightKey: Hashable {
        let rootEpoch: WorkspaceCodemapRootEpoch
        let key: RootCatalogShardKey
        let appliedIndexGeneration: UInt64
        let graphIndexInvalidationGeneration: UInt64
    }

    struct CodemapGraphIndexCatalogShardFlight {
        let task: Task<RootCatalogShard?, Never>
        var waiterIDs: Set<UUID>
    }

    struct CodemapGraphIndexCatalogShardBuildSnapshot: @unchecked Sendable {
        let key: RootCatalogShardKey
        let root: WorkspaceRootRecord
        let appliedIndexGeneration: UInt64
        let files: [WorkspaceFileRecord]
        let folders: [WorkspaceFolderRecord]
        let managedOnlyFileIDs: Set<UUID>
        let managedOnlyFolderIDs: Set<UUID>
    }

    enum CodemapGraphIndexCatalogShardPublicationDisposition {
        case ready
        case retry
        case unavailable
    }

    final class WeakRootCatalogShardReference {
        weak var shard: RootCatalogShard?

        init(_ shard: RootCatalogShard) {
            self.shard = shard
        }
    }

    struct RootCatalogMergeCursor {
        let shardIndex: Int
        let elementIndex: Int
    }

    struct AuthoritativeCatalogComponents {
        let files: [WorkspaceFileRecord]
        let folders: [WorkspaceFolderRecord]
        let entries: [WorkspaceSearchCatalogEntry]
    }

    struct RootCatalogShardDeltaState {
        let lifetimeID: UUID
        var lastAppliedIndexGeneration: UInt64
        var isDirty: Bool
        let capability: WorkspaceSearchCatalogAccessRequirement
    }

    enum RootCatalogShardBuildKind {
        case patch
        case authoritative
        case promotion
    }

    struct RootCatalogShardBuilderOutput {
        let files: [WorkspaceFileRecord]
        let folders: [WorkspaceFolderRecord]
        let logicalMutationCount: Int
        let pathIndexChangedFileIDs: Set<UUID>
        #if DEBUG
            var work = RootCatalogPatchWork()
        #endif
    }

    #if DEBUG
        /// Actual merge work, not elapsed time. Flat immutable arrays require linear visits;
        /// only replacement records may be sorted. Kept local to each build (no global counters).
        struct RootCatalogPatchWork {
            var fileBufferMaterializations = 0
            var fileVisits = 0
            var folderVisits = 0
            var fileComparisons = 0
            var folderComparisons = 0
            var sortedFileCount = 0
            var sortedFolderCount = 0
        }
    #endif

    struct SearchCatalogRootDependency: Hashable {
        let canonicalIdentity: String
        let rootID: UUID
        let lifetimeID: UUID
        let generation: UInt64
    }

    enum SearchCatalogSnapshotValidationToken: Hashable {
        case staticScope(generation: UInt64)
        case sessionBound(
            logicalRootPaths: [String],
            physicalRootPaths: [String],
            dependencies: [SearchCatalogRootDependency]
        )
    }

    struct SearchCatalogSnapshotCacheEntry {
        let validationToken: SearchCatalogSnapshotValidationToken
        let capability: WorkspaceSearchCatalogAccessRequirement
        let snapshot: WorkspaceSearchCatalogSnapshot
        /// Identity only: the snapshot's generation lease already owns these shards.
        let leasedShardIdentitiesByRootID: [UUID: ObjectIdentifier]
        var lastAccessSequence: UInt64
    }

    struct SessionCatalogGenerationState {
        let validationToken: SearchCatalogSnapshotValidationToken
        let generation: UInt64
        var lastAccessSequence: UInt64
    }

    struct StaticPathMatchSnapshotCacheEntry {
        let snapshot: StaticPathMatchData
        var lastAccessSequence: UInt64
    }
}
