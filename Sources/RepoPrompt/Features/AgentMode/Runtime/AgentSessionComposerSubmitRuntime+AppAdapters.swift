import Foundation
import RepoPromptAgentRuntime

@MainActor
extension AgentSessionComposerSubmitClaim {
    var canonicalHost: AgentSessionRuntimeHost? {
        guard let host = scope.executableHost, host.workspaceActivation != nil else { return nil }
        return host
    }
}

@MainActor
extension AgentSessionComposerSubmitRuntime {
    typealias FreshTaskRoutingOwnership = AgentFreshTaskRoutingOwnership<AgentTaskRoutingPolicy.StagedTaskRoutingResult>

    subscript(freshTaskRouting tabID: UUID) -> FreshTaskRoutingOwnership? {
        get { freshTaskRoutingStorageByTabID[tabID]?.payload as? FreshTaskRoutingOwnership }
        set {
            freshTaskRoutingStorageByTabID[tabID] = newValue.map { (requestID: $0.requestID, payload: $0) }
        }
    }

    var freshTaskRoutingByTabID: [UUID: FreshTaskRoutingOwnership] {
        get {
            freshTaskRoutingStorageByTabID.compactMapValues { $0.payload as? FreshTaskRoutingOwnership }
        }
        set {
            var mapped: [UUID: (requestID: UUID, payload: Any)] = [:]
            for (key, value) in newValue {
                mapped[key] = (value.requestID, value)
            }
            freshTaskRoutingStorageByTabID = mapped
        }
    }
}
