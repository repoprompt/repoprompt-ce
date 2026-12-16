import Darwin
import Foundation
import OSLog
import RepoPromptFileSystem
import RepoPromptShared

package enum CodeMapRootManifestStoreError: Error, Equatable {
    case invalidRoot
    case insecureDirectory
    case insecureLeaf
    case quotaExceeded
    case staleWriterAuthority
    case simulatedProcessTermination(CodeMapRootManifestStoreFaultPoint)
    case ioFailure(operation: String, code: Int32)
}

package struct CodeMapRootManifestWriterSessionToken: Hashable {
    package init(
        storeID: UUID,
        sequence: UInt64,
        nonce: UUID
    ) {
        self.storeID = storeID
        self.sequence = sequence
        self.nonce = nonce
    }

    fileprivate let storeID: UUID
    fileprivate let sequence: UInt64
    fileprivate let nonce: UUID
}

package struct CodeMapRootManifestWriterAuthorityToken: Hashable {
    package init(
        storeID: UUID,
        writerSession: CodeMapRootManifestWriterSessionToken,
        namespace: CodeMapRootManifestNamespace,
        authority: CodeMapRootManifestAuthority,
        nonce: UUID
    ) {
        self.storeID = storeID
        self.writerSession = writerSession
        self.namespace = namespace
        self.authority = authority
        self.nonce = nonce
    }

    fileprivate let storeID: UUID
    fileprivate let writerSession: CodeMapRootManifestWriterSessionToken
    fileprivate let namespace: CodeMapRootManifestNamespace
    fileprivate let authority: CodeMapRootManifestAuthority
    fileprivate let nonce: UUID
}

package enum CodeMapRootManifestStoreFaultPoint: String, Equatable {
    case afterTemporaryWrite
    case afterTemporaryFileSync
    case afterManifestRename
    case afterManifestDirectorySync
}

package enum CodeMapRootManifestStoreFaultAction {
    case proceed
    case simulateProcessTermination
}

package enum CodeMapRootManifestStoreTerminalOperation {
    case removeNamespace
    case accounting
    case maintenance
    case publicationQuota
}

package struct CodeMapRootManifestStorePolicy: Equatable {
    package let maximumRecordCountPerManifest: Int
    package let maximumManifestByteCount: UInt64
    package let maximumManifestCount: Int
    package let maximumStoreByteCount: UInt64
    package let maximumQuarantineCount: Int
    package let maintenanceEntryLimit: Int
    package let minimumAccessRefreshIntervalSeconds: UInt64
    package let regenerationBaseBackoffSeconds: UInt64
    package let maximumDecodedManifestCacheByteCount: UInt64

    package static let `default` = CodeMapRootManifestStorePolicy(
        maximumRecordCountPerManifest: 100_000,
        maximumManifestByteCount: 32 * 1024 * 1024,
        maximumManifestCount: 256,
        maximumStoreByteCount: 256 * 1024 * 1024,
        maximumQuarantineCount: 64,
        maintenanceEntryLimit: 4096,
        minimumAccessRefreshIntervalSeconds: 60,
        regenerationBaseBackoffSeconds: 30,
        maximumDecodedManifestCacheByteCount: 64 * 1024 * 1024
    )

    package init(
        maximumRecordCountPerManifest: Int,
        maximumManifestByteCount: UInt64,
        maximumManifestCount: Int,
        maximumStoreByteCount: UInt64,
        maximumQuarantineCount: Int,
        maintenanceEntryLimit: Int,
        minimumAccessRefreshIntervalSeconds: UInt64 = 60,
        regenerationBaseBackoffSeconds: UInt64 = 30,
        maximumDecodedManifestCacheByteCount: UInt64 = 64 * 1024 * 1024
    ) {
        precondition(maximumRecordCountPerManifest > 0)
        precondition(maximumManifestByteCount > 0)
        precondition(maximumManifestCount > 0)
        precondition(maximumStoreByteCount >= maximumManifestByteCount)
        precondition(maximumQuarantineCount > 0)
        precondition(maintenanceEntryLimit > maximumManifestCount)
        precondition(regenerationBaseBackoffSeconds > 0)
        precondition(maximumDecodedManifestCacheByteCount > 0)
        self.maximumRecordCountPerManifest = maximumRecordCountPerManifest
        self.maximumManifestByteCount = maximumManifestByteCount
        self.maximumManifestCount = maximumManifestCount
        self.maximumStoreByteCount = maximumStoreByteCount
        self.maximumQuarantineCount = maximumQuarantineCount
        self.maintenanceEntryLimit = maintenanceEntryLimit
        self.minimumAccessRefreshIntervalSeconds = minimumAccessRefreshIntervalSeconds
        self.regenerationBaseBackoffSeconds = regenerationBaseBackoffSeconds
        self.maximumDecodedManifestCacheByteCount = maximumDecodedManifestCacheByteCount
    }
}

