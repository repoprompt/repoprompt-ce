import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider

@MainActor
final class AgentModeProviderBindingService {
    let preferences: AgentProviderPreferenceSnapshotStore

    convenience init() {
        self.init(preferences: AgentProviderPreferenceSnapshotStore())
    }

    init(preferences: AgentProviderPreferenceSnapshotStore) {
        self.preferences = preferences
    }

    func topLevelSettingsControlsBinding(
        providerID: AgentProviderBindingID,
        claudeEffortLevel: ClaudeCodeEffortLevel? = nil
    ) -> AgentProviderControlsBinding {
        preferences.topLevelSettingsControlsBinding(providerID: providerID, claudeEffortLevel: claudeEffortLevel)
    }

    func controlsBinding(
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String? = nil,
        claudeEffortLevel: ClaudeCodeEffortLevel? = nil,
        permissionProfile: AgentProviderPermissionProfile,
        isSubagent: Bool,
        externallyManagedReason: String?
    ) -> AgentProviderControlsBinding {
        preferences.controlsBinding(
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw,
            claudeEffortLevel: claudeEffortLevel,
            permissionProfile: permissionProfile,
            isSubagent: isSubagent,
            externallyManagedReason: externallyManagedReason,
            forPresentation: true
        )
    }

    func runtimePermission(
        for agent: AgentProviderKind,
        profile: AgentProviderPermissionProfile
    ) -> AgentProviderRuntimePermissionBinding {
        preferences.runtimePermission(for: agent, profile: profile)
    }

    /// Snapshots human-owned Codex capability preferences for a direct Agent Mode launch.
    /// MCP-related sessions remain restricted for their lifetime regardless of preference state.
    func codexCapabilitiesForLaunch(isMCPRelated: Bool) -> CodexCapabilitySettings {
        guard !isMCPRelated else { return .disabled }
        let defaults = preferences.defaults
        return CodexCapabilitySettings(
            appsEnabled: CodexAgentModeBooleanPreference.apps.isEnabled(defaults: defaults),
            pluginsEnabled: CodexAgentModeBooleanPreference.plugins.isEnabled(defaults: defaults),
            mcpElicitationEnabled: CodexAgentModeBooleanPreference.mcpElicitation.isEnabled(defaults: defaults),
            toolSuggestionsEnabled: CodexAgentModeBooleanPreference.toolSuggestions.isEnabled(defaults: defaults)
        )
    }

    func permissionProfileForMCPActivation(isSubagent: Bool) -> AgentProviderPermissionProfile {
        permissionProfileForMCPActivation(isSubagent: isSubagent, provider: nil)
    }

    /// Provider-aware variant of `permissionProfileForMCPActivation(isSubagent:)`.
    ///
    /// MCP-originated agents use the same permission policy as sub-agents, including
    /// top-level sessions created by `agent_run.start` / `agent_manage.create_session`.
    /// When the global policy is `.custom`, the resolver consults the per-provider
    /// override; with `provider == nil` we fall back to `.mcpSafeDefaults` because we can't
    /// make a safer choice without the provider context.
    ///
    /// SEARCH-HELPER: Sub-agent Permissions, tri-state policy, Safe Managed resolution
    func permissionProfileForMCPActivation(
        isSubagent: Bool,
        provider: AgentProviderBindingID?
    ) -> AgentProviderPermissionProfile {
        _ = isSubagent
        let defaults = preferences.defaults
        let global = AgentModePermissionPreferences.subagentPermissionPolicy(defaults: defaults, secureStore: preferences.securePermissions)
        switch global {
        case .safeManaged:
            return .mcpSafeDefaults
        case .inheritProviderSettings:
            return .userConfigured
        case .custom:
            guard let provider else { return .mcpSafeDefaults }
            let level = AgentModePermissionPreferences.providerSubagentPermissionLevel(
                for: provider,
                defaults: defaults,
                secureStore: preferences.securePermissions
            )
            return .providerOverride(level)
        }
    }

