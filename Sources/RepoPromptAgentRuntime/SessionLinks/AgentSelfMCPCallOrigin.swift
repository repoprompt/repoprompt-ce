import Foundation
import RepoPromptDomainRuntime
import RepoPromptShared

/// Immutable registration-time caller evidence. A delayed tool body may not borrow a later turn's
/// run attempt or a rebound tab even if its connection still resolves to the same session UUID.
package struct AgentSelfMCPCallOrigin: Equatable {
    package let endpoint: DomainAgentSessionLinkEndpointIdentity
    package let runID: UUID
    package let runAttemptID: UUID

    package init(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        runID: UUID,
        runAttemptID: UUID
    ) {
        self.endpoint = endpoint
        self.runID = runID
        self.runAttemptID = runAttemptID
    }

    // Boxed: runtime-sized payloads must not use `@TaskLocal` directly (#1039).
    package static let currentTaskLocal = BoxedTaskLocal<AgentSelfMCPCallOrigin?>(nil)
    package static var current: AgentSelfMCPCallOrigin? {
        currentTaskLocal.get()
    }
}
