import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

/// App-side typed adapters over `AgentTabSession`'s and `AgentTabSessionUIState`'s
/// module-boundary storage slots.
@MainActor
extension AgentTabSession {
    convenience init(tabID: UUID, perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()) {
        self.init(tabID: tabID, perfRecorder: perfRecorder, reconcileContextWindow: AgentTabSession.reconcileAppContextWindow)
    }

    static func reconcileAppContextWindow(_ session: AgentTabSession) {
        guard ClaudeContextUsageEstimator.estimatesUsage(for: session.selectedAgent) else { return }
        ClaudeContextUsageEstimator.reconcileContextWindow(session: session, createsUsage: false)
    }

    var workflowSessionPolicy: AgentWorkflowAvailability.SessionPolicy {
        .init(taskLabelKind: mcpControlContext?.taskLabelKind, isParented: parentSessionID != nil, isMCPControlled: mcpControlContext != nil)
    }

    var selectedModel: AgentModel {
        get { AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel }
        set { selectedModelRaw = newValue.rawValue }
    }

    var codexController: (any CodexSessionControlling)? {
        get { codexControllerStorage as? (any CodexSessionControlling) }
        set { codexControllerStorage = newValue }
    }

    var composerStartCancellation: AgentComposerStartCancellation? {
        get { composerStartCancellationStorage as? AgentComposerStartCancellation }
        set { composerStartCancellationStorage = newValue }
    }

    var permissionProfile: AgentProviderPermissionProfile {
        get { (permissionProfileStorage?.base as? AgentProviderPermissionProfile) ?? .userConfigured }
        set {
            guard permissionProfile != newValue else { return }
            permissionProfileStorage = AnyHashable(newValue)
        }
    }

    var codexControllerPermissionProfile: AgentProviderPermissionProfile? {
        get { codexControllerPermissionProfileStorage?.base as? AgentProviderPermissionProfile }
        set { codexControllerPermissionProfileStorage = newValue.map(AnyHashable.init) }
    }

    var quietTranscriptDisplayCache: AgentQuietTranscriptDisplayCache? {
        get { uiState.quietTranscriptDisplayCache }
        set { uiState.quietTranscriptDisplayCache = newValue }
    }

    var quietTranscriptArchiveDisplayCache: AgentQuietTranscriptDisplayCache.Archive? {
        get { uiState.quietTranscriptArchiveDisplayCache }
        set { uiState.quietTranscriptArchiveDisplayCache = newValue }
    }
}

@MainActor
extension AgentTabSessionUIState {
    var quietTranscriptDisplayCache: AgentQuietTranscriptDisplayCache? {
        get { quietTranscriptDisplayCacheStorage as? AgentQuietTranscriptDisplayCache }
        set { quietTranscriptDisplayCacheStorage = newValue }
    }

    var quietTranscriptArchiveDisplayCache: AgentQuietTranscriptDisplayCache.Archive? {
        get { quietTranscriptArchiveDisplayCacheStorage as? AgentQuietTranscriptDisplayCache.Archive }
        set { quietTranscriptArchiveDisplayCacheStorage = newValue }
    }
}
