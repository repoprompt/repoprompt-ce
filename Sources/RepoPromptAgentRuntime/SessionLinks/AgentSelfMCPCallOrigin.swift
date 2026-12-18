import Foundation
import RepoPromptDomainRuntime
import RepoPromptShared

/// Immutable registration-time caller evidence. A delayed tool body may not borrow a later turn's
/// run attempt or a rebound tab even if its connection still resolves to the same session UUID.
package struct AgentSelfMCPCallOrigin: Equatable {
    package let endpoint: DomainAgentSessionLinkEndpointIdentity
    package let runID: UUID
    package let runAttemptID: UUID

    /// Only wake-setting calls can change durable wake policy. Capture Stop and
    /// the exact activation before the first route validation can suspend.
    package struct WakeAdmission: Equatable {
        package let stopFence: AgentRunStartStopFence
        package let activation: AgentSessionOverseerActivation?

        package init(stopFence: AgentRunStartStopFence, activation: AgentSessionOverseerActivation?) {
            self.stopFence = stopFence
            self.activation = activation
        }
    }

    package let wakeAdmission: WakeAdmission?

    package init(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        runID: UUID,
        runAttemptID: UUID,
        wakeAdmission: WakeAdmission? = nil
    ) {
        self.endpoint = endpoint
        self.runID = runID
        self.runAttemptID = runAttemptID
        self.wakeAdmission = wakeAdmission
    }

    // Boxed: runtime-sized payloads must not use `@TaskLocal` directly (#1039).
    package static let currentTaskLocal = BoxedTaskLocal<AgentSelfMCPCallOrigin?>(nil)
    package static var current: AgentSelfMCPCallOrigin? {
        currentTaskLocal.get()
    }
}
