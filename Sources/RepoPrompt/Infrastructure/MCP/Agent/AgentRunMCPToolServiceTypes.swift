import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext

struct AgentRunWaitScopeRegistration: Equatable {
    let token: UUID
    let parentRunID: UUID
}

struct AgentRunWaitScopeCompletion: Equatable {
    enum Reason: String, Equatable {
        case snapshotReady = "snapshot_ready"
        case timedOut = "timed_out"
        case startupPending = "startup_pending"
        case expired
        case superseded
        case cancelled
        case error
    }

    let reason: Reason
    let result: String?
    let winnerSessionID: UUID?
    let pendingSessionIDs: Set<UUID>
    let errorDescription: String?
}

enum MultiWaitDisposition {
    case actionable(AgentRunMCPSnapshot)
    case steeringInterrupted(AgentRunSessionStore.NoteworthyWake)
    case superseded(AgentRunMCPSnapshot)
    case terminalPublicationRejected(String)
    case timedOut
    case expired
    case cancelled
}

struct WaitAnyResult {
    let sessionID: UUID
    let disposition: MultiWaitDisposition
}

struct SteerControlIdentity {
    let sessionID: UUID
    let activationID: UUID
    let registration: AgentRunSessionStore.Registration
}

struct SteerControlResolution {
    let session: AgentModeViewModel.TabSession
    let reactivatedTarget: AgentModeViewModel.MCPSessionTarget?
    let reactivatedControlIdentity: SteerControlIdentity?
}

struct TimestampedWaitAnyResult {
    let result: WaitAnyResult
    let completedAt: ContinuousClock.Instant
}

struct CancelledSingleWaitResolution {
    let rawValue: Value
    let completion: AgentRunWaitScopeCompletion
}

final class WaitScopeCompletionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storedCompletion: AgentRunWaitScopeCompletion?

    func set(_ completion: AgentRunWaitScopeCompletion) {
        lock.lock()
        storedCompletion = completion
        lock.unlock()
    }

    func get() -> AgentRunWaitScopeCompletion? {
        lock.lock()
        let completion = storedCompletion
        lock.unlock()
        return completion
    }
}

let agentRunSteeringWakeNote = "Steering interrupted this wait; the agent run has not completed. After responding to the user, call agent_run.wait for this session again to resume waiting."
let agentRunExpiredHandleRecoveryNote = [
    "This run/control/wait handle has expired.",
    "If the session still exists in the active workspace, you can usually continue it with `agent_run` using `op: \"steer\"`,",
    "the same `session_id`, and a new `message`.",
    "Use `op: \"start\"` only when you want a new session."
].joined(separator: " ")
