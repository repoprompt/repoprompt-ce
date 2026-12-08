import Foundation
import RepoPromptAgentRuntime

/// App-owned composition hooks for `AgentSessionDataService`. Headless/module clients
/// use the inert defaults in `AgentSessionDataServiceRuntimeHooks` or pass explicit hooks.
enum AgentSessionDataServiceAppIntegration {
    private static let hookInstallation: Void = {
        AgentSessionDataServiceRuntimeHooks.install(AgentSessionDataServiceRuntimeHooks(
            normalizePersistedSelection: { agentRaw, modelRaw in
                AgentModelCatalog.normalizePersistedSelection(agentRaw: agentRaw, modelRaw: modelRaw)
            },
            defaultWorktreeMergeReconciliationHooks: {
                .live()
            },
            beginDurableDeletion: { sessionID, origin, admissionIsCurrent in
                let token = try await AgentSessionDurableDeletionReporter.beginDurableDeletion(
                    sessionID: sessionID,
                    origin: origin,
                    admissionIsCurrent: admissionIsCurrent
                )
                return AgentSessionDurableDeletionToken(token)
            },
            didFailDurableDeletion: { token in
                guard let attempt = token.rawValue as? AgentSessionDeletionRegistry.AttemptToken else { return }
                await AgentSessionDurableDeletionReporter.didFailDurableDeletion(attempt)
            },
            didCommitDurableDeletion: { token, fileRemoved in
                guard let attempt = token.rawValue as? AgentSessionDeletionRegistry.AttemptToken else { return }
                await AgentSessionDurableDeletionReporter.didCommitDurableDeletion(attempt, fileRemoved: fileRemoved)
            },
            isOracleIdleForDeletion: { sessionID in
                OracleBackgroundInvocationRegistry.shared.isIdleForDeletion(sessionID)
            },
            closeAllOracleInvocations: { sessionID in
                OracleBackgroundInvocationRegistry.shared.closeAll(sessionID: sessionID)
            },
            removeIdleDeletedOracleSession: { sessionID in
                OracleBackgroundInvocationRegistry.shared.removeIdleDeletedSession(sessionID)
            },
            removeSettledOracleSession: { sessionID in
                OracleBackgroundInvocationRegistry.shared.removeSettledSession(sessionID)
            }
        ))
    }()

    @MainActor
    static func installHooks() {
        _ = hookInstallation
        if AgentRuntimeCatalogAdvertisementSignal.onChange == nil {
            AgentRuntimeCatalogAdvertisementSignal.onChange = {
                ServerNetworkManager.catalogAdvertisementDidChange()
            }
        }
        if AgentSessionDeletionFence.isPermanentlyDeleted == nil {
            AgentSessionDeletionFence.isPermanentlyDeleted = { sessionID in
                AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID)
            }
        }
        if AgentSessionDeletionFence.isDeletionInProgress == nil {
            AgentSessionDeletionFence.isDeletionInProgress = { sessionID in
                AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID)
            }
        }
        if AgentTabSession.reconcileContextWindowAfterIdentityChangeHook == nil {
            AgentTabSession.reconcileContextWindowAfterIdentityChangeHook = { session in
                guard ClaudeContextUsageEstimator.estimatesUsage(for: session.selectedAgent) else { return }
                ClaudeContextUsageEstimator.reconcileContextWindow(session: session, createsUsage: false)
            }
        }
        if AgentSessionRuntimeStore.onInit == nil {
            AgentSessionRuntimeStore.onInit = {
                AgentSessionDataServiceAppIntegration.installHooks()
            }
        }
        if AgentSessionRuntimeStore.onMakeScope == nil {
            AgentSessionRuntimeStore.onMakeScope = { scope in
                scope.installAppHooksIfNeeded()
            }
        }
    }
}
