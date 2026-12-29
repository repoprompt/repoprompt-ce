import Foundation
import RepoPromptDomainRuntime

/// Compatibility admissions that save a complete workspace document need a clean snapshot.
/// The adapter supplies its owned saves, while this service owns the readiness decision.
@MainActor
enum WorkspaceAgentAdmissionReadiness {
    struct Sample {
        let snapshot: DomainWorkspaceSnapshot?
        var diagnostic: DomainWorkspaceTransitionDiagnostic?

        init(snapshot: DomainWorkspaceSnapshot?) {
            self.snapshot = snapshot
        }

        init(_ admission: DomainWorkspaceAdmissionSnapshot) {
            snapshot = admission.snapshot
            diagnostic = admission.diagnostic
        }
    }

    /// `NSError.userInfo` keys on Code 2 admission rejections. Values are fixed enum strings only.
    static let agentAdmissionCanonicalOwnershipKey = "RepoPromptAgentAdmissionCanonicalOwnership"
    static let agentAdmissionConvergenceFailureCategoryKey = "RepoPromptAgentAdmissionConvergenceFailureCategory"

    enum DirtyOwnership: Equatable {
        /// Dirty canonical state is not exactly this window's last own commit.
        case notOwnedByWindow
        /// This window's own interrupted save could not be finished.
        case ownedConvergenceFailed(WorkspacePersistenceFailureCategory)
        /// Only agent tools wrote the dirty state, and saving it for them failed.
        case agentToolSaveFailed(WorkspacePersistenceFailureCategory)

        var userInfoValue: String {
            switch self {
            case .notOwnedByWindow: "not_owned_by_window"
            case .ownedConvergenceFailed: "owned_convergence_failed"
            case .agentToolSaveFailed: "agent_tool_save_failed"
            }
        }
    }

    static func requireClean(
        initial: Sample,
        refresh: () async -> DomainWorkspaceAdmissionSnapshot,
        awaitOwnedSave: () async throws -> Bool,
        finishOwnedWorkingSave: () async -> (ownership: DirtyOwnership?, refreshed: DomainWorkspaceAdmissionSnapshot?),
        timing: WorkspaceAgentAdmissionTiming?
    ) async throws -> DomainWorkspaceSnapshot {
        try Task.checkCancellation()
        var current = initial
        if let state = current.diagnostic?.admissionState,
           state == .dirtySaveInFlight || state == .dirtyWithoutLiveSave,
           try await awaitOwnedSave()
        {
            current = await Sample(refresh())
        }

        var ownership: DirtyOwnership?
        if current.diagnostic?.admissionState == .dirtyWithoutLiveSave {
            timing?.begin(.save)
            let resolution = await finishOwnedWorkingSave()
            timing?.end()
            try Task.checkCancellation()
            ownership = resolution.ownership
            if let refreshed = resolution.refreshed { current = Sample(refreshed) }
        }
        guard let snapshot = current.snapshot, snapshot.health.acceptsMutations, snapshot.revisions.dirtyRevision == nil else {
            throw agentAdmissionCanonicalRejection(snapshot: current.snapshot, diagnostic: current.diagnostic, ownership: ownership)
        }
        return snapshot
    }

    private static func agentAdmissionCanonicalRejection(
        snapshot: DomainWorkspaceSnapshot?,
        diagnostic: DomainWorkspaceTransitionDiagnostic?,
        ownership: DirtyOwnership?
    ) -> NSError {
        var userInfo: [String: Any] = [:]
        let isDirtyAndWritable = snapshot?.health.acceptsMutations == true
            && snapshot?.revisions.dirtyRevision != nil
        let description = switch ownership {
        case .notOwnedByWindow where isDirtyAndWritable:
            "Canonical workspace has unsaved changes that are not owned by this window (they include changes from another window or an earlier app session) and no save is in flight; Agent admission remains blocked so they are never overwritten. Save or discard them where they were made, then retry."
        case let .ownedConvergenceFailed(category) where isDirtyAndWritable:
            "Canonical workspace has unsaved changes from this window whose interrupted save could not be completed (category=\(category.rawValue)); Agent admission remains blocked. Retry once the workspace persistence failure is resolved."
        case let .agentToolSaveFailed(category) where isDirtyAndWritable:
            "Canonical workspace has unsaved changes written by agent tools that could not be saved (category=\(category.rawValue)); Agent admission remains blocked. Retry once the workspace persistence failure is resolved."
        default:
            diagnostic?.rejectionDescription
                ?? (
                    snapshot == nil ? "Canonical workspace snapshot is unavailable for Agent admission."
                        : snapshot?.health.acceptsMutations != true
                        ? "Canonical workspace authority is not mutation-safe for Agent admission."
                        : "Canonical workspace has unsaved changes; Agent admission remains blocked."
                )
        }
        if isDirtyAndWritable, let ownership {
            userInfo[agentAdmissionCanonicalOwnershipKey] = ownership.userInfoValue
            switch ownership {
            case let .ownedConvergenceFailed(category), let .agentToolSaveFailed(category):
                userInfo[agentAdmissionConvergenceFailureCategoryKey] = category.rawValue
            case .notOwnedByWindow:
                break
            }
        }
        let evidence = diagnostic.map { " Canonical diagnostic: \($0.encodedEvidence)" } ?? ""
        userInfo[NSLocalizedDescriptionKey] = description + evidence
        return NSError(domain: "RepoPrompt.AgentAdmission", code: 2, userInfo: userInfo)
    }
}
