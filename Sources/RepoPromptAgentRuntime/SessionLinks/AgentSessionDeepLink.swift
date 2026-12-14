import Foundation

/// A session address never pins a transient window or the tab currently presenting it.
package enum AgentSessionDeepLink {
    package static let scheme = "repoprompt-ce"

    package static func canonicalSessionURL(workspaceID: UUID?, sessionID: UUID) -> URL? {
        guard let workspaceID else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = "agent"
        components.path = "/session"
        components.queryItems = [
            URLQueryItem(name: "workspace_id", value: workspaceID.uuidString),
            URLQueryItem(name: "session_id", value: sessionID.uuidString)
        ]
        return components.url
    }
}
