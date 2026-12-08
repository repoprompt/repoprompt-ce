import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts

@MainActor
extension AgentModeViewModel {
    func toggleAutoEdit() {
        setAutoEditEnabled(!autoEditEnabled)
    }

    func setAutoEditEnabled(_ enabled: Bool) {
        guard let tabID = currentTabID else {
            ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(enabled)
            autoEditEnabled = enabled
            refreshAutoEditPermissionGuidanceForActiveSession()
            syncAllActiveUIState()
            return
        }
        // Saved sessions must finish restoration before accepting a manual mutation.
        if interactionRuntime.setAutoEditEnabled(enabled, for: session(for: tabID)) == nil {
            syncAllActiveUIState()
        }
    }

    static func autoEditPermissionGuidance(
        agent: AgentProviderKind,
        autoEditEnabled: Bool,
        codexPermissionLevel: CodexAgentToolPreferences.PermissionLevel,
        claudePermissionLevel: ClaudeAgentToolPreferences.PermissionLevel,
        claudeBashToolEnabled: Bool
    ) -> AutoEditPermissionGuidance? {
        guard autoEditEnabled == false else { return nil }

        if agent == .codexExec {
            guard codexPermissionLevel != .readOnly else { return nil }
            return AutoEditPermissionGuidance(
                provider: .codex,
                message: "Codex sandbox allows file edits — set Read Only",
                actionTitle: "Set Read Only",
                action: .setCodexReadOnly
            )
        }

        if agent.usesClaudeTooling {
            guard claudePermissionLevel != .requireApproval else { return nil }
            return AutoEditPermissionGuidance(
                provider: .claude,
                message: "Claude sandbox allows file edits — set Require Approval",
                actionTitle: "Set Require Approval",
                action: .setClaudeRequireApproval
            )
        }

        return nil
    }

    @discardableResult
    func refreshAutoEditPermissionGuidanceForActiveSession(syncUI: Bool = true) -> Bool {
        guard let activeSession else {
            guard autoEditPermissionGuidance != nil else { return false }
            autoEditPermissionGuidance = nil
            if syncUI {
                ui.statusPills.update(makeStatusPillsSnapshot())
            }
            return true
        }
        let nextGuidance = providerBindingService.autoEditGuidance(for: activeSession)
        if activeSession.runState.isActive,
           activeSession.autoEditEnabled == false,
           autoEditPermissionGuidance != nil,
           nextGuidance == nil
        {
            return false
        }
        guard autoEditPermissionGuidance != nextGuidance else { return false }
        autoEditPermissionGuidance = nextGuidance
        if syncUI {
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
        return true
    }

    func applyAutoEditPermissionGuidanceAction() {
        guard let guidance = autoEditPermissionGuidance else { return }
        let providerID = providerBindingService.applyAutoEditGuidanceAction(guidance.action)
        providerPreferenceDidChange(providerID, bumpProviderBindingRevision: false)
        refreshAutoEditPermissionGuidanceForActiveSession()
    }

    func setProviderPermissionLevel(_ id: AgentProviderPermissionLevelID) {
        let providerID = providerBindingService.setPermissionLevel(id)
        // Secure Antigravity writes refresh every window through the store notification.
        guard providerID != .antigravity || providerBindingService.preferences.securePermissions == nil else { return }
        providerPreferenceDidChange(providerID, bumpProviderBindingRevision: false)
    }

    func applyCodexToolSettingMutation(_ mutation: CodexToolSettingMutation) {
        providerBindingService.applyCodexToolSettingMutation(mutation)
        providerPreferenceDidChange(.codex, bumpProviderBindingRevision: false)
    }

    func applyClaudeToolSettingMutation(_ mutation: ClaudeToolSettingMutation) {
        providerBindingService.applyClaudeToolSettingMutation(mutation)
        providerPreferenceDidChange(.claude, bumpProviderBindingRevision: false)
    }

    func setClaudeEffortLevel(_ level: ClaudeCodeEffortLevel) {
        if let activeSession, activeSession.selectedAgent.usesClaudeTooling {
            guard AgentModelCatalog.supportedClaudeEfforts(
                forSelectedModelRaw: activeSession.selectedModelRaw,
                agentKind: activeSession.selectedAgent
            ).contains(level) else { return }
            activeSession.selectedClaudeEffortRaw = level.rawValue
            providerBindingService.setClaudeEffortLevel(
                level,
                forModelRaw: activeSession.selectedModelRaw,
                agentKind: activeSession.selectedAgent
            )
            if activeSession.isMCPOriginated {
                activeSession.selectedReasoningEffortRaw = level.rawValue
            }
            activeSession.isDirty = true
            persistenceRuntime.scheduleSave(for: activeSession)
            updateBindingsFromSession(activeSession)
            claudeCoordinator.scheduleApplyCurrentClaudeModelAndEffortIfPossible(
                for: activeSession,
                reason: "claude_effort_changed"
            )
        } else {
            providerBindingService.setClaudeEffortLevel(level)
        }
        syncAllActiveUIState()
    }

    func restoreClaudeEffort(from persisted: AgentSession, to session: TabSession) {
        session.selectedClaudeEffortRaw = session.selectedAgent.usesClaudeTooling
            ? persisted.agentReasoningEffort : nil
        if session.selectedAgent.usesClaudeTooling {
            _ = claudeCoordinator.currentClaudeEffortLevel(for: session)
        }
    }

    func providerPreferenceDidChange(
        _ providerID: AgentProviderBindingID,
        bumpProviderBindingRevision: Bool = true
    ) {
        if bumpProviderBindingRevision {
            providerBindingService.bumpRevision(for: providerID)
        }
        if providerBindingService.preferences.securePermissions == nil {
            runtimeHost.applyProviderPermissionPreferenceChange(providerID)
        }
        providerBindingService.providerPreferenceChanged(
            providerID: providerID,
            sessions: Array(sessions.values),
            currentTabID: currentTabID,
            codexCoordinator: codexCoordinator,
            scheduleSave: { [weak self] tabID in
                self?.persistenceRuntime.scheduleSave(for: tabID)
            },
            updateActiveBindings: { [weak self] session in
                self?.updateBindingsFromSession(session)
            },
            refreshGuidance: { [weak self] in
                self?.refreshAutoEditPermissionGuidanceForActiveSession()
            }
        )
        syncAllActiveUIState()
    }
}
