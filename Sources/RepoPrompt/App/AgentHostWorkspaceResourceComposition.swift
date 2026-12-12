import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

extension AgentHostWorkspaceResources {
    static func makeFiles(settingsStore: GlobalSettingsStore) -> WorkspaceFileContextStore {
        makeFiles(
            nonGitCodeMapsEnabled: settingsStore.nonGitCodeMapsEnabled,
            codeMapsGloballyDisabled: settingsStore.globalCodeMapsDisabled()
        )
    }

    nonisolated static func makeFiles(
        nonGitCodeMapsEnabled: Bool,
        codeMapsGloballyDisabled: Bool
    ) -> WorkspaceFileContextStore {
        #if DEBUG
            WorkspaceFileContextStore(
                startupFeatureFlags: .current(), enableCatalogShardShadowValidation: false,
                nonGitCodeMapsEnabled: nonGitCodeMapsEnabled,
                codeMapsGloballyDisabled: codeMapsGloballyDisabled,
                restorePerfRecorder: AppWorkspaceRestorePerfRecorder(), perfRecorder: AppAgentModePerfRecorder()
            )
        #else
            WorkspaceFileContextStore(
                startupFeatureFlags: .current(), nonGitCodeMapsEnabled: nonGitCodeMapsEnabled,
                codeMapsGloballyDisabled: codeMapsGloballyDisabled,
                restorePerfRecorder: AppWorkspaceRestorePerfRecorder(), perfRecorder: AppAgentModePerfRecorder()
            )
        #endif
    }
}
