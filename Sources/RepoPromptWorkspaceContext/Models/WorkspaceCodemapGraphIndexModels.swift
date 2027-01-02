import Foundation
import RepoPromptCodeMapCore
import RepoPromptPersistence

/// Bounded catalog paging and writer contracts owned directly by the graph index.
struct WorkspaceCodemapGraphIndexCatalogToken: Hashable {
    let rootEpoch: WorkspaceCodemapRootEpoch
    let topologyGeneration: UInt64
    let appliedIndexGeneration: UInt64
    let catalogGeneration: UInt64
    let ingressGeneration: UInt64
    let graphIndexInvalidationGeneration: UInt64
}

struct WorkspaceCodemapGraphIndexCatalogCursor: Hashable {
    let standardizedRelativePath: String
    let fileID: UUID
}

struct WorkspaceCodemapGraphIndexCatalogCandidate: Hashable {
    let identity: WorkspaceCodemapArtifactBindingIdentity
    let language: LanguageType
    let requestGeneration: UInt64
    let pathGeneration: UInt64
}

struct WorkspaceCodemapGraphIndexCatalogPageRequest: Hashable {
    let rootEpoch: WorkspaceCodemapRootEpoch
    let token: WorkspaceCodemapGraphIndexCatalogToken?
    let cursor: WorkspaceCodemapGraphIndexCatalogCursor?
    let maximumEntryCount: Int
    let maximumPathByteCount: UInt64

    init(
        rootEpoch: WorkspaceCodemapRootEpoch,
        token: WorkspaceCodemapGraphIndexCatalogToken?,
        cursor: WorkspaceCodemapGraphIndexCatalogCursor?,
        maximumEntryCount: Int,
        maximumPathByteCount: UInt64
    ) {
        precondition(maximumEntryCount > 0)
        precondition(maximumPathByteCount > 0)
        precondition(token == nil || token?.rootEpoch == rootEpoch)
        precondition(cursor == nil || token != nil)
        self.rootEpoch = rootEpoch
        self.token = token
        self.cursor = cursor
        self.maximumEntryCount = maximumEntryCount
        self.maximumPathByteCount = maximumPathByteCount
    }
}

enum WorkspaceCodemapGraphIndexCatalogPageError: Error, Hashable {
    case rootMismatch
    case tokenMismatch
    case entryLimit(attempted: Int, limit: Int)
    case pathByteLimit(attempted: UInt64, limit: UInt64)
    case duplicateFileID(UUID)
    case nonCanonicalOrder
    case cursorOrder
    case endCursorMismatch
    case continuationCursorMismatch
    case supportedCandidateCountMismatch
    case pathByteCountOverflow
}

struct WorkspaceCodemapGraphIndexCatalogPage: Hashable {
    let token: WorkspaceCodemapGraphIndexCatalogToken
    let entries: [WorkspaceCodemapGraphIndexCatalogCandidate]
    let nextCursor: WorkspaceCodemapGraphIndexCatalogCursor?
    let isEnd: Bool
    let pathByteCount: UInt64
    let supportedCandidateCountThroughPage: UInt64
    let projectedSupportedCandidateTotal: UInt64

    private init(
        token: WorkspaceCodemapGraphIndexCatalogToken,
        entries: [WorkspaceCodemapGraphIndexCatalogCandidate],
        nextCursor: WorkspaceCodemapGraphIndexCatalogCursor?,
        isEnd: Bool,
        pathByteCount: UInt64,
        supportedCandidateCountThroughPage: UInt64,
        projectedSupportedCandidateTotal: UInt64
    ) {
        self.token = token
        self.entries = entries
        self.nextCursor = nextCursor
        self.isEnd = isEnd
        self.pathByteCount = pathByteCount
        self.supportedCandidateCountThroughPage = supportedCandidateCountThroughPage
        self.projectedSupportedCandidateTotal = projectedSupportedCandidateTotal
    }

