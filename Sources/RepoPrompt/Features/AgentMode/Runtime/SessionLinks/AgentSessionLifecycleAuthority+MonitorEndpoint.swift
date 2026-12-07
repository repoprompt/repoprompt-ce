import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

extension AgentSessionLifecycleAuthority.Identity {
    /// Maps the app-owned lifecycle identity onto the domain endpoint DTO.
    ///
    /// This is deliberately the only conversion in the codebase: the domain actor must never learn
    /// about `AgentSessionLifecycleAuthority`, and oversight must never invent an endpoint from a
    /// raw `(tabID, sessionID)` pair. A `nil` `sessionID` yields `nil` rather than an endpoint that
    /// could compare equal to another unbound tab.
    func monitorEndpoint(windowID: Int) -> DomainAgentSessionLinkEndpointIdentity? {
        guard let sessionID else { return nil }
        return DomainAgentSessionLinkEndpointIdentity(
            windowID: windowID,
            workspaceID: workspaceID,
            tabID: tabID,
            sessionID: sessionID,
            persistentBindingGeneration: persistentBindingGeneration,
            bindingTransitionGeneration: bindingTransitionGeneration
        )
    }
}
