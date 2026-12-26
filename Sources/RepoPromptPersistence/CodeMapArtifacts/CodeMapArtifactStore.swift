import Foundation
import RepoPromptCodeMapCore
import RepoPromptFileSystem

package struct CodeMapArtifactStorePolicy: Equatable {
    package static let `default` = CodeMapArtifactStorePolicy()

    package let residentPositiveEntryLimit: Int
    package let residentPositiveByteLimit: UInt64
    package let residentNegativeEntryLimit: Int
    package let residentNegativeByteLimit: UInt64
    package let softQuotaBytes: UInt64
    package let hardQuotaBytes: UInt64
    package let unreferencedGraceSeconds: UInt64
    package let quarantineDelaySeconds: UInt64
    package let negativeQuotaBytes: UInt64
    package let negativeMaximumAgeSeconds: UInt64
    package let maximumCatalogRecordCount: Int
    package let maximumCatalogScanByteCount: Int
    package let maximumArtifactScanCount: Int
    package let maximumArtifactReconciliationByteCount: UInt64
    package let maximumMaintenanceWriteByteCount: UInt64
    package let maximumQuarantineEpochCount: Int
    package let maximumMetadataRecordByteCount: Int
    package let maximumGCStepBudget: Int
    package let maximumActiveLeaseCount: Int
    package let maximumActiveLeaseBytes: UInt64
    package let containerPolicy: CodeMapArtifactContainerPolicy

    package init(
        residentPositiveEntryLimit: Int = 512,
        residentPositiveByteLimit: UInt64 = 64 * 1024 * 1024,
        residentNegativeEntryLimit: Int = 1024,
        residentNegativeByteLimit: UInt64 = 4 * 1024 * 1024,
        softQuotaBytes: UInt64 = 2 * 1024 * 1024 * 1024,
        hardQuotaBytes: UInt64 = 3 * 1024 * 1024 * 1024,
        unreferencedGraceSeconds: UInt64 = 30 * 24 * 60 * 60,
        quarantineDelaySeconds: UInt64 = 24 * 60 * 60,
        negativeQuotaBytes: UInt64 = 64 * 1024 * 1024,
        negativeMaximumAgeSeconds: UInt64 = 30 * 24 * 60 * 60,
        maximumCatalogRecordCount: Int = 65536,
        maximumCatalogScanByteCount: Int = 64 * 1024 * 1024,
        maximumArtifactScanCount: Int = 65536,
        maximumArtifactReconciliationByteCount: UInt64 = 128 * 1024 * 1024,
        maximumMaintenanceWriteByteCount: UInt64 = 8 * 1024 * 1024,
        maximumQuarantineEpochCount: Int = 4096,
        maximumMetadataRecordByteCount: Int = 64 * 1024,
        maximumGCStepBudget: Int = 4096,
        maximumActiveLeaseCount: Int = 128,
        maximumActiveLeaseBytes: UInt64 = 512 * 1024 * 1024,
        containerPolicy: CodeMapArtifactContainerPolicy = .default
    ) {
        precondition(residentPositiveEntryLimit >= 0)
        precondition(residentNegativeEntryLimit >= 0)
        precondition(softQuotaBytes <= hardQuotaBytes)
        precondition(maximumCatalogRecordCount > 0)
        precondition(maximumCatalogScanByteCount > 0)
        precondition(maximumArtifactScanCount > 0)
        precondition(maximumArtifactReconciliationByteCount > 0)
        precondition(maximumMaintenanceWriteByteCount > 0)
        precondition(maximumQuarantineEpochCount > 0)
        precondition(maximumMetadataRecordByteCount > 0)
        precondition(maximumMaintenanceWriteByteCount >= UInt64(maximumMetadataRecordByteCount) * 2)
        precondition(maximumGCStepBudget > 0)
        precondition(maximumActiveLeaseCount > 0)
        precondition(maximumActiveLeaseBytes > 0)
        self.residentPositiveEntryLimit = residentPositiveEntryLimit
        self.residentPositiveByteLimit = residentPositiveByteLimit
        self.residentNegativeEntryLimit = residentNegativeEntryLimit
        self.residentNegativeByteLimit = residentNegativeByteLimit
        self.softQuotaBytes = softQuotaBytes
        self.hardQuotaBytes = hardQuotaBytes
        self.unreferencedGraceSeconds = unreferencedGraceSeconds
        self.quarantineDelaySeconds = quarantineDelaySeconds
        self.negativeQuotaBytes = negativeQuotaBytes
        self.negativeMaximumAgeSeconds = negativeMaximumAgeSeconds
        self.maximumCatalogRecordCount = maximumCatalogRecordCount
        self.maximumCatalogScanByteCount = maximumCatalogScanByteCount
        self.maximumArtifactScanCount = maximumArtifactScanCount
        self.maximumArtifactReconciliationByteCount = maximumArtifactReconciliationByteCount
        self.maximumMaintenanceWriteByteCount = maximumMaintenanceWriteByteCount
        self.maximumQuarantineEpochCount = maximumQuarantineEpochCount
        self.maximumMetadataRecordByteCount = maximumMetadataRecordByteCount
        self.maximumGCStepBudget = maximumGCStepBudget
        self.maximumActiveLeaseCount = maximumActiveLeaseCount
        self.maximumActiveLeaseBytes = maximumActiveLeaseBytes
        self.containerPolicy = containerPolicy
    }
}

package struct CodeMapArtifactStoreClock {
    private let nowProvider: @Sendable () -> UInt64

    package static let system = CodeMapArtifactStoreClock {
        UInt64(max(0, Date().timeIntervalSince1970))
    }

    package init(now: @escaping @Sendable () -> UInt64) {
        nowProvider = now
    }

    package func nowEpochSeconds() -> UInt64 {
        nowProvider()
    }
}