    /// Active global sub-agent policy. Exposed so UI callers can bind to the tri-state
    /// without reaching into `AgentModePermissionPreferences` directly.
    func subagentPermissionPolicy() -> AgentSubagentPermissionPolicy {
        AgentModePermissionPreferences.subagentPermissionPolicy(defaults: preferences.defaults, secureStore: preferences.securePermissions)
    }

    func setSubagentPermissionPolicy(_ policy: AgentSubagentPermissionPolicy) {
        AgentModePermissionPreferences.setSubagentPermissionPolicy(policy, defaults: preferences.defaults, secureStore: preferences.securePermissions)
    }

    func providerSubagentPermissionLevel(for providerID: AgentProviderBindingID) -> AgentProviderPermissionLevelID {
        AgentModePermissionPreferences.providerSubagentPermissionLevel(for: providerID, defaults: preferences.defaults, secureStore: preferences.securePermissions)
    }

    func setProviderSubagentPermissionLevel(
        _ level: AgentProviderPermissionLevelID,
        for providerID: AgentProviderBindingID
    ) {
        AgentModePermissionPreferences.setProviderSubagentPermissionLevel(level, for: providerID, defaults: preferences.defaults, secureStore: preferences.securePermissions)
    }

    func externallyManagedPermissionReason(
        isSubagent: Bool,
        isMCPControlled: Bool = true,
        permissionProfile: AgentProviderPermissionProfile
    ) -> String? {
        if isSubagent || isMCPControlled {
            switch permissionProfile {
            case .mcpSafeDefaults:
                return "MCP-started agents use the sub-agent Safe Managed permission defaults."
            case .userConfigured:
                return "MCP-started agents inherit your provider-configured permissions. Change the global sub-agent policy before starting an agent."
            case .providerOverride:
                return "MCP-started agents use the Custom per-provider mode selected in Agent Permissions."
            }
        }
        return nil
    }

    func autoEditGuidance(
        for session: AgentTabSession
    ) -> AgentModeViewModel.AutoEditPermissionGuidance? {
        autoEditGuidance(
            agent: session.selectedAgent,
            autoEditEnabled: session.autoEditEnabled
        )
    }

    func autoEditGuidance(
        agent: AgentProviderKind,
        autoEditEnabled: Bool
    ) -> AgentModeViewModel.AutoEditPermissionGuidance? {
        guard autoEditEnabled == false else { return nil }

        if agent == .codexExec {
            let level: CodexAgentToolPreferences.PermissionLevel
            if let store = preferences.securePermissions {
                guard let document = store.presentationDocuments(for: .codex).codex else { return nil }
                level = document.permissionLevel()
            } else {
                level = CodexAgentToolPreferences.permissionLevel(defaults: preferences.defaults)
            }
            guard level != .readOnly else { return nil }
            return AgentModeViewModel.AutoEditPermissionGuidance(
                provider: .codex,
                message: "Codex sandbox allows file edits — set Read Only",
                actionTitle: "Set Read Only",
                action: .setCodexReadOnly
            )
        }

        if agent.usesClaudeTooling {
            let level: ClaudeAgentToolPreferences.PermissionLevel
            if let store = preferences.securePermissions {
                guard let document = store.presentationDocuments(for: .claude).claude else { return nil }
                level = document.permissionLevel()
            } else {
                level = ClaudeAgentToolPreferences.permissionLevel(defaults: preferences.defaults)
            }
            guard level != .requireApproval else { return nil }
            return AgentModeViewModel.AutoEditPermissionGuidance(
                provider: .claude,
                message: "Claude sandbox allows file edits — set Require Approval",
                actionTitle: "Set Require Approval",
                action: .setClaudeRequireApproval
            )
        }

        return nil
    }

    @discardableResult
    func applyAutoEditGuidanceAction(
        _ action: AgentModeViewModel.AutoEditPermissionGuidance.Action
    ) -> AgentProviderBindingID {
        switch action {
        case .setCodexReadOnly:
            setPermissionLevel(.codex(.readOnly))
        case .setClaudeRequireApproval:
            setPermissionLevel(.claude(.requireApproval))
        }
    }

