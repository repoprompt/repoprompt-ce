import Foundation

/// Single decision authority identity for Agent compose-tab/session identity transitions.
///
/// Callers may own presentation, persistence, provider, or MCP mechanics, but none of
/// those layers may independently retarget a live Agent operation. They consume the
/// immutable identities produced here.
// swiftformat:disable:next redundantSendable
package struct AgentProvisionalAdmissionIdentity: Equatable, Hashable, Sendable {
    package let recoveryID: UUID
    package let workspaceID: UUID
    package let tabID: UUID
    package let sessionID: UUID
    package let replacementTabID: UUID

    package init(
        recoveryID: UUID,
        workspaceID: UUID,
        tabID: UUID,
        sessionID: UUID,
        replacementTabID: UUID
    ) {
        self.recoveryID = recoveryID
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.sessionID = sessionID
        self.replacementTabID = replacementTabID
    }
}
