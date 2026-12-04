import Foundation
import RepoPromptSettingsCore

package typealias AgentTaskRouterDemandSnapshot = RoutingSettingsSnapshot

package extension RoutingSettingsSnapshot {
    var requiredBackendIDs: Set<DecisionServiceID> {
        var ids: Set<DecisionServiceID> = []
        if routerEnabled || autoWorkflowEnabled, let raw = selectedBackendRawValue,
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            ids.insert(.init(rawValue: raw))
        }
        if autoEffortEnabled {
            let raw = autoEffortBackendRawValue ?? DecisionServiceID.jev.rawValue
            if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ids.insert(.init(rawValue: raw))
            }
        }
        return ids
    }
}

@MainActor
package protocol AgentTaskRouterDemandSource: Sendable {
    func routerDemandSnapshot() -> AgentTaskRouterDemandSnapshot
    func routerDemandUpdates() -> AsyncStream<AgentTaskRouterDemandSnapshot>
}

extension GlobalSettingsStore: AgentTaskRouterDemandSource {
    package func routerDemandSnapshot() -> AgentTaskRouterDemandSnapshot {
        routingSettingsSnapshot()
    }

    package func routerDemandUpdates() -> AsyncStream<AgentTaskRouterDemandSnapshot> {
        routingSettingsUpdates()
    }
}
