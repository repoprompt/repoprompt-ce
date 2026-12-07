import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Explicit opt-in belongs to one session object and exact binding, never to a run/controller or UUID.
package struct AgentSessionOverseerActivation: Hashable {
    package let endpoint: DomainAgentSessionLinkEndpointIdentity
    package let token: UUID

    package init(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        token: UUID
    ) {
        self.endpoint = endpoint
        self.token = token
    }
}

/// An eligible, memory-only incarnation read. The object identity fences activation across awaits.
package struct AgentSessionOverseerBootstrapState: Equatable {
    package let sessionIdentity: ObjectIdentifier
    package let provider: AgentProviderKind
    package let activation: AgentSessionOverseerActivation?

    package init(
        sessionIdentity: ObjectIdentifier,
        provider: AgentProviderKind,
        activation: AgentSessionOverseerActivation?
    ) {
        self.sessionIdentity = sessionIdentity
        self.provider = provider
        self.activation = activation
    }
}

/// Why `become_overseer` cannot activate this session right now.
///
/// `isPermanent` separates sessions that can never oversee (lanes, children, MCP-created or
/// MCP-controlled sessions, explore role, closing) from transient states (thread still loading,
/// binding settling). Only permanent refusals hide the bootstrap tool; a transient refusal keeps
/// it listed so the agent can call it and relay an actionable reason instead of silently lacking it.
package struct AgentSessionOverseerBootstrapRefusal: Equatable {
    package let reason: String
    package let isPermanent: Bool

    package init(reason: String, isPermanent: Bool) {
        self.reason = reason
        self.isPermanent = isPermanent
    }

    package static let notLoaded = Self(
        reason: "This session isn't routed to a loaded Agent Mode tab right now, or its binding is still settling. Retry become_overseer once after this turn; if it still fails, ask the user to start oversight from the session's own tab.",
        isPermanent: false
    )
    package static let overseerLane = Self(
        reason: "This session is a lane created by an overseer, and lanes can't become overseers. Ask the user to start oversight from a top-level session they opened.",
        isPermanent: true
    )
    package static let terminating = Self(reason: "The app is quitting, so oversight can't start.", isPermanent: true)

    package static func classify(
        candidate: AgentSessionLinkEndpointCandidate?,
        isOverseerLane: Bool
    ) -> Self {
        if isOverseerLane { return .overseerLane }
        guard let candidate else { return .notLoaded }
        let input = candidate.eligibilityInput
        if input.isChildSession || input.isMCPControlled || input.isMCPOriginated
            || !candidate.roleAllowsOutboundMonitoring
        {
            return Self(
                reason: "This session can't oversee others: it is a child, MCP-created, MCP-controlled or explore-role session. Ask the user to start oversight from a top-level session they opened.",
                isPermanent: true
            )
        }
        if input.isClosing || input.isDeletionInProgress {
            return Self(reason: "This session is closing or being deleted, so it can't become an overseer.", isPermanent: true)
        }
        if !input.hasDurableBinding, !input.bindingTransitionInProgress {
            return Self(
                reason: "This session hasn't finished saving its first turn yet. Retry become_overseer after this turn ends; if the user is waiting, tell them oversight starts on their next message.",
                isPermanent: false
            )
        }
        if let reason = AgentSessionLinkEndpointEligibility.addDisabledReason(
            input, roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring
        ) {
            return Self(
                reason: "\(reason) This is temporary: retry become_overseer once after this turn.",
                isPermanent: false
            )
        }
        return Self(
            reason: "This session's oversight state changed during the call. Retry become_overseer once.",
            isPermanent: false
        )
    }
}