package struct CodeMapArtifactLeaseHooks {
    package static let none = CodeMapArtifactLeaseHooks()

    package let beforeDescriptorOpen: @Sendable () throws -> Void
    package let afterDescriptorOpen: @Sendable () -> Void

    package init(
        beforeDescriptorOpen: @escaping @Sendable () throws -> Void = {},
        afterDescriptorOpen: @escaping @Sendable () -> Void = {}
    ) {
        self.beforeDescriptorOpen = beforeDescriptorOpen
        self.afterDescriptorOpen = afterDescriptorOpen
    }
}

package enum CodeMapArtifactHitSource: Equatable {
    case memory
    case disk
}

package final class CodeMapArtifactHandle: Sendable {
    package let key: CodeMapArtifactKey
    package let outcome: CodeMapSyntaxArtifactOutcome
    package let payloadByteCount: UInt64
    package let containerByteCount: UInt64
    package let estimatedResidentByteCount: UInt64
    fileprivate let storeIdentity: UUID

    fileprivate init(
        key: CodeMapArtifactKey,
        verified: CodeMapArtifactVerifiedFile,
        storeIdentity: UUID
    ) {
        self.key = key
        outcome = verified.outcome
        payloadByteCount = UInt64(verified.payloadByteCount)
        containerByteCount = UInt64(verified.containerByteCount)
        estimatedResidentByteCount = UInt64(verified.containerByteCount)
        self.storeIdentity = storeIdentity
    }
}

package enum CodeMapArtifactLookupResult {
    case miss
    case hit(source: CodeMapArtifactHitSource, handle: CodeMapArtifactHandle)
}

package enum CodeMapArtifactInsertResult: Equatable {
    case inserted
    case alreadyPresent
}

package struct CodeMapArtifactStoreAccounting: Equatable {
    package init(
        livePositiveCount: Int,
        livePositiveBytes: UInt64,
        liveNegativeCount: Int,
        liveNegativeBytes: UInt64,
        quarantinedCount: Int,
        quarantinedBytes: UInt64,
        residentPositiveCount: Int,
        residentPositiveBytes: UInt64,
        residentNegativeCount: Int,
        residentNegativeBytes: UInt64,
        activeLeaseCount: Int,
        activeLeaseBytes: UInt64,
        pendingAccessTouchCount: Int,
        corruptMetadataCount: Int,
        corruptPayloadCount: Int,
        missingPayloadCount: Int,
        repairedOrphanArtifactCount: Int,
        observedOrphanArtifactCount: Int,
        ignoredTemporaryCount: Int,
        removedTemporaryCount: Int,
        retainedPrivateDeletionCount: Int,
        retainedPrivateDeletionBytes: UInt64,
        recoveredPrivateDeletionCount: Int,
        recoveredPrivateDeletionBytes: UInt64,
        quarantineOrphanCount: Int,
        liveReconciliationComplete: Bool,
        quarantineInventoryComplete: Bool
    ) {
        self.livePositiveCount = livePositiveCount
        self.livePositiveBytes = livePositiveBytes
        self.liveNegativeCount = liveNegativeCount
        self.liveNegativeBytes = liveNegativeBytes
        self.quarantinedCount = quarantinedCount
        self.quarantinedBytes = quarantinedBytes
        self.residentPositiveCount = residentPositiveCount
        self.residentPositiveBytes = residentPositiveBytes
        self.residentNegativeCount = residentNegativeCount
        self.residentNegativeBytes = residentNegativeBytes
        self.activeLeaseCount = activeLeaseCount
        self.activeLeaseBytes = activeLeaseBytes
        self.pendingAccessTouchCount = pendingAccessTouchCount
        self.corruptMetadataCount = corruptMetadataCount
        self.corruptPayloadCount = corruptPayloadCount
        self.missingPayloadCount = missingPayloadCount
        self.repairedOrphanArtifactCount = repairedOrphanArtifactCount
        self.observedOrphanArtifactCount = observedOrphanArtifactCount
        self.ignoredTemporaryCount = ignoredTemporaryCount
        self.removedTemporaryCount = removedTemporaryCount
        self.retainedPrivateDeletionCount = retainedPrivateDeletionCount
        self.retainedPrivateDeletionBytes = retainedPrivateDeletionBytes
        self.recoveredPrivateDeletionCount = recoveredPrivateDeletionCount
        self.recoveredPrivateDeletionBytes = recoveredPrivateDeletionBytes
        self.quarantineOrphanCount = quarantineOrphanCount
        self.liveReconciliationComplete = liveReconciliationComplete
        self.quarantineInventoryComplete = quarantineInventoryComplete
    }

    package let livePositiveCount: Int
    package let livePositiveBytes: UInt64
    package let liveNegativeCount: Int
    package let liveNegativeBytes: UInt64
    package let quarantinedCount: Int
    package let quarantinedBytes: UInt64
    package let residentPositiveCount: Int
    package let residentPositiveBytes: UInt64
    package let residentNegativeCount: Int
    package let residentNegativeBytes: UInt64
    package let activeLeaseCount: Int
    package let activeLeaseBytes: UInt64
    package let pendingAccessTouchCount: Int
    package let corruptMetadataCount: Int
    package let corruptPayloadCount: Int
    package let missingPayloadCount: Int
    package let repairedOrphanArtifactCount: Int
    package let observedOrphanArtifactCount: Int
    package let ignoredTemporaryCount: Int
    package let removedTemporaryCount: Int
    package let retainedPrivateDeletionCount: Int
    package let retainedPrivateDeletionBytes: UInt64
    package let recoveredPrivateDeletionCount: Int
    package let recoveredPrivateDeletionBytes: UInt64
    package let quarantineOrphanCount: Int
    package let liveReconciliationComplete: Bool
    package let quarantineInventoryComplete: Bool
}

package enum CodeMapArtifactGCPhase: String, Equatable {
    case flushTouches
    case reconcileCatalog
    case reconcileArtifacts
    case reconcileMissingMetadata
    case reconcileCleanup
    case select
    case quarantine
    case quarantineCatalog
    case selectSweep
    case quarantineArtifacts
    case repairQuarantine
    case sweep
}

