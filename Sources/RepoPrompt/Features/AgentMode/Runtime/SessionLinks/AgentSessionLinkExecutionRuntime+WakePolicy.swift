import Foundation
import RepoPromptDomainRuntime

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
}
