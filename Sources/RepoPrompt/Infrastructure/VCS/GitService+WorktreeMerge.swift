import CryptoKit
import Darwin
import Foundation
import OSLog
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptPersistence
import RepoPromptProcess
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension GitService {
    // MARK: - Worktree Merge Primitives

    func getMergeBase(sourceHead: String, targetHead: String, at repoURL: URL) async throws -> String {
        try GitRevisionArgument.validate(sourceHead)
        try GitRevisionArgument.validate(targetHead)
        let (stdout, stderr, exitCode) = try await runGit(
            ["merge-base", targetHead, sourceHead],
            at: repoURL
        )
        guard exitCode == 0 else {
            throw GitError(message: "git merge-base failed: \(stderr)")
        }
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func isAncestor(_ ancestor: String, of descendant: String, at repoURL: URL) async throws -> Bool {
        try GitRevisionArgument.validate(ancestor)
        try GitRevisionArgument.validate(descendant)
        let (_, stderr, exitCode) = try await runGit(
            ["merge-base", "--is-ancestor", ancestor, descendant],
            at: repoURL
        )
        if exitCode == 0 { return true }
        if exitCode == 1 { return false }
        throw GitError(message: "git merge-base --is-ancestor failed: \(stderr)")
    }

    func inspectMergeState(at repoURL: URL) async throws -> GitWorktreeMergeState {
        let layout = try requireLayout(for: repoURL)
        let mergeHeadURL = layout.gitDir.appendingPathComponent("MERGE_HEAD")
        let mergeHead: String? = if FileManager.default.fileExists(atPath: mergeHeadURL.path) {
            try String(contentsOf: mergeHeadURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            nil
        }
        let conflicts = try await getUnmergedConflictFiles(at: repoURL)
        return GitWorktreeMergeState(
            inProgress: mergeHead?.isEmpty == false,
            mergeHead: mergeHead?.isEmpty == false ? mergeHead : nil,
            conflictFiles: conflicts
        )
    }

    func predictWorktreeMergeConflicts(
        sourceHead: String,
        targetHead: String,
        at repoURL: URL
    ) async throws -> GitWorktreeMergeConflictPrediction {
        let (stdout, stderr, exitCode) = try await runGit(
            ["merge-tree", "--write-tree", "--name-only", "--no-messages", targetHead, sourceHead],
            at: repoURL
        )

        if exitCode == 0 {
            return GitWorktreeMergeConflictPrediction(status: .clean)
        }
        if exitCode == 1 {
            return GitWorktreeMergeConflictPrediction(
                status: .conflicts,
                files: parseMergeTreeConflictFiles(stdout),
                message: stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "git merge-tree predicted conflicts" : nil
            )
        }

        let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "git merge-tree conflict prediction unavailable"
            : stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return GitWorktreeMergeConflictPrediction(status: .unavailable, message: message)
    }

    func getWorktreeMergeSummary(
        sourceHead: String,
        targetHead: String,
        mergeBase: String,
        at repoURL: URL,
        detectRenames: Bool = false
    ) async throws -> GitWorktreeMergeSummary {
        let sourceOnlyRevspec = "\(targetHead)..\(sourceHead)"
        let previewDiffRevspec = "\(mergeBase)..\(sourceHead)"
        let (commitCountOut, commitCountErr, commitCountExit) = try await runGit(
            ["rev-list", "--count", sourceOnlyRevspec],
            at: repoURL
        )
        guard commitCountExit == 0 else {
            throw GitError(message: "git rev-list --count failed: \(commitCountErr)")
        }
        let commits = Int(commitCountOut.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let files = try await getChangedFilesStats(
            compare: .revspec(previewDiffRevspec),
            includeUntrackedWhenApplicable: false,
            detectRenames: detectRenames,
            at: repoURL
        )
        return GitWorktreeMergeSummary(
            commits: commits,
            files: files.count,
            insertions: files.reduce(0) { $0 + ($1.additions ?? 0) },
            deletions: files.reduce(0) { $0 + ($1.deletions ?? 0) }
        )
    }

    func makeWorktreeMergeVisualization(
        source: GitWorktreeMergeEndpoint,
        target: GitWorktreeMergeEndpoint,
        summary: GitWorktreeMergeSummary,
        graphLimit: Int,
        at repoURL: URL
    ) async -> String {
        let header = """
        target \(target.branch ?? target.displayName)      \(target.shortHead)  \(target.path)
           \\
            +-- merge preview: \(summary.commits) commits, \(summary.files) files (+\(summary.insertions) -\(summary.deletions))
           /
        source \(source.branch ?? source.displayName)      \(source.shortHead)  \(source.path)
        """
        let limit = max(0, min(graphLimit, 80))
        guard limit > 0 else { return header }
        let graphRange = "\(target.head)..\(source.head)"
        do {
            let (stdout, _, exitCode) = try await runGit(
                ["log", "--graph", "--decorate", "--oneline", "--color=never", "-n", "\(limit)", graphRange],
                at: repoURL
            )
            let graph = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard exitCode == 0, !graph.isEmpty else { return header }
            return header + "\n\n" + graph
        } catch {
            return header
        }
    }

    func inspectWorktreeMerge(_ request: GitWorktreeMergeInspectRequest) async throws -> GitWorktreeMergeInspection {
        let sourceURL = request.source.url
        let targetURL = request.target.url
        try await validateCurrentEndpoint(request.source, label: "Source")
        try await validateCurrentEndpoint(request.target, label: "Target")
        let mergeBase = try await getMergeBase(
            sourceHead: request.source.head,
            targetHead: request.target.head,
            at: targetURL
        )
        async let sourceStatus = getWorkingStatus(at: sourceURL)
        async let targetStatus = getWorkingStatus(at: targetURL)
        async let sourceMergeState = inspectMergeState(at: sourceURL)
        async let targetMergeState = inspectMergeState(at: targetURL)
        async let sourceFingerprint = getStatusFingerprint(at: sourceURL, baseRef: "HEAD")
        async let targetFingerprint = getStatusFingerprint(at: targetURL, baseRef: "HEAD")
        async let conflictPrediction = predictWorktreeMergeConflicts(
            sourceHead: request.source.head,
            targetHead: request.target.head,
            at: targetURL
        )
        async let summary = getWorktreeMergeSummary(
            sourceHead: request.source.head,
            targetHead: request.target.head,
            mergeBase: mergeBase,
            at: targetURL
        )
        async let sourceAlreadyMerged = isAncestor(request.source.head, of: request.target.head, at: targetURL)

        var blockers: [GitWorktreeMergeBlocker] = []
        if request.source.repositoryID != request.target.repositoryID {
            blockers.append(.init(code: .differentRepository, message: "Source and target worktrees are from different repositories."))
        }
        if request.source.worktreeID == request.target.worktreeID {
            blockers.append(.init(code: .sameWorktree, message: "Source and target worktrees are the same worktree."))
        }

        let resolvedSourceStatus = try await sourceStatus
        let resolvedTargetStatus = try await targetStatus
        let resolvedSourceMergeState = try await sourceMergeState
        let resolvedTargetMergeState = try await targetMergeState
        if !resolvedSourceStatus.isClean {
            blockers.append(.init(
                code: .sourceDirty,
                message: "Source worktree must be clean and committed before merge.",
                paths: resolvedSourceStatus.changedPaths
            ))
        }
        if !resolvedTargetStatus.isClean {
            blockers.append(.init(
                code: .targetDirty,
                message: "Target worktree must be clean before merge.",
                paths: resolvedTargetStatus.changedPaths
            ))
        }
        if resolvedSourceMergeState.inProgress {
            blockers.append(.init(code: .sourceMergeInProgress, message: "Source worktree already has a merge in progress."))
        }
        if resolvedTargetMergeState.inProgress {
            blockers.append(.init(code: .targetMergeInProgress, message: "Target worktree already has a merge in progress."))
        }
        if try await sourceAlreadyMerged {
            blockers.append(.init(code: .noSourceCommits, message: "Source HEAD is already reachable from the target HEAD."))
        }

        let resolvedSummary = try await summary
        let visualization = await makeWorktreeMergeVisualization(
            source: request.source,
            target: request.target,
            summary: resolvedSummary,
            graphLimit: request.graphLimit,
            at: targetURL
        )

        return try await GitWorktreeMergeInspection(
            source: request.source,
            target: request.target,
            mergeBase: mergeBase,
            sourceHead: request.source.head,
            targetHead: request.target.head,
            sourceFingerprint: sourceFingerprint,
            targetFingerprint: targetFingerprint,
            blockers: blockers,
            conflictPrediction: conflictPrediction,
            summary: resolvedSummary,
            visualization: visualization
        )
    }

    func withWorktreeMergeAdvisoryLock<T: Sendable>(
        at repoURL: URL,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        let commonGitDir = try requireLayout(for: repoURL).commonDir.standardizedFileURL.path
        return try await worktreeMutationCoordinator.withLock(key: commonGitDir) {
            try await GitWorktreeMergeAdvisoryLock.withLock(commonGitDir: commonGitDir, operation: operation)
        }
    }

    func applyNoCommitWorktreeMerge(
        sourceHead: String,
        at targetRepoURL: URL
    ) async throws -> GitWorktreeMergeState {
        try await withWorkspaceAuthorityMutation(at: targetRepoURL, kind: .mergeApply) {
            try await withWorktreeMergeAdvisoryLock(at: targetRepoURL) { [weak self] in
                guard let self else {
                    throw GitError(message: "git service was released before merge apply")
                }
                let (_, stderr, exitCode) = try await runGit(
                    ["merge", "--no-ff", "--no-commit", "--no-edit", sourceHead],
                    at: targetRepoURL
                )
                if exitCode == 0 || exitCode == 1 {
                    return try await inspectMergeState(at: targetRepoURL)
                }
                throw GitError(message: "git merge --no-commit failed: \(stderr)")
            }
        }
    }

    func applyAndCommitWorktreeMerge(
        sourceHead: String,
        message: String,
        at targetRepoURL: URL
    ) async throws -> (state: GitWorktreeMergeState, commit: String?) {
        try await withWorkspaceAuthorityMutation(at: targetRepoURL, kind: .mergeApply) {
            try await withWorktreeMergeAdvisoryLock(at: targetRepoURL) { [weak self] in
                guard let self else {
                    throw GitError(message: "git service was released before merge apply")
                }
                let (_, stderr, exitCode) = try await runGit(
                    ["merge", "--no-ff", "--no-commit", "--no-edit", sourceHead],
                    at: targetRepoURL
                )
                if exitCode == 0 || exitCode == 1 {
                    let state = try await inspectMergeState(at: targetRepoURL)
                    guard state.conflictFiles.isEmpty else { return (state: state, commit: nil) }
                    guard state.inProgress else { return (state: state, commit: nil) }
                    let commit = try await commitCurrentMergeWithoutLock(message: message, at: targetRepoURL)
                    return (state: state, commit: commit)
                }
                throw GitError(message: "git merge --no-commit failed: \(stderr)")
            }
        }
    }

    /// Apply a preview whose endpoint identities are revalidated inside the mutation boundary.
    func applyAndCommitWorktreeMerge(
        sourceEndpoint: GitWorktreeMergeEndpoint,
        targetEndpoint: GitWorktreeMergeEndpoint,
        sourceHead: String,
        message: String,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> (state: GitWorktreeMergeState, commit: String?) {
        try await withWorkspaceAuthorityMutation(at: targetEndpoint.url, kind: .mergeApply) {
            try await withWorktreeMergeAdvisoryLock(at: targetEndpoint.url) { [weak self] in
                guard let self else {
                    throw GitError(message: "git service was released before merge apply")
                }
                try await validateCurrentEndpoint(sourceEndpoint, label: "Source")
                try await validateCurrentEndpoint(targetEndpoint, label: "Target")
                let (_, stderr, exitCode) = try await runGit(
                    ["merge", "--no-ff", "--no-commit", "--no-edit", sourceHead],
                    at: targetEndpoint.url,
                    beforeCommit: beforeCommit
                )
                if exitCode == 0 || exitCode == 1 {
                    let state = try await inspectMergeState(at: targetEndpoint.url)
                    guard state.conflictFiles.isEmpty else { return (state: state, commit: nil) }
                    guard state.inProgress else { return (state: state, commit: nil) }
                    let commit = try await commitCurrentMergeWithoutLock(
                        message: message,
                        at: targetEndpoint.url,
                        sourceEndpoint: sourceEndpoint,
                        targetEndpoint: targetEndpoint
                    )
                    return (state: state, commit: commit)
                }
                throw GitError(message: "git merge --no-commit failed: \(stderr)")
            }
        }
    }

    func commitWorktreeMerge(message: String, at targetRepoURL: URL) async throws -> String {
        try await withWorkspaceAuthorityMutation(at: targetRepoURL, kind: .mergeCommit) {
            try await withWorktreeMergeAdvisoryLock(at: targetRepoURL) { [weak self] in
                guard let self else {
                    throw GitError(message: "git service was released before merge commit")
                }
                return try await commitCurrentMergeWithoutLock(message: message, at: targetRepoURL)
            }
        }
    }

    func continueWorktreeMerge(message: String, at targetRepoURL: URL) async throws -> String {
        try await withWorkspaceAuthorityMutation(at: targetRepoURL, kind: .mergeContinue) {
            try await withWorktreeMergeAdvisoryLock(at: targetRepoURL) { [weak self] in
                guard let self else {
                    throw GitError(message: "git service was released before merge continue")
                }
                return try await commitCurrentMergeWithoutLock(message: message, at: targetRepoURL)
            }
        }
    }

    func abortWorktreeMerge(at targetRepoURL: URL) async throws -> Bool {
        let state = try await inspectMergeState(at: targetRepoURL)
        guard state.inProgress else { return false }
        return try await withWorkspaceAuthorityMutation(at: targetRepoURL, kind: .mergeAbort) {
            try await withWorktreeMergeAdvisoryLock(at: targetRepoURL) { [weak self] in
                guard let self else {
                    throw GitError(message: "git service was released before merge abort")
                }
                let (_, stderr, exitCode) = try await runGit(["merge", "--abort"], at: targetRepoURL)
                guard exitCode == 0 else {
                    throw GitError(message: "git merge --abort failed: \(stderr)")
                }
                return true
            }
        }
    }

    func continueWorktreeMerge(
        sourceEndpoint: GitWorktreeMergeEndpoint,
        targetEndpoint: GitWorktreeMergeEndpoint,
        message: String,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> String {
        try await withWorkspaceAuthorityMutation(at: targetEndpoint.url, kind: .mergeContinue) {
            try await withWorktreeMergeAdvisoryLock(at: targetEndpoint.url) { [weak self] in
                guard let self else {
                    throw GitError(message: "git service was released before merge continue")
                }
                try await validateCurrentEndpoint(sourceEndpoint, label: "Source")
                try await validateCurrentEndpoint(targetEndpoint, label: "Target")
                return try await commitCurrentMergeWithoutLock(
                    message: message,
                    at: targetEndpoint.url,
                    sourceEndpoint: sourceEndpoint,
                    targetEndpoint: targetEndpoint,
                    beforeCommit: beforeCommit
                )
            }
        }
    }

    func abortWorktreeMerge(
        targetEndpoint: GitWorktreeMergeEndpoint,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> Bool {
        try await withWorkspaceAuthorityMutation(at: targetEndpoint.url, kind: .mergeAbort) {
            try await withWorktreeMergeAdvisoryLock(at: targetEndpoint.url) { [weak self] in
                guard let self else {
                    throw GitError(message: "git service was released before merge abort")
                }
                let state = try await inspectMergeState(at: targetEndpoint.url)
                guard state.inProgress else { return false }
                try await validateCurrentEndpoint(targetEndpoint, label: "Target")
                let (_, stderr, exitCode) = try await runGit(["merge", "--abort"], at: targetEndpoint.url, beforeCommit: beforeCommit)
                guard exitCode == 0 else {
                    throw GitError(message: "git merge --abort failed: \(stderr)")
                }
                return true
            }
        }
    }

    func commitCurrentMergeWithoutLock(
        message: String,
        at targetRepoURL: URL,
        sourceEndpoint: GitWorktreeMergeEndpoint? = nil,
        targetEndpoint: GitWorktreeMergeEndpoint? = nil,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> String {
        let state = try await inspectMergeState(at: targetRepoURL)
        guard state.inProgress else {
            throw GitError(message: "No Git merge is in progress at \(targetRepoURL.path)")
        }
        guard state.conflictFiles.isEmpty else {
            throw GitError(message: "Cannot commit merge with unresolved conflicts: \(state.conflictFiles.joined(separator: ", "))")
        }
        if let sourceEndpoint {
            try await validateCurrentEndpoint(sourceEndpoint, label: "Source")
        }
        if let targetEndpoint {
            try await validateCurrentEndpoint(targetEndpoint, label: "Target")
        }
        let (_, stderr, exitCode) = try await runGit(
            ["commit", "--no-gpg-sign", "-m", message],
            at: targetRepoURL,
            beforeCommit: beforeCommit
        )
        guard exitCode == 0 else {
            throw GitError(message: "git commit failed: \(stderr)")
        }
        return try await getHeadSHA(at: targetRepoURL)
    }

    func requireLayout(for repoURL: URL) throws -> GitRepositoryLayout {
        guard let layout = getLayout(for: repoURL) else {
            throw GitError(message: "Not a Git worktree: \(repoURL.path)")
        }
        return layout
    }

    func validateCurrentEndpoint(_ endpoint: GitWorktreeMergeEndpoint, label: String) async throws {
        let worktrees = try await listWorktrees(at: endpoint.url)
        let canonicalPath = GitRepoRootAuthorization.canonicalPath(endpoint.path)
        guard let current = worktrees.first(where: {
            GitRepoRootAuthorization.canonicalPath($0.path) == canonicalPath
        }) else {
            throw GitError(message: "\(label) worktree is unavailable: \(endpoint.path)")
        }
        guard current.worktreeID == endpoint.worktreeID else {
            throw GitError(message: "\(label) worktree identity changed since it was resolved: \(endpoint.path)")
        }
        guard current.repository.repositoryID == endpoint.repositoryID else {
            throw GitError(message: "\(label) repository identity changed since it was resolved: \(endpoint.path)")
        }
        guard current.head == endpoint.head else {
            throw GitError(message: "\(label) worktree HEAD changed since it was resolved: \(endpoint.path)")
        }
    }

    func getUnmergedConflictFiles(at repoURL: URL) async throws -> [String] {
        let (stdout, stderr, exitCode) = try await runGit(
            ["diff", "--name-only", "--diff-filter=U", "-z"],
            at: repoURL
        )
        guard exitCode == 0 || exitCode == 1 else {
            throw GitError(message: "git diff --diff-filter=U failed: \(stderr)")
        }
        return stdout.split(separator: "\0", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.isEmpty }
            .sorted()
    }

    func parseMergeTreeConflictFiles(_ stdout: String) -> [String] {
        stdout.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !isHexObjectID($0) }
            .sorted()
    }

    func isHexObjectID(_ text: String) -> Bool {
        guard text.count >= 40 else { return false }
        return text.allSatisfy { character in
            character.isNumber || ("a" ... "f").contains(character.lowercased())
        }
    }

    // Get uncommitted modified files in the repository
}

private extension GitService.WorkingStatus {
    var isClean: Bool {
        staged.isEmpty && modified.isEmpty && untracked.isEmpty
    }

    var changedPaths: [String] {
        Array(Set(staged + modified + untracked)).sorted()
    }
}

// MARK: - Worktree Merge Advisory Lock

private enum GitWorktreeMergeAdvisoryLock {
    static func withLock<T: Sendable>(
        commonGitDir: String,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        let fileManager = FileManager.default
        let mutexDir = URL(fileURLWithPath: commonGitDir, isDirectory: true)
            .appendingPathComponent("repoprompt-mutex", isDirectory: true)
        try fileManager.createDirectory(at: mutexDir, withIntermediateDirectories: true)
        let lockPath = mutexDir.appendingPathComponent("worktree.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw GitService.GitError(message: "Unable to open Git worktree merge lock at \(lockPath): errno \(errno)")
        }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else {
            throw GitService.GitError(message: "Unable to acquire Git worktree merge lock at \(lockPath): errno \(errno)")
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try await operation()
    }
}
