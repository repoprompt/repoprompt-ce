import Foundation
import os
import RepoPromptAIContracts

/// Opaque durable-deletion attempt token bridged between `AgentSessionDataService`
/// and the process-owned deletion registry installed at app composition.
package struct AgentSessionDurableDeletionToken {
    package let rawValue: any Sendable

    package init(_ rawValue: any Sendable) {
        self.rawValue = rawValue
    }
}

/// Process-composition delegate injected into `AgentSessionDataService` so the
/// persistence actor remains app-free in `RepoPromptAgentRuntime`.
package protocol AgentSessionDataServiceRuntimeDelegate: Sendable {
    func normalizePersistedSelection(agentRaw: String?, modelRaw: String?) -> AgentNormalizedSelection
    func defaultWorktreeMergeReconciliationHooks() -> AgentSessionWorktreeMergeReconciliationHooks
    func beginDurableDeletion(
        sessionID: UUID,
        origin: AgentSessionDeletionOrigin,
        admissionIsCurrent: (@MainActor @Sendable () throws -> Bool)?
    ) async throws -> AgentSessionDurableDeletionToken
    func didFailDurableDeletion(_ token: AgentSessionDurableDeletionToken) async
    func didCommitDurableDeletion(_ token: AgentSessionDurableDeletionToken, fileRemoved: Bool?) async
    @MainActor
    func isOracleIdleForDeletion(_ sessionID: UUID) -> Bool
    @MainActor
    func closeAllOracleInvocations(_ sessionID: UUID) -> Task<Void, Never>
    @MainActor
    func removeIdleDeletedOracleSession(_ sessionID: UUID)
    @MainActor
    func removeSettledOracleSession(_ sessionID: UUID)
}

package extension AgentSessionDataServiceRuntimeDelegate {
    func normalizePersistedSelection(agentRaw: String?, modelRaw: String?) -> AgentNormalizedSelection {
        AgentNormalizedSelection(
            agent: agentRaw.flatMap(AgentProviderKind.init(rawValue:)) ?? .claudeCode,
            modelRaw: modelRaw ?? ""
        )
    }

    func defaultWorktreeMergeReconciliationHooks() -> AgentSessionWorktreeMergeReconciliationHooks {
        AgentSessionWorktreeMergeReconciliationHooks { _ in
            AgentSessionWorktreeMergeReconciliationInspection(
                targetMergeInProgress: false,
                targetHead: nil,
                conflictFiles: [],
                previewArtifactsAvailable: false,
                previewFingerprintsMatch: true
            )
        }
    }

    func beginDurableDeletion(
        sessionID _: UUID,
        origin _: AgentSessionDeletionOrigin,
        admissionIsCurrent: (@MainActor @Sendable () throws -> Bool)?
    ) async throws -> AgentSessionDurableDeletionToken {
        if let admissionIsCurrent {
            let current = try await MainActor.run { try admissionIsCurrent() }
            if !current { throw AgentSessionDestructiveCommitRefused() }
        }
        return AgentSessionDurableDeletionToken(UUID())
    }

    func didFailDurableDeletion(_: AgentSessionDurableDeletionToken) async {}

    func didCommitDurableDeletion(_: AgentSessionDurableDeletionToken, fileRemoved _: Bool?) async {}
}

@MainActor
package extension AgentSessionDataServiceRuntimeDelegate {
    func isOracleIdleForDeletion(_: UUID) -> Bool {
        true
    }

    func closeAllOracleInvocations(_: UUID) -> Task<Void, Never> {
        Task {}
    }

    func removeIdleDeletedOracleSession(_: UUID) {}

    func removeSettledOracleSession(_: UUID) {}
}

package struct DefaultAgentSessionDataServiceRuntimeDelegate: AgentSessionDataServiceRuntimeDelegate {
    package init() {}
}

package enum AgentSessionDataServiceRuntimeRegistry {
    private static let storage = OSAllocatedUnfairLock<any AgentSessionDataServiceRuntimeDelegate>(
        initialState: DefaultAgentSessionDataServiceRuntimeDelegate()
    )

    package static var current: any AgentSessionDataServiceRuntimeDelegate {
        storage.withLock { $0 }
    }

    package static func install(_ delegate: any AgentSessionDataServiceRuntimeDelegate) {
        storage.withLock { $0 = delegate }
    }
}