    func providerPreferenceChanged(
        providerID: AgentProviderBindingID,
        sessions: [AgentTabSession],
        currentTabID: UUID?,
        codexCoordinator: CodexAgentModeCoordinator,
        scheduleSave: @escaping (UUID) -> Void,
        updateActiveBindings: @escaping (AgentTabSession) -> Void,
        refreshGuidance: @escaping () -> Void
    ) {
        var shouldRefreshActiveBindings = false
        var shouldRefreshGuidance = false

        for session in sessions where session.selectedAgent.providerBindingID == providerID {
            scheduleSave(session.tabID)
            if session.tabID == currentTabID {
                shouldRefreshActiveBindings = true
                shouldRefreshGuidance = true
            }

            switch providerID {
            case .codex:
                codexCoordinator.handleToolPreferencesChanged(for: session)
            case .claude, .antigravity:
                // The execution host observes live permission changes for these providers.
                break
            case .openCode, .cursor:
                applyLiveACPPermissionPreferences(
                    to: session, currentTabID: currentTabID, updateActiveBindings: updateActiveBindings
                )
            case .grokBuild, .devin:
                // These providers take their permission level as a launch-time CLI flag
                // (`--always-approve` / `--permission-mode`); it applies to newly launched
                // processes and never mutates a running controller. The next run builds a
                // fresh controller because `isCompatibleWith` keys on that flag.
                break
            }
        }

        if shouldRefreshActiveBindings, let active = sessions.first(where: { $0.tabID == currentTabID }) {
            updateActiveBindings(active)
        } else if shouldRefreshGuidance {
            refreshGuidance()
        }
    }