package struct CodeMapRootManifestStoreHooks {
    package var afterReadAdmission: @Sendable () async -> Void
    package var afterWriteShardAdmission: @Sendable () -> Void
    package var beforePublish: @Sendable () -> Void
    package var afterPublishRename: @Sendable () -> Void
    package var beforeMaintenanceLock: @Sendable () async -> Void
    package var beforeTerminalAuthorityCheck: @Sendable (CodeMapRootManifestStoreTerminalOperation) -> Void
    package var onManifestScanInspection: @Sendable (String) -> Void
    package var scanStarted: @Sendable () -> Void
    package var committedMaintenanceRetrySleep: @Sendable (UInt64) async -> Void
    package var faultAction: @Sendable (CodeMapRootManifestStoreFaultPoint) -> CodeMapRootManifestStoreFaultAction
    package var waitForRegenerationBackpressure: @Sendable (UInt64) async throws -> Void

    package init(
        afterReadAdmission: @escaping @Sendable () async -> Void = {},
        afterWriteShardAdmission: @escaping @Sendable () -> Void = {},
        beforePublish: @escaping @Sendable () -> Void = {},
        afterPublishRename: @escaping @Sendable () -> Void = {},
        beforeMaintenanceLock: @escaping @Sendable () async -> Void = {},
        beforeTerminalAuthorityCheck: @escaping @Sendable (CodeMapRootManifestStoreTerminalOperation) ->
            Void = { _ in },
        onManifestScanInspection: @escaping @Sendable (String) -> Void = { _ in },
        scanStarted: @escaping @Sendable () -> Void = {},
        committedMaintenanceRetrySleep: @escaping @Sendable (UInt64) async -> Void = { nanoseconds in
            try? await Task.sleep(nanoseconds: nanoseconds)
        },
        faultAction: @escaping @Sendable (CodeMapRootManifestStoreFaultPoint) ->
            CodeMapRootManifestStoreFaultAction = { _ in .proceed },
        waitForRegenerationBackpressure: @escaping @Sendable (UInt64) async throws -> Void = { seconds in
            let (nanoseconds, overflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
            try await Task.sleep(nanoseconds: overflow ? UInt64.max : nanoseconds)
        }
    ) {
        self.afterReadAdmission = afterReadAdmission
        self.afterWriteShardAdmission = afterWriteShardAdmission
        self.beforePublish = beforePublish
        self.afterPublishRename = afterPublishRename
        self.beforeMaintenanceLock = beforeMaintenanceLock
        self.beforeTerminalAuthorityCheck = beforeTerminalAuthorityCheck
        self.onManifestScanInspection = onManifestScanInspection
        self.scanStarted = scanStarted
        self.committedMaintenanceRetrySleep = committedMaintenanceRetrySleep
        self.faultAction = faultAction
        self.waitForRegenerationBackpressure = waitForRegenerationBackpressure
    }

    package static let none = CodeMapRootManifestStoreHooks()
}

package enum CodeMapRootManifestLoadResult: Equatable {
    case miss
    case stale(existingAuthority: CodeMapRootManifestAuthority)
    case hit(CodeMapRootManifestSnapshot)
}

package enum CodeMapRootManifestWriteResult: Equatable {
    case inserted(manifestGeneration: UInt64)
    case replaced(manifestGeneration: UInt64)
    case unchanged(manifestGeneration: UInt64)
}

#if DEBUG
    private enum CodeMapRootManifestDebugOperationContext {
        // Boxed: runtime-sized payloads must not use `@TaskLocal` directly (#1039).
        static let operationIDTaskLocal = BoxedTaskLocal<UUID?>(nil)
        static var operationID: UUID? {
            operationIDTaskLocal.get()
        }
    }

    package struct CodeMapRootManifestDebugAttemptMetrics: Hashable {
        package init(
            ordinal: UInt64,
            startedUptimeNanoseconds: UInt64,
            completedUptimeNanoseconds: UInt64 = 0,
            inputSnapshotRecordCount: UInt64 = 0,
            inputSnapshotEncodedByteCount: UInt64 = 0,
            decodedByteCount: UInt64 = 0,
            mutationCount: UInt64 = 0,
            outputSnapshotRecordCount: UInt64 = 0,
            outputSnapshotEncodedByteCount: UInt64 = 0,
            loadReadDecodeDurationNanoseconds: UInt64 = 0,
            mergeDurationNanoseconds: UInt64 = 0,
            sortDurationNanoseconds: UInt64 = 0,
            encodeDurationNanoseconds: UInt64 = 0,
            temporaryWriteDurationNanoseconds: UInt64 = 0,
            temporaryFileSyncDurationNanoseconds: UInt64 = 0,
            atomicReplaceDurationNanoseconds: UInt64 = 0,
            manifestDirectorySyncDurationNanoseconds: UInt64 = 0,
            readbackDecodeDurationNanoseconds: UInt64 = 0,
            totalDurationNanoseconds: UInt64 = 0
        ) {
            self.ordinal = ordinal
            self.startedUptimeNanoseconds = startedUptimeNanoseconds
            self.completedUptimeNanoseconds = completedUptimeNanoseconds
            self.inputSnapshotRecordCount = inputSnapshotRecordCount
            self.inputSnapshotEncodedByteCount = inputSnapshotEncodedByteCount
            self.decodedByteCount = decodedByteCount
            self.mutationCount = mutationCount
            self.outputSnapshotRecordCount = outputSnapshotRecordCount
            self.outputSnapshotEncodedByteCount = outputSnapshotEncodedByteCount
            self.loadReadDecodeDurationNanoseconds = loadReadDecodeDurationNanoseconds
            self.mergeDurationNanoseconds = mergeDurationNanoseconds
            self.sortDurationNanoseconds = sortDurationNanoseconds
            self.encodeDurationNanoseconds = encodeDurationNanoseconds
            self.temporaryWriteDurationNanoseconds = temporaryWriteDurationNanoseconds
            self.temporaryFileSyncDurationNanoseconds = temporaryFileSyncDurationNanoseconds
            self.atomicReplaceDurationNanoseconds = atomicReplaceDurationNanoseconds
            self.manifestDirectorySyncDurationNanoseconds = manifestDirectorySyncDurationNanoseconds
            self.readbackDecodeDurationNanoseconds = readbackDecodeDurationNanoseconds
            self.totalDurationNanoseconds = totalDurationNanoseconds
        }

        package let ordinal: UInt64
        package let startedUptimeNanoseconds: UInt64
        package var completedUptimeNanoseconds: UInt64 = 0
        package var succeeded = false
        package var published = false
        package var inputSnapshotRecordCount: UInt64 = 0
        package var inputSnapshotEncodedByteCount: UInt64 = 0
        package var decodedByteCount: UInt64 = 0
        package var mutationCount: UInt64 = 0
        package var outputSnapshotRecordCount: UInt64 = 0
        package var outputSnapshotEncodedByteCount: UInt64 = 0
        package var loadReadDecodeDurationNanoseconds: UInt64 = 0
        package var mergeDurationNanoseconds: UInt64 = 0
        package var sortDurationNanoseconds: UInt64 = 0
        package var encodeDurationNanoseconds: UInt64 = 0
        package var temporaryWriteDurationNanoseconds: UInt64 = 0
        package var temporaryFileSyncDurationNanoseconds: UInt64 = 0
        package var atomicReplaceDurationNanoseconds: UInt64 = 0
        package var manifestDirectorySyncDurationNanoseconds: UInt64 = 0
        package var readbackDecodeDurationNanoseconds: UInt64 = 0
        package var totalDurationNanoseconds: UInt64 = 0
    }

    package struct CodeMapRootManifestDebugPublicationMetrics: Equatable {
        package init(
            attemptCount: UInt64 = 0,
            successfulAttemptCount: UInt64 = 0,
            publicationCount: UInt64 = 0,
            inputSnapshotRecordVolume: UInt64 = 0,
            inputSnapshotByteVolume: UInt64 = 0,
            decodedByteVolume: UInt64 = 0,
            mutationCountVolume: UInt64 = 0,
            snapshotRecordVolume: UInt64 = 0,
            snapshotByteVolume: UInt64 = 0,
            loadReadDecodeDurationNanoseconds: UInt64 = 0,
            mergeDurationNanoseconds: UInt64 = 0,
            sortDurationNanoseconds: UInt64 = 0,
            encodeDurationNanoseconds: UInt64 = 0,
            temporaryWriteDurationNanoseconds: UInt64 = 0,
            temporaryFileSyncDurationNanoseconds: UInt64 = 0,
            atomicReplaceDurationNanoseconds: UInt64 = 0,
            manifestDirectorySyncDurationNanoseconds: UInt64 = 0,
            readbackDecodeDurationNanoseconds: UInt64 = 0,
            totalDurationNanoseconds: UInt64 = 0,
            lastAttempt: CodeMapRootManifestDebugAttemptMetrics? = nil
        ) {
            self.attemptCount = attemptCount
            self.successfulAttemptCount = successfulAttemptCount
            self.publicationCount = publicationCount
            self.inputSnapshotRecordVolume = inputSnapshotRecordVolume
            self.inputSnapshotByteVolume = inputSnapshotByteVolume
            self.decodedByteVolume = decodedByteVolume
            self.mutationCountVolume = mutationCountVolume
            self.snapshotRecordVolume = snapshotRecordVolume
            self.snapshotByteVolume = snapshotByteVolume
            self.loadReadDecodeDurationNanoseconds = loadReadDecodeDurationNanoseconds
            self.mergeDurationNanoseconds = mergeDurationNanoseconds
            self.sortDurationNanoseconds = sortDurationNanoseconds
            self.encodeDurationNanoseconds = encodeDurationNanoseconds
            self.temporaryWriteDurationNanoseconds = temporaryWriteDurationNanoseconds
            self.temporaryFileSyncDurationNanoseconds = temporaryFileSyncDurationNanoseconds
            self.atomicReplaceDurationNanoseconds = atomicReplaceDurationNanoseconds
            self.manifestDirectorySyncDurationNanoseconds = manifestDirectorySyncDurationNanoseconds
            self.readbackDecodeDurationNanoseconds = readbackDecodeDurationNanoseconds
            self.totalDurationNanoseconds = totalDurationNanoseconds
            self.lastAttempt = lastAttempt
        }

        package var attemptCount: UInt64 = 0
        package var successfulAttemptCount: UInt64 = 0
        package var publicationCount: UInt64 = 0
        package var inputSnapshotRecordVolume: UInt64 = 0
        package var inputSnapshotByteVolume: UInt64 = 0
        package var decodedByteVolume: UInt64 = 0
        package var mutationCountVolume: UInt64 = 0
        package var snapshotRecordVolume: UInt64 = 0
        package var snapshotByteVolume: UInt64 = 0
        package var loadReadDecodeDurationNanoseconds: UInt64 = 0
        package var mergeDurationNanoseconds: UInt64 = 0
        package var sortDurationNanoseconds: UInt64 = 0
        package var encodeDurationNanoseconds: UInt64 = 0
        package var temporaryWriteDurationNanoseconds: UInt64 = 0
        package var temporaryFileSyncDurationNanoseconds: UInt64 = 0
        package var atomicReplaceDurationNanoseconds: UInt64 = 0
        package var manifestDirectorySyncDurationNanoseconds: UInt64 = 0
        package var readbackDecodeDurationNanoseconds: UInt64 = 0
        package var totalDurationNanoseconds: UInt64 = 0
        package var lastAttempt: CodeMapRootManifestDebugAttemptMetrics?
    }
#endif

package struct CodeMapRootManifestAccounting: Equatable {
    package init(
        manifestCount: Int,
        manifestByteCount: UInt64,
        recordCount: Int,
        temporaryCount: Int,
        quarantineCount: Int,
        hasMore: Bool
    ) {
        self.manifestCount = manifestCount
        self.manifestByteCount = manifestByteCount
        self.recordCount = recordCount
        self.temporaryCount = temporaryCount
        self.quarantineCount = quarantineCount
        self.hasMore = hasMore
    }

    package let manifestCount: Int
    package let manifestByteCount: UInt64
    package let recordCount: Int
    package let temporaryCount: Int
    package let quarantineCount: Int
    package let hasMore: Bool
}

package struct CodeMapRootManifestMaintenanceResult: Equatable {
    package init(
        examinedCount: Int,
        removedTemporaryCount: Int,
        quarantinedCorruptCount: Int,
        removedQuarantineCount: Int,
        evictedManifestCount: Int,
        prunedShardCount: Int,
        accounting: CodeMapRootManifestAccounting
    ) {
        self.examinedCount = examinedCount
        self.removedTemporaryCount = removedTemporaryCount
        self.quarantinedCorruptCount = quarantinedCorruptCount
        self.removedQuarantineCount = removedQuarantineCount
        self.evictedManifestCount = evictedManifestCount
        self.prunedShardCount = prunedShardCount
        self.accounting = accounting
    }

    package let examinedCount: Int
    package let removedTemporaryCount: Int
    package let quarantinedCorruptCount: Int
    package let removedQuarantineCount: Int
    package let evictedManifestCount: Int
    package let prunedShardCount: Int
    package let accounting: CodeMapRootManifestAccounting
}

package struct CodeMapRootManifestDecodeFailureAccounting: Equatable {
    package init(
        counts: [CodeMapRootManifestDecodeFailure: UInt64],
        regenerationBackpressureCount: UInt64
    ) {
        self.counts = counts
        self.regenerationBackpressureCount = regenerationBackpressureCount
    }

    package let counts: [CodeMapRootManifestDecodeFailure: UInt64]
    package let regenerationBackpressureCount: UInt64

    package var totalCount: UInt64 {
        counts.values.reduce(0) { partial, count in
            let (sum, overflow) = partial.addingReportingOverflow(count)
            return overflow ? .max : sum
        }
    }
}

package struct CodeMapRootManifestMaintenanceStatus: Equatable {
    package init(
        hasPendingCommittedWork: Bool,
        attempt: Int,
        isScheduled: Bool,
        isExhausted: Bool
    ) {
        self.hasPendingCommittedWork = hasPendingCommittedWork
        self.attempt = attempt
        self.isScheduled = isScheduled
        self.isExhausted = isExhausted
    }

    package let hasPendingCommittedWork: Bool
    package let attempt: Int
    package let isScheduled: Bool
    package let isExhausted: Bool
}

private enum ManifestAuthorityReplacementPolicy {
    case unconstrained
    case exactPredecessor(CodeMapRootManifestAuthority?)
}

private struct ManifestRegenerationFailureState {
    var authority: CodeMapRootManifestAuthority?
    var failureCount: UInt64
    var blockedUntilEpochSeconds: UInt64
}

private struct ManifestCommittedMaintenanceWork: Equatable {
    let namespace: CodeMapRootManifestNamespace
    let authority: CodeMapRootManifestAuthority
    let manifestGeneration: UInt64
    let committedIdentity: ManifestFileIdentity
}

private enum ManifestCommittedMaintenanceDebt {
    case idle
    case pending(work: ManifestCommittedMaintenanceWork, attempt: Int)
    case scheduled(
        work: ManifestCommittedMaintenanceWork,
        attempt: Int,
        task: Task<Void, Never>
    )
    case running(work: ManifestCommittedMaintenanceWork, attempt: Int)
    case exhausted(work: ManifestCommittedMaintenanceWork, attempt: Int)

    var work: ManifestCommittedMaintenanceWork? {
        switch self {
        case .idle:
            nil
        case let .pending(work, _), let .scheduled(work, _, _), let .running(work, _),
             let .exhausted(work, _):
            work
        }
    }

    var attempt: Int {
        switch self {
        case .idle:
            0
        case let .pending(_, attempt), let .scheduled(_, attempt, _), let .running(_, attempt),
             let .exhausted(_, attempt):
            attempt
        }
    }

    var isScheduled: Bool {
        if case .scheduled = self {
            true
        } else {
            false
        }
    }

    var isExhausted: Bool {
        if case .exhausted = self {
            true
        } else {
            false
        }
    }
}

/// Inert, Git-only root-manifest persistence.
///
/// A whole namespace snapshot is published with one rename, so readers observe either the old
/// complete authority generation or the new complete authority generation. No workspace consumer
/// consults this store until the later binding-engine slice.
package actor CodeMapRootManifestStore {
    private static let logger = Logger(
        subsystem: "com.repoprompt.codemap",
        category: "manifest-maintenance"
    )
    private static let directoryMode = mode_t(0o700)
    private static let fileMode = mode_t(0o600)
    private static let regenerationFailureThreshold: UInt64 = 2
    private static let regenerationMaximumBackoffExponent: UInt64 = 4
    private static let committedMaintenanceMaximumRetryCount = 3
    private static let committedMaintenanceRetryBaseNanoseconds: UInt64 = 250_000_000

    package nonisolated let rootURL: URL
    private let policy: CodeMapRootManifestStorePolicy
    private let hooks: CodeMapRootManifestStoreHooks
    private let globalCodeMapsDisabled: @Sendable () async -> Bool
    private let lockAnchor: ManifestDirectoryDescriptor
    /// Per-root lock target (`rootURL` itself) so distinct flavor runtimes sharing the same
    /// parent directory (e.g. production vs debug under `Application Support/RepoPrompt CE`)
    /// never cross-lock each other on `flock(LOCK_EX)`.
    private let rootLockAnchor: ManifestDirectoryDescriptor
    private let accessEpochSeconds: @Sendable () -> UInt64
    private let writerAuthorityStoreID = UUID()
    private var nextWriterSessionSequence: UInt64? = 1
    private var activeWriterSessions: Set<CodeMapRootManifestWriterSessionToken> = []
    private var currentWriterAuthorities: [
        CodeMapRootManifestNamespace: CodeMapRootManifestWriterAuthorityToken
    ] = [:]
    private var pendingAccessRefreshes: [String: ManifestPendingAccessRefresh] = [:]
    private var accessRefreshTask: Task<Void, Never>?
    private var decodeFailureCounts: [CodeMapRootManifestDecodeFailure: UInt64] = [:]
    private var regenerationFailures: [String: ManifestRegenerationFailureState] = [:]
    private var regenerationBackpressureCount: UInt64 = 0
    private var decodedManifestCache: [ManifestCacheLocation: ManifestCachedSnapshot] = [:]
    private var decodedManifestCacheOrder: [ManifestCacheLocation] = []
    private var decodedManifestCacheByteCount: UInt64 = 0
    /// Byte-budget-independent scan accounting. Full scans walk every manifest in a fixed order, so
    /// once the store outgrows the decoded LRU budget every scan would otherwise re-decode the
    /// whole store. Entries live until explicit invalidation or a complete scan stops observing them.
    private var manifestScanSummaries: [ManifestCacheLocation: ManifestScanSummary] = [:]
    #if DEBUG
        private var debugScanDecodeCount = 0
    #endif
    private var committedMaintenanceDebt: ManifestCommittedMaintenanceDebt = .idle
    #if DEBUG
        private var debugPublicationMetricsByNamespace: [
            CodeMapRootManifestNamespace: CodeMapRootManifestDebugPublicationMetrics
        ] = [:]
        private var nextDebugPublicationAttemptOrdinal: UInt64 = 0
        private var debugPublicationAttemptsByOperationID: [
            UUID: CodeMapRootManifestDebugAttemptMetrics
        ] = [:]
        private var debugPublicationAttemptOperationOrder: [UUID] = []
    #endif

    package init(
        rootURL: URL,
        policy: CodeMapRootManifestStorePolicy = .default,
        hooks: CodeMapRootManifestStoreHooks = .none,
        globalCodeMapsDisabled: @escaping @Sendable () async -> Bool = { false },
        accessEpochSeconds: @escaping @Sendable () -> UInt64 = {
            UInt64(max(0, Date().timeIntervalSince1970))
        }
    ) throws {
        guard rootURL.isFileURL,
              rootURL.path.hasPrefix("/"),
              rootURL.path != "/",
              !rootURL.path.contains("//"),
              !rootURL.path.contains("\0")
        else {
            throw CodeMapRootManifestStoreError.invalidRoot
        }
        self.rootURL = rootURL
        self.policy = policy
        self.hooks = hooks
        self.globalCodeMapsDisabled = globalCodeMapsDisabled
        self.accessEpochSeconds = accessEpochSeconds
        let lockAnchor = try Self.openRootParent(rootURL)
        let rootLockAnchor = try Self.openVerifiedRoot(rootURL)
        try Self.lock(rootLockAnchor.rawValue, operation: "manifest-anchor-lock")
        defer { Self.unlock(rootLockAnchor.rawValue) }
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL) else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        _ = try Self.openLayout(rootURL: rootURL, lockedRoot: rootLockAnchor, create: true)
        self.lockAnchor = lockAnchor
        self.rootLockAnchor = rootLockAnchor
    }

    package func registerManifestWriterSession() throws -> CodeMapRootManifestWriterSessionToken {
        guard let sequence = nextWriterSessionSequence else {
            throw CodeMapRootManifestStoreError.quotaExceeded
        }
        let token = CodeMapRootManifestWriterSessionToken(
            storeID: writerAuthorityStoreID,
            sequence: sequence,
            nonce: UUID()
        )
        nextWriterSessionSequence = sequence == .max ? nil : sequence + 1
        activeWriterSessions.insert(token)
        return token
    }

    #if DEBUG
        /// Writer-session bookkeeping for tests that must prove a root never registered one.
        ///
        /// From a fresh store with capacity available, any registration attempt succeeds and
        /// advances the sequence, so an unchanged sequence together with no active sessions proves
        /// no registration happened. Observe it before teardown as well: zero active sessions after
        /// cleanup alone would also hold for a root that registered and then ended a session.
        package func debugWriterSessionState() -> (nextSequence: UInt64?, activeCount: Int) {
            (nextWriterSessionSequence, activeWriterSessions.count)
        }

        package func debugPublicationMetrics(
            namespace: CodeMapRootManifestNamespace
        ) -> CodeMapRootManifestDebugPublicationMetrics {
            debugPublicationMetricsByNamespace[namespace] ?? CodeMapRootManifestDebugPublicationMetrics()
        }

        package func takeDebugPublicationAttempt(
            operationID: UUID
        ) -> CodeMapRootManifestDebugAttemptMetrics? {
            guard let attempt = debugPublicationAttemptsByOperationID.removeValue(forKey: operationID) else {
                return nil
            }
            debugPublicationAttemptOperationOrder.removeAll { $0 == operationID }
            return attempt
        }

        private func nextDebugPublicationAttempt(
            mutationCount: UInt64,
            startedUptimeNanoseconds: UInt64
        ) -> CodeMapRootManifestDebugAttemptMetrics {
            nextDebugPublicationAttemptOrdinal = debugAddingSaturating(
                nextDebugPublicationAttemptOrdinal,
                1
            )
            var attempt = CodeMapRootManifestDebugAttemptMetrics(
                ordinal: nextDebugPublicationAttemptOrdinal,
                startedUptimeNanoseconds: startedUptimeNanoseconds
            )
            attempt.mutationCount = mutationCount
            return attempt
        }

        private func recordDebugPublicationAttempt(
            _ attempt: CodeMapRootManifestDebugAttemptMetrics,
            namespace: CodeMapRootManifestNamespace,
            operationID: UUID?
        ) {
            var aggregate = debugPublicationMetricsByNamespace[namespace]
                ?? CodeMapRootManifestDebugPublicationMetrics()
            aggregate.attemptCount = debugAddingSaturating(aggregate.attemptCount, 1)
            if attempt.succeeded {
                aggregate.successfulAttemptCount = debugAddingSaturating(
                    aggregate.successfulAttemptCount,
                    1
                )
            }
            if attempt.published {
                aggregate.publicationCount = debugAddingSaturating(aggregate.publicationCount, 1)
                aggregate.snapshotRecordVolume = debugAddingSaturating(
                    aggregate.snapshotRecordVolume,
                    attempt.outputSnapshotRecordCount
                )
                aggregate.snapshotByteVolume = debugAddingSaturating(
                    aggregate.snapshotByteVolume,
                    attempt.outputSnapshotEncodedByteCount
                )
            }
            aggregate.inputSnapshotRecordVolume = debugAddingSaturating(
                aggregate.inputSnapshotRecordVolume,
                attempt.inputSnapshotRecordCount
            )
            aggregate.inputSnapshotByteVolume = debugAddingSaturating(
                aggregate.inputSnapshotByteVolume,
                attempt.inputSnapshotEncodedByteCount
            )
            aggregate.decodedByteVolume = debugAddingSaturating(
                aggregate.decodedByteVolume,
                attempt.decodedByteCount
            )
            aggregate.mutationCountVolume = debugAddingSaturating(
                aggregate.mutationCountVolume,
                attempt.mutationCount
            )
            aggregate.loadReadDecodeDurationNanoseconds = debugAddingSaturating(
                aggregate.loadReadDecodeDurationNanoseconds,
                attempt.loadReadDecodeDurationNanoseconds
            )
            aggregate.mergeDurationNanoseconds = debugAddingSaturating(
                aggregate.mergeDurationNanoseconds,
                attempt.mergeDurationNanoseconds
            )
            aggregate.sortDurationNanoseconds = debugAddingSaturating(
                aggregate.sortDurationNanoseconds,
                attempt.sortDurationNanoseconds
            )
            aggregate.encodeDurationNanoseconds = debugAddingSaturating(
                aggregate.encodeDurationNanoseconds,
                attempt.encodeDurationNanoseconds
            )
            aggregate.temporaryWriteDurationNanoseconds = debugAddingSaturating(
                aggregate.temporaryWriteDurationNanoseconds,
                attempt.temporaryWriteDurationNanoseconds
            )
            aggregate.temporaryFileSyncDurationNanoseconds = debugAddingSaturating(
                aggregate.temporaryFileSyncDurationNanoseconds,
                attempt.temporaryFileSyncDurationNanoseconds
            )
            aggregate.atomicReplaceDurationNanoseconds = debugAddingSaturating(
                aggregate.atomicReplaceDurationNanoseconds,
                attempt.atomicReplaceDurationNanoseconds
            )
            aggregate.manifestDirectorySyncDurationNanoseconds = debugAddingSaturating(
                aggregate.manifestDirectorySyncDurationNanoseconds,
                attempt.manifestDirectorySyncDurationNanoseconds
            )
            aggregate.readbackDecodeDurationNanoseconds = debugAddingSaturating(
                aggregate.readbackDecodeDurationNanoseconds,
                attempt.readbackDecodeDurationNanoseconds
            )
            aggregate.totalDurationNanoseconds = debugAddingSaturating(
                aggregate.totalDurationNanoseconds,
                attempt.totalDurationNanoseconds
            )
            aggregate.lastAttempt = attempt
            debugPublicationMetricsByNamespace[namespace] = aggregate
            if let operationID {
                debugPublicationAttemptsByOperationID[operationID] = attempt
                debugPublicationAttemptOperationOrder.append(operationID)
                while debugPublicationAttemptOperationOrder.count > 512 {
                    let evicted = debugPublicationAttemptOperationOrder.removeFirst()
                    debugPublicationAttemptsByOperationID.removeValue(forKey: evicted)
                }
            }
        }

        private func debugAddingSaturating(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
            let (sum, overflow) = lhs.addingReportingOverflow(rhs)
            return overflow ? .max : sum
        }

        private func debugElapsedNanoseconds(from start: UInt64, to end: UInt64) -> UInt64 {
            end >= start ? end - start : 0
        }
    #endif

    package func decodeFailureAccounting() -> CodeMapRootManifestDecodeFailureAccounting {
        CodeMapRootManifestDecodeFailureAccounting(
            counts: decodeFailureCounts,
            regenerationBackpressureCount: regenerationBackpressureCount
        )
    }

    package func maintenanceStatus() -> CodeMapRootManifestMaintenanceStatus {
        CodeMapRootManifestMaintenanceStatus(
            hasPendingCommittedWork: committedMaintenanceDebt.work != nil,
            attempt: committedMaintenanceDebt.attempt,
            isScheduled: committedMaintenanceDebt.isScheduled,
            isExhausted: committedMaintenanceDebt.isExhausted
        )
    }

    #if DEBUG
        package func decodedManifestCacheEntryCountForTesting() -> Int {
            decodedManifestCache.count
        }

        package func decodedManifestCacheByteCountForTesting() -> UInt64 {
            decodedManifestCacheByteCount
        }

        package func scanDecodeCountForTesting() -> Int {
            debugScanDecodeCount
        }

        package func committedMaintenanceRetryStateForTesting() -> (
            pendingCount: UInt64,
            attempt: Int,
            isScheduled: Bool
        ) {
            (
                committedMaintenanceDebt.work == nil ? 0 : 1,
                committedMaintenanceDebt.attempt,
                committedMaintenanceDebt.isScheduled
            )
        }

        package func waitForCommittedMaintenanceRetryForTesting() async {
            while true {
                guard case let .scheduled(_, _, task) = committedMaintenanceDebt else { return }
                await task.value
            }
        }
    #endif

    package func endManifestWriterSession(_ token: CodeMapRootManifestWriterSessionToken) {
        guard token.storeID == writerAuthorityStoreID else { return }
        activeWriterSessions.remove(token)
    }

    package func claimManifestWriterAuthority(
        namespace: CodeMapRootManifestNamespace,
        authority: CodeMapRootManifestAuthority,
        writerSession: CodeMapRootManifestWriterSessionToken
    ) -> CodeMapRootManifestWriterAuthorityToken? {
        guard writerSession.storeID == writerAuthorityStoreID,
              activeWriterSessions.contains(writerSession)
        else { return nil }
        if let current = currentWriterAuthorities[namespace] {
            if current.writerSession == writerSession {
                return current.authority == authority ? current : nil
            }
            guard current.writerSession.sequence < writerSession.sequence else { return nil }
        }
        let token = CodeMapRootManifestWriterAuthorityToken(
            storeID: writerAuthorityStoreID,
            writerSession: writerSession,
            namespace: namespace,
            authority: authority,
            nonce: UUID()
        )
        currentWriterAuthorities[namespace] = token
        return token
    }

    package func manifestWriterAuthorityIsCurrent(
        _ token: CodeMapRootManifestWriterAuthorityToken
    ) -> Bool {
        writerAuthorityIsCurrent(token)
    }

    private func writerAuthorityIsCurrent(
        _ token: CodeMapRootManifestWriterAuthorityToken
    ) -> Bool {
        token.storeID == writerAuthorityStoreID &&
            activeWriterSessions.contains(token.writerSession) &&
            currentWriterAuthorities[token.namespace] == token
    }

    package nonisolated func manifestURL(for namespace: CodeMapRootManifestNamespace) -> URL {
        rootURL
            .appendingPathComponent("CodeMapRootManifests", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("manifests", isDirectory: true)
            .appendingPathComponent(namespace.shard, isDirectory: true)
            .appendingPathComponent(namespace.storageDigestHex, isDirectory: false)
    }

    package func loadCurrentManifest(
        namespace: CodeMapRootManifestNamespace,
        currentAuthority: CodeMapRootManifestAuthority
    ) async throws -> CodeMapRootManifestLoadResult {
        guard namespace.isCurrent else { return .miss }
        let layout = try Self.openLayout(rootURL: rootURL, lockedRoot: rootLockAnchor, create: false)
        guard let shard = try Self.openOwnedDirectory(
            parent: layout.manifests,
            name: namespace.shard,
            create: false
        ) else {
            return .miss
        }
        let name = namespace.storageDigestHex
        let descriptor = openat(shard.rawValue, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT || errno == ELOOP {
                return .miss
            }
            throw Self.ioError("manifest-open")
        }
        defer { Darwin.close(descriptor) }

        let before: ManifestFileIdentity
        do {
            before = try Self.validatedFileIdentity(
                descriptor,
                parent: shard,
                name: name,
                expectedMode: Self.fileMode
            )
        } catch CodeMapRootManifestStoreError.insecureLeaf {
            return .miss
        }
        guard before.size >= 0,
              UInt64(before.size) <= min(policy.maximumManifestByteCount, UInt64(Int.max)),
              before.size <= off_t(CodeMapRootManifestCodec.maximumEncodedByteCount)
        else {
            try await quarantineIfCurrent(layout: layout, shard: shard, name: name, descriptor: descriptor)
            return .miss
        }

        await hooks.afterReadAdmission()
        guard Self.layoutIsCurrent(layout, rootURL: rootURL),
              Self.directoryIsCurrent(
                  shard,
                  parent: layout.manifests,
                  name: namespace.shard
              ),
              let admitted = try? Self.validatedFileIdentity(
                  descriptor,
                  parent: shard,
                  name: name,
                  expectedMode: Self.fileMode
              ),
              admitted == before
        else {
            return .miss
        }
        let data: Data
        do {
            data = try Self.readExactly(descriptor, byteCount: Int(before.size))
        } catch {
            try await quarantineIfCurrent(layout: layout, shard: shard, name: name, descriptor: descriptor)
            return .miss
        }
        guard let after = try? Self.validatedFileIdentity(
            descriptor,
            parent: shard,
            name: name,
            expectedMode: Self.fileMode
        ), before == after else {
            return .miss
        }
        let snapshot: CodeMapRootManifestSnapshot
        do {
            snapshot = try CodeMapRootManifestCodec.decode(
                data,
                expectedNamespace: namespace,
                filenameDigest: name
            )
        } catch let failure as CodeMapRootManifestDecodeFailure {
            recordDecodeFailure(failure)
            recordRegenerationFailure(
                failure: failure,
                digest: namespace.storageDigestHex,
                authority: currentAuthority
            )
            try await quarantineIfCurrent(layout: layout, shard: shard, name: name, descriptor: descriptor)
            return .miss
        } catch {
            try await quarantineIfCurrent(layout: layout, shard: shard, name: name, descriptor: descriptor)
            return .miss
        }
        guard Self.layoutIsCurrent(layout, rootURL: rootURL),
              Self.directoryIsCurrent(
                  shard,
                  parent: layout.manifests,
                  name: namespace.shard
              ),
              let current = try? Self.validatedFileIdentity(
                  descriptor,
                  parent: shard,
                  name: name,
                  expectedMode: Self.fileMode
              ),
              current == after
        else {
            return .miss
        }
        guard snapshot.authority == currentAuthority else {
            return .stale(existingAuthority: snapshot.authority)
        }
        clearRegenerationFailure(namespace: namespace, authority: currentAuthority)
        scheduleAccessRefresh(for: snapshot)
        return .hit(snapshot)
    }

    private func scheduleAccessRefresh(for snapshot: CodeMapRootManifestSnapshot) {
        let accessEpoch = accessEpochSeconds()
        guard accessEpoch > snapshot.lastAccessEpochSeconds,
              accessEpoch - snapshot.lastAccessEpochSeconds >= policy.minimumAccessRefreshIntervalSeconds
        else { return }
        let digest = snapshot.namespace.storageDigestHex
        let candidate = ManifestPendingAccessRefresh(snapshot: snapshot, accessEpochSeconds: accessEpoch)
        if let pending = pendingAccessRefreshes[digest] {
            if candidate.snapshot.manifestGeneration > pending.snapshot.manifestGeneration ||
                candidate.snapshot.manifestGeneration == pending.snapshot.manifestGeneration &&
                candidate.accessEpochSeconds > pending.accessEpochSeconds
            {
                pendingAccessRefreshes[digest] = candidate
            }
        } else {
            pendingAccessRefreshes[digest] = candidate
        }
        guard accessRefreshTask == nil else { return }
        accessRefreshTask = Task { [weak self] in
            await self?.drainPendingAccessRefreshes()
        }
    }

    private func drainPendingAccessRefreshes() async {
        while !pendingAccessRefreshes.isEmpty {
            let batch = pendingAccessRefreshes
            pendingAccessRefreshes.removeAll(keepingCapacity: true)
            for digest in batch.keys.sorted() {
                guard let refresh = batch[digest] else { continue }
                _ = try? await publishCurrentManifest(
                    namespace: refresh.snapshot.namespace,
                    authority: refresh.snapshot.authority,
                    records: refresh.snapshot.records,
                    lastAccessEpochSeconds: refresh.accessEpochSeconds,
                    expectedSnapshot: refresh.snapshot,
                    authorityReplacementPolicy: .unconstrained
                )
            }
        }
        accessRefreshTask = nil
    }

    #if DEBUG
        package func waitForPendingAccessRefreshesForTesting() async {
            while true {
                if let task = accessRefreshTask {
                    await task.value
                    continue
                }
                guard !pendingAccessRefreshes.isEmpty else { return }
                await drainPendingAccessRefreshes()
            }
        }
    #endif

    package func replaceCurrentManifest(
        namespace: CodeMapRootManifestNamespace,
        authority: CodeMapRootManifestAuthority,
        records: [CodeMapRootManifestRecord],
        lastAccessEpochSeconds: UInt64
    ) async throws -> CodeMapRootManifestWriteResult {
        try await updateCurrentManifest(
            namespace: namespace,
            authority: authority,
            records: records,
            lastAccessEpochSeconds: lastAccessEpochSeconds
        )
    }

    /// Atomically replaces the complete namespace snapshot. The name emphasizes that callers must
    /// provide the complete post-update record set; there is no record-at-a-time publication.
    package func updateCurrentManifest(
        namespace: CodeMapRootManifestNamespace,
        authority: CodeMapRootManifestAuthority,
        records: [CodeMapRootManifestRecord],
        lastAccessEpochSeconds: UInt64
    ) async throws -> CodeMapRootManifestWriteResult {
        guard records.allSatisfy(\.isVerifiedForPublication) else {
            throw CodeMapRootManifestModelError.corruptRecord
        }
        return try await publishCurrentManifest(
            namespace: namespace,
            authority: authority,
            records: records,
            lastAccessEpochSeconds: lastAccessEpochSeconds,
            expectedSnapshot: nil,
            authorityReplacementPolicy: .unconstrained
        )
    }

    /// Atomically merges namespace-local changes while holding the secure store authority lock.
    /// The on-disk value remains a complete manifest snapshot.
    package func mergeCurrentManifest(
        namespace: CodeMapRootManifestNamespace,
        authority: CodeMapRootManifestAuthority,
        replacingPreviouslyObservedAuthority predecessor: CodeMapRootManifestAuthority?,
        upserting records: [CodeMapRootManifestRecord],
        removing repositoryRelativePaths: Set<String>,
        lastAccessEpochSeconds: UInt64
    ) async throws -> CodeMapRootManifestWriteResult {
        let upsertPaths = Set(records.map(\.repositoryRelativePath))
        guard records.allSatisfy(\.isVerifiedForPublication),
              upsertPaths.count == records.count,
              upsertPaths.isDisjoint(with: repositoryRelativePaths),
              upsertPaths.allSatisfy(namespace.contains(repositoryRelativePath:)),
              repositoryRelativePaths.allSatisfy(namespace.contains(repositoryRelativePath:))
        else {
            throw CodeMapRootManifestModelError.corruptRecord
        }
        return try await publishCurrentManifest(
            namespace: namespace,
            authority: authority,
            records: records,
            lastAccessEpochSeconds: lastAccessEpochSeconds,
            expectedSnapshot: nil,
            authorityReplacementPolicy: .exactPredecessor(predecessor),
            mergeExisting: true,
            removingRepositoryRelativePaths: repositoryRelativePaths
        )
    }

    /// Production writer entry point. The opaque token is revalidated after the final suspension
    /// point so an older writer session cannot publish after a newer session claims the namespace.
    package func mergeCurrentManifest(
        namespace: CodeMapRootManifestNamespace,
        authority: CodeMapRootManifestAuthority,
        writerAuthority: CodeMapRootManifestWriterAuthorityToken,
        replacingPreviouslyObservedAuthority predecessor: CodeMapRootManifestAuthority?,
        upserting records: [CodeMapRootManifestRecord],
        removing repositoryRelativePaths: Set<String>,
        lastAccessEpochSeconds: UInt64
    ) async throws -> CodeMapRootManifestWriteResult {
        let upsertPaths = Set(records.map(\.repositoryRelativePath))
        guard records.allSatisfy(\.isVerifiedForPublication),
              upsertPaths.count == records.count,
              upsertPaths.isDisjoint(with: repositoryRelativePaths),
              upsertPaths.allSatisfy(namespace.contains(repositoryRelativePath:)),
              repositoryRelativePaths.allSatisfy(namespace.contains(repositoryRelativePath:)),
              writerAuthority.namespace == namespace,
              writerAuthority.authority == authority
        else {
            throw CodeMapRootManifestModelError.corruptRecord
        }
        return try await publishCurrentManifest(
            namespace: namespace,
            authority: authority,
            records: records,
            lastAccessEpochSeconds: lastAccessEpochSeconds,
            expectedSnapshot: nil,
            authorityReplacementPolicy: .exactPredecessor(predecessor),
            writerAuthority: writerAuthority,
            mergeExisting: true,
            removingRepositoryRelativePaths: repositoryRelativePaths
        )
    }

    #if DEBUG
        package func mergeCurrentManifestDebug(
            namespace: CodeMapRootManifestNamespace,
            authority: CodeMapRootManifestAuthority,
            writerAuthority: CodeMapRootManifestWriterAuthorityToken,
            replacingPreviouslyObservedAuthority predecessor: CodeMapRootManifestAuthority?,
            upserting records: [CodeMapRootManifestRecord],
            removing repositoryRelativePaths: Set<String>,
            lastAccessEpochSeconds: UInt64,
            operationID: UUID
        ) async throws -> CodeMapRootManifestWriteResult {
            try await CodeMapRootManifestDebugOperationContext.operationIDTaskLocal.withValue(operationID) {
                try await mergeCurrentManifest(
                    namespace: namespace,
                    authority: authority,
                    writerAuthority: writerAuthority,
                    replacingPreviouslyObservedAuthority: predecessor,
                    upserting: records,
                    removing: repositoryRelativePaths,
                    lastAccessEpochSeconds: lastAccessEpochSeconds
                )
            }
        }
    #endif

    private func publishCurrentManifest(
        namespace: CodeMapRootManifestNamespace,
        authority: CodeMapRootManifestAuthority,
        records: [CodeMapRootManifestRecord],
        lastAccessEpochSeconds: UInt64,
        expectedSnapshot: CodeMapRootManifestSnapshot?,
        authorityReplacementPolicy: ManifestAuthorityReplacementPolicy,
        writerAuthority: CodeMapRootManifestWriterAuthorityToken? = nil,
        mergeExisting: Bool = false,
        removingRepositoryRelativePaths: Set<String> = []
    ) async throws -> CodeMapRootManifestWriteResult {
        guard await !globalCodeMapsDisabled(), !Task.isCancelled else { throw CancellationError() }
        #if DEBUG
            let debugAttemptStartedUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
            let debugMutationCount = debugAddingSaturating(
                UInt64(records.count),
                UInt64(removingRepositoryRelativePaths.count)
            )
            var debugAttempt = nextDebugPublicationAttempt(
                mutationCount: debugMutationCount,
                startedUptimeNanoseconds: debugAttemptStartedUptimeNanoseconds
            )
            defer {
                debugAttempt.completedUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
                debugAttempt.totalDurationNanoseconds = debugElapsedNanoseconds(
                    from: debugAttemptStartedUptimeNanoseconds,
                    to: debugAttempt.completedUptimeNanoseconds
                )
                recordDebugPublicationAttempt(
                    debugAttempt,
                    namespace: namespace,
                    operationID: CodeMapRootManifestDebugOperationContext.operationID
                )
            }
        #endif
        guard namespace.isCurrent else {
            throw CodeMapRootManifestStoreError.quotaExceeded
        }
        try await waitForRegenerationBackpressure(namespace: namespace, authority: authority)
        let layout = try Self.openLayout(rootURL: rootURL, lockedRoot: rootLockAnchor, create: false)
        await hooks.beforeMaintenanceLock()
        // This is the last suspension before synchronous persistence/reconciliation. Once
        // entered, its scan cannot be preempted; no subsequent publication is admitted on ON.
        guard await !globalCodeMapsDisabled(), !Task.isCancelled else { throw CancellationError() }
        try Self.lock(rootLockAnchor.rawValue, operation: "manifest-anchor-lock")
        defer { Self.unlock(rootLockAnchor.rawValue) }
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL)
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        if let writerAuthority, !writerAuthorityIsCurrent(writerAuthority) {
            throw CodeMapRootManifestStoreError.staleWriterAuthority
        }

        let shard = try Self.requireOwnedDirectory(parent: layout.manifests, name: namespace.shard)
        hooks.afterWriteShardAdmission()
        guard Self.layoutIsCurrent(layout, rootURL: rootURL),
              Self.directoryIsCurrent(shard, parent: layout.manifests, name: namespace.shard)
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        let name = namespace.storageDigestHex
        #if DEBUG
            let debugLoadStartedUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        #endif
        let existing = try inspectExisting(shard: shard, namespace: namespace, name: name)
        #if DEBUG
            debugAttempt.loadReadDecodeDurationNanoseconds = debugElapsedNanoseconds(
                from: debugLoadStartedUptimeNanoseconds,
                to: DispatchTime.now().uptimeNanoseconds
            )
            debugAttempt.inputSnapshotRecordCount = UInt64(existing.snapshot?.records.count ?? 0)
            debugAttempt.inputSnapshotEncodedByteCount = existing.identity.map {
                $0.size > 0 ? UInt64($0.size) : 0
            } ?? 0
            debugAttempt.decodedByteCount = existing.decodedByteCount
        #endif
        if let expectedSnapshot {
            guard let current = existing.snapshot,
                  current.manifestGeneration == expectedSnapshot.manifestGeneration,
                  current.authority == expectedSnapshot.authority,
                  current.records == expectedSnapshot.records,
                  current.lastAccessEpochSeconds >= expectedSnapshot.lastAccessEpochSeconds
            else {
                return .unchanged(manifestGeneration: expectedSnapshot.manifestGeneration)
            }
        }
        if case let .exactPredecessor(predecessor) = authorityReplacementPolicy,
           let existingAuthority = existing.snapshot?.authority,
           existingAuthority != authority
        {
            guard existingAuthority == predecessor,
                  existingAuthority.authorityGeneration < authority.authorityGeneration
            else {
                throw CodeMapRootManifestModelError.staleAuthority
            }
        }
        let sortedRecords: [CodeMapRootManifestRecord]
        #if DEBUG
            var debugSortStartedUptimeNanoseconds: UInt64 = 0
        #endif
        if mergeExisting {
            #if DEBUG
                let debugMergeStartedUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
            #endif
            var recordsByPath: [String: CodeMapRootManifestRecord] = [:]
            if let snapshot = existing.snapshot, snapshot.authority == authority {
                recordsByPath = Dictionary(
                    uniqueKeysWithValues: snapshot.records.map { ($0.repositoryRelativePath, $0) }
                )
            }
            for path in removingRepositoryRelativePaths {
                recordsByPath.removeValue(forKey: path)
            }
            for record in records {
                recordsByPath[record.repositoryRelativePath] = record
            }
            #if DEBUG
                debugAttempt.mergeDurationNanoseconds = debugElapsedNanoseconds(
                    from: debugMergeStartedUptimeNanoseconds,
                    to: DispatchTime.now().uptimeNanoseconds
                )
                debugSortStartedUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
            #endif
            sortedRecords = recordsByPath.values.sorted {
                $0.repositoryRelativePath.utf8.lexicographicallyPrecedes($1.repositoryRelativePath.utf8)
            }
        } else {
            #if DEBUG
                debugSortStartedUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
            #endif
            sortedRecords = records.sorted {
                $0.repositoryRelativePath.utf8.lexicographicallyPrecedes($1.repositoryRelativePath.utf8)
            }
        }
        #if DEBUG
            debugAttempt.sortDurationNanoseconds = debugElapsedNanoseconds(
                from: debugSortStartedUptimeNanoseconds,
                to: DispatchTime.now().uptimeNanoseconds
            )
            debugAttempt.outputSnapshotRecordCount = UInt64(sortedRecords.count)
        #endif
        guard sortedRecords.count <= policy.maximumRecordCountPerManifest,
              sortedRecords.count <= CodeMapRootManifestCodec.maximumRecordCount
        else {
            throw CodeMapRootManifestStoreError.quotaExceeded
        }
        let semanticUnchanged = existing.snapshot.map {
            $0.authority == authority && $0.records == sortedRecords
        } ?? false
        let persistedAccessEpoch = existing.snapshot?.lastAccessEpochSeconds ?? 0
        let candidateAccessEpoch = max(persistedAccessEpoch, lastAccessEpochSeconds)
        let effectiveAccessEpoch = if semanticUnchanged,
                                      candidateAccessEpoch > persistedAccessEpoch,
                                      candidateAccessEpoch - persistedAccessEpoch <
                                      policy.minimumAccessRefreshIntervalSeconds
        {
            persistedAccessEpoch
        } else {
            candidateAccessEpoch
        }
        if let current = existing.snapshot,
           semanticUnchanged,
           current.lastAccessEpochSeconds == effectiveAccessEpoch
        {
            #if DEBUG
                debugAttempt.succeeded = true
                debugAttempt.outputSnapshotEncodedByteCount = debugAttempt.inputSnapshotEncodedByteCount
            #endif
            return .unchanged(manifestGeneration: current.manifestGeneration)
        }
        let nextGeneration: UInt64 = if semanticUnchanged, let previous = existing.snapshot?.manifestGeneration {
            previous
        } else if let previous = existing.snapshot?.manifestGeneration, previous < UInt64.max {
            previous + 1
        } else {
            1
        }
        let snapshot = try CodeMapRootManifestSnapshot(
            namespace: namespace,
            authority: authority,
            manifestGeneration: nextGeneration,
            lastAccessEpochSeconds: effectiveAccessEpoch,
            records: sortedRecords
        )
        #if DEBUG
            let debugEncodeStartedUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        #endif
        let encoded = try CodeMapRootManifestCodec.encode(snapshot: snapshot)
        #if DEBUG
            debugAttempt.encodeDurationNanoseconds = debugElapsedNanoseconds(
                from: debugEncodeStartedUptimeNanoseconds,
                to: DispatchTime.now().uptimeNanoseconds
            )
            debugAttempt.outputSnapshotEncodedByteCount = UInt64(encoded.count)
        #endif
        guard UInt64(encoded.count) <= policy.maximumManifestByteCount else {
            throw CodeMapRootManifestStoreError.quotaExceeded
        }
        // Reconciliation is disk-derived maintenance; a proven no-growth access replacement can defer it.
        let canSkipGlobalReconciliation = expectedSnapshot != nil &&
            semanticUnchanged &&
            existing.identity.map { UInt64(encoded.count) <= UInt64($0.size) } == true

        if !canSkipGlobalReconciliation {
            try reconcilePublicationLocked(
                layout: layout,
                protectingDigest: name,
                incomingByteCount: UInt64(encoded.count),
                replacedByteCount: existing.snapshot.flatMap { _ in existing.identity }
                    .map { UInt64($0.size) } ?? 0
            )
        }
        guard Self.layoutIsCurrent(layout, rootURL: rootURL),
              Self.directoryIsCurrent(shard, parent: layout.manifests, name: namespace.shard)
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        let publicationExistingIdentity = try Self.fileIdentityAt(parent: shard, name: name)
        if let current = publicationExistingIdentity,
           !current.isSecureRegularFile(in: shard.identity.device, expectedMode: Self.fileMode)
        {
            throw CodeMapRootManifestStoreError.insecureLeaf
        }
        if canSkipGlobalReconciliation {
            guard let admittedExistingIdentity = existing.identity,
                  publicationExistingIdentity == admittedExistingIdentity
            else {
                throw CodeMapRootManifestStoreError.insecureLeaf
            }
        }

        let temporaryName = ".tmp.\(getpid()).\(UUID().uuidString.lowercased())"
        let descriptor = openat(
            shard.rawValue,
            temporaryName,
            O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            Self.fileMode
        )
        guard descriptor >= 0 else { throw Self.ioError("temporary-open") }
        var temporaryExists = true
        defer {
            Darwin.close(descriptor)
            if temporaryExists {
                _ = unlinkat(shard.rawValue, temporaryName, 0)
            }
        }
        let initial = try Self.validatedFileIdentity(
            descriptor,
            parent: shard,
            name: temporaryName,
            expectedMode: Self.fileMode
        )
        guard initial.size == 0 else { throw CodeMapRootManifestStoreError.insecureLeaf }
        #if DEBUG
            let debugTemporaryWriteStartedUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        #endif
        try Self.writeAll(descriptor, data: encoded)
        #if DEBUG
            debugAttempt.temporaryWriteDurationNanoseconds = debugElapsedNanoseconds(
                from: debugTemporaryWriteStartedUptimeNanoseconds,
                to: DispatchTime.now().uptimeNanoseconds
            )
        #endif
        if hooks.faultAction(.afterTemporaryWrite) == .simulateProcessTermination {
            temporaryExists = false
            throw CodeMapRootManifestStoreError.simulatedProcessTermination(.afterTemporaryWrite)
        }
        #if DEBUG
            let debugTemporarySyncStartedUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        #endif
        try Self.synchronize(descriptor, operation: "temporary-fsync")
        #if DEBUG
            debugAttempt.temporaryFileSyncDurationNanoseconds = debugElapsedNanoseconds(
                from: debugTemporarySyncStartedUptimeNanoseconds,
                to: DispatchTime.now().uptimeNanoseconds
            )
        #endif
        if hooks.faultAction(.afterTemporaryFileSync) == .simulateProcessTermination {
            temporaryExists = false
            throw CodeMapRootManifestStoreError.simulatedProcessTermination(.afterTemporaryFileSync)
        }
        let completed = try Self.validatedFileIdentity(
            descriptor,
            parent: shard,
            name: temporaryName,
            expectedMode: Self.fileMode
        )
        guard initial.sameObject(as: completed), completed.size == off_t(encoded.count) else {
            throw CodeMapRootManifestStoreError.insecureLeaf
        }

        hooks.beforePublish()
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL),
              Self.directoryIsCurrent(shard, parent: layout.manifests, name: namespace.shard)
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        if let expected = publicationExistingIdentity {
            guard let current = try Self.fileIdentityAt(parent: shard, name: name), current == expected else {
                throw CodeMapRootManifestStoreError.insecureLeaf
            }
        } else if try Self.fileIdentityAt(parent: shard, name: name) != nil {
            throw CodeMapRootManifestStoreError.insecureLeaf
        }
        #if DEBUG
            let debugAtomicReplaceStartedUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        #endif
        guard renameat(shard.rawValue, temporaryName, shard.rawValue, name) == 0 else {
            throw Self.ioError("manifest-publish")
        }
        #if DEBUG
            debugAttempt.atomicReplaceDurationNanoseconds = debugElapsedNanoseconds(
                from: debugAtomicReplaceStartedUptimeNanoseconds,
                to: DispatchTime.now().uptimeNanoseconds
            )
        #endif
        temporaryExists = false
        if hooks.faultAction(.afterManifestRename) == .simulateProcessTermination {
            throw CodeMapRootManifestStoreError.simulatedProcessTermination(.afterManifestRename)
        }
        hooks.afterPublishRename()
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL),
              Self.directoryIsCurrent(shard, parent: layout.manifests, name: namespace.shard)
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        let published = try Self.validatedFileIdentity(
            descriptor,
            parent: shard,
            name: name,
            expectedMode: Self.fileMode
        )
        guard completed.sameObject(as: published), published.size == completed.size else {
            throw CodeMapRootManifestStoreError.insecureLeaf
        }
        #if DEBUG
            let debugDirectorySyncStartedUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        #endif
        try Self.synchronize(shard.rawValue, operation: "manifest-directory-fsync")
        #if DEBUG
            debugAttempt.manifestDirectorySyncDurationNanoseconds = debugElapsedNanoseconds(
                from: debugDirectorySyncStartedUptimeNanoseconds,
                to: DispatchTime.now().uptimeNanoseconds
            )
        #endif
        if hooks.faultAction(.afterManifestDirectorySync) == .simulateProcessTermination {
            throw CodeMapRootManifestStoreError.simulatedProcessTermination(.afterManifestDirectorySync)
        }
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL),
              Self.directoryIsCurrent(shard, parent: layout.manifests, name: namespace.shard),
              let committed = try? Self.validatedFileIdentity(
                  descriptor,
                  parent: shard,
                  name: name,
                  expectedMode: Self.fileMode
              ),
              committed == published
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        #if DEBUG
            let debugReadbackStartedUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        #endif
        let readBack = try Self.readExactly(descriptor, byteCount: encoded.count)
        guard try CodeMapRootManifestCodec.decode(
            readBack,
            expectedNamespace: namespace,
            filenameDigest: name
        ) == snapshot else {
            throw CodeMapRootManifestStoreError.insecureLeaf
        }
        #if DEBUG
            debugAttempt.readbackDecodeDurationNanoseconds = debugElapsedNanoseconds(
                from: debugReadbackStartedUptimeNanoseconds,
                to: DispatchTime.now().uptimeNanoseconds
            )
            debugAttempt.published = true
        #endif
        try cacheDecodedManifest(
            at: ManifestCacheLocation(shard: namespace.shard, digest: name),
            identity: committed,
            snapshot: snapshot,
            validatedContentChecksum: CodeMapRootManifestCodec.validatedContentChecksum(readBack)
        )
        if !canSkipGlobalReconciliation {
            try reconcileAfterCommittedPublication(
                layout: layout,
                shard: shard,
                snapshot: snapshot,
                protectingDigest: name,
                committedIdentity: committed
            )
        }
        #if DEBUG
            debugAttempt.succeeded = true
        #endif
        if semanticUnchanged {
            return .unchanged(manifestGeneration: nextGeneration)
        }
        return existing.identity == nil
            ? .inserted(manifestGeneration: nextGeneration)
            : .replaced(manifestGeneration: nextGeneration)
    }

    package func removeNamespace(_ namespace: CodeMapRootManifestNamespace) async throws -> Bool {
        let layout = try Self.openLayout(rootURL: rootURL, lockedRoot: rootLockAnchor, create: false)
        await hooks.beforeMaintenanceLock()
        try Self.lock(rootLockAnchor.rawValue, operation: "manifest-anchor-lock")
        defer { Self.unlock(rootLockAnchor.rawValue) }
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL),
              let shard = try Self.openOwnedDirectory(
                  parent: layout.manifests,
                  name: namespace.shard,
                  create: false
              )
        else {
            return false
        }
        let name = namespace.storageDigestHex
        let descriptor = openat(shard.rawValue, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT {
                return false
            }
            if errno == ELOOP {
                throw CodeMapRootManifestStoreError.insecureLeaf
            }
            throw Self.ioError("remove-open")
        }
        defer { Darwin.close(descriptor) }
        _ = try Self.validatedFileIdentity(
            descriptor,
            parent: shard,
            name: name,
            expectedMode: Self.fileMode
        )
        guard Self.directoryIsCurrent(shard, parent: layout.manifests, name: namespace.shard) else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        let removed = try Self.secureRemove(parent: shard, name: name, descriptor: descriptor)
        let shardPruned = try Self.pruneShardIfEmpty(
            parent: layout.manifests,
            shard: shard,
            name: namespace.shard
        )
        hooks.beforeTerminalAuthorityCheck(.removeNamespace)
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL),
              Self.removalPathIsCurrent(
                  layout: layout,
                  shard: shard,
                  shardName: namespace.shard,
                  name: name,
                  removed: removed,
                  shardPruned: shardPruned
              )
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        if removed {
            removeDecodedManifestCacheEntry(
                at: ManifestCacheLocation(shard: namespace.shard, digest: name)
            )
        }
        if removed {
            regenerationFailures.removeValue(forKey: name)
            #if DEBUG
                debugPublicationMetricsByNamespace.removeValue(forKey: namespace)
            #endif
        }
        return removed
    }

    package func accounting(maximumEntries: Int? = nil) async throws -> CodeMapRootManifestAccounting {
        let layout = try Self.openLayout(rootURL: rootURL, lockedRoot: rootLockAnchor, create: false)
        await hooks.beforeMaintenanceLock()
        try Self.lock(rootLockAnchor.rawValue, operation: "manifest-anchor-lock")
        defer { Self.unlock(rootLockAnchor.rawValue) }
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL)
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        let scan = try scanLocked(
            layout: layout,
            maximumEntries: maximumEntries,
            mutate: false
        )
        hooks.beforeTerminalAuthorityCheck(.accounting)
        guard scanAuthorityIsCurrent(layout: layout, scan: scan) else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        return scan.accounting
    }

    package func maintain(maximumEntries: Int? = nil) async throws -> CodeMapRootManifestMaintenanceResult {
        let result = try await performMaintenance(maximumEntries: maximumEntries)
        if result.accounting.hasMore {
            scheduleCommittedMaintenanceRetryIfNeeded()
        } else {
            clearCommittedMaintenanceDebt()
        }
        return result
    }

    private func performMaintenance(maximumEntries: Int?) async throws -> CodeMapRootManifestMaintenanceResult {
        let layout = try Self.openLayout(rootURL: rootURL, lockedRoot: rootLockAnchor, create: false)
        await hooks.beforeMaintenanceLock()
        try Self.lock(rootLockAnchor.rawValue, operation: "manifest-anchor-lock")
        defer { Self.unlock(rootLockAnchor.rawValue) }
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL)
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        let protectedWork = try currentCommittedMaintenanceProtection(layout: layout)
        let outcome = try reconcileLocked(
            layout: layout,
            maximumEntries: maximumEntries,
            protectingDigest: protectedWork?.namespace.storageDigestHex,
            incomingByteCount: 0,
            replacedByteCount: 0
        )
        if let protectedWork,
           try !committedMaintenanceWorkIsCurrent(protectedWork, layout: layout)
        {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        hooks.beforeTerminalAuthorityCheck(.maintenance)
        guard scanAuthorityIsCurrent(layout: layout, scan: outcome.terminalScan) else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        return outcome.result
    }

    private func inspectExisting(
        shard: ManifestDirectoryDescriptor,
        namespace: CodeMapRootManifestNamespace,
        name: String
    ) throws -> (identity: ManifestFileIdentity?, snapshot: CodeMapRootManifestSnapshot?, decodedByteCount: UInt64) {
        let descriptor = openat(shard.rawValue, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT {
                return (nil, nil, 0)
            }
            if errno == ELOOP {
                throw CodeMapRootManifestStoreError.insecureLeaf
            }
            throw Self.ioError("existing-open")
        }
        defer { Darwin.close(descriptor) }
        let identity = try Self.validatedFileIdentity(
            descriptor,
            parent: shard,
            name: name,
            expectedMode: Self.fileMode
        )
        guard identity.size >= 0,
              identity.size <= off_t(CodeMapRootManifestCodec.maximumEncodedByteCount),
              UInt64(identity.size) <= policy.maximumManifestByteCount
        else {
            return (identity, nil, 0)
        }
        let data = try Self.readExactly(descriptor, byteCount: Int(identity.size))
        guard try Self.validatedFileIdentity(
            descriptor,
            parent: shard,
            name: name,
            expectedMode: Self.fileMode
        ) == identity else {
            throw CodeMapRootManifestStoreError.insecureLeaf
        }
        guard let checksum = try? CodeMapRootManifestCodec.validatedContentChecksum(data) else {
            return (identity, nil, 0)
        }
        let location = ManifestCacheLocation(shard: namespace.shard, digest: name)
        if let snapshot = cachedManifestSnapshot(at: location, identity: identity, checksum: checksum),
           snapshot.namespace == namespace
        {
            return (identity, snapshot, 0)
        }
        let snapshot = try? CodeMapRootManifestCodec.decodeStored(
            data,
            filenameDigest: name
        )
        guard let snapshot, snapshot.namespace == namespace else {
            return (identity, nil, UInt64(identity.size))
        }
        cacheDecodedManifest(
            at: location,
            identity: identity,
            snapshot: snapshot,
            validatedContentChecksum: checksum
        )
        return (identity, snapshot, UInt64(identity.size))
    }

    private func quarantineIfCurrent(
        layout: ManifestStoreLayout,
        shard: ManifestDirectoryDescriptor,
        name: String,
        descriptor: Int32
    ) async throws {
        await hooks.beforeMaintenanceLock()
        try Self.lock(rootLockAnchor.rawValue, operation: "manifest-anchor-lock")
        defer { Self.unlock(rootLockAnchor.rawValue) }
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL),
              Self.directoryIsCurrent(shard, parent: layout.manifests, name: String(name.prefix(2))),
              let held = try? Self.fileIdentity(descriptor),
              let current = try Self.fileIdentityAt(parent: shard, name: name),
              current == held,
              current.isSecureRegularFile(in: shard.identity.device, expectedMode: Self.fileMode)
        else { return }
        let quarantineName = "\(name).corrupt.\(UUID().uuidString.lowercased())"
        guard renameat(shard.rawValue, name, layout.quarantine.rawValue, quarantineName) == 0 else {
            if errno == ENOENT {
                return
            }
            throw Self.ioError("quarantine-rename")
        }
        guard let moved = try Self.fileIdentityAt(parent: layout.quarantine, name: quarantineName),
              moved.sameObject(as: held),
              moved.size == held.size
        else {
            throw CodeMapRootManifestStoreError.insecureLeaf
        }
        guard Self.layoutIsCurrent(layout, rootURL: rootURL),
              Self.directoryIsCurrent(shard, parent: layout.manifests, name: String(name.prefix(2)))
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        try Self.synchronize(shard.rawValue, operation: "quarantine-source-fsync")
        try Self.synchronize(layout.quarantine.rawValue, operation: "quarantine-destination-fsync")
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL),
              Self.directoryIsCurrent(shard, parent: layout.manifests, name: String(name.prefix(2)))
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        removeDecodedManifestCacheEntry(
            at: ManifestCacheLocation(shard: String(name.prefix(2)), digest: name)
        )
    }

    /// Publication needs authoritative quota/LRU accounting, but not the general cleanup work
    /// performed by explicit maintenance. One immutable scan plus exact per-leaf revalidation is
    /// sufficient while the cross-process anchor lock is held; corrupt/temp cleanup remains on the
    /// maintenance path instead of multiplying every writer completion.
    private func reconcilePublicationLocked(
        layout: ManifestStoreLayout,
        protectingDigest: String,
        incomingByteCount: UInt64,
        replacedByteCount: UInt64
    ) throws {
        let scan = try scanLocked(layout: layout, maximumEntries: nil, mutate: false)
        hooks.beforeTerminalAuthorityCheck(.publicationQuota)
        guard scanAuthorityIsCurrent(layout: layout, scan: scan) else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        guard !scan.accounting.hasMore else {
            throw CodeMapRootManifestStoreError.quotaExceeded
        }

        let evicted = try evictToQuotaLocked(
            layout: layout,
            scan: scan,
            protectingDigest: protectingDigest,
            incomingByteCount: incomingByteCount,
            replacedByteCount: replacedByteCount
        )
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL)
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        if evicted > 0 {
            let terminalScan = try scanLocked(layout: layout, maximumEntries: nil, mutate: false)
            guard scanAuthorityIsCurrent(layout: layout, scan: terminalScan) else {
                throw CodeMapRootManifestStoreError.insecureDirectory
            }
            return
        }
    }

    private func evictToQuotaLocked(
        layout: ManifestStoreLayout,
        scan: ManifestScanResult,
        protectingDigest: String?,
        incomingByteCount: UInt64,
        replacedByteCount: UInt64
    ) throws -> Int {
        let pendingProtection = try currentCommittedMaintenanceProtection(layout: layout)
        var protectedDigests = Set([protectingDigest].compactMap(\.self))
        if let pendingProtection {
            protectedDigests.insert(pendingProtection.namespace.storageDigestHex)
        }
        var projectedCount = try Self.adding(
            scan.accounting.manifestCount,
            replacedByteCount == 0 && incomingByteCount > 0 ? 1 : 0
        )
        var projectedBytes = scan.accounting.manifestByteCount
        projectedBytes = projectedBytes >= replacedByteCount ? projectedBytes - replacedByteCount : 0
        projectedBytes = try Self.adding(projectedBytes, incomingByteCount)

        var evicted = 0
        for entry in scan.validEntries.sorted(by: { lhs, rhs in
            if lhs.lastAccessEpochSeconds != rhs.lastAccessEpochSeconds {
                return lhs.lastAccessEpochSeconds < rhs.lastAccessEpochSeconds
            }
            if lhs.manifestGeneration != rhs.manifestGeneration {
                return lhs.manifestGeneration < rhs.manifestGeneration
            }
            return lhs.digest < rhs.digest
        }) where projectedCount > policy.maximumManifestCount || projectedBytes > policy.maximumStoreByteCount {
            if protectedDigests.contains(entry.digest) {
                continue
            }
            guard let shard = try Self.openOwnedDirectory(
                parent: layout.manifests,
                name: entry.shard,
                create: false
            ) else {
                continue
            }
            let descriptor = openat(
                shard.rawValue,
                entry.digest,
                O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC
            )
            guard descriptor >= 0 else { continue }
            defer { Darwin.close(descriptor) }
            guard let current = try? Self.validatedFileIdentity(
                descriptor,
                parent: shard,
                name: entry.digest,
                expectedMode: Self.fileMode
            ), current == entry.identity,
            Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
            Self.layoutIsCurrent(layout, rootURL: rootURL),
            Self.directoryIsCurrent(shard, parent: layout.manifests, name: entry.shard)
            else { continue }
            if try Self.secureRemove(parent: shard, name: entry.digest, descriptor: descriptor) {
                projectedCount -= 1
                projectedBytes = projectedBytes >= entry.byteCount ? projectedBytes - entry.byteCount : 0
                evicted = Self.addingSaturating(evicted, 1)
                removeDecodedManifestCacheEntry(
                    at: ManifestCacheLocation(shard: entry.shard, digest: entry.digest)
                )
            }
        }
        guard projectedCount <= policy.maximumManifestCount,
              projectedBytes <= policy.maximumStoreByteCount
        else {
            throw CodeMapRootManifestStoreError.quotaExceeded
        }
        if let pendingProtection,
           try !committedMaintenanceWorkIsCurrent(pendingProtection, layout: layout)
        {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        return evicted
    }

    /// The rename, directory fsync, target identity, and canonical readback above already prove a
    /// durable commit. This terminal pass detects unrelated same-UID mutations after the preflight
    /// witness without turning a committed write into an apparent failure. The ordinary path is
    /// one non-mutating scan whose unchanged leaves reuse the per-file decoded cache; full cleanup
    /// is entered only when the terminal authority or quota proof is no longer current.
    private func reconcileAfterCommittedPublication(
        layout: ManifestStoreLayout,
        shard: ManifestDirectoryDescriptor,
        snapshot: CodeMapRootManifestSnapshot,
        protectingDigest: String,
        committedIdentity: ManifestFileIdentity
    ) throws {
        do {
            let terminalScan = try scanLocked(layout: layout, maximumEntries: nil, mutate: false)
            guard scanAuthorityIsCurrent(layout: layout, scan: terminalScan),
                  !terminalScan.accounting.hasMore,
                  terminalScan.accounting.manifestCount <= policy.maximumManifestCount,
                  terminalScan.accounting.manifestByteCount <= policy.maximumStoreByteCount
            else {
                throw CodeMapRootManifestStoreError.insecureDirectory
            }
            clearCommittedMaintenanceDebt()
        } catch {
            do {
                let outcome = try reconcileLocked(
                    layout: layout,
                    maximumEntries: nil,
                    protectingDigest: protectingDigest,
                    incomingByteCount: 0,
                    replacedByteCount: 0
                )
                guard !outcome.terminalScan.accounting.hasMore else {
                    throw CodeMapRootManifestStoreError.quotaExceeded
                }
                clearCommittedMaintenanceDebt()
            } catch {
                guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
                      Self.layoutIsCurrent(layout, rootURL: rootURL),
                      Self.directoryIsCurrent(
                          shard,
                          parent: layout.manifests,
                          name: String(protectingDigest.prefix(2))
                      ),
                      try Self.fileIdentityAt(parent: shard, name: protectingDigest) == committedIdentity
                else {
                    throw CodeMapRootManifestStoreError.insecureDirectory
                }
                scheduleCommittedMaintenanceRetryIfNeeded(
                    ManifestCommittedMaintenanceWork(
                        namespace: snapshot.namespace,
                        authority: snapshot.authority,
                        manifestGeneration: snapshot.manifestGeneration,
                        committedIdentity: committedIdentity
                    )
                )
            }
        }
    }

    private func scheduleCommittedMaintenanceRetryIfNeeded(
        _ replacementWork: ManifestCommittedMaintenanceWork? = nil
    ) {
        if let replacementWork, committedMaintenanceDebt.work != replacementWork {
            clearCommittedMaintenanceDebt()
            committedMaintenanceDebt = .pending(work: replacementWork, attempt: 0)
        }
        guard let work = committedMaintenanceDebt.work else { return }
        switch committedMaintenanceDebt {
        case .scheduled, .running, .exhausted:
            return
        case .idle, .pending:
            break
        }
        let previousAttempt = committedMaintenanceDebt.attempt
        guard previousAttempt < Self.committedMaintenanceMaximumRetryCount else {
            committedMaintenanceDebt = .exhausted(work: work, attempt: previousAttempt)
            Self.logger.error(
                "Committed manifest maintenance exhausted after \(previousAttempt, privacy: .public) attempts"
            )
            return
        }
        let attempt = previousAttempt + 1
        let exponent = min(attempt - 1, 2)
        let delay = Self.committedMaintenanceRetryBaseNanoseconds << exponent
        let sleep = hooks.committedMaintenanceRetrySleep
        let task = Task { [weak self] in
            await sleep(delay)
            guard !Task.isCancelled else { return }
            await self?.runCommittedMaintenanceRetry(work: work, attempt: attempt)
        }
        committedMaintenanceDebt = .scheduled(work: work, attempt: attempt, task: task)
    }

    private func runCommittedMaintenanceRetry(
        work: ManifestCommittedMaintenanceWork,
        attempt: Int
    ) async {
        guard case let .scheduled(currentWork, currentAttempt, _) = committedMaintenanceDebt,
              currentWork == work,
              currentAttempt == attempt
        else {
            return
        }
        committedMaintenanceDebt = .running(work: work, attempt: attempt)
        do {
            let completed = try await performCommittedMaintenanceRetry(work)
            guard case let .running(currentWork, currentAttempt) = committedMaintenanceDebt,
                  currentWork == work,
                  currentAttempt == attempt
            else {
                return
            }
            if completed {
                clearCommittedMaintenanceDebt()
            } else {
                committedMaintenanceDebt = .pending(work: work, attempt: attempt)
                scheduleCommittedMaintenanceRetryIfNeeded()
            }
        } catch {
            guard case let .running(currentWork, currentAttempt) = committedMaintenanceDebt,
                  currentWork == work,
                  currentAttempt == attempt
            else {
                return
            }
            committedMaintenanceDebt = .pending(work: work, attempt: attempt)
            scheduleCommittedMaintenanceRetryIfNeeded()
        }
    }

    private func performCommittedMaintenanceRetry(
        _ work: ManifestCommittedMaintenanceWork
    ) async throws -> Bool {
        let layout = try Self.openLayout(rootURL: rootURL, lockedRoot: rootLockAnchor, create: false)
        await hooks.beforeMaintenanceLock()
        try Self.lock(rootLockAnchor.rawValue, operation: "manifest-anchor-lock")
        defer { Self.unlock(rootLockAnchor.rawValue) }
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL)
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        guard try committedMaintenanceWorkIsCurrent(work, layout: layout) else {
            return true
        }
        let outcome = try reconcileLocked(
            layout: layout,
            maximumEntries: nil,
            protectingDigest: work.namespace.storageDigestHex,
            incomingByteCount: 0,
            replacedByteCount: 0
        )
        guard try committedMaintenanceWorkIsCurrent(work, layout: layout) else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        return !outcome.terminalScan.accounting.hasMore
    }

    private func currentCommittedMaintenanceProtection(
        layout: ManifestStoreLayout
    ) throws -> ManifestCommittedMaintenanceWork? {
        guard let work = committedMaintenanceDebt.work else { return nil }
        guard try committedMaintenanceWorkIsCurrent(work, layout: layout) else {
            clearCommittedMaintenanceDebt()
            return nil
        }
        return work
    }

    private func committedMaintenanceWorkIsCurrent(
        _ work: ManifestCommittedMaintenanceWork,
        layout: ManifestStoreLayout
    ) throws -> Bool {
        guard let shard = try Self.openOwnedDirectory(
            parent: layout.manifests,
            name: work.namespace.shard,
            create: false
        ) else {
            return false
        }
        let existing = try inspectExisting(
            shard: shard,
            namespace: work.namespace,
            name: work.namespace.storageDigestHex
        )
        return existing.identity == work.committedIdentity &&
            existing.snapshot?.authority == work.authority &&
            existing.snapshot?.manifestGeneration == work.manifestGeneration
    }

    private func clearCommittedMaintenanceDebt() {
        if case let .scheduled(_, _, task) = committedMaintenanceDebt {
            task.cancel()
        }
        committedMaintenanceDebt = .idle
    }

    private func reconcileLocked(
        layout: ManifestStoreLayout,
        maximumEntries: Int?,
        protectingDigest: String?,
        incomingByteCount: UInt64,
        replacedByteCount: UInt64
    ) throws -> ManifestReconciliationOutcome {
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL)
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        var scan = try scanLocked(layout: layout, maximumEntries: maximumEntries, mutate: true)
        let scanMutatedStore = scan.removedTemporaryCount > 0 ||
            scan.quarantinedCorruptCount > 0 ||
            scan.removedQuarantineCount > 0 ||
            scan.prunedShardCount > 0
        let projectionScan = scanMutatedStore
            ? try scanLocked(layout: layout, maximumEntries: maximumEntries, mutate: false)
            : scan
        if incomingByteCount > 0 {
            hooks.beforeTerminalAuthorityCheck(.publicationQuota)
            guard scanAuthorityIsCurrent(layout: layout, scan: projectionScan) else {
                throw CodeMapRootManifestStoreError.insecureDirectory
            }
        }
        if projectionScan.accounting.hasMore,
           incomingByteCount > 0 || projectionScan.accounting.manifestCount > policy.maximumManifestCount ||
           projectionScan.accounting.manifestByteCount > policy.maximumStoreByteCount
        {
            throw CodeMapRootManifestStoreError.quotaExceeded
        }
        let evicted = try evictToQuotaLocked(
            layout: layout,
            scan: projectionScan,
            protectingDigest: protectingDigest,
            incomingByteCount: incomingByteCount,
            replacedByteCount: replacedByteCount
        )

        let finalScan = evicted == 0
            ? projectionScan
            : try scanLocked(layout: layout, maximumEntries: maximumEntries, mutate: false)
        guard scanAuthorityIsCurrent(layout: layout, scan: finalScan) else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        scan.evictedManifestCount = try Self.adding(scan.evictedManifestCount, evicted)
        return ManifestReconciliationOutcome(
            result: CodeMapRootManifestMaintenanceResult(
                examinedCount: scan.examinedCount,
                removedTemporaryCount: scan.removedTemporaryCount,
                quarantinedCorruptCount: scan.quarantinedCorruptCount,
                removedQuarantineCount: scan.removedQuarantineCount,
                evictedManifestCount: scan.evictedManifestCount,
                prunedShardCount: scan.prunedShardCount,
                accounting: finalScan.accounting
            ),
            terminalScan: finalScan
        )
    }

    private func scanAuthorityIsCurrent(
        layout: ManifestStoreLayout,
        scan: ManifestScanResult
    ) -> Bool {
        guard scan.authorityComplete,
              Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL)
        else {
            return false
        }
        do {
            guard let manifestsMutation = scan.manifestsMutation,
                  let quarantineMutation = scan.quarantineMutation,
                  try Self.directoryMutationIdentity(layout.manifests.rawValue) == manifestsMutation,
                  try Self.directoryMutationIdentity(layout.quarantine.rawValue) == quarantineMutation
            else {
                return false
            }
            for (name, identity) in scan.observedShards {
                guard try Self.directoryIdentityAt(parent: layout.manifests, name: name) == identity else {
                    return false
                }
            }
            for (name, mutation) in scan.observedShardMutations {
                guard let shard = try Self.openOwnedDirectory(
                    parent: layout.manifests,
                    name: name,
                    create: false
                ), try Self.directoryMutationIdentity(shard.rawValue) == mutation
                else {
                    return false
                }
            }
            for entry in scan.observedShardEntries {
                guard let shard = try Self.openOwnedDirectory(
                    parent: layout.manifests,
                    name: entry.shard,
                    create: false
                ), shard.identity == entry.shardIdentity,
                try Self.fileIdentityAt(parent: shard, name: entry.name) == entry.identity
                else {
                    return false
                }
            }
            for entry in scan.observedQuarantineEntries {
                guard try Self.fileIdentityAt(
                    parent: layout.quarantine,
                    name: entry.name
                ) == entry.identity else {
                    return false
                }
            }
            return true
        } catch {
            return false
        }
    }

    private static func removalPathIsCurrent(
        layout: ManifestStoreLayout,
        shard: ManifestDirectoryDescriptor,
        shardName: String,
        name: String,
        removed: Bool,
        shardPruned: Bool
    ) -> Bool {
        do {
            if shardPruned {
                guard removed else { return false }
                return try directoryIdentityAt(parent: layout.manifests, name: shardName) == nil
            }
            guard directoryIsCurrent(shard, parent: layout.manifests, name: shardName) else {
                return false
            }
            guard removed else { return true }
            return try fileIdentityAt(parent: shard, name: name) == nil
        } catch {
            return false
        }
    }

    private func scanLocked(
        layout: ManifestStoreLayout,
        maximumEntries: Int?,
        mutate: Bool
    ) throws -> ManifestScanResult {
        hooks.scanStarted()
        guard Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
              Self.layoutIsCurrent(layout, rootURL: rootURL)
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        let limit = max(1, min(maximumEntries ?? policy.maintenanceEntryLimit, policy.maintenanceEntryLimit))
        var result = ManifestScanResult()
        var remaining = limit
        let shardListing = try Self.directoryEntryNames(layout.manifests, maximumCount: remaining + 1)
        result.hasMore = shardListing.truncated
        for shardName in shardListing.names {
            guard remaining > 0 else {
                result.hasMore = true
                break
            }
            guard Self.isCanonicalShard(shardName) else { continue }
            guard let shard = try Self.openOwnedDirectory(
                parent: layout.manifests,
                name: shardName,
                create: false
            ) else {
                result.authorityComplete = false
                continue
            }
            result.observedShards[shardName] = shard.identity
            let listing = try Self.directoryEntryNames(shard, maximumCount: remaining + 1)
            if listing.truncated {
                result.hasMore = true
            }
            for name in listing.names {
                guard remaining > 0 else {
                    result.hasMore = true
                    break
                }
                remaining -= 1
                result.examinedCount += 1
                if let identity = try Self.fileIdentityAt(parent: shard, name: name) {
                    result.observedShardEntries.append(
                        ManifestObservedShardEntry(
                            shard: shardName,
                            shardIdentity: shard.identity,
                            name: name,
                            identity: identity
                        )
                    )
                } else {
                    result.authorityComplete = false
                }
                if name.hasPrefix(".tmp.") {
                    result.temporaryCount += 1
                    if mutate,
                       Self.directoryIsCurrent(shard, parent: layout.manifests, name: shardName),
                       try Self.removeNamedSecureFileIfPresent(parent: shard, name: name)
                    {
                        result.removedTemporaryCount += 1
                        result.temporaryCount -= 1
                    }
                    continue
                }
                guard Self.isCanonicalDigest(name) else { continue }
                let descriptor = openat(shard.rawValue, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                guard descriptor >= 0 else { continue }
                #if DEBUG
                    hooks.onManifestScanInspection(name)
                #endif
                let inspection = inspectManifestDescriptor(
                    descriptor,
                    manifests: layout.manifests,
                    shard: shard,
                    shardName: shardName,
                    name: name
                )
                Darwin.close(descriptor)
                switch inspection {
                case let .valid(summary, identity):
                    result.manifestCount = try Self.adding(result.manifestCount, 1)
                    result.manifestByteCount = try Self.adding(result.manifestByteCount, UInt64(identity.size))
                    result.recordCount = Self.addingSaturating(result.recordCount, summary.recordCount)
                    result.validEntries.append(
                        ManifestMaintenanceEntry(
                            shard: shardName,
                            digest: name,
                            byteCount: UInt64(identity.size),
                            lastAccessEpochSeconds: summary.lastAccessEpochSeconds,
                            manifestGeneration: summary.manifestGeneration,
                            identity: identity
                        )
                    )
                case .corrupt:
                    if mutate, try Self.quarantineWithoutHeldDescriptor(
                        manifests: layout.manifests,
                        shard: shard,
                        shardName: shardName,
                        name: name,
                        quarantine: layout.quarantine
                    ) {
                        result.quarantinedCorruptCount += 1
                        removeDecodedManifestCacheEntry(
                            at: ManifestCacheLocation(shard: shardName, digest: name)
                        )
                    }
                case .insecure:
                    break
                }
            }
            result.observedShardMutations[shardName] = try Self.directoryMutationIdentity(shard.rawValue)
        }

        let quarantineListing = try Self.directoryEntryNames(layout.quarantine, maximumCount: remaining + 1)
        if quarantineListing.truncated {
            result.hasMore = true
        }
        var quarantineEntries: [(String, ManifestFileIdentity)] = []
        for name in quarantineListing.names where remaining > 0 {
            remaining -= 1
            result.examinedCount += 1
            if let identity = try Self.fileIdentityAt(parent: layout.quarantine, name: name) {
                result.observedQuarantineEntries.append(
                    ManifestObservedQuarantineEntry(name: name, identity: identity)
                )
            } else {
                result.authorityComplete = false
            }
            let descriptor = openat(
                layout.quarantine.rawValue,
                name,
                O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC
            )
            guard descriptor >= 0 else { continue }
            let identity = try? Self.validatedFileIdentity(
                descriptor,
                parent: layout.quarantine,
                name: name,
                expectedMode: Self.fileMode
            )
            Darwin.close(descriptor)
            if let identity {
                quarantineEntries.append((name, identity))
            }
        }
        result.quarantineCount = quarantineEntries.count
        if mutate, quarantineEntries.count > policy.maximumQuarantineCount {
            let excess = quarantineEntries.count - policy.maximumQuarantineCount
            for (name, identity) in quarantineEntries.sorted(by: { lhs, rhs in
                if lhs.1.modificationSeconds != rhs.1.modificationSeconds {
                    return lhs.1.modificationSeconds < rhs.1.modificationSeconds
                }
                return lhs.1.modificationNanoseconds < rhs.1.modificationNanoseconds
            }).prefix(excess) {
                let descriptor = openat(
                    layout.quarantine.rawValue,
                    name,
                    O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC
                )
                guard descriptor >= 0 else { continue }
                defer { Darwin.close(descriptor) }
                guard let current = try? Self.validatedFileIdentity(
                    descriptor,
                    parent: layout.quarantine,
                    name: name,
                    expectedMode: Self.fileMode
                ), current == identity,
                Self.rootParentIsCurrent(lockAnchor, rootURL: rootURL),
                Self.layoutIsCurrent(layout, rootURL: rootURL)
                else { continue }
                if try Self.secureRemove(parent: layout.quarantine, name: name, descriptor: descriptor) {
                    result.removedQuarantineCount += 1
                    result.quarantineCount -= 1
                }
            }
        }
        if remaining == 0 {
            result.hasMore = true
        }
        if !result.hasMore {
            let observedLocations = Set(result.validEntries.map {
                ManifestCacheLocation(shard: $0.shard, digest: $0.digest)
            })
            let staleLocations = Set(decodedManifestCache.keys)
                .union(manifestScanSummaries.keys)
                .subtracting(observedLocations)
            for location in staleLocations {
                removeDecodedManifestCacheEntry(at: location)
            }
        }
        result.manifestsMutation = try Self.directoryMutationIdentity(layout.manifests.rawValue)
        result.quarantineMutation = try Self.directoryMutationIdentity(layout.quarantine.rawValue)
        return result
    }

    private func inspectManifestDescriptor(
        _ descriptor: Int32,
        manifests: ManifestDirectoryDescriptor,
        shard: ManifestDirectoryDescriptor,
        shardName: String,
        name: String
    ) -> ManifestInspection {
        do {
            guard Self.directoryIsCurrent(shard, parent: manifests, name: shardName) else {
                return .insecure
            }
            let identity = try Self.validatedFileIdentity(
                descriptor,
                parent: shard,
                name: name,
                expectedMode: Self.fileMode
            )
            guard identity.size >= 0,
                  identity.size <= off_t(CodeMapRootManifestCodec.maximumEncodedByteCount),
                  UInt64(identity.size) <= policy.maximumManifestByteCount
            else { return .corrupt }
            let cacheLocation = ManifestCacheLocation(shard: shardName, digest: name)
            let data = try Self.readExactly(descriptor, byteCount: Int(identity.size))
            guard Self.directoryIsCurrent(shard, parent: manifests, name: shardName),
                  try Self.validatedFileIdentity(
                      descriptor,
                      parent: shard,
                      name: name,
                      expectedMode: Self.fileMode
                  ) == identity
            else {
                return .insecure
            }
            let validatedContentChecksum = try CodeMapRootManifestCodec.validatedContentChecksum(data)
            if let summary = manifestScanSummaries[cacheLocation],
               summary.identity == identity,
               summary.validatedContentChecksum == validatedContentChecksum
            {
                // Summaries are only recorded for snapshots that already passed the shard and
                // record-count checks below, and `policy` is immutable.
                return .valid(summary, identity)
            }
            #if DEBUG
                debugScanDecodeCount += 1
            #endif
            let snapshot = try CodeMapRootManifestCodec.decodeStored(data, filenameDigest: name)
            guard snapshot.namespace.shard == shardName,
                  snapshot.records.count <= policy.maximumRecordCountPerManifest
            else { return .corrupt }
            cacheDecodedManifest(
                at: cacheLocation,
                identity: identity,
                snapshot: snapshot,
                validatedContentChecksum: validatedContentChecksum
            )
            return .valid(
                ManifestScanSummary(
                    identity: identity,
                    snapshot: snapshot,
                    validatedContentChecksum: validatedContentChecksum
                ),
                identity
            )
        } catch CodeMapRootManifestStoreError.insecureLeaf {
            return .insecure
        } catch let failure as CodeMapRootManifestDecodeFailure {
            recordDecodeFailure(failure)
            recordRegenerationFailure(
                failure: failure,
                digest: name,
                authority: nil
            )
            return .corrupt
        } catch {
            return .corrupt
        }
    }

    /// Reuse only after the caller rereads and validates the current secure file.
    private func cachedManifestSnapshot(
        at location: ManifestCacheLocation,
        identity: ManifestFileIdentity,
        checksum: Data
    ) -> CodeMapRootManifestSnapshot? {
        guard let cached = decodedManifestCache[location],
              cached.identity == identity,
              cached.validatedContentChecksum == checksum
        else { return nil }
        touchDecodedManifestCacheEntry(at: location)
        return cached.snapshot
    }

    private func cacheDecodedManifest(
        at location: ManifestCacheLocation,
        identity: ManifestFileIdentity,
        snapshot: CodeMapRootManifestSnapshot,
        validatedContentChecksum: Data
    ) {
        guard identity.size >= 0 else { return }
        removeDecodedManifestCacheEntry(at: location)
        guard snapshot.records.count <= policy.maximumRecordCountPerManifest else { return }
        manifestScanSummaries[location] = ManifestScanSummary(
            identity: identity,
            snapshot: snapshot,
            validatedContentChecksum: validatedContentChecksum
        )
        let encodedByteCount = UInt64(identity.size)
        guard encodedByteCount <= policy.maximumDecodedManifestCacheByteCount else { return }

        while decodedManifestCacheByteCount > policy.maximumDecodedManifestCacheByteCount - encodedByteCount {
            guard let leastRecentlyUsed = decodedManifestCacheOrder.first else {
                preconditionFailure("decoded manifest cache byte accounting lost its eviction order")
            }
            // Budget eviction drops only the decoded snapshot; the scan summary stays valid.
            evictDecodedManifestSnapshot(at: leastRecentlyUsed)
        }
        decodedManifestCache[location] = ManifestCachedSnapshot(
            identity: identity,
            snapshot: snapshot,
            validatedContentChecksum: validatedContentChecksum,
            encodedByteCount: encodedByteCount
        )
        decodedManifestCacheOrder.append(location)
        decodedManifestCacheByteCount += encodedByteCount
    }

    private func touchDecodedManifestCacheEntry(at location: ManifestCacheLocation) {
        guard decodedManifestCache[location] != nil else { return }
        decodedManifestCacheOrder.removeAll { $0 == location }
        decodedManifestCacheOrder.append(location)
    }

    private func removeDecodedManifestCacheEntry(at location: ManifestCacheLocation) {
        manifestScanSummaries.removeValue(forKey: location)
        evictDecodedManifestSnapshot(at: location)
    }

    private func evictDecodedManifestSnapshot(at location: ManifestCacheLocation) {
        guard let removed = decodedManifestCache.removeValue(forKey: location) else { return }
        precondition(decodedManifestCacheByteCount >= removed.encodedByteCount)
        decodedManifestCacheByteCount -= removed.encodedByteCount
        decodedManifestCacheOrder.removeAll { $0 == location }
    }

    private func recordDecodeFailure(_ failure: CodeMapRootManifestDecodeFailure) {
        let current = decodeFailureCounts[failure, default: 0]
        decodeFailureCounts[failure] = current == .max ? .max : current + 1
    }

    private func recordRegenerationFailure(
        failure: CodeMapRootManifestDecodeFailure,
        digest: String,
        authority: CodeMapRootManifestAuthority?
    ) {
        switch failure {
        case .namespaceValidation, .namespaceDigestMismatch, .expectedNamespaceMismatch,
             .authorityValidation, .orderingValidation, .contributionValidation,
             .recordValidation, .trailingPayload, .nonCanonicalEncoding:
            break
        case .invalidEnvelope, .checksumMismatch, .invalidMagic, .unsupportedCodecVersion:
            return
        }
        var state: ManifestRegenerationFailureState
        if let existing = regenerationFailures[digest], authority == nil || existing.authority == authority || existing.authority == nil {
            state = existing
            if state.authority == nil, let authority {
                state.authority = authority
            }
            state.failureCount = state.failureCount == .max ? .max : state.failureCount + 1
        } else {
            state = ManifestRegenerationFailureState(
                authority: authority,
                failureCount: 1,
                blockedUntilEpochSeconds: 0
            )
        }
        if state.failureCount >= Self.regenerationFailureThreshold {
            let exponent = min(
                state.failureCount - Self.regenerationFailureThreshold,
                Self.regenerationMaximumBackoffExponent
            )
            let multiplier = UInt64(1) << exponent
            let (candidateDelay, delayOverflow) = policy.regenerationBaseBackoffSeconds
                .multipliedReportingOverflow(by: multiplier)
            let delay = delayOverflow ? UInt64.max : candidateDelay
            let now = accessEpochSeconds()
            let (deadline, overflow) = now.addingReportingOverflow(delay)
            state.blockedUntilEpochSeconds = max(
                state.blockedUntilEpochSeconds,
                overflow ? .max : deadline
            )
        }
        regenerationFailures[digest] = state
    }

    private func waitForRegenerationBackpressure(
        namespace: CodeMapRootManifestNamespace,
        authority: CodeMapRootManifestAuthority
    ) async throws {
        let digest = namespace.storageDigestHex
        while let state = regenerationFailures[digest], state.authority == authority || state.authority == nil {
            let now = accessEpochSeconds()
            guard now < state.blockedUntilEpochSeconds else { return }
            regenerationBackpressureCount = regenerationBackpressureCount == .max
                ? .max
                : regenerationBackpressureCount + 1
            try await hooks.waitForRegenerationBackpressure(state.blockedUntilEpochSeconds - now)
            try Task.checkCancellation()
        }
    }

    private func clearRegenerationFailure(
        namespace: CodeMapRootManifestNamespace,
        authority: CodeMapRootManifestAuthority
    ) {
        let digest = namespace.storageDigestHex
        guard let state = regenerationFailures[digest], state.authority == nil || state.authority == authority else { return }
        regenerationFailures.removeValue(forKey: digest)
    }

    private static func openLayout(
        rootURL: URL,
        lockedRoot: ManifestDirectoryDescriptor,
        create: Bool
    ) throws -> ManifestStoreLayout {
        let root = try openVerifiedRoot(rootURL)
        // A replacement at the same path belongs to a different lock, even if the parent
        // never moved. Check before creating or using anything in that directory.
        guard root.identity == lockedRoot.identity else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        guard let namespace = try openOwnedDirectory(parent: root, name: "CodeMapRootManifests", create: create),
              let version = try openOwnedDirectory(parent: namespace, name: "v1", create: create),
              let manifests = try openOwnedDirectory(parent: version, name: "manifests", create: create),
              let quarantine = try openOwnedDirectory(parent: version, name: "quarantine", create: create)
        else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        let maintenance = try openMaintenanceFile(parent: version, create: create)
        return ManifestStoreLayout(
            root: root,
            namespace: namespace,
            version: version,
            manifests: manifests,
            quarantine: quarantine,
            maintenance: maintenance
        )
    }

    private static func openRootParent(_ rootURL: URL) throws -> ManifestDirectoryDescriptor {
        let components = rootURL.path.split(separator: "/").map(String.init)
        guard !components.isEmpty else { throw CodeMapRootManifestStoreError.invalidRoot }
        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw ioError("root-anchor-open") }
        for component in components.dropLast() {
            guard isSafeComponent(component) else {
                Darwin.close(descriptor)
                throw CodeMapRootManifestStoreError.invalidRoot
            }
            let next = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(descriptor)
            guard next >= 0 else {
                if errno == ELOOP {
                    throw CodeMapRootManifestStoreError.insecureDirectory
                }
                throw ioError("root-parent-component-open")
            }
            descriptor = next
        }
        let identity = try directoryIdentity(descriptor)
        guard identity.type == mode_t(S_IFDIR) else {
            Darwin.close(descriptor)
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        return ManifestDirectoryDescriptor(rawValue: descriptor, identity: identity)
    }

    private static func rootParentIsCurrent(
        _ anchor: ManifestDirectoryDescriptor,
        rootURL: URL
    ) -> Bool {
        do {
            return try openRootParent(rootURL).identity == anchor.identity
        } catch {
            return false
        }
    }

    private static func openVerifiedRoot(_ rootURL: URL) throws -> ManifestDirectoryDescriptor {
        let components = rootURL.path.split(separator: "/").map(String.init)
        guard !components.isEmpty else { throw CodeMapRootManifestStoreError.invalidRoot }
        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw ioError("root-anchor-open") }
        for component in components {
            guard isSafeComponent(component) else {
                Darwin.close(descriptor)
                throw CodeMapRootManifestStoreError.invalidRoot
            }
            let next = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(descriptor)
            guard next >= 0 else {
                if errno == ELOOP {
                    throw CodeMapRootManifestStoreError.insecureDirectory
                }
                throw ioError("root-component-open")
            }
            descriptor = next
        }
        let identity = try directoryIdentity(descriptor)
        guard identity.isPrivateDirectory else {
            Darwin.close(descriptor)
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        return ManifestDirectoryDescriptor(rawValue: descriptor, identity: identity)
    }

    private static func openOwnedDirectory(
        parent: ManifestDirectoryDescriptor,
        name: String,
        create: Bool
    ) throws -> ManifestDirectoryDescriptor? {
        guard isSafeComponent(name) else { throw CodeMapRootManifestStoreError.insecureDirectory }
        var created = false
        if create {
            if mkdirat(parent.rawValue, name, directoryMode) == 0 {
                created = true
            } else if errno != EEXIST {
                throw ioError("directory-create")
            }
        }
        let descriptor = openat(parent.rawValue, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            if !create, errno == ENOENT {
                return nil
            }
            if errno == ELOOP || errno == ENOTDIR {
                throw CodeMapRootManifestStoreError.insecureDirectory
            }
            throw ioError("directory-open")
        }
        let identity = try directoryIdentity(descriptor)
        guard identity.isPrivateDirectory,
              identity.device == parent.identity.device,
              let linked = try directoryIdentityAt(parent: parent, name: name),
              linked == identity
        else {
            Darwin.close(descriptor)
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        let directory = ManifestDirectoryDescriptor(rawValue: descriptor, identity: identity)
        if created {
            try synchronize(directory.rawValue, operation: "directory-fsync")
            try synchronize(parent.rawValue, operation: "directory-parent-fsync")
        }
        return directory
    }

    private static func requireOwnedDirectory(
        parent: ManifestDirectoryDescriptor,
        name: String
    ) throws -> ManifestDirectoryDescriptor {
        guard let directory = try openOwnedDirectory(parent: parent, name: name, create: true) else {
            throw CodeMapRootManifestStoreError.insecureDirectory
        }
        return directory
    }

    private static func openMaintenanceFile(
        parent: ManifestDirectoryDescriptor,
        create: Bool
    ) throws -> ManifestFileDescriptor {
        var created = false
        var descriptor = openat(
            parent.rawValue,
            "maintenance.lock",
            O_RDWR | O_NOFOLLOW | O_CLOEXEC | (create ? O_CREAT | O_EXCL : 0),
            fileMode
        )
        if descriptor < 0, create, errno == EEXIST {
            descriptor = openat(parent.rawValue, "maintenance.lock", O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        } else if descriptor >= 0, create {
            created = true
        }
        guard descriptor >= 0 else {
            if !create, errno == ENOENT {
                throw CodeMapRootManifestStoreError.insecureDirectory
            }
            if errno == ELOOP {
                throw CodeMapRootManifestStoreError.insecureLeaf
            }
            throw ioError("maintenance-open")
        }
        let identity = try validatedFileIdentity(
            descriptor,
            parent: parent,
            name: "maintenance.lock",
            expectedMode: fileMode
        )
        if created {
            try synchronize(descriptor, operation: "maintenance-file-fsync")
            try synchronize(parent.rawValue, operation: "maintenance-parent-fsync")
        }
        return ManifestFileDescriptor(rawValue: descriptor, identity: identity)
    }

    private static func validatedFileIdentity(
        _ descriptor: Int32,
        parent: ManifestDirectoryDescriptor,
        name: String,
        expectedMode: mode_t
    ) throws -> ManifestFileIdentity {
        let held = try fileIdentity(descriptor)
        guard held.isSecureRegularFile(in: parent.identity.device, expectedMode: expectedMode),
              let linked = try fileIdentityAt(parent: parent, name: name),
              linked == held
        else {
            throw CodeMapRootManifestStoreError.insecureLeaf
        }
        return held
    }

    private static func directoryIdentity(_ descriptor: Int32) throws -> ManifestDirectoryIdentity {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw ioError("directory-fstat") }
        return ManifestDirectoryIdentity(status)
    }

    private static func directoryMutationIdentity(_ descriptor: Int32) throws -> ManifestDirectoryMutationIdentity {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw ioError("directory-mutation-fstat") }
        return ManifestDirectoryMutationIdentity(status)
    }

    private static func directoryIdentityAt(
        parent: ManifestDirectoryDescriptor,
        name: String
    ) throws -> ManifestDirectoryIdentity? {
        var status = stat()
        if fstatat(parent.rawValue, name, &status, AT_SYMLINK_NOFOLLOW) == 0 {
            return ManifestDirectoryIdentity(status)
        }
        if errno == ENOENT {
            return nil
        }
        throw ioError("directory-fstatat")
    }

    private static func directoryIsCurrent(
        _ directory: ManifestDirectoryDescriptor,
        parent: ManifestDirectoryDescriptor,
        name: String
    ) -> Bool {
        guard let current = try? directoryIdentityAt(parent: parent, name: name) else { return false }
        return current == directory.identity && current.isPrivateDirectory
    }

    private static func fileIdentity(_ descriptor: Int32) throws -> ManifestFileIdentity {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw ioError("file-fstat") }
        return ManifestFileIdentity(status)
    }

    private static func fileIdentityAt(
        parent: ManifestDirectoryDescriptor,
        name: String
    ) throws -> ManifestFileIdentity? {
        var status = stat()
        if fstatat(parent.rawValue, name, &status, AT_SYMLINK_NOFOLLOW) == 0 {
            return ManifestFileIdentity(status)
        }
        if errno == ENOENT {
            return nil
        }
        throw ioError("file-fstatat")
    }

    private static func layoutIsCurrent(_ layout: ManifestStoreLayout, rootURL: URL) -> Bool {
        do {
            let current = try openLayout(rootURL: rootURL, lockedRoot: layout.root, create: false)
            return layout.root.identity == current.root.identity &&
                layout.namespace.identity == current.namespace.identity &&
                layout.version.identity == current.version.identity &&
                layout.manifests.identity == current.manifests.identity &&
                layout.quarantine.identity == current.quarantine.identity &&
                layout.maintenance.identity.sameObject(as: current.maintenance.identity)
        } catch {
            return false
        }
    }

    private static func quarantineWithoutHeldDescriptor(
        manifests: ManifestDirectoryDescriptor,
        shard: ManifestDirectoryDescriptor,
        shardName: String,
        name: String,
        quarantine: ManifestDirectoryDescriptor
    ) throws -> Bool {
        guard directoryIsCurrent(shard, parent: manifests, name: shardName),
              let identity = try fileIdentityAt(parent: shard, name: name),
              identity.isSecureRegularFile(in: shard.identity.device, expectedMode: fileMode)
        else { return false }
        let quarantineName = "\(name).corrupt.\(UUID().uuidString.lowercased())"
        guard renameat(shard.rawValue, name, quarantine.rawValue, quarantineName) == 0 else {
            if errno == ENOENT {
                return false
            }
            throw ioError("maintenance-quarantine")
        }
        guard let moved = try fileIdentityAt(parent: quarantine, name: quarantineName),
              moved.sameObject(as: identity),
              moved.size == identity.size,
              directoryIsCurrent(shard, parent: manifests, name: shardName)
        else {
            throw CodeMapRootManifestStoreError.insecureLeaf
        }
        try synchronize(shard.rawValue, operation: "maintenance-quarantine-source-fsync")
        try synchronize(quarantine.rawValue, operation: "maintenance-quarantine-destination-fsync")
        return true
    }

    private static func removeNamedSecureFileIfPresent(
        parent: ManifestDirectoryDescriptor,
        name: String
    ) throws -> Bool {
        let descriptor = openat(parent.rawValue, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            return false
        }
        defer { Darwin.close(descriptor) }
        _ = try validatedFileIdentity(descriptor, parent: parent, name: name, expectedMode: fileMode)
        return try secureRemove(parent: parent, name: name, descriptor: descriptor)
    }

    private static func secureRemove(
        parent: ManifestDirectoryDescriptor,
        name: String,
        descriptor: Int32
    ) throws -> Bool {
        do {
            return try CodeMapSecureFileRemoval.remove(
                parentDescriptor: parent.rawValue,
                expectedDevice: parent.identity.device,
                name: name,
                heldDescriptor: descriptor
            )
        } catch CodeMapSecureFileRemovalError.insecureEntry {
            throw CodeMapRootManifestStoreError.insecureLeaf
        } catch let CodeMapSecureFileRemovalError.ioFailure(operation, code) {
            throw CodeMapRootManifestStoreError.ioFailure(operation: operation, code: code)
        }
    }

    private static func pruneShardIfEmpty(
        parent: ManifestDirectoryDescriptor,
        shard: ManifestDirectoryDescriptor,
        name: String
    ) throws -> Bool {
        guard directoryIsCurrent(shard, parent: parent, name: name),
              try directoryEntryNames(shard, maximumCount: 1).names.isEmpty
        else { return false }
        if unlinkat(parent.rawValue, name, AT_REMOVEDIR) == 0 {
            try synchronize(parent.rawValue, operation: "shard-prune-parent-fsync")
            return true
        } else if errno != ENOENT, errno != ENOTEMPTY {
            throw ioError("shard-prune")
        }
        return false
    }

    private static func directoryEntryNames(
        _ directory: ManifestDirectoryDescriptor,
        maximumCount: Int
    ) throws -> (names: [String], truncated: Bool) {
        let duplicate = dup(directory.rawValue)
        guard duplicate >= 0 else { throw ioError("directory-dup") }
        guard let stream = fdopendir(duplicate) else {
            Darwin.close(duplicate)
            throw ioError("directory-open-stream")
        }
        defer { closedir(stream) }
        rewinddir(stream)
        var names: [String] = []
        var truncated = false
        errno = 0
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." {
                continue
            }
            if names.count >= maximumCount {
                truncated = true
                break
            }
            names.append(name)
        }
        guard errno == 0 else { throw ioError("directory-read") }
        return (names.sorted(), truncated)
    }

    private static func readExactly(_ descriptor: Int32, byteCount: Int) throws -> Data {
        var data = Data(count: byteCount)
        var completed = 0
        try data.withUnsafeMutableBytes { bytes in
            while completed < byteCount {
                let count = pread(
                    descriptor,
                    bytes.baseAddress!.advanced(by: completed),
                    byteCount - completed,
                    off_t(completed)
                )
                if count > 0 {
                    completed += count
                } else if count == 0 {
                    throw CodeMapRootManifestModelError.corruptRecord
                } else if errno != EINTR {
                    throw ioError("manifest-read")
                }
            }
        }
        return data
    }

    private static func writeAll(_ descriptor: Int32, data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var completed = 0
            while completed < bytes.count {
                let count = Darwin.write(
                    descriptor,
                    bytes.baseAddress!.advanced(by: completed),
                    bytes.count - completed
                )
                if count > 0 {
                    completed += count
                } else if errno != EINTR {
                    throw ioError("manifest-write")
                }
            }
        }
    }

    private static func synchronize(_ descriptor: Int32, operation: String) throws {
        while fsync(descriptor) != 0 {
            guard errno == EINTR else { throw ioError(operation) }
        }
    }

    private static func lock(_ descriptor: Int32, operation: String) throws {
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw ioError(operation) }
        }
    }

    private static func unlock(_ descriptor: Int32) {
        while flock(descriptor, LOCK_UN) != 0, errno == EINTR {}
    }

    private static func adding(_ lhs: Int, _ rhs: Int) throws -> Int {
        let (result, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else { throw CodeMapRootManifestStoreError.quotaExceeded }
        return result
    }

    private static func addingSaturating(_ lhs: Int, _ rhs: Int) -> Int {
        let (result, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : result
    }

    private static func adding(_ lhs: UInt64, _ rhs: UInt64) throws -> UInt64 {
        let (result, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else { throw CodeMapRootManifestStoreError.quotaExceeded }
        return result
    }

    private static func isCanonicalShard(_ value: String) -> Bool {
        value.utf8.count == 2 && value.utf8.allSatisfy(isLowercaseHex)
    }

    private static func isCanonicalDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy(isLowercaseHex)
    }

    private static func isLowercaseHex(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte) ||
            (UInt8(ascii: "a") ... UInt8(ascii: "f")).contains(byte)
    }

    private static func isSafeComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/") && !value.contains("\0")
    }

    private static func ioError(_ operation: String) -> CodeMapRootManifestStoreError {
        CodeMapRootManifestStoreError.ioFailure(operation: operation, code: errno)
    }
}

