import Foundation
import RepoPromptAgentRuntime
import RepoPromptVCS

extension AgentContextWindowCapacity {
    /// The identity a capacity is stored under: the base model, or the default model when none is named.
    static func modelKey(forRaw raw: String?) -> String {
        ClaudeModelSpecifier(raw: raw).baseModel ?? AgentModel.defaultModel.rawValue
    }
}

extension AgentSelfCompactOwner {
    @MainActor
    func matchesLocalBinding(_ session: AgentTabSession) -> Bool {
        session.tabID == tabID
            && session.persistentSessionBindingIdentity?.sessionID == sessionID
            && session.persistentSessionBindingIdentity?.generation == persistentBindingGeneration
            && session.bindingTransitionGeneration == bindingTransitionGeneration
            && !session.bindingTransitionInProgress
    }
}

extension AgentSelfCompactState {
    /// A parked note belongs to its old incarnation, never to a rebound replacement tab.
    @MainActor
    mutating func cancelStaleParkedNote(for session: AgentTabSession) -> Bool {
        guard let attempt = active, attempt.phase == .parked,
              let owner = attempt.owner, !owner.matchesLocalBinding(session)
        else { return false }
        settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
        return true
    }
}

extension AgentSessionWorktreeMergeReconciliationHooks {
    static func live(
        vcsService: VCSService = .shared,
        fileManager: FileManager = .default
    ) -> AgentSessionWorktreeMergeReconciliationHooks {
        AgentSessionWorktreeMergeReconciliationHooks { operation in
            let git = await vcsService.gitBackend()
            async let targetMergeState = git.inspectMergeState(at: operation.target.url)
            async let targetHead = git.getHeadID(at: operation.target.url)
            let previewValidity = try await Self.previewValidity(
                for: operation,
                vcsService: vcsService,
                fileManager: fileManager
            )
            let state = try await targetMergeState
            return try await AgentSessionWorktreeMergeReconciliationInspection(
                targetMergeInProgress: state.inProgress,
                targetHead: targetHead,
                conflictFiles: state.conflictFiles,
                previewArtifactsAvailable: previewValidity.artifactsAvailable,
                previewFingerprintsMatch: previewValidity.fingerprintsMatch
            )
        }
    }

    private static func previewValidity(
        for operation: AgentSessionWorktreeMergeOperation,
        vcsService: VCSService,
        fileManager: FileManager
    ) async throws -> (artifactsAvailable: Bool, fingerprintsMatch: Bool) {
        let artifactsAvailable = operation.previewArtifacts.map { artifacts in
            let requiredPaths = [artifacts.manifestPath, artifacts.mapPath, artifacts.sidecarPath]
            let optionalPaths = [artifacts.allPatchPath].compactMap(\.self)
            return (requiredPaths + optionalPaths).allSatisfy { fileManager.fileExists(atPath: $0) }
        } ?? false

        guard operation.sourceFingerprint != nil || operation.targetFingerprint != nil else {
            return (artifactsAvailable, true)
        }

        let inspection = try await vcsService.inspectGitWorktreeMerge(.init(
            source: operation.source,
            target: operation.target
        ))
        let sourceMatches = operation.sourceFingerprint.map { $0 == inspection.sourceFingerprint } ?? true
        let targetMatches = operation.targetFingerprint.map { $0 == inspection.targetFingerprint } ?? true
        return (artifactsAvailable, sourceMatches && targetMatches)
    }
}

extension AgentSessionWorktreeMergeReconciler {
    static func reconcile(
        _ operations: [AgentSessionWorktreeMergeOperation],
        now: Date = Date()
    ) async -> [AgentSessionWorktreeMergeOperation] {
        await reconcile(operations, now: now, hooks: .live())
    }
}

extension AgentSessionLinkPendingSendRejection {
    /// The immediate-send rejection this corresponds to.
    ///
    /// Mapped rather than duplicated so a queued failure and the identical immediate one keep one
    /// set of wire strings, one retryability rule, and one explanatory sentence.
    var sendRejection: AgentSessionLinkRuntimeBridge.SendRejection {
        switch self {
        case .idempotencyConflict: .idempotencyConflict
        case .deliveryLedgerExhausted: .deliveryLedgerExhausted
        }
    }
}

extension WorktreeOwnershipStore {
    func recordCreation(_ info: SessionAdminWorktreeInfo, createdBySessionID: UUID, delegationScopeID: UUID, at date: Date) {
        let row = WorktreeOwnershipRecord(
            worktreeID: info.worktreeID,
            repositoryID: info.repositoryID,
            path: info.path,
            repoRootPath: info.repoRootPath,
            branch: info.branch,
            createdBySessionID: createdBySessionID,
            delegationScopeID: delegationScopeID,
            createdAt: date
        )
        record(row)
    }
}

extension WorkspaceModel: AgentSessionWorkspaceTarget {}
