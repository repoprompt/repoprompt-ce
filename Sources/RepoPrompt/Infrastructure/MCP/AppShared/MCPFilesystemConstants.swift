import Foundation
import RepoPromptShared
import RepoPromptWorkspaceContext

enum MCPFilesystemConstants {
    static let identity = WorkspaceContextFilesystemIdentity.identity

    static var bootstrapSocketName: String {
        identity.bootstrapSocketName
    }

    static func socketDirectoryURL() -> URL {
        identity.socketDirectoryURL()
    }

    static func bootstrapSocketURL() -> URL {
        identity.bootstrapSocketURL()
    }

    static func eventsDirectoryURL() -> URL {
        identity.externalEventsDirectoryURL()
    }
}
