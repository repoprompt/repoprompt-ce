import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Asks for a task title only while the live tab has a default one and the run offers `set_status`.
@MainActor
enum AgentSessionLinkTabNaming {
    /// Samples the live title and returned tool list. A missing catalog skips the cue.
    static func cue(
        for session: AgentTabSession, dispatchID: AgentSessionLinkPromptDispatchID, links: AgentSessionLinkExecutionRuntime
    ) -> String? {
        guard links.commands.isAvailable(), !dispatchID.isWaitingContinuation,
              !AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(session, dispatchID),
              links.sessions[session.tabID] === session,
              let endpoint = links.agentSessionLinkObserverEndpoint(tabID: session.tabID),
              let title = links.scope?.executableHost?.workspaceActivation?.defaultExecutionSessionTitle(for: endpoint),
              ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.setStatus),
              let projection = links.agentSessionLinkRunCatalogProjectionByEndpoint[endpoint],
              let route = projection.routeToken, route.runID == session.runID, route.observerEndpoint == endpoint,
              projection.returnedCatalog?[MCPWindowToolName.setStatus]?.count == 1,
              links.hasCurrentRunCatalogRouteTokenInCurrentMCPServer(route, tabID: session.tabID)
        else { return nil }
        return AgentSessionLinkPromptComposer.tabNamingCue(forDefaultTitle: title)
    }

    /// Rebuilds a retry from its released claim and a fresh title sample.
    static func retryText(
        _ text: String, claim: AgentSessionLinkOutboundPromptClaim?, session: AgentTabSession,
        dispatchID: AgentSessionLinkPromptDispatchID, links: AgentSessionLinkExecutionRuntime?
    ) -> String {
        let namingCue = links.flatMap { cue(for: session, dispatchID: dispatchID, links: $0) }
        return AgentSessionLinkPromptComposer.decorated(text, tabNamingCue: namingCue, fragment: claim?.fragment)
    }
}
