import Foundation
import RepoPromptAgentRuntime

extension AgentRepromptHistory {
    private static let maximumTitleBytes = 256

    /// A real title gives the rewriter a topic; a placeholder ("New Chat", "T3") would only add noise.
    static func sessionTitle(_ name: String?) -> String? {
        guard let name = ChatSession.displayableName(name), name != "Agent Session",
              name.range(of: "^[Tt][0-9]+$", options: .regularExpression) == nil else { return nil }
        return trimmed(name, bytes: maximumTitleBytes)
    }
}
