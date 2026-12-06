import Foundation
import RepoPromptVCS

/// Persisted, compact Agent-session metadata for a worktree merge workflow.
///
/// The operation intentionally stores identifiers, endpoints, fingerprints, artifact references,
/// and resume state only. Full patch text remains in the published preview artifacts.
package struct AgentSessionWorktreeMergeOperation: Codable, Equatable, Identifiable {
    package enum Status: String, Codable, Equatable {
        case previewed
        case awaitingApproval = "awaiting_approval"
        case applying
        case conflicted
        case awaitingCommit = "awaiting_commit"
        case stale
        case completed
        case failed
        case cancelled
        case aborted

        package var isTerminal: Bool {
            switch self {
            case .stale, .completed, .failed, .cancelled, .aborted:
                true
            case .previewed, .awaitingApproval, .applying, .conflicted, .awaitingCommit:
                false
            }
        }

        package var isActive: Bool {
            !isTerminal
        }
    }

    package let id: String
    package var source: GitWorktreeMergeEndpoint
    package var target: GitWorktreeMergeEndpoint
    package var mergeBase: String
    package var sourceHead: String
    package var targetHeadBefore: String
    package var sourceFingerprint: GitDiffFingerprint?
    package var targetFingerprint: GitDiffFingerprint?
    package var previewArtifacts: GitWorktreeMergePreviewArtifacts?
    package var summary: GitWorktreeMergeSummary?
    package var visualization: String?
    package var status: Status
    package var conflictFiles: [String]
    package var resultCommit: String?
    package var createdAt: Date
    package var updatedAt: Date
    package var completedAt: Date?
    package var lastError: String?

    package init(
        id: String,
        source: GitWorktreeMergeEndpoint,
        target: GitWorktreeMergeEndpoint,
        mergeBase: String,
        sourceHead: String,
        targetHeadBefore: String,
        sourceFingerprint: GitDiffFingerprint? = nil,
        targetFingerprint: GitDiffFingerprint? = nil,
        previewArtifacts: GitWorktreeMergePreviewArtifacts? = nil,
        summary: GitWorktreeMergeSummary? = nil,
        visualization: String? = nil,
        status: Status = .previewed,
        conflictFiles: [String] = [],
        resultCommit: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        completedAt: Date? = nil,
        lastError: String? = nil
    ) {
        self.id = id
        self.source = source
        self.target = target
        self.mergeBase = mergeBase
        self.sourceHead = sourceHead
        self.targetHeadBefore = targetHeadBefore
        self.sourceFingerprint = sourceFingerprint
        self.targetFingerprint = targetFingerprint
        self.previewArtifacts = previewArtifacts
        self.summary = summary
        self.visualization = visualization
        self.status = status
        self.conflictFiles = conflictFiles.sorted()
        self.resultCommit = resultCommit
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.completedAt = completedAt
        self.lastError = lastError
    }

    package var activeSummary: AgentSessionWorktreeMergeSummary? {
        guard status.isActive else { return nil }
        return AgentSessionWorktreeMergeSummary(operation: self)
    }
}

/// Lightweight merge state copied into session-list/header/index data so restored sessions can
/// surface active merge attention without decoding transcripts or embedding patch contents.
package struct AgentSessionWorktreeMergeSummary: Codable, Equatable, Identifiable {
    package let id: String
    package let status: AgentSessionWorktreeMergeOperation.Status
    package let sourceWorktreeID: String
    package let sourceLabel: String
    package let sourceBranch: String?
    package let sourcePath: String
    package let targetWorktreeID: String
    package let targetLabel: String
    package let targetBranch: String?
    package let targetPath: String
    package let repositoryID: String
    package let repoKey: String
    package let conflictFileCount: Int
    package let updatedAt: Date

    package init(
        id: String,
        status: AgentSessionWorktreeMergeOperation.Status,
        sourceWorktreeID: String,
        sourceLabel: String,
        sourceBranch: String?,
        sourcePath: String,
        targetWorktreeID: String,
        targetLabel: String,
        targetBranch: String?,
        targetPath: String,
        repositoryID: String,
        repoKey: String,
        conflictFileCount: Int,
        updatedAt: Date
    ) {
        self.id = id
        self.status = status
        self.sourceWorktreeID = sourceWorktreeID
        self.sourceLabel = sourceLabel
        self.sourceBranch = sourceBranch
        self.sourcePath = sourcePath
        self.targetWorktreeID = targetWorktreeID
        self.targetLabel = targetLabel
        self.targetBranch = targetBranch
        self.targetPath = targetPath
        self.repositoryID = repositoryID
        self.repoKey = repoKey
        self.conflictFileCount = max(0, conflictFileCount)
        self.updatedAt = updatedAt
    }

    package init(operation: AgentSessionWorktreeMergeOperation) {
        self.init(
            id: operation.id,
            status: operation.status,
            sourceWorktreeID: operation.source.worktreeID,
            sourceLabel: operation.source.displayName,
            sourceBranch: operation.source.branch,
            sourcePath: operation.source.path,
            targetWorktreeID: operation.target.worktreeID,
            targetLabel: operation.target.displayName,
            targetBranch: operation.target.branch,
            targetPath: operation.target.path,
            repositoryID: operation.source.repositoryID,
            repoKey: operation.source.repoKey,
            conflictFileCount: operation.conflictFiles.count,
            updatedAt: operation.updatedAt
        )
    }
}