package struct CodeMapArtifactGCContinuation: Equatable {
    package init(
        cycle: UInt64,
        phase: CodeMapArtifactGCPhase,
        nextOffset: Int
    ) {
        self.cycle = cycle
        self.phase = phase
        self.nextOffset = nextOffset
    }

    package let cycle: UInt64
    package let phase: CodeMapArtifactGCPhase
    package let nextOffset: Int
}

package struct CodeMapArtifactGCProgress: Equatable {
    package init(
        cycle: UInt64,
        examinedCount: Int,
        quarantinedCount: Int,
        quarantinedBytes: UInt64,
        sweptCount: Int,
        sweptBytes: UInt64,
        leasedSkipCount: Int,
        changedSkipCount: Int,
        visitedEntryCount: Int,
        readByteCount: UInt64,
        writtenByteCount: UInt64,
        selectionCount: Int,
        repairedCount: Int,
        tombstoneCount: Int,
        sweptDigests: [String],
        continuation: CodeMapArtifactGCContinuation?
    ) {
        self.cycle = cycle
        self.examinedCount = examinedCount
        self.quarantinedCount = quarantinedCount
        self.quarantinedBytes = quarantinedBytes
        self.sweptCount = sweptCount
        self.sweptBytes = sweptBytes
        self.leasedSkipCount = leasedSkipCount
        self.changedSkipCount = changedSkipCount
        self.visitedEntryCount = visitedEntryCount
        self.readByteCount = readByteCount
        self.writtenByteCount = writtenByteCount
        self.selectionCount = selectionCount
        self.repairedCount = repairedCount
        self.tombstoneCount = tombstoneCount
        self.sweptDigests = sweptDigests
        self.continuation = continuation
    }

    package let cycle: UInt64
    package let examinedCount: Int
    package let quarantinedCount: Int
    package let quarantinedBytes: UInt64
    package let sweptCount: Int
    package let sweptBytes: UInt64
    package let leasedSkipCount: Int
    package let changedSkipCount: Int
    package let visitedEntryCount: Int
    package let readByteCount: UInt64
    package let writtenByteCount: UInt64
    package let selectionCount: Int
    package let repairedCount: Int
    package let tombstoneCount: Int
    package let sweptDigests: [String]
    package let continuation: CodeMapArtifactGCContinuation?

    package var isComplete: Bool {
        continuation == nil
    }
}

package struct CodeMapArtifactStoreMaintenanceIndexAccounting: Equatable {
    package init(
        recordOrderCount: Int,
        recordSetCount: Int,
        mutationGenerationCount: Int
    ) {
        self.recordOrderCount = recordOrderCount
        self.recordSetCount = recordSetCount
        self.mutationGenerationCount = mutationGenerationCount
    }

    package let recordOrderCount: Int
    package let recordSetCount: Int
    package let mutationGenerationCount: Int
}

package struct CodeMapArtifactReconciliationProgress: Equatable {
    package init(
        accounting: CodeMapArtifactStoreAccounting,
        visitedEntryCount: Int,
        readByteCount: UInt64,
        writtenByteCount: UInt64,
        repairedCount: Int,
        continuation: CodeMapArtifactGCContinuation?
    ) {
        self.accounting = accounting
        self.visitedEntryCount = visitedEntryCount
        self.readByteCount = readByteCount
        self.writtenByteCount = writtenByteCount
        self.repairedCount = repairedCount
        self.continuation = continuation
    }

    package let accounting: CodeMapArtifactStoreAccounting
    package let visitedEntryCount: Int
    package let readByteCount: UInt64
    package let writtenByteCount: UInt64
    package let repairedCount: Int
    package let continuation: CodeMapArtifactGCContinuation?

    package var isComplete: Bool {
        continuation == nil
    }
}

package enum CodeMapArtifactLeaseBusyReason: Equatable {
    case activeLeaseCountLimit
    case activeLeaseByteLimit
    case catalogLock
    case fileDescriptorLimit
}

package enum CodeMapArtifactLeaseError: Error, Equatable {
    case busy(CodeMapArtifactLeaseBusyReason)
    case foreignHandle
    case artifactMissing
    case artifactCorrupt
    case artifactChanged
    case accountingOverflow
}

package struct CodeMapArtifactLeaseReservation: Equatable {
    package init(
        token: UUID,
        scope: UUID,
        digest: String,
        byteCount: UInt64
    ) {
        self.token = token
        self.scope = scope
        self.digest = digest
        self.byteCount = byteCount
    }

    package let token: UUID
    package let scope: UUID
    package let digest: String
    package let byteCount: UInt64
}