private final class ManifestDirectoryDescriptor {
    let rawValue: Int32
    let identity: ManifestDirectoryIdentity

    init(rawValue: Int32, identity: ManifestDirectoryIdentity) {
        self.rawValue = rawValue
        self.identity = identity
    }

    deinit { Darwin.close(rawValue) }
}

private final class ManifestFileDescriptor {
    let rawValue: Int32
    let identity: ManifestFileIdentity

    init(rawValue: Int32, identity: ManifestFileIdentity) {
        self.rawValue = rawValue
        self.identity = identity
    }

    deinit { Darwin.close(rawValue) }
}

private struct ManifestStoreLayout {
    let root: ManifestDirectoryDescriptor
    let namespace: ManifestDirectoryDescriptor
    let version: ManifestDirectoryDescriptor
    let manifests: ManifestDirectoryDescriptor
    let quarantine: ManifestDirectoryDescriptor
    let maintenance: ManifestFileDescriptor
}

private struct ManifestDirectoryIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let owner: uid_t
    let type: mode_t
    let permissions: mode_t

    init(_ status: stat) {
        device = status.st_dev
        inode = status.st_ino
        owner = status.st_uid
        type = status.st_mode & mode_t(S_IFMT)
        permissions = status.st_mode & mode_t(0o777)
    }

    var isPrivateDirectory: Bool {
        type == mode_t(S_IFDIR) && owner == getuid() && permissions == mode_t(0o700)
    }
}