package struct AgentSessionWorktreeMergeReconciliationInspection: Equatable {
    package var targetMergeInProgress: Bool
    package var targetHead: String?
    package var conflictFiles: [String]
    package var previewArtifactsAvailable: Bool?
    package var previewFingerprintsMatch: Bool?

    package init(
        targetMergeInProgress: Bool,
        targetHead: String?,
        conflictFiles: [String] = [],
        previewArtifactsAvailable: Bool? = nil,
        previewFingerprintsMatch: Bool? = nil
    ) {
        self.targetMergeInProgress = targetMergeInProgress
        self.targetHead = targetHead
        self.conflictFiles = conflictFiles.sorted()
        self.previewArtifactsAvailable = previewArtifactsAvailable
        self.previewFingerprintsMatch = previewFingerprintsMatch
    }
}

package struct AgentSessionWorktreeMergeReconciliationHooks {
    package var inspect: @Sendable (AgentSessionWorktreeMergeOperation) async throws -> AgentSessionWorktreeMergeReconciliationInspection

    package init(
        inspect: @escaping @Sendable (AgentSessionWorktreeMergeOperation) async throws -> AgentSessionWorktreeMergeReconciliationInspection
    ) {
        self.inspect = inspect
    }
}

package enum AgentSessionWorktreeMergeReconciler {
    package static func reconcile(
        _ operations: [AgentSessionWorktreeMergeOperation],
        now: Date = Date(),
        hooks: AgentSessionWorktreeMergeReconciliationHooks
    ) async -> [AgentSessionWorktreeMergeOperation] {
        var reconciled: [AgentSessionWorktreeMergeOperation] = []
        reconciled.reserveCapacity(operations.count)
        for operation in operations {
            await reconciled.append(reconcile(operation, now: now, hooks: hooks))
        }
        return reconciled
    }

    package static func reconcile(
        _ operation: AgentSessionWorktreeMergeOperation,
        now: Date = Date(),
        hooks: AgentSessionWorktreeMergeReconciliationHooks
    ) async -> AgentSessionWorktreeMergeOperation {
        guard !operation.status.isTerminal else { return operation }

        var updated = operation
        switch operation.status {
        case .awaitingApproval:
            updated.status = .cancelled
            updated.updatedAt = now
            updated.completedAt = now
            updated.lastError = "Merge approval was cancelled because pending approval continuations do not survive relaunch."
            return updated
        case .previewed:
            do {
                let inspection = try await hooks.inspect(operation)
                if inspection.previewArtifactsAvailable == false || inspection.previewFingerprintsMatch == false {
                    updated.status = .stale
                    updated.updatedAt = now
                    updated.completedAt = now
                    updated.lastError = inspection.previewArtifactsAvailable == false
                        ? "Merge preview artifacts are no longer available."
                        : "Merge preview fingerprints are no longer current."
                }
                return updated
            } catch {
                updated.status = .stale
                updated.updatedAt = now
                updated.completedAt = now
                updated.lastError = "Merge preview could not be revalidated: \(error.localizedDescription)"
                return updated
            }
        case .applying, .conflicted, .awaitingCommit:
            do {
                let inspection = try await hooks.inspect(operation)
                return reconcileInFlight(updated, inspection: inspection, now: now)
            } catch {
                updated.status = .failed
                updated.updatedAt = now
                updated.completedAt = now
                updated.lastError = "Merge state could not be inspected: \(error.localizedDescription)"
                return updated
            }
        case .stale, .completed, .failed, .cancelled, .aborted:
            return operation
        }
    }

    private static func reconcileInFlight(
        _ operation: AgentSessionWorktreeMergeOperation,
        inspection: AgentSessionWorktreeMergeReconciliationInspection,
        now: Date
    ) -> AgentSessionWorktreeMergeOperation {
        var updated = operation
        updated.conflictFiles = inspection.conflictFiles
        updated.updatedAt = now

        if inspection.targetMergeInProgress {
            updated.resultCommit = nil
            updated.completedAt = nil
            updated.lastError = nil
            updated.status = inspection.conflictFiles.isEmpty ? .awaitingCommit : .conflicted
            return updated
        }

        if let targetHead = inspection.targetHead, targetHead != operation.targetHeadBefore {
            updated.status = .completed
            updated.resultCommit = targetHead
            updated.completedAt = now
            updated.lastError = nil
            updated.conflictFiles = []
            return updated
        }

        updated.status = .failed
        updated.completedAt = now
        updated.lastError = "No Git merge is in progress for the target worktree and no merge commit was detected."
        return updated
    }
}

package extension Sequence<AgentSessionWorktreeMergeOperation> {
    var activeWorktreeMergeSummaries: [AgentSessionWorktreeMergeSummary] {
        compactMap(\.activeSummary)
    }
}