    static func validated(
        request: WorkspaceCodemapGraphIndexCatalogPageRequest,
        token: WorkspaceCodemapGraphIndexCatalogToken,
        entries: [WorkspaceCodemapGraphIndexCatalogCandidate],
        nextCursor: WorkspaceCodemapGraphIndexCatalogCursor?,
        isEnd: Bool,
        supportedCandidateCountThroughPage: UInt64,
        projectedSupportedCandidateTotal: UInt64
    ) -> Result<Self, WorkspaceCodemapGraphIndexCatalogPageError> {
        guard token.rootEpoch == request.rootEpoch else { return .failure(.rootMismatch) }
        guard request.token == nil || request.token == token else { return .failure(.tokenMismatch) }
        guard entries.count <= request.maximumEntryCount else {
            return .failure(.entryLimit(attempted: entries.count, limit: request.maximumEntryCount))
        }

        var fileIDs = Set<UUID>()
        var previous = request.cursor
        var pathByteCount: UInt64 = 0
        for entry in entries {
            guard entry.identity.rootID == token.rootEpoch.rootID,
                  entry.identity.rootLifetimeID == token.rootEpoch.rootLifetimeID
            else { return .failure(.rootMismatch) }
            guard fileIDs.insert(entry.identity.fileID).inserted else {
                return .failure(.duplicateFileID(entry.identity.fileID))
            }
            let cursor = WorkspaceCodemapGraphIndexCatalogCursor(
                standardizedRelativePath: entry.identity.standardizedRelativePath,
                fileID: entry.identity.fileID
            )
            if let previous {
                guard workspaceCodemapGraphIndexCatalogKeyPrecedes(previous, cursor) else {
                    return .failure(request.cursor == previous ? .cursorOrder : .nonCanonicalOrder)
                }
            }
            previous = cursor
            guard let byteCount = UInt64(exactly: entry.identity.standardizedRelativePath.utf8.count) else {
                return .failure(.pathByteCountOverflow)
            }
            let (nextPathByteCount, overflow) = pathByteCount.addingReportingOverflow(byteCount)
            guard !overflow else { return .failure(.pathByteCountOverflow) }
            pathByteCount = nextPathByteCount
        }
        guard pathByteCount <= request.maximumPathByteCount else {
            return .failure(.pathByteLimit(
                attempted: pathByteCount,
                limit: request.maximumPathByteCount
            ))
        }
        if isEnd {
            guard nextCursor == nil else { return .failure(.endCursorMismatch) }
        } else {
            guard let last = previous, last != request.cursor, nextCursor == last else {
                return .failure(.continuationCursorMismatch)
            }
        }
        guard request.cursor != nil || supportedCandidateCountThroughPage == UInt64(entries.count) else {
            return .failure(.supportedCandidateCountMismatch)
        }
        guard supportedCandidateCountThroughPage >= UInt64(entries.count),
              projectedSupportedCandidateTotal >= supportedCandidateCountThroughPage,
              !isEnd || projectedSupportedCandidateTotal == supportedCandidateCountThroughPage
        else {
            return .failure(.supportedCandidateCountMismatch)
        }
        return .success(Self(
            token: token,
            entries: entries,
            nextCursor: nextCursor,
            isEnd: isEnd,
            pathByteCount: pathByteCount,
            supportedCandidateCountThroughPage: supportedCandidateCountThroughPage,
            projectedSupportedCandidateTotal: projectedSupportedCandidateTotal
        ))
    }
}

enum WorkspaceCodemapGraphIndexCatalogUnavailableReason: Hashable {
    case rootNotCurrent
    case catalogNotReady
    case catalogUnavailable
}

enum WorkspaceCodemapGraphIndexCatalogPageDisposition: Hashable {
    case page(WorkspaceCodemapGraphIndexCatalogPage)
    case stale
    case unavailable(WorkspaceCodemapGraphIndexCatalogUnavailableReason)
}

