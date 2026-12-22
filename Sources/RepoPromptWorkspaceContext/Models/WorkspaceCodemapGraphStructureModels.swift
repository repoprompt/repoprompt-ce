import Foundation

package enum WorkspaceCodemapStructureStatus: String, Codable, Hashable {
    case ok
    case partial
    case pending
    case unavailable
}

package enum WorkspaceCodemapStructureSeedState: String, Codable, Hashable {
    case covered
    case pending
    case notIndexed = "not_indexed"
    case excluded
}

struct WorkspaceCodemapGraphStructureQuery: Hashable {
    let seedFileIDs: [UUID]
    let direction: WorkspaceCodemapStructureTraversalDirection?
    let maximumDepth: Int
    let budget: WorkspaceCodemapGraphQueryBudget
}

struct WorkspaceCodemapGraphStructureSeed: Hashable {
    package let fileID: UUID
    let standardizedRelativePath: String?
    package let state: WorkspaceCodemapStructureSeedState
}

struct WorkspaceCodemapGraphStructureNode: Hashable {
    package let fileID: UUID
    let standardizedRelativePath: String
    package let depth: Int
    package let isSeed: Bool
    package let reachedBy: Set<WorkspaceCodemapStructureTraversalReachDirection>
}

struct WorkspaceCodemapGraphStructureEdge: Hashable {
    let sourceFileID: UUID
    let targetFileID: UUID
    package let symbols: [String]
    package let ambiguous: Bool
}

struct WorkspaceCodemapGraphStructureUnresolved: Hashable {
    let sourceFileID: UUID
    let referencedName: String
    package let reason: WorkspaceCodemapGraphUnresolvedReason
}

package struct WorkspaceCodemapGraphStructureTruncation: Hashable {
    package let droppedNodeCount: Int
}

enum WorkspaceCodemapGraphStructureIssue: Hashable {
    case emptySeeds
    case updatesPending
    case watcherGapReconciling
    case indexing
    case seedPending(UUID)
    case seedNotIndexed(UUID)
    case seedExcluded(UUID)
    case seedFenced(UUID)
    case sizeLimit
    case deadline
    case graphRevoked(WorkspaceCodemapGraphRevocationReason)
    case graphPending
}

struct WorkspaceCodemapGraphStructureRootResult: Hashable {
    package let rootEpoch: WorkspaceCodemapRootEpoch
    package let status: WorkspaceCodemapStructureStatus
    package let coverage: WorkspaceCodemapGraphCatalogCoverage?
    package let updatesPending: Bool
    let reconciling: Bool
    let receipt: WorkspaceCodemapGraphSnapshotReceipt?
    package let seeds: [WorkspaceCodemapGraphStructureSeed]
    package let nodes: [WorkspaceCodemapGraphStructureNode]
    package let edges: [WorkspaceCodemapGraphStructureEdge]
    package let unresolved: [WorkspaceCodemapGraphStructureUnresolved]
    package let truncation: WorkspaceCodemapGraphStructureTruncation?
    package let issues: [WorkspaceCodemapGraphStructureIssue]

    package var hasUsefulData: Bool {
        !nodes.isEmpty || !edges.isEmpty || !unresolved.isEmpty
    }
}

package struct WorkspaceCodemapStructureIssueRecord: Hashable {
    package let code: String
    package let phase: String
    package let path: String?
    package let retryable: Bool
    package let retryAfterMilliseconds: Int?
    package let attempted: Int?
    package let limit: Int?
    package let message: String
}

package struct WorkspaceCodemapStructureSeedResult: Hashable {
    package let fileID: UUID
    package let path: String
    package let state: WorkspaceCodemapStructureSeedState
}

package struct WorkspaceCodemapStructureNodeResult: Hashable {
    package let fileID: UUID
    package let path: String
    package let depth: Int
    package let isSeed: Bool
    package let reachedBy: Set<WorkspaceCodemapStructureTraversalReachDirection>
}

