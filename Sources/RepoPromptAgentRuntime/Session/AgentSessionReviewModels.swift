import Foundation
import RepoPromptVCS

package struct ApplyEditsApprovalScope: Hashable {
    package let windowID: Int
    package let tabID: UUID

    package init(windowID: Int, tabID: UUID) {
        self.windowID = windowID
        self.tabID = tabID
    }
}

package struct PendingApplyEditsReview: Identifiable, Hashable {
    package let id: UUID
    package let scope: ApplyEditsApprovalScope
    package let path: String
    package let unifiedDiff: String
    package let createdAt: Date
    /// Process-local admission ordering, never wall-clock cancellation or persisted identity.
    package let admissionTime: ContinuousClock.Instant

    package init(
        id: UUID = UUID(),
        scope: ApplyEditsApprovalScope,
        path: String,
        unifiedDiff: String,
        createdAt: Date = Date(),
        admissionTime: ContinuousClock.Instant = .now
    ) {
        self.id = id
        self.scope = scope
        self.path = path
        self.unifiedDiff = unifiedDiff
        self.createdAt = createdAt
        self.admissionTime = admissionTime
    }
}

package enum ApplyEditsReviewDecision: Hashable {
    case accept
    case reject(reason: String)
    case timeout
    case cancelled(reason: String)

    package var editFlowPerfOutcome: String {
        switch self {
        case .accept:
            "accept"
        case .reject:
            "reject"
        case .timeout:
            "timeout"
        case .cancelled:
            "cancelled"
        }
    }
}

package struct AgentAutoEditOverride: Equatable {
    package let scope: ApplyEditsApprovalScope
    package let revision: UUID
    package let expectedValue: Bool
    package let restoreValue: Bool
    package let id: UUID

    package init(
        scope: ApplyEditsApprovalScope,
        revision: UUID,
        expectedValue: Bool,
        restoreValue: Bool,
        id: UUID = UUID()
    ) {
        self.scope = scope
        self.revision = revision
        self.expectedValue = expectedValue
        self.restoreValue = restoreValue
        self.id = id
    }
}

package struct WorktreeMergeReviewScope: Hashable {
    package let windowID: Int
    package let tabID: UUID

    package init(windowID: Int, tabID: UUID) {
        self.windowID = windowID
        self.tabID = tabID
    }
}

package struct PendingWorktreeMergeReview: Identifiable, Equatable {
    package let id: UUID
    package let scope: WorktreeMergeReviewScope
    package let operationID: String
    package let sourceLabel: String
    package let sourceBranch: String?
    package let sourcePath: String
    package let sourceHead: String
    package let targetLabel: String
    package let targetBranch: String?
    package let targetPath: String
    package let targetHead: String
    package let mergeBase: String
    package let visualization: String
    package let summary: GitWorktreeMergeSummary?
    package let artifacts: GitWorktreeMergePreviewArtifacts?
    package let conflictPrediction: GitWorktreeMergeConflictPrediction
    package let createdAt: Date

    package init(
        id: UUID = UUID(),
        scope: WorktreeMergeReviewScope,
        preview: GitWorktreeMergePreview,
        createdAt: Date = Date()
    ) {
        let inspection = preview.inspection
        self.id = id
        self.scope = scope
        operationID = preview.operationID
        sourceLabel = inspection.source.displayName
        sourceBranch = inspection.source.branch
        sourcePath = inspection.source.path
        sourceHead = inspection.sourceHead
        targetLabel = inspection.target.displayName
        targetBranch = inspection.target.branch
        targetPath = inspection.target.path
        targetHead = inspection.targetHead
        mergeBase = inspection.mergeBase
        visualization = inspection.visualization
        summary = inspection.summary
        artifacts = preview.artifacts
        conflictPrediction = inspection.conflictPrediction
        self.createdAt = createdAt
    }
}

package enum WorktreeMergeReviewDecision: Equatable {
    case accept
    case reject(reason: String)
    case timeout
    case cancelled(reason: String)

    package var cancelledReason: String? {
        switch self {
        case .accept:
            nil
        case let .reject(reason):
            reason
        case .timeout:
            "Timed out while waiting for worktree merge approval."
        case let .cancelled(reason):
            reason
        }
    }
}