enum WorkspaceCodemapGraphIndexCatalogTokenDisposition: Hashable {
    case current
    case stale
    case unavailable(WorkspaceCodemapGraphIndexCatalogUnavailableReason)
}

private func workspaceCodemapGraphIndexCatalogKeyPrecedes(
    _ lhs: WorkspaceCodemapGraphIndexCatalogCursor,
    _ rhs: WorkspaceCodemapGraphIndexCatalogCursor
) -> Bool {
    if lhs.standardizedRelativePath != rhs.standardizedRelativePath {
        return lhs.standardizedRelativePath.utf8.lexicographicallyPrecedes(
            rhs.standardizedRelativePath.utf8
        )
    }
    return lhs.fileID.uuidString.utf8.lexicographicallyPrecedes(rhs.fileID.uuidString.utf8)
}

package enum WorkspaceCodemapGraphIndexLaunchPhase: Hashable {
    case notScheduled
    case eligibilityQueued
    case setupJoining
    case engineScheduling
    case handedOff
    case terminalUnavailable
    case transientRetry
    case retryExhausted
    case cancelled
    case superseded
}

package enum WorkspaceCodemapGraphIndexPhase: Hashable {
    case scheduled
    case waitingForAdmission
    case readingCatalogPage
    case loadingEnvelopes
    case classifyingBatch
    case resolvingArtifacts
    case stagingManifestCache
    case publishingGraphChanges
    case checkpointed
    case persistingManifestCache
    case suspendedBusy
    case budgetLimited
    case retryExhausted
    case complete
    case cancelled
    case superseded
}

struct WorkspaceCodemapGraphIndexGeneration: Hashable {
    let catalogToken: WorkspaceCodemapGraphIndexCatalogToken
    let rootAuthority: WorkspaceCodemapRootAuthorityToken
    let contributionGeneration: WorkspaceCodemapSelectionGraphContributionGeneration
    let schemaVersion: UInt32
    let policyVersion: UInt32

    init(
        catalogToken: WorkspaceCodemapGraphIndexCatalogToken,
        rootAuthority: WorkspaceCodemapRootAuthorityToken,
        contributionGeneration: WorkspaceCodemapSelectionGraphContributionGeneration,
        schemaVersion: UInt32 = CodeMapSelectionGraphContribution.currentSchemaVersion,
        policyVersion: UInt32 = CodeMapSelectionGraphContribution.currentPolicyVersion
    ) {
        precondition(schemaVersion > 0)
        precondition(policyVersion > 0)
        self.catalogToken = catalogToken
        self.rootAuthority = rootAuthority
        self.contributionGeneration = contributionGeneration
        self.schemaVersion = schemaVersion
        self.policyVersion = policyVersion
    }

    var rootEpoch: WorkspaceCodemapRootEpoch {
        catalogToken.rootEpoch
    }

    var catalogGeneration: UInt64 {
        catalogToken.catalogGeneration
    }
}

enum WorkspaceCodemapGraphIndexEntryOutcome: Hashable {
    case contributed(CodeMapSelectionGraphContribution)
    case empty(CodeMapSelectionGraphContribution)
    case terminalArtifact(WorkspaceCodemapGraphTerminalArtifactReason)
    case terminalExcluded(WorkspaceCodemapGraphTerminalExclusionReason)
}

struct WorkspaceCodemapGraphIndexEntry: Hashable {
    let identity: WorkspaceCodemapArtifactBindingIdentity
    let requestGeneration: UInt64
    let pathGeneration: UInt64
    let pipelineIdentity: CodeMapPipelineIdentity
    let outcome: WorkspaceCodemapGraphIndexEntryOutcome
}

enum WorkspaceCodemapGraphIndexAccountingField: Hashable {
    case supportedCandidates
    case processedCandidates
    case contributed
    case empty
    case terminalArtifacts
    case terminalExcluded
    case transient
    case catalogPages
    case catalogPathBytes
    case publishedGraphChanges
    case publishedGraphChangeBytes
    case retainedPathBytes
    case retainedSourceBytes
    case retainedGraphIndexBytes
    case stagedGraphBytes
    case residentGraphBytes
    case queuedManifestMutationBytes
}