private struct ManifestDirectoryMutationIdentity: Equatable {
    let linkCount: nlink_t
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
    let statusChangeSeconds: Int64
    let statusChangeNanoseconds: Int64

    init(_ status: stat) {
        linkCount = status.st_nlink
        modificationSeconds = Int64(status.st_mtimespec.tv_sec)
        modificationNanoseconds = Int64(status.st_mtimespec.tv_nsec)
        statusChangeSeconds = Int64(status.st_ctimespec.tv_sec)
        statusChangeNanoseconds = Int64(status.st_ctimespec.tv_nsec)
    }
}

private struct ManifestFileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let owner: uid_t
    let type: mode_t
    let permissions: mode_t
    let linkCount: nlink_t
    let size: off_t
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
    let statusChangeSeconds: Int64
    let statusChangeNanoseconds: Int64

    init(_ status: stat) {
        device = status.st_dev
        inode = status.st_ino
        owner = status.st_uid
        type = status.st_mode & mode_t(S_IFMT)
        permissions = status.st_mode & mode_t(0o777)
        linkCount = status.st_nlink
        size = status.st_size
        modificationSeconds = Int64(status.st_mtimespec.tv_sec)
        modificationNanoseconds = Int64(status.st_mtimespec.tv_nsec)
        statusChangeSeconds = Int64(status.st_ctimespec.tv_sec)
        statusChangeNanoseconds = Int64(status.st_ctimespec.tv_nsec)
    }

    func sameObject(as other: ManifestFileIdentity) -> Bool {
        device == other.device && inode == other.inode
    }

    func isSecureRegularFile(in expectedDevice: dev_t, expectedMode: mode_t) -> Bool {
        type == mode_t(S_IFREG) &&
            owner == getuid() &&
            permissions == expectedMode &&
            linkCount == 1 &&
            device == expectedDevice
    }
}

