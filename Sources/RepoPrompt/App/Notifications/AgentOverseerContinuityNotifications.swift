import Foundation
import RepoPromptAgentRuntime

extension Notification.Name {
    /// Projection invalidation only. Carries no permission, scope, message, or session identity.
    static let agentOverseerContinuityDidChange = AgentSessionOversightIntentStore.continuityDidChangeNotificationName
}