enum WorkspaceCodemapGraphIndexAccountingError: Error, Hashable {
    case overflow(WorkspaceCodemapGraphIndexAccountingField)
    case underflow(WorkspaceCodemapGraphIndexAccountingField)
}

package struct WorkspaceCodemapGraphIndexCounts: Hashable {
    static let zero = Self(
        supportedCandidateCount: 0,
        processedCandidateCount: 0,
        contributedCount: 0,
        emptyCount: 0,
        terminalArtifactCount: 0,
        terminalExcludedCount: 0,
        transientCount: 0
    )

    package let supportedCandidateCount: UInt64
    package let processedCandidateCount: UInt64
    package let contributedCount: UInt64
    package let emptyCount: UInt64
    package let terminalArtifactCount: UInt64
    package let terminalExcludedCount: UInt64
    package let transientCount: UInt64

    func adding(
        _ other: Self
    ) -> Result<Self, WorkspaceCodemapGraphIndexAccountingError> {
        do {
            return try .success(Self(
                supportedCandidateCount: graphIndexAdding(
                    supportedCandidateCount,
                    other.supportedCandidateCount,
                    field: .supportedCandidates
                ),
                processedCandidateCount: graphIndexAdding(
                    processedCandidateCount,
                    other.processedCandidateCount,
                    field: .processedCandidates
                ),
                contributedCount: graphIndexAdding(
                    contributedCount,
                    other.contributedCount,
                    field: .contributed
                ),
                emptyCount: graphIndexAdding(emptyCount, other.emptyCount, field: .empty),
                terminalArtifactCount: graphIndexAdding(
                    terminalArtifactCount,
                    other.terminalArtifactCount,
                    field: .terminalArtifacts
                ),
                terminalExcludedCount: graphIndexAdding(
                    terminalExcludedCount,
                    other.terminalExcludedCount,
                    field: .terminalExcluded
                ),
                transientCount: graphIndexAdding(
                    transientCount,
                    other.transientCount,
                    field: .transient
                )
            ))
        } catch let error as WorkspaceCodemapGraphIndexAccountingError {
            return .failure(error)
        } catch {
            preconditionFailure("Unexpected graph-index accounting error: \(error)")
        }
    }
}

struct WorkspaceCodemapGraphIndexCatalogCompletion: Hashable {
    let token: WorkspaceCodemapGraphIndexCatalogToken
    let finalCursor: WorkspaceCodemapGraphIndexCatalogCursor?
    package let supportedCandidateCount: UInt64
}

package struct WorkspaceCodemapGraphIndexRetry: Hashable {
    package let attempt: UInt64
    package let retryAfterMilliseconds: UInt64?
    package let nextEligibleAdmissionUptimeNanoseconds: UInt64?
}

struct WorkspaceCodemapGraphIndexInBatchProgress: Hashable {
    let batchID: UUID
    let acceptedProcessedCandidateBaseline: UInt64
    let resolvedCandidateCount: UInt64
    let candidateCount: UInt64

    init(
        batchID: UUID,
        acceptedProcessedCandidateBaseline: UInt64,
        resolvedCandidateCount: UInt64,
        candidateCount: UInt64
    ) {
        precondition(resolvedCandidateCount <= candidateCount)
        precondition(acceptedProcessedCandidateBaseline <= UInt64.max - resolvedCandidateCount)
        self.batchID = batchID
        self.acceptedProcessedCandidateBaseline = acceptedProcessedCandidateBaseline
        self.resolvedCandidateCount = resolvedCandidateCount
        self.candidateCount = candidateCount
    }
}

