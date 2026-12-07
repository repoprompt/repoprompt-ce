import Foundation

package struct GitWorktreeCreateFailure: Equatable {
    /// Refused under the mutation lock before any creation side effect or commit fence: nothing was created.
    package let refusedBeforeCreation: Bool
    /// The requested branch already exists, by the preflight check or by Git's own report.
    package let branchExists: Bool

    package init(refusedBeforeCreation: Bool, branchExists: Bool) {
        self.refusedBeforeCreation = refusedBeforeCreation
        self.branchExists = branchExists
    }
}

package struct GitError: LocalizedError {
    package let message: String
    /// Set only by worktree creation, where the evidence is: its preflight or Git's own `worktree add` stderr.
    /// Callers classify from this, never by searching a message that also carries refs and paths.
    package var worktreeCreateFailure: GitWorktreeCreateFailure?

    package init(message: String, worktreeCreateFailure: GitWorktreeCreateFailure? = nil) {
        self.message = message
        self.worktreeCreateFailure = worktreeCreateFailure
    }

    package var errorDescription: String? {
        Self.friendlyErrorDescription(for: message)
    }

    /// The same failure, also naming the workspace root that `checkout` serves.
    package func naming(workspaceRoot: String, servedBy checkout: String) -> GitError {
        GitError(
            message: "\(message) Workspace root \(workspaceRoot) is served by checkout \(checkout).",
            worktreeCreateFailure: worktreeCreateFailure
        )
    }

    package static func friendlyErrorDescription(for rawMessage: String) -> String {
        let lowercased = rawMessage.lowercased()
        guard lowercased.contains("git-lfs"), lowercased.contains("command not found") else {
            return rawMessage
        }

        let action = if lowercased.hasPrefix("git diff") {
            "Git diff"
        } else if lowercased.hasPrefix("git fetch") {
            "Git fetch"
        } else if lowercased.hasPrefix("git status") {
            "Git status"
        } else {
            "Git"
        }

        return "\(action) couldn’t launch git-lfs from RepoPrompt’s subprocess environment. If git-lfs is installed, restart RepoPrompt and make sure it’s available from your login shell PATH.\n\nRaw error: \(rawMessage)"
    }
}
