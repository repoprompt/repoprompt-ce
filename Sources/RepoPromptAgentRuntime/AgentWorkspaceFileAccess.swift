import Darwin
import Foundation

/// A missing project directory cannot grant a different checkout. The runtime can
/// still use an empty working directory for an unbound conversation.
package enum AgentWorkspaceFileAccess {
    case workspace
    case conversationOnly(directory: URL)

    package static func conversationOnly(in temporaryDirectory: URL) throws -> Self {
        let directory = temporaryDirectory.appendingPathComponent("RepoPrompt-Agent-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        return .conversationOnly(directory: directory)
    }

    package var permitsWorkspaceFiles: Bool {
        if case .workspace = self { return true }
        return false
    }

    package func workingDirectory(primaryWorkspacePath: String?) -> String? {
        switch self {
        case .workspace: primaryWorkspacePath
        case let .conversationOnly(directory): directory.path
        }
    }

    /// A provider may have written output here. Release the directory only if it is empty.
    package func release() {
        guard case let .conversationOnly(directory) = self else { return }
        _ = rmdir(directory.path)
    }
}
