import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

extension AgentHostWorkspaceResources {
    static func makeFiles(settingsStore: GlobalSettingsStore) -> WorkspaceFileContextStore {
        makeFiles(codeMapSettings: settingsStore.codeMapSettingsSnapshot())
    }

    nonisolated static func makeFiles(
        codeMapSettings: GlobalSettingsStore.CodeMapSettingsSnapshot
    ) -> WorkspaceFileContextStore {
        makeFiles(
            nonGitCodeMapsEnabled: codeMapSettings.nonGitCodeMapsEnabled,
            codeMapsGloballyDisabled: codeMapSettings.codeMapsGloballyDisabled,
            nonGitSettingRevision: codeMapSettings.nonGitSettingRevision,
            codeMapsGlobalSettingRevision: codeMapSettings.globalSettingRevision
        )
    }

    nonisolated static func makeFiles(
        nonGitCodeMapsEnabled: Bool,
        codeMapsGloballyDisabled: Bool,
        nonGitSettingRevision: UInt64 = 0,
        codeMapsGlobalSettingRevision: UInt64 = 0
    ) -> WorkspaceFileContextStore {
        #if DEBUG
            WorkspaceFileContextStore(
                startupFeatureFlags: .current(), enableCatalogShardShadowValidation: false,
                nonGitCodeMapsEnabled: nonGitCodeMapsEnabled,
                codeMapsGloballyDisabled: codeMapsGloballyDisabled,
                nonGitSettingRevision: nonGitSettingRevision,
                codeMapsGlobalSettingRevision: codeMapsGlobalSettingRevision,
                restorePerfRecorder: AppWorkspaceRestorePerfRecorder(), perfRecorder: AppAgentModePerfRecorder()
            )
        #else
            WorkspaceFileContextStore(
                startupFeatureFlags: .current(), nonGitCodeMapsEnabled: nonGitCodeMapsEnabled,
                codeMapsGloballyDisabled: codeMapsGloballyDisabled,
                nonGitSettingRevision: nonGitSettingRevision,
                codeMapsGlobalSettingRevision: codeMapsGlobalSettingRevision,
                restorePerfRecorder: AppWorkspaceRestorePerfRecorder(), perfRecorder: AppAgentModePerfRecorder()
            )
        #endif
    }
}