package struct WorkspaceCodemapGraphIndexProgress: Hashable {
    static let notStarted = Self(
        phase: .scheduled,
        counts: .zero,
        catalogPageCount: 0,
        catalogPathByteCount: 0,
        publishedGraphChangeCount: 0,
        publishedGraphChangeByteCount: 0,
        catalogCompletion: nil
    )

    let phase: WorkspaceCodemapGraphIndexPhase
    package let counts: WorkspaceCodemapGraphIndexCounts
    let catalogPageCount: UInt64
    let catalogPathByteCount: UInt64
    package let publishedGraphChangeCount: UInt64
    package let publishedGraphChangeByteCount: UInt64
    let catalogCompletion: WorkspaceCodemapGraphIndexCatalogCompletion?

    func advancing(
        to phase: WorkspaceCodemapGraphIndexPhase,
        by delta: WorkspaceCodemapGraphIndexProgressDelta,
        catalogCompletion: WorkspaceCodemapGraphIndexCatalogCompletion? = nil
    ) -> Result<Self, WorkspaceCodemapGraphIndexAccountingError> {
        let counts: WorkspaceCodemapGraphIndexCounts
        switch self.counts.adding(delta.counts) {
        case let .success(value):
            counts = value
        case let .failure(error):
            return .failure(error)
        }
        do {
            return try .success(Self(
                phase: phase,
                counts: counts,
                catalogPageCount: graphIndexAdding(
                    catalogPageCount,
                    delta.catalogPageCount,
                    field: .catalogPages
                ),
                catalogPathByteCount: graphIndexAdding(
                    catalogPathByteCount,
                    delta.catalogPathByteCount,
                    field: .catalogPathBytes
                ),
                publishedGraphChangeCount: graphIndexAdding(
                    publishedGraphChangeCount,
                    delta.publishedGraphChangeCount,
                    field: .publishedGraphChanges
                ),
                publishedGraphChangeByteCount: graphIndexAdding(
                    publishedGraphChangeByteCount,
                    delta.publishedGraphChangeByteCount,
                    field: .publishedGraphChangeBytes
                ),
                catalogCompletion: catalogCompletion ?? self.catalogCompletion
            ))
        } catch let error as WorkspaceCodemapGraphIndexAccountingError {
            return .failure(error)
        } catch {
            preconditionFailure("Unexpected graph-index progress error: \(error)")
        }
    }
}

struct WorkspaceCodemapGraphIndexProgressDelta: Hashable {
    static let zero = Self(
        counts: .zero,
        catalogPageCount: 0,
        catalogPathByteCount: 0,
        publishedGraphChangeCount: 0,
        publishedGraphChangeByteCount: 0
    )

    package let counts: WorkspaceCodemapGraphIndexCounts
    let catalogPageCount: UInt64
    let catalogPathByteCount: UInt64
    package let publishedGraphChangeCount: UInt64
    package let publishedGraphChangeByteCount: UInt64
}

enum WorkspaceCodemapGraphIndexByteAccounting {
    static let headerByteCount: UInt64 = 128

    static func entryByteCount(
        _ entry: WorkspaceCodemapGraphIndexEntry
    ) -> Result<UInt64, WorkspaceCodemapGraphIndexAccountingError> {
        do {
            var bytes: UInt64 = 160
            bytes = try add(bytes, entry.identity.standardizedRootPath.utf8.count)
            bytes = try add(bytes, entry.identity.standardizedRelativePath.utf8.count)
            bytes = try add(bytes, entry.identity.standardizedFullPath.utf8.count)
            bytes = try add(bytes, entry.pipelineIdentity.canonicalByteCount)
            switch entry.outcome {
            case let .contributed(contribution), let .empty(contribution):
                bytes = try add(bytes, contribution.artifactKey.canonicalByteCount)
                bytes = try add(bytes, UInt64(CodeMapSHA256Digest.byteCount))
                for name in contribution.sortedUniqueDefinitions {
                    bytes = try add(bytes, UInt64(16))
                    bytes = try add(bytes, name.utf8.count)
                }
                for name in contribution.sortedUniqueReferences {
                    bytes = try add(bytes, UInt64(16))
                    bytes = try add(bytes, name.utf8.count)
                }
            case .terminalArtifact, .terminalExcluded:
                bytes = try add(bytes, UInt64(8))
            }
            return .success(bytes)
        } catch let error as WorkspaceCodemapGraphIndexAccountingError {
            return .failure(error)
        } catch {
            preconditionFailure("Unexpected graph-index byte-accounting error: \(error)")
        }
    }

