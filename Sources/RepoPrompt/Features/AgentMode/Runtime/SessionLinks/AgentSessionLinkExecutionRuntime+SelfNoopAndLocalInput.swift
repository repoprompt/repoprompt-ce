import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

extension AgentSessionLinkExecutionRuntime {
    /// Count the body, not registration or a deduplicated transcript representation. A suspended
    /// old body never counts against a replacement attempt.
    func enterSelfNoopBody(origin: AgentSelfMCPCallOrigin, invocationID: UUID, argumentsAreEmpty: Bool) {
        guard let session = sessions[origin.endpoint.tabID], session.runID == origin.runID,
              let owner = session.activeRunOwnership, owner.attemptID == origin.runAttemptID,
              session.isCurrentRunAttemptForCurrentBinding(owner) else { return }
        session.quietLedger.enterDeclarationBody(owner: owner, hostInvocationID: invocationID)
        if !argumentsAreEmpty || session.hasOwnPendingQuietInteraction {
            session.quietLedger.noteOccurrence(owner: owner)
        }
    }

    /// Acceptance is provisional. Call acknowledgement never depends on this verdict.
    func acceptSelfNoopBody(origin: AgentSelfMCPCallOrigin, endpoint: DomainAgentSessionLinkEndpointIdentity?, invocationID: UUID) {
        guard let session = sessions[origin.endpoint.tabID], session.runID == origin.runID,
              let owner = session.activeRunOwnership, owner.attemptID == origin.runAttemptID,
              session.isCurrentRunAttemptForCurrentBinding(owner) else { return }
        guard let endpoint, agentSessionLinkObserverEndpoint(tabID: session.tabID) == endpoint,
              let wakeID = session.quietLedger.routineWakeID(owner: owner),
              !session.hasOwnPendingQuietInteraction
        else {
            session.quietLedger.noteOccurrence(owner: owner)
            return
        }
        session.quietLedger.acceptDeclarationBody(
            owner: owner, hostInvocationID: invocationID, wakeID: wakeID,
            origin: origin, currentEndpoint: endpoint, currentRunID: session.runID
        )
    }

    /// Exact memory-only target lookup. Never hydrates, materializes Read, or scans session history.
    func agentSessionLinkLocalInputSnapshot(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        includeRecords: Bool
    ) -> AgentSessionLinkRetainedLocalInputIndex.Snapshot? {
        guard agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint,
              let session = sessions[endpoint.tabID], session.hasLoadedPersistedState,
              !session.localInputCanonicalCommitPending,
              let snapshot = session.localInputIndex.snapshot else { return nil }
        if includeRecords { return snapshot }
        return .init(
            epoch: snapshot.epoch,
            revision: snapshot.revision,
            producedThrough: snapshot.producedThrough,
            droppedThrough: snapshot.droppedThrough,
            records: []
        )
    }
}