package struct WorkspaceCodemapStructureEdgeResult: Hashable {
    package let fromPath: String
    package let toPath: String
    package let symbols: [String]
    package let ambiguous: Bool
}

package struct WorkspaceCodemapStructureUnresolvedResult: Hashable {
    package let fromPath: String
    package let name: String
    package let reason: WorkspaceCodemapGraphUnresolvedReason
}

package enum WorkspaceCodemapStructureStopReason: String, Hashable {
    case budgetExhausted = "graph_budget_exhausted"
    case retryExhausted = "graph_retry_exhausted"
    case workerRecoveryExhausted = "graph_worker_recovery_exhausted"
}

/// What an agent's request to retry one root's indexing did. Raw values are wire codes.
package enum WorkspaceCodemapIndexRetryOutcome: Hashable {
    case started
    case notStopped
    case paused
    case rateLimited(retryAfterMilliseconds: Int)
    /// The resource limit that stopped the root still applies, so a retry would stop again.
    case budgetLimited
    case unavailable

    package var code: String {
        switch self {
        case .started: "started"
        case .notStopped: "not_stopped"
        case .paused: "paused"
        case .rateLimited: "rate_limited"
        case .budgetLimited: "budget_limited"
        case .unavailable: "unavailable"
        }
    }

    package var retryAfterMilliseconds: Int? {
        if case let .rateLimited(milliseconds) = self { return milliseconds }
        return nil
    }
}

package struct WorkspaceCodemapIndexRetryResult: Hashable {
    package let rootDisplayName: String
    package let outcome: WorkspaceCodemapIndexRetryOutcome
}

package struct WorkspaceCodemapStructureExecutionStop: Hashable {
    package let reason: WorkspaceCodemapStructureStopReason
    package let budget: WorkspaceCodemapGraphIndexBudget?
    package var failure: WorkspaceCodemapGraphIndexFailure?
    package var nextRetryMilliseconds: Int?
}

package struct WorkspaceCodemapStructureRootResult: Hashable {
    package let rootEpoch: WorkspaceCodemapRootEpoch
    package let rootDisplayName: String
    package let status: WorkspaceCodemapStructureStatus
    package let coverage: WorkspaceCodemapGraphCatalogCoverage?
    package let updatesPending: Bool
    package let seeds: [WorkspaceCodemapStructureSeedResult]
    package let nodes: [WorkspaceCodemapStructureNodeResult]
    package let edges: [WorkspaceCodemapStructureEdgeResult]
    package let unresolved: [WorkspaceCodemapStructureUnresolvedResult]
    package let truncation: WorkspaceCodemapGraphStructureTruncation?
    package let issues: [WorkspaceCodemapStructureIssueRecord]
    let receipt: WorkspaceCodemapGraphSnapshotReceipt?
    package var executionStop: WorkspaceCodemapStructureExecutionStop?
    package var exclusions: [WorkspaceCodemapGraphIndexExclusion] = []

    package var hasUsefulData: Bool {
        !nodes.isEmpty || !edges.isEmpty || !unresolved.isEmpty
    }
}

package struct WorkspaceCodemapStructureAggregateResult: Hashable {
    package let status: WorkspaceCodemapStructureStatus
    package let roots: [WorkspaceCodemapStructureRootResult]
    package let issues: [WorkspaceCodemapStructureIssueRecord]

    var orderedNodeFileIDs: [UUID] {
        roots.flatMap { $0.nodes.map(\.fileID) }
    }
}

package enum WorkspaceCodemapStructureGraphRevalidationResult: Hashable {
    case valid(updatesPending: Bool)
    case invalid(code: String, message: String)
}

package enum WorkspaceCodemapStructureTraversalDirection: String, Hashable {
    case referencedDefinitions
    case referrers
    case both
}

package enum WorkspaceCodemapStructureTraversalReachDirection: String, Hashable {
    case referencedDefinitions
    case referrers
}