    private func applyLiveACPPermissionPreferences(
        to session: AgentTabSession, currentTabID: UUID?,
        updateActiveBindings: @escaping (AgentTabSession) -> Void
    ) {
        guard session.runState.isActive, let controller = session.acpController else { return }
        let agent = session.selectedAgent
        let profile = session.permissionProfile
        let runtime = runtimePermission(for: agent, profile: profile)
        let attempt = session.activeRunAttemptID
        let binding = session.bindingTransitionGeneration
        let runID = session.runID
        let ownsRun: @MainActor @Sendable () -> Bool = { [weak session, weak controller] in
            guard let session, let controller else { return false }
            return session.runState.isActive && session.acpController === controller
                && session.activeRunAttemptID == attempt && session.runID == runID
                && session.bindingTransitionGeneration == binding && session.selectedAgent == agent
        }
        let isCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak session] in
            guard let self, let session, !Task.isCancelled, ownsRun() else { return false }
            return session.permissionProfile == profile && runtimePermission(for: agent, profile: profile) == runtime
        }
        Task { @MainActor in
            guard isCurrent() else { return }
            do {
                if agent == .openCode {
                    guard let mode = runtime.acpSessionModeID else { return }
                    await controller.setAutoApproveAllToolPermissions(false)
                    guard isCurrent() else { return }
                    try await controller.setSessionMode(mode)
                } else {
                    await controller.setAutoApproveAllToolPermissions(runtime.autoApproveAllACPToolPermissions)
                }
                guard isCurrent() else { return }
                if runtime.acceptsPendingACPApprovalWhenActivated {
                    for request in session.pendingApprovals {
                        guard isCurrent() else { return }
                        guard case .acp = request.requestID else { continue }
                        let replied = await controller.respondToPendingPermissionAfterModeChange(
                            id: request.requestID.displayValue, expectedID: request.id
                        ) {
                            await MainActor.run { isCurrent() && session.pendingApprovals.contains(request) }
                        }
                        guard ownsRun() else { return }
                        if replied, session.pendingApprovals.contains(request), session.removePendingApproval(id: request.id) != nil {
                            AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
                        }
                    }
                }
            } catch {
                if AgentRuntimeProviderService.enableDebugLogging {
                    print("[ACP-Runner] Failed to update \(agent.displayName) permissions: \(error.localizedDescription)")
                }
            }
            if isCurrent(), session.tabID == currentTabID { updateActiveBindings(session) }
        }
    }

    func antigravityFullAccessAuthority(for profile: AgentProviderPermissionProfile) -> @Sendable () -> Bool {
        if profile == .userConfigured, let secureStore = preferences.securePermissions {
            return { secureStore.cachedAntigravityAllowsFullAccess() }
        }
        let allows = runtimePermission(for: .antigravity, profile: profile).autoApproveAllACPToolPermissions
        return { allows }
    }

    func applyAntigravityPermissionPreferences(
        to session: AgentTabSession,
        scope: AgentSessionRuntimeStore.Scope,
        membership: AgentSessionRuntimeStore.MembershipIdentity,
        allowPrivilegeIncrease: Bool
    ) {
        guard let controller = session.acpController else { return }
        let profile = session.permissionProfile
        let runtime = runtimePermission(for: .antigravity, profile: profile)
        guard let sessionModeID = runtime.acpSessionModeID else { return }
        controller.updateAntigravityFullAccessAuthority(
            antigravityFullAccessAuthority(for: profile), allowPrivilegeIncrease: allowPrivilegeIncrease
        )
        let updateID = UUID()
        session.antigravityPermissionUpdateID = updateID
        let isCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak scope, weak session, weak controller] in
            guard let self, let scope, let session, let controller,
                  scope.holds(membership, for: session),
                  session.antigravityPermissionUpdateID == updateID,
                  session.selectedAgent == .antigravity, session.acpController === controller,
                  session.permissionProfile == profile,
                  runtimePermission(for: .antigravity, profile: profile) == runtime
            else { return false }
            if allowPrivilegeIncrease, runtime.autoApproveAllACPToolPermissions {
                guard session.runState.isActive, scope.membership(of: session)?.permitsBindingPreparation == true,
                      scope.executableHost?.route.isClosing == false
                else { return false }
            }
            return true
        }
        Task { @MainActor in
            do {
                try await controller.applyAntigravityPermissionMode(
                    sessionModeID, yolo: runtime.autoApproveAllACPToolPermissions,
                    allowPrivilegeIncrease: allowPrivilegeIncrease, isCurrent: { @MainActor in isCurrent() }
                )
            } catch {
                if AgentRuntimeProviderService.enableDebugLogging {
                    print("[ACP-Runner] Antigravity permission mode update failed: \(error.localizedDescription)")
                }
            }
        }
    }

    @discardableResult
    func setPermissionLevel(_ id: AgentProviderPermissionLevelID) -> AgentProviderBindingID {
        preferences.setPermissionLevel(id)
    }

    func applyCodexToolSettingMutation(_ mutation: CodexToolSettingMutation) {
        preferences.applyCodexToolSettingMutation(mutation)
    }

    func applyClaudeToolSettingMutation(_ mutation: ClaudeToolSettingMutation) {
        preferences.applyClaudeToolSettingMutation(mutation)
    }

    func setClaudeEffortLevel(_ level: ClaudeCodeEffortLevel) {
        preferences.setClaudeEffortLevel(level)
    }

    func setClaudeEffortLevel(
        _ level: ClaudeCodeEffortLevel,
        forModelRaw modelRaw: String?,
        agentKind: AgentProviderKind?
    ) {
        preferences.setClaudeEffortLevel(level, forModelRaw: modelRaw, agentKind: agentKind)
    }

    func claudeEffortLevel() -> ClaudeCodeEffortLevel {
        ClaudeAgentToolPreferences.effortLevel(defaults: preferences.defaults)
    }

    func claudeEffortLevel(
        forModelRaw modelRaw: String?,
        agentKind: AgentProviderKind?
    ) -> ClaudeCodeEffortLevel {
        guard let modelRaw, let agentKind else {
            return claudeEffortLevel()
        }
        return ClaudeAgentToolPreferences.effortLevel(
            forModelRaw: modelRaw,
            agentKind: agentKind,
            defaults: preferences.defaults
        )
    }

    func bumpRevision(for providerID: AgentProviderBindingID) {
        preferences.bumpRevision(for: providerID)
    }
}
