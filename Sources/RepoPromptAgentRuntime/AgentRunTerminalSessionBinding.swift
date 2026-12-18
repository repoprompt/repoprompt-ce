import Foundation
import RepoPromptDomainRuntime

/// Provider-specific terminal observation hooks attached to an `AgentRunTerminalSessionBinding`
/// (quiet-check-in tool observation flushing/completeness and provider follow-up deferral).
@MainActor
package protocol AgentRunTerminalObservationDelegate: AnyObject {
    var canFlushQuietToolObservations: Bool { get }
    func flushQuietToolObservations() async -> Bool
    func quietToolObservationsAreComplete() -> Bool
    func deferQueuedFollowUp(_ revision: AgentRunTerminalCommitRevision) -> Bool
}

package extension AgentRunTerminalObservationDelegate {
    var canFlushQuietToolObservations: Bool {
        false
    }

    func flushQuietToolObservations() async -> Bool {
        false
    }

    func quietToolObservationsAreComplete() -> Bool {
        true
    }

    func deferQueuedFollowUp(_: AgentRunTerminalCommitRevision) -> Bool {
        false
    }
}

/// Exact-object-bound capabilities used by the terminal settlement spine.
///
/// This protocol carries no concrete app session class and performs no lookup by
/// `tabID`. Concrete runtime implementations hold the exact session directly while
/// the terminal barrier operates only on this capability surface and `AgentRunAttemptLifecycle`.
@MainActor
package protocol AgentRunTerminalSessionBinding: AnyObject {
    var tabID: UUID { get }
    var lifecycle: AgentRunAttemptLifecycle { get }
    var terminalObservations: (any AgentRunTerminalObservationDelegate)? { get set }

    func validatesOwnership(_ ownership: AgentRunOwnership, expectedRunID: UUID?) -> Bool
    var providerDrainGeneration: UInt64 { get }
    var terminalTurnID: UUID? { get }
    var queuedFollowUp: AgentRunPendingInstruction? { get }
    func setFollowUpPending(_ pending: Bool)
    func removeFirstQueuedFollowUp() -> AgentRunPendingInstruction?
    var preservesStaleQueuedInput: Bool { get }
    func appendError(_ text: String)
    func finishActiveState(ownership: AgentRunOwnership, terminalState: AgentSessionRunState, source: String)
    func retainProcessRunIdentity(_ runID: UUID, terminalTurnID: UUID)
    var sourceItemsRevision: Int { get }
    var assistantDeltaFlushGeneration: UInt64 { get }
    var latestFailureText: String? { get }

    func sealQuietCheckIn(
        owner: AgentRunOwnership,
        terminalState: AgentSessionRunState,
        normal: Bool,
        hasSuccessor: Bool
    )
    func flushPendingAssistantDelta()
    func finalizeStreamingItems()
    func finalizePendingToolCalls(_ terminalState: AgentSessionRunState)
    func finalizeNonCodexTurnUsage()
    func cancelPendingInteractions(reviewReason: String)
    func finalizeAttachments(
        reservationID: UUID?,
        disposition: DomainAgentRunAttachmentTurnDisposition
    )
    func setAgentRunInactive()
    func prepareTerminalPublication()
    func makeTerminalPublicationEnvelope(
        ownership: AgentRunOwnership,
        terminalState: AgentSessionRunState,
        expectedRunID: UUID?,
        failureReason: DomainAgentRunSnapshot.FailureReason?
    ) -> AgentRunTerminalPublicationEnvelope?
    func updateBindings()
    func notifyAgentTurnComplete()
    func notifyAgentTurnFailed(_ errorText: String?)
    func scheduleSave()
    func publishTerminalCommit(
        revision: AgentRunTerminalCommitRevision,
        successorKind: AgentRunEpochTransitionKind?
    ) async -> AgentRunTerminalPublicationResult
    func permitsTerminalSuccessor(
        revision: AgentRunTerminalCommitRevision,
        publicationResult: AgentRunTerminalPublicationResult
    ) -> Bool
    func startFollowUpRun(_ instruction: AgentRunPendingInstruction)
    func onSelfCompactTerminalSettled(
        revision: AgentRunTerminalCommitRevision,
        publicationResult: AgentRunTerminalPublicationResult,
        teardownSettled: @escaping AgentDispatchCondition
    )
}

package extension AgentRunTerminalSessionBinding {
    var preservesStaleQueuedInput: Bool {
        false
    }

    /// A queued composer turn has no transcript row to fall back to. Keep it
    /// editable if publication loses authority before committing a successor.
    func discardStaleFollowUp() {
        if !preservesStaleQueuedInput { _ = removeFirstQueuedFollowUp() }
    }

    func sealQuietCheckIn(
        owner _: AgentRunOwnership,
        terminalState _: AgentSessionRunState,
        normal _: Bool,
        hasSuccessor _: Bool
    ) {}

    func notifyAgentTurnFailed(_: String?) {}

    func permitsTerminalSuccessor(
        revision _: AgentRunTerminalCommitRevision,
        publicationResult _: AgentRunTerminalPublicationResult
    ) -> Bool {
        true
    }

    func onSelfCompactTerminalSettled(
        revision _: AgentRunTerminalCommitRevision,
        publicationResult _: AgentRunTerminalPublicationResult,
        teardownSettled _: @escaping AgentDispatchCondition
    ) {}
}
