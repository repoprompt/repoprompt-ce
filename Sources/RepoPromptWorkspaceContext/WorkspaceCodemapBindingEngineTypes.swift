import Foundation
import OSLog
import RepoPromptCodeMapCore
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptPersistence
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceCore

#if DEBUG
    enum WorkspaceCodemapDebugReadContext {
        // UUID payloads must use the boxed task-local to avoid the back-deployed runtime bug (#1039).
        static let manifestWriterIDTaskLocal = BoxedTaskLocal<UUID?>(nil)
        static var manifestWriterID: UUID? {
            manifestWriterIDTaskLocal.get()
        }
    }
#endif

/// Inert orchestration for Git-only, artifact-backed workspace codemap bindings.
///
/// One injected instance can own bounded sessions for many roots. It deliberately owns no source
/// catalog and no artifact cache: those remain with the caller and the process-wide artifact runtime.
struct WorkspaceCodemapManifestFIFO<Element> {
    private(set) var storage: [Element] = []
    private(set) var head = 0

    var count: Int {
        storage.count - head
    }

    var isEmpty: Bool {
        head == storage.count
    }

    var first: Element? {
        head < storage.count ? storage[head] : nil
    }

    mutating func append(_ item: Element) {
        storage.append(item)
    }

    mutating func popFirst() -> Element? {
        guard head < storage.count else { return nil }
        let item = storage[head]
        head += 1
        compactIfNeeded()
        return item
    }

    mutating func popBatch(
        maximumItemCount: Int,
        maximumByteCount: UInt64,
        byteCount: (Element) -> UInt64,
        canAppend: (Element, Element, Element) -> Bool
    ) -> [Element] {
        guard let first = popFirst() else { return [] }
        var items = [first]
        var bytes = byteCount(first)
        while items.count < maximumItemCount,
              let previous = items.last,
              let next = self.first
        {
            let nextBytes = byteCount(next)
            let (candidateBytes, overflow) = bytes.addingReportingOverflow(nextBytes)
            guard !overflow,
                  candidateBytes <= maximumByteCount,
                  canAppend(first, previous, next),
                  let absorbed = popFirst()
            else { break }
            items.append(absorbed)
            bytes = candidateBytes
        }
        return items
    }

    func contains(where predicate: (Element) -> Bool) -> Bool {
        storage[head...].contains(where: predicate)
    }

    mutating func removeAll(where shouldRemove: (Element) -> Bool) {
        storage = storage[head...].filter { !shouldRemove($0) }
        head = 0
    }

    mutating func prepend(contentsOf items: [Element]) {
        guard !items.isEmpty else { return }
        storage = items + Array(storage[head...])
        head = 0
    }

    mutating func drain() -> [Element] {
        let items = Array(storage[head...])
        storage.removeAll(keepingCapacity: false)
        head = 0
        return items
    }

    private mutating func compactIfNeeded() {
        guard head >= 64, head * 2 >= storage.count else { return }
        storage.removeFirst(head)
        head = 0
    }
}

package struct WorkspaceCodemapBindingEngineServices {
    let capability: WorkspaceCodemapRootCapabilityService
    let identity: GitBlobIdentityService
    let materialization: GitBlobSourceMaterializationService

    package init(capability: WorkspaceCodemapRootCapabilityService, identity: GitBlobIdentityService, materialization: GitBlobSourceMaterializationService) {
        self.capability = capability
        self.identity = identity
        self.materialization = materialization
    }
}

extension WorkspaceCodemapBindingEngine {
    enum GraphIndexPublicationDisposition {
        case accepted(WorkspaceCodemapGraphIndexProgress)
        case exactDuplicate(WorkspaceCodemapGraphIndexProgress)
        case stale
        case superseded
        case busy(retryAfterMilliseconds: UInt64?)
        case budget(dimension: WorkspaceCodemapGraphIndexBudgetDimension, attempted: UInt64, limit: UInt64)
        case unavailable
    }

    static let maximumManifestWriterBatchItemCount = 64
    static let maximumManifestWriterDeferredAttempts = 3

    final class DemandCancellationState: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = false

        var isCancelled: Bool {
            lock.withLock { storage }
        }

