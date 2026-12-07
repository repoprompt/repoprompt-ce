import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

extension AgentSessionLinkDispatchContext {
    @MainActor
    init(session: AgentTabSession, dispatchID: AgentSessionLinkPromptDispatchID) {
        if var attempt = session.oversight.pendingAutoWake,
           attempt.phase.ownsTransportBoundary,
           !dispatchID.isAutoWakeFamily || dispatchID.autoWakeID == attempt.wakeID
        {
            self.init(dispatchID: .autoWake(wakeID: attempt.wakeID), isPeriodic: attempt.isPeriodic)
            if attempt.isPeriodic, attempt.phase == .preparingDispatch,
               attempt.periodicProducerDispatchID == nil, !dispatchID.isAutoWakeFamily
            {
                attempt.periodicProducerDispatchID = dispatchID
                session.oversight.pendingAutoWake = attempt
            }
        } else {
            self.init(dispatchID: dispatchID, isPeriodic: false)
        }
    }
}

extension AgentSessionLinkExecutionRuntime {
    /// nil when `agentSessionLinkBootstrapState(for:)` would admit this endpoint now.
    func agentSessionLinkBootstrapRefusal(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionOverseerBootstrapRefusal? {
        guard agentSessionLinkBootstrapState(for: endpoint) == nil else { return nil }
        let isLane = sessions[endpoint.tabID]?.createdByOverseerSessionID != nil
        return .classify(candidate: agentSessionLinkModelCandidate(for: endpoint), isOverseerLane: isLane)
    }

    func agentSessionLinkBootstrapState(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionOverseerBootstrapState? {
        guard let candidate = agentSessionLinkModelCandidate(for: endpoint),
              let session = sessions[endpoint.tabID],
              session.createdByOverseerSessionID == nil,
              AgentSessionLinkEndpointEligibility.addDisabledReason(
                  candidate.eligibilityInput,
                  roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring
              ) == nil
        else { return nil }
        let activation = session.oversight.overseerActivation
        if let activation, activation.endpoint != endpoint {
            return nil // Reads fail closed; binding/provenance write owners retire stale activation.
        }
        return AgentSessionOverseerBootstrapState(
            sessionIdentity: ObjectIdentifier(session), provider: session.selectedAgent,
            activation: activation
        )
    }

    /// Synchronous final commit; no authority, persistence, prompt inventory or wake state changes.
    func agentSessionLinkActivateOverseer(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        expected: AgentSessionOverseerBootstrapState
    ) -> Bool {
        guard expected.activation == nil,
              agentSessionLinkBootstrapState(for: endpoint) == expected,
              let session = sessions[endpoint.tabID]
        else { return false }
        session.oversight.overseerActivation = AgentSessionOverseerActivation(endpoint: endpoint, token: UUID())
        return true
    }
}
