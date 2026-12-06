import Foundation

// MARK: - Git Branch Switch Models

package enum GitShortRef {
    package static func shortHead(_ head: String) -> String {
        String(head.prefix(7))
    }

    package static func detachedLabel(head: String) -> String {
        "detached \(shortHead(head))"
    }
}

package struct GitBranchSwitchOptions: Equatable {
    package let rootPath: String
    package let repoRootPath: String
    package let currentBranch: String?
    package let currentHead: String
    package let isDetached: Bool
    package let branches: [VCSBranch]

    package init(
        rootPath: String,
        repoRootPath: String,
        currentBranch: String?,
        currentHead: String,
        isDetached: Bool,
        branches: [VCSBranch]
    ) {
        self.rootPath = rootPath
        self.repoRootPath = repoRootPath
        self.currentBranch = currentBranch
        self.currentHead = currentHead
        self.isDetached = isDetached
        self.branches = branches
    }
}

package enum GitBranchSwitchPreflightWarning: String, Equatable {
    case detachedHead
    case uncommittedChanges
    case mergeInProgress
}

package struct GitBranchSwitchPreflight: Equatable {
    package let rootPath: String
    package let repoRootPath: String
    package let targetBranch: String
    package let currentBranch: String?
    package let currentHead: String
    package let isCurrentBranch: Bool
    package let warnings: [GitBranchSwitchPreflightWarning]

    package init(
        rootPath: String,
        repoRootPath: String,
        targetBranch: String,
        currentBranch: String?,
        currentHead: String,
        isCurrentBranch: Bool,
        warnings: [GitBranchSwitchPreflightWarning]
    ) {
        self.rootPath = rootPath
        self.repoRootPath = repoRootPath
        self.targetBranch = targetBranch
        self.currentBranch = currentBranch
        self.currentHead = currentHead
        self.isCurrentBranch = isCurrentBranch
        self.warnings = warnings
    }

    package var isDetached: Bool {
        currentBranch == nil
    }
}

package struct GitBranchSwitchRequest: Equatable {
    package let branchName: String
    package let expectedCurrentBranch: String?
    package let expectedCurrentHead: String?

    package init(
        branchName: String,
        expectedCurrentBranch: String? = nil,
        expectedCurrentHead: String? = nil
    ) {
        self.branchName = branchName
        self.expectedCurrentBranch = expectedCurrentBranch
        self.expectedCurrentHead = expectedCurrentHead
    }
}

package struct GitBranchSwitchResult: Equatable {
    package let rootPath: String
    package let repoRootPath: String
    package let previousBranch: String?
    package let previousHead: String
    package let newBranch: String
    package let newHead: String
    package let didSwitch: Bool

    package init(
        rootPath: String,
        repoRootPath: String,
        previousBranch: String?,
        previousHead: String,
        newBranch: String,
        newHead: String,
        didSwitch: Bool
    ) {
        self.rootPath = rootPath
        self.repoRootPath = repoRootPath
        self.previousBranch = previousBranch
        self.previousHead = previousHead
        self.newBranch = newBranch
        self.newHead = newHead
        self.didSwitch = didSwitch
    }
}

package enum GitBranchSwitchError: LocalizedError, Equatable {
    case unavailable(String)
    case invalidBranchName(String)
    case branchNotLocal(String)
    case branchCheckedOutInWorktree(branch: String, worktreePath: String, worktreeName: String?)
    case staleCheckout(expectedBranch: String?, actualBranch: String?, expectedHead: String?, actualHead: String?)
    case gitRefused(String)

    package var errorDescription: String? {
        switch self {
        case let .unavailable(message):
            return message
        case let .invalidBranchName(branch):
            return "Invalid Git branch name for branch switching: \(branch)"
        case let .branchNotLocal(branch):
            return "Local branch not found: \(branch). RepoPrompt only switches existing local branches in this UI."
        case let .branchCheckedOutInWorktree(branch, worktreePath, worktreeName):
            if let worktreeName = worktreeName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !worktreeName.isEmpty
            {
                return "Cannot switch this checkout to \(branch) because that branch is already checked out in worktree \(worktreeName) at \(worktreePath)."
            }
            return "Cannot switch this checkout to \(branch) because that branch is already checked out in another worktree at \(worktreePath)."
        case let .staleCheckout(expectedBranch, actualBranch, expectedHead, actualHead):
            let expected = expectedBranch ?? expectedHead.map(GitShortRef.detachedLabel(head:)) ?? "unknown checkout"
            let actual = actualBranch ?? actualHead.map(GitShortRef.detachedLabel(head:)) ?? "unknown checkout"
            return "The checkout changed before RepoPrompt switched branches. Expected \(expected), now on \(actual). Reload branches and try again."
        case let .gitRefused(message):
            return GitError.friendlyErrorDescription(for: message)
        }
    }
}

package enum GitBranchSwitchValidation {
    package static func validateLocalBranchName(_ branchName: String) throws {
        let trimmed = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == branchName,
              !branchName.isEmpty,
              !branchName.hasPrefix("-"),
              !branchName.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0) })
        else {
            throw GitBranchSwitchError.invalidBranchName(branchName)
        }
    }

    package static func validateExpectedCheckout(
        expectedBranch: String?,
        expectedHead: String?,
        actualBranch: String?,
        actualHead: String
    ) throws {
        if let expectedBranch, expectedBranch != actualBranch {
            throw GitBranchSwitchError.staleCheckout(
                expectedBranch: expectedBranch,
                actualBranch: actualBranch,
                expectedHead: expectedHead,
                actualHead: actualHead
            )
        }
        if let expectedHead, expectedHead != actualHead {
            throw GitBranchSwitchError.staleCheckout(
                expectedBranch: expectedBranch,
                actualBranch: actualBranch,
                expectedHead: expectedHead,
                actualHead: actualHead
            )
        }
    }

    package static func shouldFallbackFromGitSwitchError(_ stderr: String) -> Bool {
        let lowercased = stderr.lowercased()
        return lowercased.contains("'switch' is not a git command")
            || lowercased.contains("unknown command 'switch'")
            || lowercased.contains("unknown subcommand: switch")
    }
}
