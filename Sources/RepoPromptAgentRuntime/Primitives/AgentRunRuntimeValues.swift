import Foundation

/// Runtime values deliberately independent of the presentation view-model namespace.
/// These are in-memory contracts, not persisted type names or new lifecycle authorities.
/// The old nested spellings remain aliases while the in-app runtime seam is prepared.
package enum AgentRunInteractionTransport: Equatable {
    case ui
    case mcp(sessionID: UUID, originatingConnectionID: UUID?)
}

package enum AgentMCPInstructionDispatch: String, Equatable {
    case deliveredIntoWaitingContinuation = "delivered_waiting_continuation"
    case queuedClaudeInterrupt = "queued_claude_interrupt"
    case queuedACPInterrupt = "queued_acp_interrupt"
    case queuedFollowUp = "queued_follow_up"
    case dispatchedCodexTurn = "dispatched_codex_turn"
    case startedRun = "started_run"

    /// Whether this dispatch sent an instruction into an already-running session.
    /// Used to suppress stale assistant previews in the immediate steer response.
    package var isActiveRunDispatch: Bool {
        switch self {
        case .queuedClaudeInterrupt, .queuedACPInterrupt, .queuedFollowUp, .dispatchedCodexTurn:
            true
        case .deliveredIntoWaitingContinuation, .startedRun:
            false
        }
    }

    /// Whether MCP waiters should be woken as soon as `mcpDispatchInstruction` returns.
    /// Some runtimes accept the local queue before provider delivery; those signal later
    /// from their provider-specific flush path.
    package var signalsMCPDeliveryAfterDispatch: Bool {
        guard isActiveRunDispatch else { return false }
        switch self {
        case .queuedClaudeInterrupt, .queuedACPInterrupt:
            return false
        case .queuedFollowUp, .dispatchedCodexTurn:
            return true
        case .deliveredIntoWaitingContinuation, .startedRun:
            return false
        }
    }
}

package struct AgentMCPActiveInstructionDispatchPlan {
    package let delivery: AgentMCPInstructionDispatch
    package let codexAttemptID: UUID?
    package let signalsDeliveryAfterDispatch: Bool

    package init(
        delivery: AgentMCPInstructionDispatch,
        codexAttemptID: UUID?,
        signalsDeliveryAfterDispatch: Bool
    ) {
        self.delivery = delivery
        self.codexAttemptID = codexAttemptID
        self.signalsDeliveryAfterDispatch = signalsDeliveryAfterDispatch
    }
}

package struct AgentNonCodexTurnTokenAccumulator {
    package var estimatedUserInputTokens: Int = 0
    package var estimatedToolInputTokens: Int = 0
    package var estimatedToolOutputTokens: Int = 0
    /// Exact stream-derived context snapshot for the current turn (from usage events),
    /// tracked separately from the session-wide display value to prevent billed-turn
    /// aggregates from overwriting it.
    package var observedContextUsedTokens: Int?

    package var estimatedInputTokens: Int {
        estimatedUserInputTokens + estimatedToolInputTokens + estimatedToolOutputTokens
    }

    package init(
        estimatedUserInputTokens: Int = 0,
        estimatedToolInputTokens: Int = 0,
        estimatedToolOutputTokens: Int = 0,
        observedContextUsedTokens: Int? = nil
    ) {
        self.estimatedUserInputTokens = estimatedUserInputTokens
        self.estimatedToolInputTokens = estimatedToolInputTokens
        self.estimatedToolOutputTokens = estimatedToolOutputTokens
        self.observedContextUsedTokens = observedContextUsedTokens
    }
}
