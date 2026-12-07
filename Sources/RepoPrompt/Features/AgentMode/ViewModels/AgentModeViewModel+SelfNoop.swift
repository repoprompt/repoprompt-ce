import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

extension AgentModeViewModel {
    func enterSelfNoopBody(origin: AgentSelfMCPCallOrigin, invocationID: UUID, argumentsAreEmpty: Bool) {
        linkExecutionRuntime.enterSelfNoopBody(origin: origin, invocationID: invocationID, argumentsAreEmpty: argumentsAreEmpty)
    }

    func acceptSelfNoopBody(origin: AgentSelfMCPCallOrigin, endpoint: DomainAgentSessionLinkEndpointIdentity?, invocationID: UUID) {
        linkExecutionRuntime.acceptSelfNoopBody(origin: origin, endpoint: endpoint, invocationID: invocationID)
    }
}