/// All mutable admission state is protected by `lock`. Reservations are made
/// before any descriptor is opened and are released exactly once by the lease's
/// synchronous claim path, including deinitialization.
package final class CodeMapArtifactLeaseAdmission: @unchecked Sendable {
    private struct ScopedDigest: Hashable {
        let scope: UUID
        let digest: String
    }

    package static let processWide = CodeMapArtifactLeaseAdmission(
        maximumCount: CodeMapArtifactStorePolicy.default.maximumActiveLeaseCount,
        maximumBytes: CodeMapArtifactStorePolicy.default.maximumActiveLeaseBytes
    )

    package struct Snapshot: Equatable {
        package init(
            activeCount: Int,
            activeBytes: UInt64
        ) {
            self.activeCount = activeCount
            self.activeBytes = activeBytes
        }

        package let activeCount: Int
        package let activeBytes: UInt64
    }

    private let lock = NSLock()
    private let maximumCount: Int
    private let maximumBytes: UInt64
    private var reservations: [UUID: CodeMapArtifactLeaseReservation] = [:]
    private var countByDigest: [ScopedDigest: Int] = [:]
    private var activeBytes: UInt64 = 0
    private var accountingFailedClosed = false

    package init(maximumCount: Int, maximumBytes: UInt64) {
        self.maximumCount = maximumCount
        self.maximumBytes = maximumBytes
    }

    package func reserve(
        scope: UUID,
        digest: String,
        byteCount: UInt64
    ) throws -> CodeMapArtifactLeaseReservation {
        try lock.withLock {
            guard !accountingFailedClosed else {
                throw CodeMapArtifactLeaseError.accountingOverflow
            }
            guard reservations.count < maximumCount else {
                throw CodeMapArtifactLeaseError.busy(.activeLeaseCountLimit)
            }
            let (nextBytes, byteOverflow) = activeBytes.addingReportingOverflow(byteCount)
            guard !byteOverflow, nextBytes <= maximumBytes else {
                throw CodeMapArtifactLeaseError.busy(.activeLeaseByteLimit)
            }
            let scopedDigest = ScopedDigest(scope: scope, digest: digest)
            let currentDigestCount = countByDigest[scopedDigest, default: 0]
            let (nextDigestCount, countOverflow) = currentDigestCount.addingReportingOverflow(1)
            guard !countOverflow else {
                accountingFailedClosed = true
                throw CodeMapArtifactLeaseError.accountingOverflow
            }
            let reservation = CodeMapArtifactLeaseReservation(
                token: UUID(),
                scope: scope,
                digest: digest,
                byteCount: byteCount
            )
            guard reservations[reservation.token] == nil else {
                accountingFailedClosed = true
                throw CodeMapArtifactLeaseError.accountingOverflow
            }
            reservations[reservation.token] = reservation
            countByDigest[scopedDigest] = nextDigestCount
            activeBytes = nextBytes
            return reservation
        }
    }

    package func release(_ reservation: CodeMapArtifactLeaseReservation) {
        lock.withLock {
            guard reservations.removeValue(forKey: reservation.token) == reservation else { return }
            guard activeBytes >= reservation.byteCount,
                  let currentDigestCount = countByDigest[
                      ScopedDigest(scope: reservation.scope, digest: reservation.digest)
                  ],
                  currentDigestCount > 0
            else {
                accountingFailedClosed = true
                activeBytes = maximumBytes
                return
            }
            activeBytes -= reservation.byteCount
            let scopedDigest = ScopedDigest(scope: reservation.scope, digest: reservation.digest)
            if currentDigestCount == 1 {
                countByDigest.removeValue(forKey: scopedDigest)
            } else {
                countByDigest[scopedDigest] = currentDigestCount - 1
            }
        }
    }

    package func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(
                activeCount: reservations.count,
                activeBytes: accountingFailedClosed ? maximumBytes : activeBytes
            )
        }
    }
}

/// Mutable ownership is confined to `state` and every close/deinit races through
/// the same lock-protected claim, which returns each descriptor/reservation once.
package final class CodeMapArtifactLease: @unchecked Sendable {
    private struct State {
        var diskLease: CodeMapArtifactDiskLease?
        var admission: CodeMapArtifactLeaseAdmission?
        var reservation: CodeMapArtifactLeaseReservation?
    }

    package let handle: CodeMapArtifactHandle
    private let lock = NSLock()
    private var state: State

    fileprivate init(
        handle: CodeMapArtifactHandle,
        diskLease: CodeMapArtifactDiskLease,
        admission: CodeMapArtifactLeaseAdmission,
        reservation: CodeMapArtifactLeaseReservation
    ) {
        self.handle = handle
        state = State(diskLease: diskLease, admission: admission, reservation: reservation)
    }

    package func close() async {
        closeSynchronously()
    }

    package func closeSynchronously() {
        guard let claimed = claim() else { return }
        claimed.diskLease.close()
        claimed.admission.release(claimed.reservation)
    }

    deinit {
        closeSynchronously()
    }

    private func claim() -> (
        diskLease: CodeMapArtifactDiskLease,
        admission: CodeMapArtifactLeaseAdmission,
        reservation: CodeMapArtifactLeaseReservation
    )? {
        lock.withLock {
            guard let diskLease = state.diskLease,
                  let admission = state.admission,
                  let reservation = state.reservation
            else { return nil }
            state = State()
            return (diskLease, admission, reservation)
        }
    }
}

