import Foundation

// MARK: - Git Backend

/// VCS backend implementation that wraps the existing GitService.
/// This provides a bridge from the VCS abstraction layer to the existing git infrastructure.
package actor GitBackend: VCSBackend {
    // MARK: - Properties

    package nonisolated let kind: VCSBackendKind = .git
    package nonisolated let capabilities: VCSCapabilities = .git

    package let gitService: GitService

    // MARK: - Initialization

    package init(gitService: GitService = GitService()) {
        self.gitService = gitService
    }

    package func invalidateUntrackedStats(at root: URL) async {
        await gitService.invalidateUntrackedStats(at: root)
    }

    /// The environment this backend's Git subprocesses inherit.
    package func gitProcessEnvironment() async -> [String: String] {
        await gitService.preparedProcessEnvironment()
    }

    // MARK: - Repository Discovery

    package func findRepoRoot(from url: URL) async throws -> URL? {
        try await gitService.findGitRoot(from: url)
    }

    package func isRepository(at url: URL) async -> Bool {
        await gitService.isGitRepository(at: url)
    }

    // MARK: - Reference Operations

    package func getHeadID(at repoURL: URL) async throws -> String {
        try await gitService.getHeadSHA(at: repoURL)
    }

    package func getRefID(ref: String, at repoURL: URL) async throws -> String {
        try await gitService.getRefSHA(at: repoURL, ref: ref)
    }

    // MARK: - Status Operations

    package func getCurrentBranch(at repoURL: URL) async throws -> String? {
        let branch = try await gitService.getCurrentBranch(at: repoURL)
        return branch.isEmpty ? nil : branch
    }

    package func getLocalBranches(at repoURL: URL, limit: Int) async throws -> [VCSBranch] {
        try await gitService.getLocalBranches(at: repoURL, limit: limit)
    }

    package func gitBranchSwitchOptions(at repoURL: URL) async throws -> GitBranchSwitchOptions {
        try await gitService.gitBranchSwitchOptions(at: repoURL)
    }

    package func preflightGitBranchSwitch(branchName: String, at repoURL: URL) async throws -> GitBranchSwitchPreflight {
        try await gitService.preflightGitBranchSwitch(branchName: branchName, at: repoURL)
    }

    package func switchGitBranch(_ request: GitBranchSwitchRequest, at repoURL: URL) async throws -> GitBranchSwitchResult {
        try await gitService.switchGitBranch(request, at: repoURL)
    }

    package func getRemoteBranches(at repoURL: URL, limit: Int) async throws -> [VCSBranch] {
        try await gitService.getRemoteBranches(at: repoURL, limit: limit)
    }

    package func getTags(at repoURL: URL, limit: Int) async throws -> [VCSTag] {
        try await gitService.getTags(at: repoURL, limit: limit)
    }

    package func getUpstreamRef(at repoURL: URL) async throws -> String? {
        try await gitService.getUpstreamRef(at: repoURL)
    }

    package func getAheadBehind(vs ref: String, at repoURL: URL) async throws -> (ahead: Int, behind: Int)? {
        try await gitService.getAheadBehind(vs: ref, at: repoURL)
    }

    package func getRepositoryStatus(at repoURL: URL) async throws -> VCSRepositoryStatus {
        try await gitService.getRepositoryStatus(at: repoURL)
    }

    package func getWorkingStatus(at repoURL: URL) async throws -> VCSWorkingStatus {
        try await gitService.getWorkingStatus(at: repoURL)
    }

    package func hasRemoteTrackingRef(named refName: String, at repoURL: URL) async -> Bool {
        await gitService.hasRemoteTrackingRef(named: refName, at: repoURL)
    }

    // MARK: - Worktree Operations

    package func listWorktrees(at repoURL: URL) async throws -> [GitWorktreeDescriptor] {
        try await gitService.listWorktrees(at: repoURL)
    }

    package func createWorktree(
        request: GitWorktreeCreateRequest,
        at repoURL: URL
    ) async throws -> GitWorktreeDescriptor {
        try await gitService.createWorktree(request: request, at: repoURL)
    }

    package func createWorktreeWithResult(
        request: GitWorktreeCreateRequest,
        at repoURL: URL,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> GitWorktreeCreateResult {
        try await gitService.createWorktreeWithResult(
            request: request,
            at: repoURL,
            beforeCommit: beforeCommit
        )
    }

    // MARK: - Worktree Merge Operations

    package func inspectWorktreeMerge(_ request: GitWorktreeMergeInspectRequest) async throws -> GitWorktreeMergeInspection {
        try await gitService.inspectWorktreeMerge(request)
    }

    package func isAncestor(_ ancestor: String, of descendant: String, at repoURL: URL) async throws -> Bool {
        try await gitService.isAncestor(ancestor, of: descendant, at: repoURL)
    }

    package func inspectMergeState(at repoURL: URL) async throws -> GitWorktreeMergeState {
        try await gitService.inspectMergeState(at: repoURL)
    }

    package func applyNoCommitWorktreeMerge(sourceHead: String, at targetRepoURL: URL) async throws -> GitWorktreeMergeState {
        try await gitService.applyNoCommitWorktreeMerge(sourceHead: sourceHead, at: targetRepoURL)
    }

    package func applyAndCommitWorktreeMerge(
        sourceHead: String,
        message: String,
        at targetRepoURL: URL
    ) async throws -> (state: GitWorktreeMergeState, commit: String?) {
        try await gitService.applyAndCommitWorktreeMerge(sourceHead: sourceHead, message: message, at: targetRepoURL)
    }

    package func applyAndCommitWorktreeMerge(
        source: GitWorktreeMergeEndpoint,
        target: GitWorktreeMergeEndpoint,
        sourceHead: String,
        message: String,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> (state: GitWorktreeMergeState, commit: String?) {
        try await gitService.applyAndCommitWorktreeMerge(
            sourceEndpoint: source,
            targetEndpoint: target,
            sourceHead: sourceHead,
            message: message,
            beforeCommit: beforeCommit
        )
    }

    package func commitWorktreeMerge(message: String, at targetRepoURL: URL) async throws -> String {
        try await gitService.commitWorktreeMerge(message: message, at: targetRepoURL)
    }

    package func continueWorktreeMerge(message: String, at targetRepoURL: URL) async throws -> String {
        try await gitService.continueWorktreeMerge(message: message, at: targetRepoURL)
    }

    package func continueWorktreeMerge(
        source: GitWorktreeMergeEndpoint,
        target: GitWorktreeMergeEndpoint,
        message: String,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> String {
        try await gitService.continueWorktreeMerge(
            sourceEndpoint: source,
            targetEndpoint: target,
            message: message,
            beforeCommit: beforeCommit
        )
    }

    package func abortWorktreeMerge(at targetRepoURL: URL) async throws -> Bool {
        try await gitService.abortWorktreeMerge(at: targetRepoURL)
    }

    package func abortWorktreeMerge(
        target: GitWorktreeMergeEndpoint,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> Bool {
        try await gitService.abortWorktreeMerge(targetEndpoint: target, beforeCommit: beforeCommit)
    }

    // MARK: - Remote Operations

    package func fetch(at repoURL: URL) async throws {
        try await gitService.fetch(at: repoURL)
    }

    // MARK: - Fingerprint Operations

    package func getStatusFingerprint(at repoURL: URL, baseRef: String) async throws -> GitDiffFingerprint {
        try await gitService.getStatusFingerprint(at: repoURL, baseRef: baseRef)
    }

    // MARK: - Diff Operations

    package func getChangedFilesStats(
        compare: GitDiffCompareSpec,
        includeUntrackedWhenApplicable: Bool,
        detectRenames: Bool,
        paths: [String]?,
        at repoURL: URL
    ) async throws -> [VCSUncommittedFile] {
        try await gitService.getChangedFilesStats(
            compare: compare,
            includeUntrackedWhenApplicable: includeUntrackedWhenApplicable,
            detectRenames: detectRenames,
            paths: paths,
            at: repoURL
        )
    }

    package func getDiffText(
        compare: GitDiffCompareSpec,
        paths: [String]?,
        contextLines: Int,
        detectRenames: Bool,
        at repoURL: URL
    ) async throws -> String {
        switch compare {
        case let .uncommitted(base):
            try await gitService.getDiffUncommitted(
                base: base,
                paths: paths,
                contextLines: contextLines,
                detectRenames: detectRenames,
                at: repoURL
            )
        case let .uncommittedMergeBase(base):
            try await gitService.getDiffUncommittedMergeBase(
                base: base,
                paths: paths,
                contextLines: contextLines,
                detectRenames: detectRenames,
                at: repoURL
            )
        case let .staged(base):
            try await gitService.getDiffStaged(
                base: base,
                paths: paths,
                contextLines: contextLines,
                detectRenames: detectRenames,
                at: repoURL
            )
        case let .stagedMergeBase(base):
            try await gitService.getDiffStagedMergeBase(
                base: base,
                paths: paths,
                contextLines: contextLines,
                detectRenames: detectRenames,
                at: repoURL
            )
        case .unstaged:
            try await gitService.getDiffUnstaged(
                paths: paths,
                contextLines: contextLines,
                detectRenames: detectRenames,
                at: repoURL
            )
        case let .revspec(revspec):
            try await gitService.getDiffRevspec(
                revspec,
                paths: paths,
                contextLines: contextLines,
                detectRenames: detectRenames,
                at: repoURL
            )
        }
    }

    package func getUntrackedDiff(
        for files: [String],
        contextLines: Int,
        at repoURL: URL
    ) async throws -> String {
        try await gitService.getUntrackedDiff(for: files, contextLines: contextLines, at: repoURL)
    }

    // MARK: - Log Operations

    package func getCommitGraph(maxLines: Int, at repoURL: URL) async throws -> String {
        try await gitService.getCommitGraph(maxLines: maxLines, at: repoURL)
    }

    package func getLogSummaries(
        count: Int,
        path: String?,
        at repoURL: URL
    ) async throws -> [VCSCommitSummary] {
        try await gitService.getLogSummaries(count: count, path: path, at: repoURL)
    }

    package func commitInfo(ref: String, at repoURL: URL) async throws -> VCSCommitInfo {
        try await gitService.commitInfo(ref: ref, at: repoURL)
    }

    // MARK: - Blame Operations

    package func blame(
        path: String,
        lineRange: ClosedRange<Int>?,
        at repoURL: URL
    ) async throws -> [VCSBlameLine] {
        try await gitService.blame(path: path, lineRange: lineRange, at: repoURL)
    }

    // MARK: - Normalization

    package nonisolated func normalizeBaseRef(_ baseRef: String) -> String {
        // Git uses refs as-is
        baseRef
    }

    package nonisolated func normalizeCompareSpec(_ spec: GitDiffCompareSpec) -> GitDiffCompareSpec {
        // Git uses all compare specs as-is
        spec
    }

    #if DEBUG
        package func setWorktreeMutationLockAcquiredHandlerForTesting(
            _ handler: (@Sendable (UUID?) async -> Void)?
        ) async {
            await gitService.setWorktreeMutationLockAcquiredHandlerForTesting(handler)
        }
    #endif
}

// MARK: - Git Backend with Warnings

extension GitBackend: VCSBackendWithWarnings {
    package nonisolated func normalizeCompareSpecWithWarning(_ spec: GitDiffCompareSpec) -> NormalizedCompareResult {
        // Git supports all compare specs natively, no warnings needed
        NormalizedCompareResult(spec: spec, warning: nil)
    }
}