private struct ManifestCacheLocation: Hashable {
    let shard: String
    let digest: String
}

private struct ManifestCachedSnapshot {
    let identity: ManifestFileIdentity
    let snapshot: CodeMapRootManifestSnapshot
    let validatedContentChecksum: Data
    let encodedByteCount: UInt64
}

private struct ManifestMaintenanceEntry {
    let shard: String
    let digest: String
    let byteCount: UInt64
    let lastAccessEpochSeconds: UInt64
    let manifestGeneration: UInt64
    let identity: ManifestFileIdentity
}

private struct ManifestPendingAccessRefresh {
    let snapshot: CodeMapRootManifestSnapshot
    let accessEpochSeconds: UInt64
}

private struct ManifestObservedShardEntry {
    let shard: String
    let shardIdentity: ManifestDirectoryIdentity
    let name: String
    let identity: ManifestFileIdentity
}

private struct ManifestObservedQuarantineEntry {
    let name: String
    let identity: ManifestFileIdentity
}

private struct ManifestReconciliationOutcome {
    let result: CodeMapRootManifestMaintenanceResult
    let terminalScan: ManifestScanResult
}

private struct ManifestScanSummary {
    let identity: ManifestFileIdentity
    let validatedContentChecksum: Data
    let recordCount: Int
    let lastAccessEpochSeconds: UInt64
    let manifestGeneration: UInt64