package actor CodeMapArtifactStore {
    private struct ResidentEntry {
        let handle: CodeMapArtifactHandle
        var accessSequence: UInt64
    }

    private struct ReconciliationDiagnostics {
        var scan = CodeMapArtifactCatalogScanDiagnostics()
        var missingPayloadCount = 0
        var corruptPayloadCount = 0
        var repairedOrphanArtifactCount = 0
    }

    private struct ReconciliationState {
        var catalogScan: CodeMapArtifactCatalogScanSession?
        var artifactScan: CodeMapArtifactCatalogScanSession?
        var candidates: [String: CodeMapArtifactCatalogRecord] = [:]
        var candidateOrder: [String] = []
        var unmatchedOffset = 0
        var cleanupOffset = 0
        var cleanupLimit = 0
        var seenDigests: Set<String> = []
        var selectionOrder: [String] = []
        var compactedOrder: [String] = []
        var compactedSet: Set<String> = []
        var compactedMutationGenerations: [String: UInt64] = [:]
        let startMutationGeneration: UInt64
    }

    private struct RecordHeap {
        var values: [CodeMapArtifactCatalogRecord] = []

        var minimum: CodeMapArtifactCatalogRecord? {
            values.first
        }

        mutating func insert(_ record: CodeMapArtifactCatalogRecord) {
            values.append(record)
            var index = values.count - 1
            while index > 0 {
                let parent = (index - 1) / 2
                guard CodeMapArtifactStore.gcOrder(values[index], values[parent]) else { break }
                values.swapAt(index, parent)
                index = parent
            }
        }
    }

    private struct PendingSweep {
        let candidate: CodeMapArtifactQuarantineCandidate
        let metadataByteCount: UInt64
    }

    private struct PendingQuarantineRepair {
        let epochSeconds: UInt64
        let shard: String
        let artifactName: String
        let byteCount: UInt64
    }

    private struct SweepHeap {
        var values: [PendingSweep] = []

        var minimum: PendingSweep? {
            values.first
        }

        mutating func insert(_ value: PendingSweep) {
            values.append(value)
            var index = values.count - 1
            while index > 0 {
                let parent = (index - 1) / 2
                guard Self.less(values[index], values[parent]) else { break }
                values.swapAt(index, parent)
                index = parent
            }
        }

        private static func less(_ lhs: PendingSweep, _ rhs: PendingSweep) -> Bool {
            let left = lhs.candidate.tombstone
            let right = rhs.candidate.tombstone
            return (left.epochSeconds, left.digest, left.token) <
                (right.epochSeconds, right.digest, right.token)
        }
    }

    private struct MaintenanceCycle {
        let id: UInt64
        let now: UInt64
        var collect: Bool
        var phase: CodeMapArtifactGCPhase = .flushTouches
        var reconciliation: ReconciliationState
        var selectionOffset = 0
        var selectionLimit = 0
        var heap = RecordHeap()
        var quarantineCatalogScan: CodeMapArtifactCatalogScanSession?
        var quarantineArtifactScan: CodeMapArtifactCatalogScanSession?
        var expectedQuarantineArtifacts: Set<String> = []
        var quarantineCount = 0
        var quarantineBytes: UInt64 = 0
        var recoveredQuarantineOrphanCount = 0
        var pendingSweepSelection: PendingSweep?
        var sweepHeap = SweepHeap()
        var presentQuarantineArtifacts: Set<String> = []
        var quarantineArtifactBytes: [String: UInt64] = [:]
        var pendingRepair: PendingQuarantineRepair?
        var retainedLivePrivateDeletionCount = 0
        var retainedLivePrivateDeletionBytes: UInt64 = 0
        var retainedQuarantinePrivateDeletionCount = 0
        var retainedQuarantinePrivateDeletionBytes: UInt64 = 0
        var workSequence = 0
    }

    private struct CallProgress {
        var examined = 0
        var quarantined = 0
        var quarantinedBytes: UInt64 = 0
        var swept = 0
        var sweptBytes: UInt64 = 0
        var leased = 0
        var changed = 0
        var visited = 0
        var readBytes: UInt64 = 0
        var writtenBytes: UInt64 = 0
        var selected = 0
        var repaired = 0
        var tombstones = 0
        var sweptDigests: [String] = []
    }

    private struct MaintenanceIOMetrics {
        var additionalReadByteCount: UInt64 = 0
        var metadataReadByteCount: UInt64 = 0
        var writtenByteCount: UInt64 = 0
        var failed = false
    }

    private let policy: CodeMapArtifactStorePolicy
    private let clock: CodeMapArtifactStoreClock
    private let storeIdentity = UUID()
    private let leaseAdmission: CodeMapArtifactLeaseAdmission
    private let leaseHooks: CodeMapArtifactLeaseHooks
    private let fileStore: CodeMapArtifactFileStore
    private let catalog: CodeMapArtifactCatalog
    private var records: [String: CodeMapArtifactCatalogRecord] = [:]
    private var recordOrder: [String] = []
    private var recordOrderSet: Set<String> = []
    private var residentPositive: [String: ResidentEntry] = [:]
    private var residentNegative: [String: ResidentEntry] = [:]
    private var pendingTouchSet: Set<String> = []
    private var pendingTouchOrder: [String] = []
    private var pendingTouchOffset = 0
    private var nextAccessSequence: UInt64 = 1
    private var nextMaintenanceCycle: UInt64 = 1
    private var maintenanceCycle: MaintenanceCycle?
    private var reconciliation = ReconciliationDiagnostics()
    private var mutationGeneration: UInt64 = 1
    private var mutationGenerationByDigest: [String: UInt64] = [:]
    private var livePositiveCount = 0
    private var livePositiveBytes: UInt64 = 0
    private var liveNegativeCount = 0
    private var liveNegativeBytes: UInt64 = 0
    private var liveReconciliationComplete = false
    private var quarantineInventoryComplete = false
    private var retainedLivePrivateDeletionCount = 0
    private var retainedLivePrivateDeletionBytes: UInt64 = 0
    private var retainedQuarantinePrivateDeletionCount = 0
    private var retainedQuarantinePrivateDeletionBytes: UInt64 = 0

    private var compoundMetadataWriteReservation: UInt64 {
        UInt64(policy.maximumMetadataRecordByteCount) * 2
    }

    private var compoundMetadataReadReservation: UInt64 {
        UInt64(policy.maximumMetadataRecordByteCount) * 2
    }

    package init(
        rootURL: URL,
        policy: CodeMapArtifactStorePolicy = .default,
        clock: CodeMapArtifactStoreClock = .system,
        removalHooks: CodeMapSecureFileRemovalHooks? = nil,
        leaseAdmission: CodeMapArtifactLeaseAdmission = CodeMapArtifactLeaseAdmission(
            maximumCount: CodeMapArtifactStorePolicy.default.maximumActiveLeaseCount,
            maximumBytes: CodeMapArtifactStorePolicy.default.maximumActiveLeaseBytes
        ),
        leaseHooks: CodeMapArtifactLeaseHooks = .none
    ) throws {
        self.policy = policy
        self.clock = clock
        self.leaseAdmission = leaseAdmission
        self.leaseHooks = leaseHooks
        fileStore = try CodeMapArtifactFileStore(
            rootURL: rootURL,
            containerPolicy: policy.containerPolicy,
            removalHooks: removalHooks
        )
        catalog = try CodeMapArtifactCatalog(rootURL: rootURL, policy: policy, removalHooks: removalHooks)
    }

    package func lookup(key: CodeMapArtifactKey) throws -> CodeMapArtifactLookupResult {
        let digest = key.storageDigestHex
        if var entry = residentPositive[digest] {
            touch(digest: digest)
            entry.accessSequence = currentSequence(for: digest)
            residentPositive[digest] = entry
            return .hit(source: .memory, handle: entry.handle)
        }
        if var entry = residentNegative[digest] {
            touch(digest: digest)
            entry.accessSequence = currentSequence(for: digest)
            residentNegative[digest] = entry
            return .hit(source: .memory, handle: entry.handle)
        }

        let now = clock.nowEpochSeconds()
        switch try fileStore.readVerified(key: key, quarantineCorruption: false) {
        case .corrupt:
            switch try catalog.liveRecord(key: key, quarantineCorruptionAt: now) {
            case let .record(record):
                if try catalog.quarantineCorruptPayload(
                    expectedRecord: record,
                    fileStore: fileStore,
                    epochSeconds: now
                ) == .completed {
                    incrementSaturating(&reconciliation.corruptPayloadCount)
                }
            case .missing, .corrupt:
                if try catalog.quarantineOrphanArtifact(
                    CodeMapArtifactOrphanCandidate(shard: key.shard, digest: digest),
                    fileStore: fileStore,
                    epochSeconds: now
                ) == .completed {
                    incrementSaturating(&reconciliation.corruptPayloadCount)
                }
            }
            removeRecord(digest: digest, localMutation: true)
            quarantineInventoryComplete = false
            return .miss

        case .miss:
            if case let .record(record) = try catalog.liveRecord(key: key, quarantineCorruptionAt: now) {
                if try catalog.quarantineMissingPayload(expectedRecord: record, epochSeconds: now) == .completed {
                    incrementSaturating(&reconciliation.missingPayloadCount)
                }
            }
            removeRecord(digest: digest, localMutation: true)
            quarantineInventoryComplete = false
            return .miss

        case let .hit(verified):
            let recordResult = try catalog.liveRecord(key: key, quarantineCorruptionAt: now)
            let record: CodeMapArtifactCatalogRecord
            if case let .record(existing) = recordResult,
               recordMatches(existing, key: key, verified: verified)
            {
                record = existing
            } else {
                if case let .record(existing) = recordResult {
                    _ = try catalog.quarantineMissingPayload(expectedRecord: existing, epochSeconds: now)
                }
                let repaired = makeRecord(key: key, verified: verified, now: now)
                record = try catalog.writeLiveRecord(repaired)
                incrementSaturating(&reconciliation.repairedOrphanArtifactCount)
                quarantineInventoryComplete = false
            }
            setRecord(record, localMutation: true)
            let handle = CodeMapArtifactHandle(
                key: key,
                verified: verified,
                storeIdentity: storeIdentity
            )
            cache(handle)
            touch(digest: digest)
            return .hit(source: .disk, handle: handle)
        }
    }

    package func insert(
        key: CodeMapArtifactKey,
        deterministicOutcome outcome: CodeMapSyntaxArtifactOutcome
    ) throws -> CodeMapArtifactInsertResult {
        let encodedContainer = try CodeMapArtifactContainer.encode(
            key: key,
            outcome: outcome,
            policy: policy.containerPolicy
        )
        let now = clock.nowEpochSeconds()
        let digest = key.storageDigestHex
        guard records[digest] != nil || records.count < policy.maximumCatalogRecordCount else {
            throw CodeMapArtifactCatalogError.boundedScanExceeded
        }
        if case .corrupt = try fileStore.readVerified(key: key, quarantineCorruption: false) {
            switch try catalog.liveRecord(key: key, quarantineCorruptionAt: now) {
            case let .record(record):
                _ = try catalog.quarantineCorruptPayload(
                    expectedRecord: record,
                    fileStore: fileStore,
                    epochSeconds: now
                )
            case .missing, .corrupt:
                _ = try catalog.quarantineOrphanArtifact(
                    CodeMapArtifactOrphanCandidate(shard: key.shard, digest: digest),
                    fileStore: fileStore,
                    epochSeconds: now
                )
            }
            removeRecord(digest: digest, localMutation: true)
            incrementSaturating(&reconciliation.corruptPayloadCount)
            quarantineInventoryComplete = false
        }

        let result: (CodeMapArtifactFileWriteResult, CodeMapArtifactVerifiedFile, CodeMapArtifactCatalogRecord) =
            try catalog.withInsertLocks(key: key) {
                let writeResult = try fileStore.writeAssumingMaintenanceLock(
                    key: key,
                    encodedContainer: encodedContainer,
                    quarantineEpochSeconds: now
                )
                guard case let .hit(verified) = try fileStore.readVerified(
                    key: key,
                    quarantineCorruption: false
                ) else { throw CodeMapArtifactCatalogError.invalidMetadata }
                let existing = records[digest]
                let incoming = CodeMapArtifactCatalogRecord(
                    key: key,
                    containerByteCount: UInt64(verified.containerByteCount),
                    payloadByteCount: UInt64(verified.payloadByteCount),
                    outcomeClass: CodeMapArtifactCatalogOutcomeClass(outcome: verified.outcome),
                    creationEpochSeconds: existing?.creationEpochSeconds ?? now,
                    lastAccessEpochSeconds: max(existing?.lastAccessEpochSeconds ?? now, now),
                    lastAccessSequence: takeSequence(),
                    state: .live
                )
                let merged = try catalog.writeLiveRecordAssumingMaintenanceLock(incoming)
                return (writeResult, verified, merged)
            }
        setRecord(result.2, localMutation: true)
        pendingTouchSet.remove(digest)
        cache(CodeMapArtifactHandle(
            key: key,
            verified: result.1,
            storeIdentity: storeIdentity
        ))
        return result.0 == .inserted ? .inserted : .alreadyPresent
    }

    package func lease(handle: CodeMapArtifactHandle) throws -> CodeMapArtifactLease {
        guard !Task.isCancelled else { throw CancellationError() }
        guard handle.storeIdentity == storeIdentity else {
            throw CodeMapArtifactLeaseError.foreignHandle
        }

        let reservation = try leaseAdmission.reserve(
            scope: storeIdentity,
            digest: handle.key.storageDigestHex,
            byteCount: handle.containerByteCount
        )
        do {
            guard !Task.isCancelled else { throw CancellationError() }
            try leaseHooks.beforeDescriptorOpen()
            let diskLease: CodeMapArtifactDiskLease
            do {
                diskLease = try catalog.acquireSharedLease(key: handle.key)
            } catch let error as CodeMapArtifactCatalogError
                where error == .ioFailure(operation: "lease-busy", code: EWOULDBLOCK)
            {
                throw CodeMapArtifactLeaseError.busy(.catalogLock)
            }
            do {
                leaseHooks.afterDescriptorOpen()
                guard !Task.isCancelled else { throw CancellationError() }
                try validateLeasePresence(handle: handle)
                guard !Task.isCancelled else { throw CancellationError() }
                return CodeMapArtifactLease(
                    handle: handle,
                    diskLease: diskLease,
                    admission: leaseAdmission,
                    reservation: reservation
                )
            } catch {
                diskLease.close()
                throw error
            }
        } catch {
            leaseAdmission.release(reservation)
            throw mapLeaseAcquisitionError(error)
        }
    }

    private func mapLeaseAcquisitionError(_ error: Error) -> Error {
        let code: Int32? = switch error {
        case let CodeMapArtifactCatalogError.ioFailure(_, code): code
        case let CodeMapArtifactFileStoreError.ioFailure(_, code): code
        default: nil
        }
        guard code == EMFILE || code == ENFILE else { return error }
        return CodeMapArtifactLeaseError.busy(.fileDescriptorLimit)
    }

    private func validateLeasePresence(handle: CodeMapArtifactHandle) throws {
        let verified: CodeMapArtifactVerifiedFile
        switch try fileStore.readVerified(key: handle.key, quarantineCorruption: false) {
        case .miss:
            throw CodeMapArtifactLeaseError.artifactMissing
        case .corrupt:
            throw CodeMapArtifactLeaseError.artifactCorrupt
        case let .hit(current):
            verified = current
        }
        guard verified.outcome == handle.outcome,
              UInt64(verified.payloadByteCount) == handle.payloadByteCount,
              UInt64(verified.containerByteCount) == handle.containerByteCount
        else {
            throw CodeMapArtifactLeaseError.artifactChanged
        }
        switch try catalog.liveRecord(key: handle.key, quarantineCorruptionAt: clock.nowEpochSeconds()) {
        case .missing:
            throw CodeMapArtifactLeaseError.artifactMissing
        case .corrupt:
            throw CodeMapArtifactLeaseError.artifactCorrupt
        case let .record(record):
            guard recordMatches(record, key: handle.key, verified: verified) else {
                throw CodeMapArtifactLeaseError.artifactChanged
            }
        }
    }

    package func accounting() -> CodeMapArtifactStoreAccounting {
        let leaseAccounting = leaseAdmission.snapshot()
        return CodeMapArtifactStoreAccounting(
            livePositiveCount: livePositiveCount,
            livePositiveBytes: livePositiveBytes,
            liveNegativeCount: liveNegativeCount,
            liveNegativeBytes: liveNegativeBytes,
            quarantinedCount: reconciliation.scan.quarantineRecordCount,
            quarantinedBytes: reconciliation.scan.quarantineContainerBytes,
            residentPositiveCount: residentPositive.count,
            residentPositiveBytes: residentPositive.values.reduce(UInt64(0)) {
                addingSaturating($0, $1.handle.estimatedResidentByteCount)
            },
            residentNegativeCount: residentNegative.count,
            residentNegativeBytes: residentNegative.values.reduce(UInt64(0)) {
                addingSaturating($0, $1.handle.estimatedResidentByteCount)
            },
            activeLeaseCount: leaseAccounting.activeCount,
            activeLeaseBytes: leaseAccounting.activeBytes,
            pendingAccessTouchCount: pendingTouchSet.count,
            corruptMetadataCount: reconciliation.scan.corruptMetadataCount,
            corruptPayloadCount: reconciliation.corruptPayloadCount,
            missingPayloadCount: reconciliation.missingPayloadCount,
            repairedOrphanArtifactCount: reconciliation.repairedOrphanArtifactCount,
            observedOrphanArtifactCount: reconciliation.scan.orphanArtifactCount,
            ignoredTemporaryCount: reconciliation.scan.ignoredTemporaryCount,
            removedTemporaryCount: reconciliation.scan.removedTemporaryCount,
            retainedPrivateDeletionCount: addingSaturating(
                retainedLivePrivateDeletionCount,
                retainedQuarantinePrivateDeletionCount
            ),
            retainedPrivateDeletionBytes: addingSaturating(
                retainedLivePrivateDeletionBytes,
                retainedQuarantinePrivateDeletionBytes
            ),
            recoveredPrivateDeletionCount: reconciliation.scan.recoveredPrivateDeletionCount,
            recoveredPrivateDeletionBytes: reconciliation.scan.recoveredPrivateDeletionBytes,
            quarantineOrphanCount: reconciliation.scan.quarantineOrphanCount,
            liveReconciliationComplete: liveReconciliationComplete,
            quarantineInventoryComplete: quarantineInventoryComplete
        )
    }

    private func makeRecord(
        key: CodeMapArtifactKey,
        verified: CodeMapArtifactVerifiedFile,
        now: UInt64
    ) -> CodeMapArtifactCatalogRecord {
        CodeMapArtifactCatalogRecord(
            key: key,
            containerByteCount: UInt64(verified.containerByteCount),
            payloadByteCount: UInt64(verified.payloadByteCount),
            outcomeClass: CodeMapArtifactCatalogOutcomeClass(outcome: verified.outcome),
            creationEpochSeconds: now,
            lastAccessEpochSeconds: now,
            lastAccessSequence: takeSequence(),
            state: .live
        )
    }

    private func recordMatches(
        _ record: CodeMapArtifactCatalogRecord,
        key: CodeMapArtifactKey,
        verified: CodeMapArtifactVerifiedFile
    ) -> Bool {
        record.key == key &&
            record.containerByteCount == UInt64(verified.containerByteCount) &&
            record.payloadByteCount == UInt64(verified.payloadByteCount) &&
            record.outcomeClass == CodeMapArtifactCatalogOutcomeClass(outcome: verified.outcome)
    }

    private func setRecord(_ record: CodeMapArtifactCatalogRecord, localMutation: Bool) {
        let digest = record.digest
        guard records[digest] != nil || records.count < policy.maximumCatalogRecordCount else { return }
        if let old = records[digest] {
            removeAccounting(old)
        }
        records[digest] = record
        addAccounting(record)
        if recordOrderSet.insert(digest).inserted {
            compactMaintenanceIndexesIfNeeded()
            recordOrder.append(digest)
        }
        if localMutation {
            markMutation(digest)
        }
    }

    private func removeRecord(digest: String, localMutation: Bool) {
        let removed = records.removeValue(forKey: digest)
        if let removed {
            removeAccounting(removed)
        }
        recordOrderSet.remove(digest)
        if localMutation, removed != nil {
            markMutation(digest)
        }
        compactMaintenanceIndexesIfNeeded()
    }

    private func addAccounting(_ record: CodeMapArtifactCatalogRecord) {
        if record.outcomeClass == .positive {
            incrementSaturating(&livePositiveCount)
            livePositiveBytes = addingSaturating(livePositiveBytes, record.containerByteCount)
        } else {
            incrementSaturating(&liveNegativeCount)
            liveNegativeBytes = addingSaturating(liveNegativeBytes, record.containerByteCount)
        }
    }

    private func removeAccounting(_ record: CodeMapArtifactCatalogRecord) {
        if record.outcomeClass == .positive {
            livePositiveCount = max(0, livePositiveCount - 1)
            livePositiveBytes = subtractingFloor(livePositiveBytes, record.containerByteCount)
        } else {
            liveNegativeCount = max(0, liveNegativeCount - 1)
            liveNegativeBytes = subtractingFloor(liveNegativeBytes, record.containerByteCount)
        }
    }

    private func markMutation(_ digest: String) {
        if mutationGenerationByDigest[digest] == nil,
           mutationGenerationByDigest.count >= policy.maximumCatalogRecordCount
        {
            abortMaintenanceAndCompactIndexes()
        }
        mutationGeneration = successor(mutationGeneration)
        mutationGenerationByDigest[digest] = mutationGeneration
    }

    private func compactMaintenanceIndexesIfNeeded() {
        let limit = policy.maximumCatalogRecordCount > Int.max / 2
            ? Int.max
            : policy.maximumCatalogRecordCount * 2
        guard recordOrder.count >= limit else { return }
        abortMaintenanceAndCompactIndexes()
    }

    private func abortMaintenanceAndCompactIndexes() {
        maintenanceCycle = nil
        recordOrder = recordOrder.filter { recordOrderSet.contains($0) }
        if recordOrder.count != recordOrderSet.count {
            recordOrder = records.keys.sorted()
            recordOrderSet = Set(recordOrder)
        }
        mutationGenerationByDigest = mutationGenerationByDigest.filter { records[$0.key] != nil }
        if mutationGenerationByDigest.count >= policy.maximumCatalogRecordCount {
            mutationGenerationByDigest.removeAll(keepingCapacity: true)
        }
        liveReconciliationComplete = false
        quarantineInventoryComplete = false
    }

    private static func gcOrder(
        _ lhs: CodeMapArtifactCatalogRecord,
        _ rhs: CodeMapArtifactCatalogRecord
    ) -> Bool {
        (lhs.lastAccessEpochSeconds, lhs.lastAccessSequence, lhs.creationEpochSeconds, lhs.digest) <
            (rhs.lastAccessEpochSeconds, rhs.lastAccessSequence, rhs.creationEpochSeconds, rhs.digest)
    }

    private func cache(_ handle: CodeMapArtifactHandle) {
        let digest = handle.key.storageDigestHex
        let entry = ResidentEntry(handle: handle, accessSequence: takeSequence())
        if CodeMapArtifactCatalogOutcomeClass(outcome: handle.outcome) == .positive {
            residentPositive[digest] = entry
            residentNegative.removeValue(forKey: digest)
            enforceResidentLimit(
                entries: &residentPositive,
                countLimit: policy.residentPositiveEntryLimit,
                byteLimit: policy.residentPositiveByteLimit
            )
        } else {
            residentNegative[digest] = entry
            residentPositive.removeValue(forKey: digest)
            enforceResidentLimit(
                entries: &residentNegative,
                countLimit: policy.residentNegativeEntryLimit,
                byteLimit: policy.residentNegativeByteLimit
            )
        }
    }

    private func enforceResidentLimit(
        entries: inout [String: ResidentEntry],
        countLimit: Int,
        byteLimit: UInt64
    ) {
        while entries.count > countLimit ||
            entries.values.reduce(UInt64(0), {
                addingSaturating($0, $1.handle.estimatedResidentByteCount)
            }) > byteLimit
        {
            guard let victim = entries.min(by: {
                ($0.value.accessSequence, $0.key) < ($1.value.accessSequence, $1.key)
            }) else { return }
            entries.removeValue(forKey: victim.key)
        }
    }

    private func touch(digest: String) {
        guard var record = records[digest] else { return }
        record.lastAccessEpochSeconds = max(record.creationEpochSeconds, clock.nowEpochSeconds())
        record.lastAccessSequence = takeSequence()
        setRecord(record, localMutation: true)
        if pendingTouchSet.insert(digest).inserted {
            pendingTouchOrder.append(digest)
        }
    }

    private func currentSequence(for digest: String) -> UInt64 {
        records[digest]?.lastAccessSequence ?? 0
    }

    private func takeSequence() -> UInt64 {
        let result = nextAccessSequence
        nextAccessSequence = successor(nextAccessSequence)
        return result
    }

    private func successor(_ value: UInt64) -> UInt64 {
        value == UInt64.max ? UInt64.max : value + 1
    }

    private func charge(
        _ cycle: inout MaintenanceCycle,
        _ remaining: inout Int,
        _ progress: inout CallProgress
    ) {
        remaining -= 1
        cycle.workSequence = addingSaturating(cycle.workSequence, 1)
        incrementSaturating(&progress.examined)
    }

    private func incrementSaturating(_ value: inout Int) {
        value = addingSaturating(value, 1)
    }

    private func addingSaturating(_ lhs: Int, _ rhs: Int) -> Int {
        let (result, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : result
    }

    private func addingSaturating(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (result, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : result
    }

    private func subtractingFloor(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        lhs >= rhs ? lhs - rhs : 0
    }
}