    static func adding(
        _ lhs: UInt64,
        _ rhs: UInt64
    ) -> Result<UInt64, WorkspaceCodemapGraphIndexAccountingError> {
        let (next, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else {
            return .failure(.overflow(.stagedGraphBytes))
        }
        return .success(next)
    }

    static func normalizedByteCount(
        entries: [WorkspaceCodemapGraphIndexEntry]
    ) -> Result<UInt64, WorkspaceCodemapGraphIndexAccountingError> {
        var bytes = headerByteCount
        for entry in entries {
            switch entryByteCount(entry) {
            case let .success(entryBytes):
                switch adding(bytes, entryBytes) {
                case let .success(next):
                    bytes = next
                case let .failure(error):
                    return .failure(error)
                }
            case let .failure(error):
                return .failure(error)
            }
        }
        return .success(bytes)
    }

    private static func add(_ current: UInt64, _ value: Int) throws -> UInt64 {
        guard let converted = UInt64(exactly: value) else {
            throw WorkspaceCodemapGraphIndexAccountingError.overflow(.stagedGraphBytes)
        }
        return try add(current, converted)
    }

    private static func add(_ current: UInt64, _ value: UInt64) throws -> UInt64 {
        let (next, overflow) = current.addingReportingOverflow(value)
        guard !overflow else {
            throw WorkspaceCodemapGraphIndexAccountingError.overflow(.stagedGraphBytes)
        }
        return next
    }
}

package enum WorkspaceCodemapGraphIndexBudgetDimension: Hashable {
    case catalogEntries
    case catalogPathBytes
    case activeBatches
    case retainedSourceBytes
    case retainedGraphIndexBytes
    case stagedGraphBytes
    case residentGraph(WorkspaceCodemapSelectionGraphSizeDimension)
    case queuedManifestMutationBytes
}

package struct WorkspaceCodemapGraphIndexBudget: Hashable {
    package let dimension: WorkspaceCodemapGraphIndexBudgetDimension
    package let attempted: UInt64
    package let limit: UInt64

    package var terminalMessage: String {
        "Code Map indexing stopped at the \(dimension) budget (attempted \(attempted), limit \(limit)). This generation cannot be resumed with Retry."
    }
}

package struct WorkspaceCodemapGraphIndexResourceAccounting: Hashable {
    static let zero = Self(
        retainedPathBytes: 0,
        retainedSourceBytes: 0,
        retainedGraphIndexBytes: 0,
        stagedGraphBytes: 0,
        residentGraphBytes: 0,
        queuedManifestMutationBytes: 0
    )

    package let retainedPathBytes: UInt64
    package let retainedSourceBytes: UInt64
    package let retainedGraphIndexBytes: UInt64
    package let stagedGraphBytes: UInt64
    package let residentGraphBytes: UInt64
    package let queuedManifestMutationBytes: UInt64

    func adding(
        _ other: Self
    ) -> Result<Self, WorkspaceCodemapGraphIndexAccountingError> {
        do {
            return try .success(Self(
                retainedPathBytes: graphIndexAdding(
                    retainedPathBytes,
                    other.retainedPathBytes,
                    field: .retainedPathBytes
                ),
                retainedSourceBytes: graphIndexAdding(
                    retainedSourceBytes,
                    other.retainedSourceBytes,
                    field: .retainedSourceBytes
                ),
                retainedGraphIndexBytes: graphIndexAdding(
                    retainedGraphIndexBytes,
                    other.retainedGraphIndexBytes,
                    field: .retainedGraphIndexBytes
                ),
                stagedGraphBytes: graphIndexAdding(
                    stagedGraphBytes,
                    other.stagedGraphBytes,
                    field: .stagedGraphBytes
                ),
                residentGraphBytes: graphIndexAdding(
                    residentGraphBytes,
                    other.residentGraphBytes,
                    field: .residentGraphBytes
                ),
                queuedManifestMutationBytes: graphIndexAdding(
                    queuedManifestMutationBytes,
                    other.queuedManifestMutationBytes,
                    field: .queuedManifestMutationBytes
                )
            ))
        } catch let error as WorkspaceCodemapGraphIndexAccountingError {
            return .failure(error)
        } catch {
            preconditionFailure("Unexpected graph-index accounting error: \(error)")
        }
    }

    func subtracting(
        _ other: Self
    ) -> Result<Self, WorkspaceCodemapGraphIndexAccountingError> {
        do {
            return try .success(Self(
                retainedPathBytes: graphIndexSubtracting(
                    retainedPathBytes,
                    other.retainedPathBytes,
                    field: .retainedPathBytes
                ),
                retainedSourceBytes: graphIndexSubtracting(
                    retainedSourceBytes,
                    other.retainedSourceBytes,
                    field: .retainedSourceBytes
                ),
                retainedGraphIndexBytes: graphIndexSubtracting(
                    retainedGraphIndexBytes,
                    other.retainedGraphIndexBytes,
                    field: .retainedGraphIndexBytes
                ),
                stagedGraphBytes: graphIndexSubtracting(
                    stagedGraphBytes,
                    other.stagedGraphBytes,
                    field: .stagedGraphBytes
                ),
                residentGraphBytes: graphIndexSubtracting(
                    residentGraphBytes,
                    other.residentGraphBytes,
                    field: .residentGraphBytes
                ),
                queuedManifestMutationBytes: graphIndexSubtracting(
                    queuedManifestMutationBytes,
                    other.queuedManifestMutationBytes,
                    field: .queuedManifestMutationBytes
                )
            ))
        } catch let error as WorkspaceCodemapGraphIndexAccountingError {
            return .failure(error)
        } catch {
            preconditionFailure("Unexpected graph-index accounting error: \(error)")
        }
    }
}

struct WorkspaceCodemapGraphIndexPipelineScope: Hashable {
    let pipelineIdentity: CodeMapPipelineIdentity
    let manifestGeneration: UInt64?
}

struct WorkspaceCodemapGraphIndexCheckpoint: Hashable {
    let generation: WorkspaceCodemapGraphIndexGeneration
    let engineSessionID: UUID
    let phase: WorkspaceCodemapGraphIndexPhase
    let cursor: WorkspaceCodemapGraphIndexCatalogCursor?
    let progress: WorkspaceCodemapGraphIndexProgress
    let nextGraphChangeSequence: UInt64
    let pipelineScopes: [WorkspaceCodemapGraphIndexPipelineScope]
    let resources: WorkspaceCodemapGraphIndexResourceAccounting
    let pendingManifestMutationCount: UInt64
    let retry: WorkspaceCodemapGraphIndexRetry?
    let budget: WorkspaceCodemapGraphIndexBudget?
}

private func graphIndexAdding(
    _ lhs: UInt64,
    _ rhs: UInt64,
    field: WorkspaceCodemapGraphIndexAccountingField
) throws -> UInt64 {
    let (value, overflow) = lhs.addingReportingOverflow(rhs)
    guard !overflow else { throw WorkspaceCodemapGraphIndexAccountingError.overflow(field) }
    return value
}

private func graphIndexSubtracting(
    _ lhs: UInt64,
    _ rhs: UInt64,
    field: WorkspaceCodemapGraphIndexAccountingField
) throws -> UInt64 {
    let (value, underflow) = lhs.subtractingReportingOverflow(rhs)
    guard !underflow else { throw WorkspaceCodemapGraphIndexAccountingError.underflow(field) }
    return value
}