    init(identity: ManifestFileIdentity, snapshot: CodeMapRootManifestSnapshot, validatedContentChecksum: Data) {
        self.identity = identity
        self.validatedContentChecksum = validatedContentChecksum
        recordCount = snapshot.records.count
        lastAccessEpochSeconds = snapshot.lastAccessEpochSeconds
        manifestGeneration = snapshot.manifestGeneration
    }
}

private enum ManifestInspection {
    case valid(ManifestScanSummary, ManifestFileIdentity)
    case corrupt
    case insecure
}

private struct ManifestScanResult {
    var examinedCount = 0
    var removedTemporaryCount = 0
    var quarantinedCorruptCount = 0
    var removedQuarantineCount = 0
    var evictedManifestCount = 0
    var prunedShardCount = 0
    var manifestCount = 0
    var manifestByteCount: UInt64 = 0
    var recordCount = 0
    var temporaryCount = 0
    var quarantineCount = 0
    var hasMore = false
    var authorityComplete = true
    var observedShards: [String: ManifestDirectoryIdentity] = [:]
    var observedShardMutations: [String: ManifestDirectoryMutationIdentity] = [:]
    var observedShardEntries: [ManifestObservedShardEntry] = []
    var observedQuarantineEntries: [ManifestObservedQuarantineEntry] = []
    var validEntries: [ManifestMaintenanceEntry] = []
    var manifestsMutation: ManifestDirectoryMutationIdentity?
    var quarantineMutation: ManifestDirectoryMutationIdentity?

    var accounting: CodeMapRootManifestAccounting {
        CodeMapRootManifestAccounting(
            manifestCount: manifestCount,
            manifestByteCount: manifestByteCount,
            recordCount: recordCount,
            temporaryCount: temporaryCount,
            quarantineCount: quarantineCount,
            hasMore: hasMore
        )
    }
}
