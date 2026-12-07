import Foundation
import RepoPromptDomainRuntime

extension AgentModeViewModel {
    func agentSessionLinkLocalInputSnapshot(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        includeRecords: Bool
    ) -> AgentSessionLinkRetainedLocalInputIndex.Snapshot? {
        linkExecutionRuntime.agentSessionLinkLocalInputSnapshot(for: endpoint, includeRecords: includeRecords)
    }
}
