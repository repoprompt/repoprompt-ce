import Foundation

/// Display-only staging candidate for a quiet-ledger run attempt, passed into
/// `AgentTranscriptBuilder.stagingQuietCandidate(_:in:)` without retaining live session state.
package struct AgentRunQuietDisplayCandidate: Equatable {
    package let owner: AgentRunOwnership
    package let startKey: Int
    package let wakeID: UUID
    package let turnID: UUID
    package let local: AgentTranscriptQuietLocalTurn

    package init(
        owner: AgentRunOwnership,
        startKey: Int,
        wakeID: UUID,
        turnID: UUID,
        local: AgentTranscriptQuietLocalTurn
    ) {
        self.owner = owner
        self.startKey = startKey
        self.wakeID = wakeID
        self.turnID = turnID
        self.local = local
    }
}