        func cancel() {
            lock.withLock { storage = true }
        }
    }

    struct RegistrationAttempt {
        let id: UUID
        let registration: WorkspaceCodemapBindingRootRegistration
        var cancelled: Bool
    }

    struct UnavailableRoot {
        let registration: WorkspaceCodemapBindingRootRegistration
        let state: WorkspaceCodemapRootCapabilityState
    }

    /// Identity of the one session a fenced invalidation is allowed to act on.
    struct SessionAuthorityExpectation {
        let sessionID: UUID
        let rootAuthority: WorkspaceCodemapRootAuthorityToken
    }

    /// Graph state removed from an epoch and owned by the caller across its suspensions.
    struct DetachedGraphRoot {
        let graph: WorkspaceCodemapSelectionGraph?
        let pull: (id: UUID, task: Task<Void, Never>)?
    }

    /// Durable Git manifest state for one pipeline.
    ///
    /// Everything a Git root persists lives here so a filesystem pipeline cannot present an empty
    /// or failed manifest that later reads as successful durable persistence.
    struct GitPipelineManifest {
        let namespace: CodeMapRootManifestNamespace
        var authority: CodeMapRootManifestAuthority
        var previouslyObservedManifestAuthority: CodeMapRootManifestAuthority?
        var manifestRecords: [String: CodeMapRootManifestRecord]
        var automaticSelectionCandidateRecords: [String: CodeMapRootManifestRecord]
        var manifestState: WorkspaceCodemapBindingManifestState
        var manifestLoadStarted: Bool
        var manifestLoadFinished: Bool
        var manifestRevision: UInt64
        var persistedManifestRevision: UInt64
        var pendingManifestChanges: [String: PendingManifestChange]
    }

    enum PipelineManifest {
        case git(GitPipelineManifest)
        /// Filesystem roots have no Git manifest lifecycle at all.
        case notApplicable

        var git: GitPipelineManifest? {
            get {
                guard case let .git(payload) = self else { return nil }
                return payload
            }
            set {
                guard case .git = self, let newValue else { return }
                self = .git(newValue)
            }
        }
    }

    struct PipelineSession {
        let id: UUID
        let language: LanguageType
        let pipelineIdentity: CodeMapPipelineIdentity
        var manifest: PipelineManifest

        /// Git manifest payload. Reading yields nil for a filesystem pipeline and writing through
        /// it is a no-op there, because such a pipeline has no manifest to mutate.
        var git: GitPipelineManifest? {
            get { manifest.git }
            set { manifest.git = newValue }
        }
    }

    enum ManifestSession: Equatable {
        case git(CodeMapRootManifestWriterSessionToken)
        /// Filesystem roots never register a manifest writer session.
        case notApplicable

        var writerSession: CodeMapRootManifestWriterSessionToken? {
            guard case let .git(token) = self else { return nil }
            return token
        }
    }

    struct Session {
        let id: UUID
        let registration: WorkspaceCodemapBindingRootRegistration
        let capability: WorkspaceCodemapRootCapability
        let manifest: ManifestSession
        var pipelines: [CodeMapPipelineIdentity: PipelineSession]
        var pathGenerations: [String: UInt64]
        var generation: UInt64
        var invalidationGeneration: UInt64
    }

    struct PipelineScope: Hashable {
        let rootEpoch: WorkspaceCodemapRootEpoch
        let pipelineIdentity: CodeMapPipelineIdentity
    }

    enum ManifestAdoptionOutcome {
        case terminal(
            adoptedReadyCount: Int,
            observedStaleAuthority: CodeMapRootManifestAuthority? = nil
        )
        case retryable
        case superseded
    }

    struct ManifestAdoptionAttempt {
        let operationID: UUID
        let scope: PipelineScope
        let sessionID: UUID
        let sessionGeneration: UInt64
        let invalidationGeneration: UInt64
        let pipelineSessionID: UUID
        let catalogGeneration: UInt64
        let repositoryAuthority: WorkspaceCodemapRepositoryAuthorityToken
        let namespace: CodeMapRootManifestNamespace
        let authority: CodeMapRootManifestAuthority
        let manifestRevision: UInt64
    }

    struct ManifestAdoptionOperation {
        let attempt: ManifestAdoptionAttempt
        let task: Task<ManifestAdoptionOutcome, Never>
        var waiters: [UUID: CheckedContinuation<Void, Never>]
    }

    struct ActiveRequest {
        let id: UUID
        let rootEpoch: WorkspaceCodemapRootEpoch
        let demand: WorkspaceCodemapBindingDemand
        let publicOwner: WorkspaceCodemapLiveDemandOwner
        let relativePath: String
        let sessionID: UUID
        let sessionGeneration: UInt64
        let pipelineIdentity: CodeMapPipelineIdentity
        let pipelineSessionID: UUID
        let rootAuthority: WorkspaceCodemapRootAuthorityToken
        let reservedSourceBytes: UInt64
        var overlayOwner: WorkspaceCodemapLiveDemandOwner?
        var preflight: WorkspaceCodemapLiveDemandPreflightTicket?
        var ticket: WorkspaceCodemapLiveDemandTicket?
        var task: Task<Void, Never>?
        var continuation: CheckedContinuation<WorkspaceCodemapBindingDemandResult, Never>?
        var cancelled: Bool
    }

    struct QueuedRequest {
        let id: UUID
        let rootEpoch: WorkspaceCodemapRootEpoch
        let demand: WorkspaceCodemapBindingDemand
        var enqueueOrdinal: UInt64
        var continuation: CheckedContinuation<WorkspaceCodemapBindingDemandResult, Never>?
    }

    struct OwnerKey: Hashable {
        let rootEpoch: WorkspaceCodemapRootEpoch
        let owner: WorkspaceCodemapLiveDemandOwner
    }

    struct ManifestAdoptionContext {
        let operationID: UUID
        let sessionID: UUID
        let sessionGeneration: UInt64
        let invalidationGeneration: UInt64
        let pipelineIdentity: CodeMapPipelineIdentity
        let pipelineSessionID: UUID
        let catalogGeneration: UInt64
        let repositoryAuthority: WorkspaceCodemapRepositoryAuthorityToken
        let namespace: CodeMapRootManifestNamespace
        let authority: CodeMapRootManifestAuthority
        let manifestRevision: UInt64
        let ticket: WorkspaceCodemapLiveManifestAdoptionTicket
    }

    struct PreparedManifestAdoption {
        let record: CodeMapRootManifestRecord
        let candidate: WorkspaceCodemapManifestBindingCandidate
        let sourceAuthority: WorkspaceCodemapSourceAuthorityToken
        let association: VerifiedGitBlobCodeMapLocatorAssociation
        let lease: CodeMapArtifactLease?
    }

    struct ManifestAdoptionAuthorityCandidate {
        let record: CodeMapRootManifestRecord
        let candidate: WorkspaceCodemapManifestBindingCandidate
        let loadedPath: String
    }

    struct PendingManifestChange {
        let revision: UInt64
        let workItemID: UUID
        let record: CodeMapRootManifestRecord?
    }

    enum ManifestMutation {
        case upsert(CodeMapRootManifestRecord)
        case remove(repositoryRelativePath: String)

        var repositoryRelativePath: String {
            switch self {
            case let .upsert(record): record.repositoryRelativePath
            case let .remove(repositoryRelativePath): repositoryRelativePath
            }
        }

        var record: CodeMapRootManifestRecord? {
            switch self {
            case let .upsert(record): record
            case .remove: nil
            }
        }
    }

    enum GraphIndexManifestSubmissionOrigin: Equatable {
        case pageCheckpoint
        case enumerationSeal
    }

    enum ManifestMutationAuthority: Equatable {
        case session(invalidationGeneration: UInt64)
        case graphIndex(
            jobID: UUID,
            generation: WorkspaceCodemapGraphIndexGeneration,
            origin: GraphIndexManifestSubmissionOrigin
        )
    }

    #if DEBUG
        struct DebugManifestStoreAttemptContext {
            let rootEpoch: WorkspaceCodemapRootEpoch
            let proof: ManifestMutationAuthority
            let deferredRetry: Bool
            let mutationByteCount: UInt64
        }

        // Boxed: runtime-sized payloads must not use `@TaskLocal` directly (#1039).
        nonisolated static let debugManifestStoreAttemptContextTaskLocal =
            BoxedTaskLocal<DebugManifestStoreAttemptContext?>(nil)
        nonisolated static var debugManifestStoreAttemptContext: DebugManifestStoreAttemptContext? {
            debugManifestStoreAttemptContextTaskLocal.get()
        }
    #endif

    enum ManifestMutationSubmissionResult {
        case persisted
        case staleAuthority(observedAuthority: CodeMapRootManifestAuthority)
        case discarded
        case durabilityFailure
        case retry
        case budget(WorkspaceCodemapGraphIndexBudget)
    }

    enum ManifestRevisionCompletion {
        case persisted
        case staleAuthority(observedAuthority: CodeMapRootManifestAuthority)
        case discarded
        case failed
    }

    struct ManifestMergeOutcome {
        let writeResult: CodeMapRootManifestWriteResult
        let observedPredecessorAuthority: CodeMapRootManifestAuthority?
    }

    struct ManifestWriterFailureDisposition {
        let terminalObservedStaleAuthority: Bool
        let terminalCompletion: ManifestRevisionCompletion
    }

    struct ManifestWriterWorkKey: Hashable {
        let scope: PipelineScope
        let sessionID: UUID
        let pipelineSessionID: UUID
    }

    struct ManifestMutationWorkItem {
        let id: UUID
        let workKey: ManifestWriterWorkKey
        let revision: UInt64
        let proof: ManifestMutationAuthority
        let mutations: [ManifestMutation]
        let byteCount: UInt64
    }

    struct ManifestMutationBatch {
        let id: UUID
        let workKey: ManifestWriterWorkKey
        let proof: ManifestMutationAuthority
        let items: [ManifestMutationWorkItem]
        let highestRevision: UInt64
        let changesByPath: [String: PendingManifestChange]
        let byteCount: UInt64
        let absorbedWorkItemCount: Int
    }

    struct ManifestWriteWaiter {
        let id: UUID
        let revision: UInt64
        let continuation: CheckedContinuation<ManifestRevisionCompletion, Never>
    }

    struct ManifestWriterState {
        var writerID: UUID?
        var task: Task<Void, Never>?
        var retryTask: Task<Void, Never>?
        var retryID: UUID?
        var queuedWork = WorkspaceCodemapManifestFIFO<ManifestMutationWorkItem>()
        var deferredHeadBatch: ManifestMutationBatch?
        var deferredWork: [ManifestMutationWorkItem] = []
        var deferredFailureCount: UInt = 0
        var inFlightBatch: ManifestMutationBatch?
        var waitersByWorkKey: [ManifestWriterWorkKey: [ManifestWriteWaiter]] = [:]
        var waiterWorkKeyByID: [UUID: ManifestWriterWorkKey] = [:]
    }

    struct GraphIndexManifestStage {
        let namespace: CodeMapRootManifestNamespace
        let pipelineSessionID: UUID
        var cachedRecordsByPath: [String: CodeMapRootManifestRecord]
        var stagedRecordsByPath: [String: CodeMapRootManifestRecord]
        var stagedByteCount: UInt64
        var isDegraded: Bool
        var sealAuthorityRecoveryAttempted: Bool
        let wasVirginAtLoad: Bool
    }

    enum GraphIndexManifestSealState {
        case collecting
        case enumerationSealed
        case persisting
        case durable
        /// A filesystem root has no manifest to seal. This is neither durable persistence nor a
        /// degraded or discarded seal; it records that the phase does not apply.
        case notApplicable
        case degraded
        case discarded
    }

    struct GraphIndexAdmissionWaiter {
        let jobID: UUID
        let rootEpoch: WorkspaceCodemapRootEpoch
        var enqueueOrdinal: UInt64
        var rootOvertakeRecorded: Bool
        var explicitOvertakeRecorded: Bool
        let continuation: CheckedContinuation<Bool, Never>
    }

    /// Root-local warm index state and progress accounting. Graph publication is
    /// exclusively overlay-driven.
    struct GraphIndexJob {
        let id: UUID
        let rootEpoch: WorkspaceCodemapRootEpoch
        let sessionID: UUID
        let sessionGeneration: UInt64
        let invalidationGeneration: UInt64
        let rootAuthority: WorkspaceCodemapRootAuthorityToken
        let catalogGeneration: UInt64
        let ingressGeneration: UInt64
        var phase: WorkspaceCodemapGraphIndexPhase
        var generation: WorkspaceCodemapGraphIndexGeneration?
        var cursor: WorkspaceCodemapGraphIndexCatalogCursor?
        var lastProcessedCursor: WorkspaceCodemapGraphIndexCatalogCursor?
        var progress: WorkspaceCodemapGraphIndexProgress
        var inBatchProgress: WorkspaceCodemapGraphIndexInBatchProgress?
        var pageStartProcessedCandidateBaseline: UInt64?
        var nextGraphChangeSequence: UInt64
        var pipelineScopes: [CodeMapPipelineIdentity: WorkspaceCodemapGraphIndexPipelineScope]
        var resources: WorkspaceCodemapGraphIndexResourceAccounting
        var pendingManifestMutationCount: UInt64
        var manifestStages: [CodeMapPipelineIdentity: GraphIndexManifestStage]
        var manifestStagedByteCount: UInt64
        var manifestSealState: GraphIndexManifestSealState
        var retryAttempt: UInt64
        var retryCatalogToken: WorkspaceCodemapGraphIndexCatalogToken?
        var retryCheckpointCandidateCount: UInt64
        var retry: WorkspaceCodemapGraphIndexRetry?
        /// Why the most recent page attempt had to be retried; cleared by durable progress.
        var lastFailure: WorkspaceCodemapGraphIndexFailure?
        /// Slow retries already made since the last durable progress.
        var slowRetryAttempt = 0
        /// True while a slow retry has restarted this stopped job but no page has succeeded yet.
        var isSlowRetrying = false
        /// An explicit retry can arrive after coverage is visible but before the worker drains.
        var wantsImmediateExclusionRecheck = false
        var budget: WorkspaceCodemapGraphIndexBudget?
        var checkpoint: WorkspaceCodemapGraphIndexCheckpoint?
        var workerID: UUID?
        var task: Task<Void, Never>?
        var workerRecoveryCount: UInt64
        var workerRecoveryExhausted: Bool
        var lastWorkerCompletionReason: WorkspaceCodemapGraphIndexWorkerCompletionReason?
        var workerRestartRequestedReason: WorkspaceCodemapGraphIndexWorkerCompletionReason?
        var isPriorityPromoted: Bool
        var isQueuedForAdmission: Bool
        var isActiveBatch: Bool
        var scheduledUptimeNanoseconds: UInt64
        var admissionWaitStartUptimeNanoseconds: UInt64?
        var admittedUptimeNanoseconds: UInt64?
        var phaseEnteredUptimeNanoseconds: UInt64
        var lastProgressUptimeNanoseconds: UInt64
        var workerFinishedUptimeNanoseconds: UInt64?
        var lastProjectedSupportedCandidateTotal: UInt64?
        var manifestMeasurements: WorkspaceCodemapManifestMeasurementAggregate
        var batchTiming = WorkspaceCodemapGraphIndexBatchTiming.zero
        var currentBatchPublishedSlotCount: UInt64 = 0
        var currentBatchPublishNanoseconds: UInt64 = 0

        mutating func recordBatch(durationNanoseconds: UInt64) {
            batchTiming.batchCount &+= 1
            batchTiming.lastBatchDurationNanoseconds = durationNanoseconds
            batchTiming.maximumBatchDurationNanoseconds = max(
                batchTiming.maximumBatchDurationNanoseconds,
                durationNanoseconds
            )
            batchTiming.totalBatchDurationNanoseconds &+= durationNanoseconds
            batchTiming.lastBatchPublishedSlotCount = currentBatchPublishedSlotCount
            batchTiming.publishedSlotCount &+= currentBatchPublishedSlotCount
            batchTiming.lastBatchPublishDurationNanoseconds = currentBatchPublishNanoseconds
            batchTiming.totalPublishDurationNanoseconds &+= currentBatchPublishNanoseconds
            currentBatchPublishedSlotCount = 0
            currentBatchPublishNanoseconds = 0
        }
    }

    static let graphIndexLogger = Logger(
        subsystem: "com.repoprompt.workspace",
        category: "CodemapGraphIndex"
    )

    struct GraphPullPauseState {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
        let timer: Task<Void, Never>
    }

    struct GraphFlushWaiter {
        let target: WorkspaceCodemapSelectionGraphContributionGeneration
        let continuation: CheckedContinuation<Bool, Never>
    }

    enum GraphIndexCandidateResolution {
        case entry(WorkspaceCodemapGraphIndexEntry, manifestRecord: CodeMapRootManifestRecord?)
        case transient(WorkspaceCodemapGraphIndexFailureCause)
        case fileFault(WorkspaceCodemapGraphIndexFileFault)
        case budget(WorkspaceCodemapGraphIndexBudget)
    }

    /// Consecutive failures attributed to one file. A new path generation starts a new count.
    struct GraphIndexFileFaultRecord {
        /// A file is left out of the graph once this many attempts in a row fail because of it.
        static let exclusionThreshold = 3

        let candidate: WorkspaceCodemapGraphIndexCatalogCandidate
        /// The job that last observed the fault; a completed job drops records it never touched.
        var jobID: UUID
        var fault: WorkspaceCodemapGraphIndexFileFault
        var consecutiveCount: Int

        var isExcluded: Bool {
            consecutiveCount >= Self.exclusionThreshold
        }
    }

    struct IndexedGraphIndexCandidateResolution: @unchecked Sendable {
        let index: Int
        let fileID: UUID
        let resolution: GraphIndexCandidateResolution
    }

    enum GraphIndexBatchResult {
        case checkpointed
        case complete
        case retry(WorkspaceCodemapGraphIndexFailure)
        case restartGeneration
        case restartPage(WorkspaceCodemapGraphIndexFailure)
        case budgetLimited
        case cancelled
        case superseded
    }

    enum GraphIndexResourceReservationResult {
        case reserved
        case retry(WorkspaceCodemapGraphIndexFailureCause)
        case budget(WorkspaceCodemapGraphIndexBudget)
    }

    enum GraphIndexPublicationStalenessResult {
        case restartGeneration
        case retry(WorkspaceCodemapGraphIndexFailureCause)
        case terminal
    }

    struct AdoptionReservation {
        let id: UUID
        var recordCount: Int
        var leaseBytesByRelativePath: [String: UInt64]

        var leaseCount: Int {
            leaseBytesByRelativePath.count
        }

        var leaseBytes: UInt64 {
            leaseBytesByRelativePath.values.reduce(0) { partial, value in
                let (sum, overflow) = partial.addingReportingOverflow(value)
                return overflow ? .max : sum
            }
        }
    }

    struct OverlayCancellation {
        let owner: WorkspaceCodemapLiveDemandOwner?
        let ticket: WorkspaceCodemapLiveDemandTicket?
        let preflight: WorkspaceCodemapLiveDemandPreflightTicket?
    }

    struct SynchronousCancellationBatch {
        let overlayCancellations: [OverlayCancellation]
        let cancelledRequestCount: Int
    }

    struct ValidatedDemandContext {
        let rootEpoch: WorkspaceCodemapRootEpoch
        let session: Session
        let pipelineIdentity: CodeMapPipelineIdentity
        let pathGeneration: UInt64
    }

    enum DemandValidation {
        case valid(ValidatedDemandContext)
        case result(WorkspaceCodemapBindingDemandResult)
    }

    enum RootRecord {
        case registering(RegistrationAttempt)
        case unavailable(UnavailableRoot)
        case eligible(Session)
    }

    /// Mode-specific coordinates accepted for one classified candidate.
    enum ClassificationBinding: Equatable {
        case git(repositoryRelativePath: String)
        case filesystem

        var repositoryRelativePath: String? {
            guard case let .git(path) = self else { return nil }
            return path
        }
    }

    struct ResolvedArtifact {
        let resolution: CodeMapArtifactCoordinatorResolution
        let association: VerifiedGitBlobCodeMapLocatorAssociation?
        let materializedByteCount: UInt64
        let performedBuild: Bool
        let locatorFastPath: Bool
        let casFastPath: Bool
    }

    struct PublishedArtifactLookupContext {
        let rootEpoch: WorkspaceCodemapRootEpoch
        let sessionID: UUID
        let sessionGeneration: UInt64
        let invalidationGeneration: UInt64
        let pipelineSessionID: UUID
        let pipelineIdentity: CodeMapPipelineIdentity
        let repositoryRelativePath: String
        let pathGeneration: UInt64
        let record: CodeMapRootManifestRecord
    }

    enum CleanArtifactFastPathResult {
        case ready(ResolvedArtifact)
        case miss(CodeMapArtifactCoordinatorMiss)
    }
}
