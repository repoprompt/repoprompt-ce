import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

extension AgentSessionLinkExecutionRuntime {
    enum PeriodicIdleWakeChange {
        case enabled(Bool)
        case intervalSeconds(Int)
    }

    enum WakePolicyChange {
        case automaticUpdates(Bool)
        case selectedTargets(Set<UUID>)
        case routineInterval(enabled: Bool, seconds: Int)
        case periodicIdle(PeriodicIdleWakeChange)
    }

    /// Policy writes and the matching admission fences belong to the session's writer.
    /// A presentation observes the committed values and can update its index afterward.
    @discardableResult
    func setWakePolicy(_ change: WakePolicyChange, for endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        let operation: AgentSessionLinkAutoWakeDiagnostics.WakePolicyOperation = switch change {
        case .automaticUpdates: .automaticUpdates
        case .selectedTargets: .selectedTargets
        case .routineInterval: .routineInterval
        case .periodicIdle: .periodicIdle
        }
        guard let command = admit(endpoint: endpoint) else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(
                operation: operation,
                reason: .runtimeEndpointMismatch,
                isIndependentHost: scope?.executableHost?.route.identity.kind == .independent
            )
            return false
        }
        guard command.writer.session.hasLoadedPersistedState else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(
                operation: operation,
                reason: .persistedStateNotLoaded,
                isIndependentHost: command.writer.scope.executableHost?.route.identity.kind == .independent
            )
            return false
        }
        let owner = command.writer.scope
        let session = command.writer.session
        let previous = session.oversight
        switch change {
        case let .automaticUpdates(enabled):
            guard previous.autoWakeOnUpdates != enabled else { return true }
            session.oversight.autoWakeOnUpdates = enabled
        case let .selectedTargets(targets):
            guard previous.autoWakeTargetSessionIDs != targets else { return true }
            session.oversight.autoWakeTargetSessionIDs = targets
        case let .routineInterval(enabled, seconds):
            let seconds = AgentSessionLinkRoutineWakeInterval.normalized(seconds)
            guard previous.routineWakeIntervalEnabled != enabled || previous.routineWakeIntervalSeconds != seconds else { return true }
            session.oversight.routineWakeIntervalEnabled = enabled
            session.oversight.routineWakeIntervalSeconds = seconds
        case let .periodicIdle(.enabled(enabled)):
            guard previous.periodicIdleWakeEnabled != enabled
                || previous.periodicIdleWakeAllowsStandalone != enabled else { return true }
            session.oversight.periodicIdleWakeEnabled = enabled
            session.oversight.periodicIdleWakeAllowsStandalone = enabled
        case let .periodicIdle(.intervalSeconds(seconds)):
            let seconds = AgentSessionLinkPeriodicWakeInterval.normalized(seconds)
            guard previous.periodicIdleWakeIntervalSeconds != seconds else { return true }
            session.oversight.periodicIdleWakeIntervalSeconds = seconds
        }
        session.isDirty = true
        owner.persistence.scheduleSave(for: session)
        switch change {
        case let .automaticUpdates(enabled):
            if enabled { agentSessionLinkClearAutoWakeSuppression(for: endpoint) }
            agentSessionLinkFenceAutoWakeSelectionChange(for: endpoint)
        case .selectedTargets:
            agentSessionLinkFenceAutoWakeSelectionChange(for: endpoint)
        case .routineInterval:
            agentSessionLinkNoteRoutineWakeIntervalChanged(for: endpoint)
        case .periodicIdle:
            agentSessionLinkReconcilePeriodicWake(for: endpoint)
        }
        session.monitorObservationSignal.send(())
        owner.presentation.oversightPolicyChanged(session)
        return true
    }

    /// Assigns only durable fields. No callback or persistence may run under the grant fence.
    static func writeWakeSettings(
        _ session: TabSession, autoWake: Bool?, routine: (enabled: Bool, seconds: Int)?,
        keepAlive: Bool?, keepAliveSeconds: Int?
    ) -> [String: Value] {
        var changed: [String: Value] = [:]
        if let autoWake, session.oversight.autoWakeOnUpdates != autoWake {
            session.oversight.autoWakeOnUpdates = autoWake
            changed["auto_wake_on_updates"] = .bool(autoWake)
        }
        if let routine, (session.oversight.routineWakeIntervalEnabled, session.oversight.routineWakeIntervalSeconds) != routine {
            session.oversight.routineWakeIntervalEnabled = routine.enabled
            session.oversight.routineWakeIntervalSeconds = routine.seconds
            changed["routine_interval_seconds"] = .int(routine.enabled ? routine.seconds : 0)
        }
        if let keepAlive,
           session.oversight.periodicIdleWakeEnabled != keepAlive
           || session.oversight.periodicIdleWakeAllowsStandalone != keepAlive
        {
            session.oversight.periodicIdleWakeEnabled = keepAlive
            session.oversight.periodicIdleWakeAllowsStandalone = keepAlive
            changed["keep_alive_enabled"] = .bool(keepAlive)
        }
        if let keepAliveSeconds, session.oversight.periodicIdleWakeIntervalSeconds != keepAliveSeconds {
            session.oversight.periodicIdleWakeIntervalSeconds = keepAliveSeconds
            changed["keep_alive_interval_seconds"] = .int(keepAliveSeconds)
        }
        return changed
    }

    func publishWakeSettings(
        _ changed: [String: Value],
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        session: TabSession,
        owner: AgentSessionRuntimeStore.Scope
    ) {
        guard !changed.isEmpty else { return }
        session.isDirty = true
        owner.persistence.scheduleSave(for: session)
        if changed["auto_wake_on_updates"] != nil {
            // Re-enable clears failure suppression, not the selection/admission fence or queue.
            if session.oversight.autoWakeOnUpdates {
                agentSessionLinkClearAutoWakeSuppression(for: endpoint)
            }
            agentSessionLinkFenceAutoWakeSelectionChange(for: endpoint)
        }
        if changed["routine_interval_seconds"] != nil {
            agentSessionLinkNoteRoutineWakeIntervalChanged(for: endpoint)
        }
        if changed["keep_alive_enabled"] != nil || changed["keep_alive_interval_seconds"] != nil {
            agentSessionLinkReconcilePeriodicWake(for: endpoint)
        }
        session.monitorObservationSignal.send(())
        owner.presentation.oversightPolicyChanged(session)
    }

    func agentSelfConfigureWake(
        patch: AgentSelfMCPToolService.WakePatch,
        origin: AgentSelfMCPCallOrigin,
        settings: GlobalSettingsStore,
        outbound: DomainAgentSessionLinkOutboundCommit?,
        isRouteCurrent: @MainActor () -> Bool
    ) async -> [String: Value]? {
        let endpoint = origin.endpoint
        let bridge = AgentSessionLinkRuntimeBridge.shared
        guard !Task.isCancelled, !bridge.isFrozenForShutdown, isRouteCurrent(),
              let session = origin.matchingSession(endpoint: endpoint, lookup: { sessions[$0] }, observerEndpoint: {
                  agentSessionLinkObserverEndpoint(tabID: $0)
              }), session.parentSessionID == nil, session.runState == .running, !session.terminalCommitInProgress,
              session.hasLoadedPersistedState,
              let admission = origin.wakeAdmission, admission.stopFence.permitsStart(of: session),
              let command = admit(endpoint: endpoint), command.writer.session === session, command.isCurrent,
              settings.allowsSelfWakeConfiguration(),
              ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.selfConfigureWake)
        else { return nil }
        let routineSelection = patch.routineSeconds.map {
            AgentSessionLinkRoutineWakeInterval.pickerSelection($0, retaining: session.oversight.routineWakeIntervalSeconds)
        }
        func mutate() -> [String: Value] {
            Self.writeWakeSettings(
                session, autoWake: patch.autoWake, routine: routineSelection,
                keepAlive: patch.keepAlive, keepAliveSeconds: patch.keepAliveSeconds
            )
        }
        let changed: [String: Value]
        if !patch.changesAutoWake {
            changed = mutate()
        } else if let activation = admission.activation {
            guard bridge.overseerBootstrapState(for: endpoint)?.activation == activation else { return nil }
            changed = mutate()
        } else {
            // A later activation cannot replace the sampled grant after revocation.
            guard let committed = outbound?.withLiveGrant(mutate) else { return nil }
            changed = committed
        }
        publishWakeSettings(changed, for: endpoint, session: session, owner: command.writer.scope)
        if changed["auto_wake_on_updates"] != nil {
            await bridge.refreshWakeSettingsProjection(for: endpoint)
        }
        return changed
    }
}
