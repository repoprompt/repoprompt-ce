import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts

private struct LiveAgentSessionDataServiceRuntimeDelegate: AgentSessionDataServiceRuntimeDelegate {
    func normalizePersistedSelection(agentRaw: String?, modelRaw: String?) -> AgentNormalizedSelection {
        AgentModelCatalog.normalizePersistedSelection(agentRaw: agentRaw, modelRaw: modelRaw)
    }

    func defaultWorktreeMergeReconciliationHooks() -> AgentSessionWorktreeMergeReconciliationHooks {
        .live()
    }

    func beginDurableDeletion(
        sessionID: UUID,
        origin: AgentSessionDeletionOrigin,
        admissionIsCurrent: (@MainActor @Sendable () throws -> Bool)?
    ) async throws -> AgentSessionDurableDeletionToken {
        let token = try await AgentSessionDurableDeletionReporter.beginDurableDeletion(
            sessionID: sessionID,
            origin: origin,
            admissionIsCurrent: admissionIsCurrent
        )
        return AgentSessionDurableDeletionToken(token)
    }

    func didFailDurableDeletion(_ token: AgentSessionDurableDeletionToken) async {
        guard let attempt = token.rawValue as? AgentSessionDeletionRegistry.AttemptToken else { return }
        await AgentSessionDurableDeletionReporter.didFailDurableDeletion(attempt)
    }

    func didCommitDurableDeletion(_ token: AgentSessionDurableDeletionToken, fileRemoved: Bool?) async {
        guard let attempt = token.rawValue as? AgentSessionDeletionRegistry.AttemptToken else { return }
        await AgentSessionDurableDeletionReporter.didCommitDurableDeletion(attempt, fileRemoved: fileRemoved)
    }

    @MainActor
    func isOracleIdleForDeletion(_ sessionID: UUID) -> Bool {
        OracleBackgroundInvocationRegistry.shared.isIdleForDeletion(sessionID)
    }

    @MainActor
    func closeAllOracleInvocations(_ sessionID: UUID) -> Task<Void, Never> {
        OracleBackgroundInvocationRegistry.shared.closeAll(sessionID: sessionID)
    }

    @MainActor
    func removeIdleDeletedOracleSession(_ sessionID: UUID) {
        OracleBackgroundInvocationRegistry.shared.removeIdleDeletedSession(sessionID)
    }

    @MainActor
    func removeSettledOracleSession(_ sessionID: UUID) {
        OracleBackgroundInvocationRegistry.shared.removeSettledSession(sessionID)
    }
}

/// App-owned composition delegate for `AgentSessionDataService`. Headless/module clients
/// use `DefaultAgentSessionDataServiceRuntimeDelegate` or pass an explicit delegate.
enum AgentSessionDataServiceAppIntegration {
    private static let delegateInstallation: Void = {
        AgentSessionDataServiceRuntimeRegistry.install(LiveAgentSessionDataServiceRuntimeDelegate())
        CodexDebugLogging.installProvider {
            UserDefaults.standard.bool(forKey: CodexDebugLogging.defaultsKey)
        }
    }()

    @MainActor
    static func installHooks() {
        _ = delegateInstallation
        if AgentRuntimeCatalogAdvertisementSignal.onChange == nil {
            AgentRuntimeCatalogAdvertisementSignal.onChange = {
                ServerNetworkManager.catalogAdvertisementDidChange()
            }
        }
    }
}
