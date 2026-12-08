import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

extension AgentSessionLinkExecutionRuntime {
    static func providerSwitchHasOwnedCarryingAttempt(_ session: TabSession) -> Bool {
        AgentSessionLinkDeliveryReadiness.providerSwitchHasOwnedCarryingAttempt(session)
    }

    static func providerSwitchUnconfirmed(_ session: TabSession) -> Bool {
        AgentSessionLinkDeliveryReadiness.providerSwitchUnconfirmed(session)
    }

    static func providerSwitchNeedsReview(_ session: TabSession, excluding inputID: UUID? = nil) -> Bool {
        AgentSessionLinkDeliveryReadiness.providerSwitchNeedsReview(session, excluding: inputID)
    }

    static func providerSwitchIsInFlightOnActiveRun(_ session: TabSession) -> Bool {
        AgentSessionLinkDeliveryReadiness.providerSwitchIsInFlightOnActiveRun(session)
    }

    static func agentSessionLinkDeliveryReadinessSnapshot(
        session: TabSession,
        endpointMatchesGrant: Bool,
        isClosing: Bool,
        ignoresComposerSubmissionInFlight: Bool = false,
        ignoresSelfCompactRequestID: UUID? = nil,
        ignoresProviderSwitchStalenessAfterAcceptance: Bool = false
    ) -> AgentSessionLinkDeliveryReadiness.Snapshot {
        AgentSessionLinkDeliveryReadiness.snapshot(
            session: session,
            endpointMatchesGrant: endpointMatchesGrant,
            isClosing: isClosing,
            ignoresComposerSubmissionInFlight: ignoresComposerSubmissionInFlight,
            ignoresSelfCompactRequestID: ignoresSelfCompactRequestID,
            ignoresProviderSwitchStalenessAfterAcceptance: ignoresProviderSwitchStalenessAfterAcceptance
        )
    }

    func agentSessionLinkRunFacts(
        for candidate: AgentSessionLinkEndpointCandidate, capturedStatus: DomainAgentSessionLinkStatus
    ) -> AgentRunQuietFacts? {
        guard case let .success(writer) = transcriptWriter(for: candidate),
              writer.session.permitsBoundOperationAndSave else { return nil }
        let session = writer.session
        // The published status, not a later mutable runState, chooses the cutoff.
        let state: AgentSessionRunState = switch capturedStatus {
        case .idle: .idle
        case .running: .running
        case .awaitingUser: .waitingForUser
        }
        guard let facts = session.quietRunFacts(capturedState: state) else { return nil }
        let instructionWait = session.runState == .waitingForUser
            && session.instructionContinuation != nil && session.instructionWaitID != nil
        return AgentRunQuietFacts(
            settledThrough: facts.settledThrough,
            ordinaryThrough: facts.ordinaryThrough,
            supplementalNeedsUser: session.pendingCodexHookReview != nil || instructionWait
        )
    }
}
