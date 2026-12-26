import Foundation
import MCP
import Ontology
import os
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptMCPToolOutput
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

private actor MCPGitRequestContext {
    typealias WorktreeDTO = ToolResultDTOs.GitToolReplyDTO.WorktreeDTO

    let rootRefs: [WorkspaceRootRef]

    private let vcsService: VCSService
    private var discoveredRepos: [GitRepoDescriptor]?
    private var backendsByPath: [String: any VCSBackend] = [:]
    private var resolvedBranchPaths: Set<String> = []
    private var branchesByPath: [String: String] = [:]
    private var resolvedHeadPaths: Set<String> = []
    private var headsByPath: [String: String] = [:]
    private var resolvedWorktreePaths: Set<String> = []
    private var worktreesByPath: [String: WorktreeDTO] = [:]
    private var resolvedMainBranchPaths: Set<String> = []
    private var mainBranchesByPath: [String: String] = [:]

    init(rootRefs: [WorkspaceRootRef], vcsService: VCSService) {
        self.rootRefs = rootRefs
        self.vcsService = vcsService
    }

    func allRepos() async -> [GitRepoDescriptor] {
        if let discoveredRepos { return discoveredRepos }

        var seenRoots = Set<String>()
        var seenRepos = Set<String>()
        var repos: [GitRepoDescriptor] = []
        for root in rootRefs {
            let standardized = root.standardizedFullPath
            let rootKey = standardized.lowercased()
            guard seenRoots.insert(rootKey).inserted else { continue }
            guard let resolved = await vcsService.resolveRepoForRead(at: URL(fileURLWithPath: standardized), authorizedRoots: rootRefs.map { URL(fileURLWithPath: $0.standardizedFullPath) }) else { continue }
            let repo = GitRepoDescriptor(rootURL: resolved.rootURL)
            guard seenRepos.insert(repo.rootPath.lowercased()).inserted else { continue }
            repos.append(repo)
        }
        discoveredRepos = repos
        return repos
    }

    func backend(for repoURL: URL) async -> any VCSBackend {
        let key = pathKey(repoURL)
        if let backend = backendsByPath[key] { return backend }
        let backend = await vcsService.backend(forRepoRoot: repoURL)
        backendsByPath[key] = backend
        return backend
    }

    func currentBranch(for repoURL: URL) async -> String? {
        let key = pathKey(repoURL)
        if resolvedBranchPaths.contains(key) { return branchesByPath[key] }
        let backend = await backend(for: repoURL)
        let branch = try? await backend.getCurrentBranch(at: repoURL)
        resolvedBranchPaths.insert(key)
        branchesByPath[key] = branch
        return branch
    }

    func repositoryStatus(for repoURL: URL) async throws -> VCSRepositoryStatus {
        let backend = await backend(for: repoURL)
        let status = try await backend.getRepositoryStatus(at: repoURL)
        let key = pathKey(repoURL)
        resolvedBranchPaths.insert(key)
        branchesByPath[key] = status.branch
        if let headID = status.headID {
            resolvedHeadPaths.insert(key)
            headsByPath[key] = headID
        }
        return status
    }

    func headID(for repoURL: URL) async -> String? {
        let key = pathKey(repoURL)
        if resolvedHeadPaths.contains(key) { return headsByPath[key] }
        let backend = await backend(for: repoURL)
        let head = try? await backend.getHeadID(at: repoURL)
        resolvedHeadPaths.insert(key)
        headsByPath[key] = head
        return head
    }

    func normalizeCompareSpec(_ spec: GitDiffCompareSpec, at repoURL: URL) async -> NormalizedCompareResult {
        let backend = await backend(for: repoURL)
        if let withWarnings = backend as? VCSBackendWithWarnings {
            return withWarnings.normalizeCompareSpecWithWarning(spec)
        }
        return NormalizedCompareResult(spec: backend.normalizeCompareSpec(spec), warning: nil)
    }

    func mainBranchRef(for repoURL: URL) async -> String? {
        let key = pathKey(repoURL)
        if resolvedMainBranchPaths.contains(key) { return mainBranchesByPath[key] }

        let backend = await backend(for: repoURL)
        let remoteBranches = await (try? backend.getRemoteBranches(at: repoURL, limit: 200).map(\.name)) ?? []
        let localBranches = await (try? backend.getLocalBranches(at: repoURL, limit: 200).map(\.name)) ?? []

        func pick(_ candidates: [String], in list: [String]) -> String? {
            candidates.first(where: list.contains)
        }

        var branch = pick(["origin/main", "upstream/main"], in: remoteBranches)
            ?? pick(["main"], in: localBranches)
            ?? pick(["origin/master", "upstream/master"], in: remoteBranches)
            ?? pick(["master"], in: localBranches)
        if branch == nil, let upstream = try? await backend.getUpstreamRef(at: repoURL), !upstream.isEmpty {
            branch = upstream
        }
        resolvedMainBranchPaths.insert(key)
        mainBranchesByPath[key] = branch
        return branch
    }

    func worktreeDTO(for repoURL: URL) async -> WorktreeDTO? {
        let key = pathKey(repoURL)
        if resolvedWorktreePaths.contains(key) { return worktreesByPath[key] }
        resolvedWorktreePaths.insert(key)

        let backend = await backend(for: repoURL)
        guard backend.kind == .git else { return nil }
        guard let layout = await vcsService.gitRepositoryLayout(forRepoRoot: repoURL), layout.isLinkedWorktree else { return nil }

        let listedMainRoot = try? await vcsService.listGitWorktrees(at: repoURL)
            .first(where: \.isMain)
            .map { URL(fileURLWithPath: $0.path).standardizedFileURL }
        let mainRoot = listedMainRoot ?? GitRepoTargetResolver.resolveMainWorktreeRoot(for: layout)
        let worktreeBranch = await currentBranch(for: repoURL)
        let worktreeHead = await (headID(for: repoURL)).map { String($0.prefix(7)) }
        var mainBranch: String?
        var mainHead: String?
        if let mainRoot, GitRepoRootAuthorization.isPathWithinAuthorizedRoots(mainRoot.path, roots: rootRefs.map(\.standardizedFullPath)) {
            mainBranch = await currentBranch(for: mainRoot)
            mainHead = await (headID(for: mainRoot)).map { String($0.prefix(7)) }
        }
        let worktree = WorktreeDTO(
            isWorktree: true,
            worktreeName: layout.gitDir.lastPathComponent.isEmpty ? nil : layout.gitDir.lastPathComponent,
            worktreeRoot: layout.workTreeRoot.path,
            commonGitDir: layout.commonDir.path,
            mainWorktreeRoot: mainRoot?.path,
            worktreeBranch: worktreeBranch,
            mainBranch: mainBranch,
            worktreeHead: worktreeHead,
            mainHead: mainHead
        )
        worktreesByPath[key] = worktree
        return worktree
    }

    private func pathKey(_ url: URL) -> String {
        url.standardizedFileURL.path.lowercased()
    }
}

struct GitArtifactCommitProjection {
    let aliases: [String]
    let selectionRevision: UInt64
}

private actor GitArtifactCommitResultBox {
    private var result: GitArtifactCommitProjection?

    func store(aliases: [String], selectionRevision: UInt64) {
        result = GitArtifactCommitProjection(
            aliases: aliases,
            selectionRevision: selectionRevision
        )
    }

    func value() -> GitArtifactCommitProjection? {
        result
    }
}

private struct MCPGitArtifactRepoOutcome {
    typealias Reply = ToolResultDTOs.GitToolReplyDTO

    let result: Reply.RepoResultDTO
    let diff: Reply.DiffDTO?
    let manifest: GitDiffSnapshotManifest?
    let snapshotDir: String?
    let publishedArtifacts: GitDiffPublishedArtifactSet?
}

private struct MCPGitArtifactReadinessPreparation {
    let autoSelectedAliases: [String]
    let warningsBySnapshotDir: [String: String]
}

private struct MCPGitStagedAdvertisement {
    let artifacts: [GitDiffPublishedArtifact]
    let expectedSelectionRevision: UInt64?
}

private struct MCPGitDiffRepoOutcome {
    typealias Reply = ToolResultDTOs.GitToolReplyDTO

    let result: Reply.RepoResultDTO
    let diff: Reply.DiffDTO?
}

/// Physical Git and worktree reads must return data only to the original route and root catalog.
struct MCPWindowRepositoryRoute {
    let metadata: MCPRequestMetadata
    let routed: MCPResolvedTabContextSnapshot?
    let activeWorkspaceID: UUID
    let ticket: WorkspaceSearchReadinessTicket?
    let repoPaths: [String]
}

/// The physical window route captured for one read. Side effects use this same tab,
/// catalog and worktree scope, even if the transport is rebound while Git is running.
struct MCPWindowGitRead {
    let metadata: MCPRequestMetadata
    let routed: MCPResolvedTabContextSnapshot?
    let repoPaths: [String]
    let authority: MCPFrozenFileToolAuthority

    var bindingSource: AgentWorkspaceLookupContextSource? {
        WorkspaceDefaultGitRepositoryElection.Snapshot.bindingSource(
            routed: routed,
            runPurpose: metadata.runPurpose
        )
    }
}

@MainActor
final class MCPGitToolProvider {
    private typealias Dependencies = (
        context: MCPAppPhysicalCapabilityAdapters.Context,
        selection: MCPAppPhysicalCapabilityAdapters.Selection
    )

    struct HostExecution {
        let workspaceID: UUID
        let workspaceDirectory: URL
        let repoPaths: [String]
        let tabID: UUID?
        let selection: StoredSelection
        let lookup: WorkspaceLookupContext
        let bindingSource: AgentWorkspaceLookupContextSource?
        let reviewTarget: ContextBuilderReviewTargetResolution?
        let files: WorkspaceFileContextStore
        let requireCurrent: @MainActor @Sendable () async throws -> Void
        let stabilizedSelection: (@MainActor @Sendable () async throws -> StoredSelection)?
        let validateArtifactSelection: @MainActor @Sendable (ContextBuilderReviewTarget) async throws -> Void
        let ensureGitDataRoot: @MainActor @Sendable () async throws -> WorkspaceRootRef
        let commitArtifacts: @MainActor @Sendable ([GitDiffPublishedArtifact], StoredSelection?) async throws -> GitArtifactCommitProjection
        let advertiseArtifacts: @MainActor @Sendable ([GitDiffPublishedArtifact], UInt64?) async throws -> Void
        let logDebug: (@Sendable (String) -> Void)?

        init(
            workspaceID: UUID,
            workspaceDirectory: URL,
            repoPaths: [String],
            tabID: UUID?,
            selection: StoredSelection,
            lookup: WorkspaceLookupContext,
            bindingSource: AgentWorkspaceLookupContextSource?,
            reviewTarget: ContextBuilderReviewTargetResolution?,
            files: WorkspaceFileContextStore,
            requireCurrent: @escaping @MainActor @Sendable () async throws -> Void,
            stabilizedSelection: (@MainActor @Sendable () async throws -> StoredSelection)? = nil,
            validateArtifactSelection: @escaping @MainActor @Sendable (ContextBuilderReviewTarget) async throws -> Void,
            ensureGitDataRoot: @escaping @MainActor @Sendable () async throws -> WorkspaceRootRef,
            commitArtifacts: @escaping @MainActor @Sendable ([GitDiffPublishedArtifact], StoredSelection?) async throws -> GitArtifactCommitProjection,
            advertiseArtifacts: @escaping @MainActor @Sendable ([GitDiffPublishedArtifact], UInt64?) async throws -> Void,
            logDebug: (@Sendable (String) -> Void)? = nil
        ) {
            self.workspaceID = workspaceID
            self.workspaceDirectory = workspaceDirectory
            self.repoPaths = repoPaths
            self.tabID = tabID
            self.selection = selection
            self.lookup = lookup
            self.bindingSource = bindingSource
            self.reviewTarget = reviewTarget
            self.files = files
            self.requireCurrent = requireCurrent
            self.stabilizedSelection = stabilizedSelection
            self.validateArtifactSelection = validateArtifactSelection
            self.ensureGitDataRoot = ensureGitDataRoot
            self.commitArtifacts = commitArtifacts
            self.advertiseArtifacts = advertiseArtifacts
            self.logDebug = logDebug
        }
    }

    private let dependencies: Dependencies

    init(runtime _: MCPAppToolBinder, context: MCPAppPhysicalCapabilityAdapters.Context, selection: MCPAppPhysicalCapabilityAdapters.Selection) {
        dependencies = (context: context, selection: selection)
    }

    private nonisolated static let maxConcurrentRepositories = max(1, HostResourceCapacity.baseline.subprocess)

    nonisolated static func worktreeWarning(from worktree: ToolResultDTOs.GitToolReplyDTO.WorktreeDTO?) -> String? {
        guard let worktree, worktree.isWorktree else { return nil }
        var parts: [String] = []
        parts.append("[Worktree] Git operations are scoped to this checkout.")
        if let branch = worktree.worktreeBranch {
            let head = worktree.worktreeHead.map { "@\($0)" } ?? ""
            parts.append("This: \(branch)\(head).")
        }
        if let mainRoot = worktree.mainWorktreeRoot {
            var mainLabel = "Main: \(mainRoot)"
            if let mainBranch = worktree.mainBranch {
                let head = worktree.mainHead.map { "@\($0)" } ?? ""
                mainLabel += " (\(mainBranch)\(head))"
            }
            parts.append(mainLabel + ".")
            parts.append("Use repo_root=\"@main\" for main checkout, repo_root=\"@main:<branch>\" to target a worktree by branch, or compare=\"main\" for trunk diff.")
        } else {
            parts.append("The primary checkout path could not be resolved. Pass its full path as repo_root to target it; compare=\"main\" still selects the trunk comparison base.")
        }
        return parts.joined(separator: " ")
    }

    nonisolated static func selectedGitDiffPathsForPublication(
        logicalSelection: StoredSelection,
        physicalSelection: StoredSelection,
        worktreeBindings: [WorkspaceSessionWorktreeBinding]
    ) -> [String] {
        let boundRoots = worktreeBindings.compactMap { binding -> (logical: String, physical: String)? in
            guard let logical = standardizedAbsoluteSelectionPath(binding.logicalRootPath),
                  let physical = standardizedAbsoluteSelectionPath(binding.worktreeRootPath)
            else { return nil }
            return (logical, physical)
        }

        var seen = Set<String>()
        var paths: [String] = []

        func append(_ path: String) {
            guard seen.insert(path).inserted else { return }
            paths.append(path)
        }

        func longestLogicalBinding(for path: String) -> (logical: String, physical: String)? {
            boundRoots
                .filter { pathIsEqualToOrDescendant(path, of: $0.logical) }
                .max { lhs, rhs in lhs.logical.count < rhs.logical.count }
        }

        func underAnyPhysicalRoot(_ path: String) -> Bool {
            boundRoots.contains { pathIsEqualToOrDescendant(path, of: $0.physical) }
        }

        for candidate in WorkspaceGitDiffSelectionResolver.candidates(from: logicalSelection) {
            guard let path = standardizedAbsoluteSelectionPath(candidate) else { continue }
            if let binding = longestLogicalBinding(for: path) {
                append(translatedPath(path, from: binding.logical, to: binding.physical))
            } else {
                append(path)
            }
        }

        for candidate in WorkspaceGitDiffSelectionResolver.candidates(from: physicalSelection) {
            guard let path = standardizedAbsoluteSelectionPath(candidate) else { continue }
            if longestLogicalBinding(for: path) != nil, !underAnyPhysicalRoot(path) {
                continue
            }
            append(path)
        }

        return paths
    }

    private nonisolated static func standardizedAbsoluteSelectionPath(_ rawPath: String) -> String? {
        guard !rawPath.isEmpty,
              !rawPath.contains("\0")
        else { return nil }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.hasPrefix("/"),
              !trimmed.split(separator: "/").contains("_git_data")
        else { return nil }
        return StandardizedPath.absolute((trimmed as NSString).expandingTildeInPath)
    }

    private nonisolated static func selectionHasPublishableGitDiffCandidates(_ selection: StoredSelection) -> Bool {
        WorkspaceGitDiffSelectionResolver.candidates(from: selection).contains {
            standardizedAbsoluteSelectionPath($0) != nil
        }
    }

    private nonisolated static func pathIsEqualToOrDescendant(_ path: String, of root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    private nonisolated static func translatedPath(_ path: String, from root: String, to replacementRoot: String) -> String {
        guard path != root else { return replacementRoot }
        return replacementRoot + String(path.dropFirst(root.count))
    }

    nonisolated static func makeStatusDTO(
        _ status: VCSRepositoryStatus
    ) -> ToolResultDTOs.GitToolReplyDTO.StatusDTO {
        var parts: [String] = []
        if let branch = status.branch { parts.append(branch) }
        if let ahead = status.ahead, let behind = status.behind {
            parts.append("+\(ahead) -\(behind)")
        }
        let workingStatus = status.workingStatus
        let counts = [
            workingStatus.staged.isEmpty ? nil : "\(workingStatus.staged.count) staged",
            workingStatus.modified.isEmpty ? nil : "\(workingStatus.modified.count) modified",
            workingStatus.untracked.isEmpty ? nil : "\(workingStatus.untracked.count) untracked"
        ].compactMap(\.self)
        if !counts.isEmpty {
            parts.append(counts.joined(separator: ", "))
        }
        return ToolResultDTOs.GitToolReplyDTO.StatusDTO(
            branch: status.branch,
            upstream: status.upstream,
            ahead: status.ahead,
            behind: status.behind,
            staged: workingStatus.staged,
            modified: workingStatus.modified,
            untracked: workingStatus.untracked,
            summary: parts.joined(separator: " | ")
        )
    }

    private enum GitOp: String {
        case status, diff, log, show, blame

        init(args: [String: Value]) throws {
            let raw = args["op"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "status"
            guard let op = GitOp(rawValue: raw) else {
                throw MCPError.invalidParams("Invalid op: \(raw). Valid ops: status, diff, log, show, blame")
            }
            self = op
        }
    }

    func executeDomainRead(
        context: DomainReadInvocationContext,
        appContext: MCPServerViewModel.DomainReadAppExecutionContext?,
        args: [String: Value],
        sideEffects: MCPDomainReadSideEffectEmitter
    ) async throws -> Value {
        let op = try GitOp(args: args)
        let host = try await resolveWindowHostExecution(connectionID: context.connectionID, appContext: appContext)
        return try await Self.executeDomainRead(op: op, args: args, sideEffects: sideEffects, host: host)
    }

    private func resolveWindowHostExecution(
        connectionID: UUID?,
        appContext: MCPServerViewModel.DomainReadAppExecutionContext?
    ) async throws -> HostExecution {
        let dependencies = dependencies
        guard let workspaceManager = dependencies.context.workspaceManager else {
            throw MCPError.invalidParams("Workspace manager unavailable for git tool.")
        }
        guard let workspace = workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace in this window. Use manage_workspaces action='list' to see available workspaces, then action='switch' to load one.")
        }
        let capturedWorkspaceID = workspace.id
        let workspaceDirectory = workspaceManager.workspaceDirectory(for: workspace)
        let declaredRepoPaths = workspace.repoPaths
        let files = try dependencies.context.requirePromptVM().workspaceFileContextStore
        let metadata: MCPRequestMetadata = if let appContext {
            appContext.metadata
        } else {
            await dependencies.context.captureRequestMetadata()
        }
        guard connectionID == metadata.connectionID else { throw MCPFileToolAuthorityFailure.superseded }
        var resolved = appContext?.resolvedTabContext
        let authority: MCPFrozenFileToolAuthority
        if let appContext {
            guard let frozen = appContext.frozenFileToolAuthority else { throw MCPFileToolAuthorityFailure.unavailable }
            guard frozen.lookupContext == appContext.lookupContext else { throw MCPFileToolAuthorityFailure.superseded }
            authority = frozen
        } else {
            resolved = try? dependencies.context.resolveTabContextSnapshot(metadata, MCPWindowToolName.git)
            if resolved != nil {
                authority = try await dependencies.selection.requiredFileToolLookupContext(metadata)
            } else {
                // A legacy read without a tab may inspect the workspace. Never downgrade a
                // failed hint or a scoped run to this unbound path.
                guard metadata.tabContextHint == nil, metadata.runPurpose != .agentModeRun,
                      metadata.runPurpose != .discoverRun else { throw MCPFileToolAuthorityFailure.superseded }
                let catalog = try await workspaceManager.awaitWorkspaceRootCatalogSnapshot(
                    workspaceID: capturedWorkspaceID,
                    timeout: MCPTimeoutPolicy.fileToolAuthorityReadinessWaitTimeout
                )
                authority = try await MCPFrozenFileToolAuthority.capture(
                    lookupContext: .visibleWorkspace,
                    rootCatalogSnapshot: catalog,
                    store: files
                )
            }
        }
        guard authority.rootCatalogSnapshot.workspaceID == capturedWorkspaceID else { throw MCPFileToolAuthorityFailure.superseded }
        // First use of an inactive tab can hydrate its persisted bindings during lookup.
        // Transfer only the worktree state. The route, session and selection stay pinned.
        if let prior = resolved, prior.snapshot.runID == nil,
           prior.snapshot.activeAgentSessionID != nil, prior.snapshot.worktreeBindingState == .unhydrated
        {
            let current = try dependencies.context.resolveTabContextSnapshot(metadata, MCPWindowToolName.git)
            guard current.source == prior.source,
                  current.snapshot.workspaceID == prior.snapshot.workspaceID,
                  current.snapshot.windowID == prior.snapshot.windowID,
                  current.snapshot.tabID == prior.snapshot.tabID,
                  current.snapshot.runID == nil,
                  current.snapshot.readFileAutoSelectionGeneration == prior.snapshot.readFileAutoSelectionGeneration,
                  current.snapshot.activeAgentSessionID == prior.snapshot.activeAgentSessionID,
                  current.snapshot.fileToolAuthoritySourceIdentity == authority.sourceIdentity
            else { throw MCPFileToolAuthorityFailure.superseded }
            resolved?.snapshot.worktreeBindingState = current.snapshot.worktreeBindingState
        }
        let routed = resolved
        let appContextForRead = MCPWindowGitRead(
            metadata: metadata,
            routed: routed,
            repoPaths: declaredRepoPaths,
            authority: authority
        )
        try dependencies.context.requireCurrentGitRead(appContextForRead)
        let reviewTarget = try await dependencies.context.resolveImplicitContextBuilderGitTarget(metadata)
        let requireCurrent: @MainActor @Sendable () async throws -> Void = { [weak workspaceManager] in
            guard let workspaceManager else { throw MCPFileToolAuthorityFailure.unavailable }
            try Task.checkCancellation()
            try await authority.validate(workspaceManager: workspaceManager, store: files)
            try dependencies.context.requireCurrentGitRead(appContextForRead)
        }

        return HostExecution(
            workspaceID: capturedWorkspaceID,
            workspaceDirectory: workspaceDirectory,
            repoPaths: declaredRepoPaths,
            tabID: routed?.snapshot.tabID,
            selection: routed?.snapshot.selection ?? StoredSelection(),
            lookup: authority.lookupContext,
            bindingSource: appContextForRead.bindingSource,
            reviewTarget: reviewTarget,
            files: files,
            requireCurrent: requireCurrent,
            stabilizedSelection: {
                guard let routed else {
                    throw MCPError.invalidParams("A tab context is required for a selected Git diff.")
                }
                try dependencies.context.requireCurrentGitRead(appContextForRead)
                return await dependencies.selection.stabilizedVirtualSelection(routed.snapshot)
            },
            validateArtifactSelection: { target in
                try dependencies.context.requireCurrentGitRead(appContextForRead)
                try await dependencies.context.validateContextBuilderGitArtifactSelection(metadata, target)
            },
            ensureGitDataRoot: { [weak workspaceManager] in
                try await requireCurrent()
                guard let workspaceManager else { throw MCPFileToolAuthorityFailure.unavailable }
                return try await dependencies.context.ensureGitDataRootLoaded(workspace, workspaceManager)
            },
            commitArtifacts: { candidates, sourceSelection in
                let commit = try await dependencies.context.commitPrimaryGitDiffArtifactsToCurrentTab(
                    appContextForRead,
                    candidates,
                    sourceSelection
                )
                return GitArtifactCommitProjection(
                    aliases: commit.autoSelectedAliases,
                    selectionRevision: commit.selectionRevision
                )
            },
            advertiseArtifacts: { artifacts, expectedRevision in
                do {
                    _ = try await dependencies.context.replaceAdvertisedGitArtifactsForCurrentTab(
                        appContextForRead,
                        artifacts,
                        expectedRevision
                    )
                } catch let error as CancellationError {
                    throw error
                } catch {
                    try dependencies.context.requireCurrentGitRead(appContextForRead)
                    dependencies.context.logDebug(
                        "Git artifacts were published, but advertised aliases were not authorized: \(error.localizedDescription)"
                    )
                }
            },
            logDebug: { message in
                Task { @MainActor in
                    dependencies.context.logDebug(message)
                }
            }
        )
    }

    nonisolated static func executeDomainRead(
        args: [String: Value],
        sideEffects: MCPDomainReadSideEffectEmitter,
        host: HostExecution
    ) async throws -> Value {
        try await executeDomainRead(op: GitOp(args: args), args: args, sideEffects: sideEffects, host: host)
    }

    private nonisolated static func executeDomainRead(
        op: GitOp,
        args: [String: Value],
        sideEffects: MCPDomainReadSideEffectEmitter,
        host: HostExecution
    ) async throws -> Value {
        let stagedAdvertisementBox = OSAllocatedUnfairLock<MCPGitStagedAdvertisement?>(initialState: nil)
        let reply = try await MCPToolWorkCountDiagnostics.withGitInvocation(operation: op.rawValue) {
            try await executeGitToolBody(
                op: op,
                args: args,
                sideEffects: sideEffects,
                host: host,
                recordStagedAdvertisement: { staged in
                    stagedAdvertisementBox.withLock { $0 = staged }
                }
            )
        }
        try await host.requireCurrent()
        let encoded = try await MCPProviderProjectionWorker.encode(
            reply,
            toolName: MCPWindowToolName.git
        )
        try Task.checkCancellation()
        if let stagedAdvertisement = stagedAdvertisementBox.withLock({ $0 }) {
            try await sideEffects.submitAndWait(
                effectClass: .gitArtifacts,
                fingerprint: "git_artifact_advertisement"
            ) {
                try await host.requireCurrent()
                try await host.advertiseArtifacts(stagedAdvertisement.artifacts, stagedAdvertisement.expectedSelectionRevision)
            }
        }
        try await host.requireCurrent()
        return encoded
    }

    /// Default for an omitted or relative selector under an available frozen Context Builder target; see
    /// `MCPContextBuilderGitReviewAdmission.frozenDefaultRepository()`.
    nonisolated static func frozenDefaultRepository(
        for admission: MCPContextBuilderGitReviewAdmission
    ) throws -> GitRepoDescriptor? {
        try admission.frozenDefaultRepository()
    }

    /// The repository an omitted or relative selector resolves against: an available frozen Context Builder
    /// target's checkout (or its refusal), otherwise the shared election, which a declared-order or binding
    /// change made while it awaited supersedes rather than retargets.
    private nonisolated static func defaultRepository(
        admission: MCPContextBuilderGitReviewAdmission,
        election snapshot: WorkspaceDefaultGitRepositoryElection.Snapshot,
        vcsService: VCSService,
        requireCurrent: @MainActor @Sendable () async throws -> Void
    ) async throws -> GitRepoDescriptor {
        do {
            if let frozen = try frozenDefaultRepository(for: admission) {
                return frozen
            }
        } catch let error as MCPContextBuilderGitReviewPolicyError {
            throw MCPError.invalidParams(error.localizedDescription)
        }
        do {
            let selection = try await WorkspaceDefaultGitRepositoryElection(vcsService: vcsService).elect(in: snapshot)
            try await requireCurrent()
            return selection.repository
        } catch let failure as WorkspaceDefaultGitRepositoryElection.Failure {
            throw MCPError.invalidParams(failure.localizedDescription)
        }
    }

    private nonisolated static func executeGitToolBody(
        op: GitOp,
        args: [String: Value],
        sideEffects: MCPDomainReadSideEffectEmitter,
        host: HostExecution,
        recordStagedAdvertisement: @escaping @Sendable (MCPGitStagedAdvertisement) -> Void
    ) async throws -> ToolResultDTOs.GitToolReplyDTO {
        typealias Reply = ToolResultDTOs.GitToolReplyDTO
        let opRaw = op.rawValue
        let evidenceOperationIdentity = MCPToolAdmissionPolicy.operationIdentity(
            forCanonicalToolName: MCPWindowToolName.git,
            arguments: args
        )

        try await host.requireCurrent()
        let workspaceID = host.workspaceID
        let workspaceDirectory = host.workspaceDirectory
        let declaredRepoPaths = host.repoPaths
        let files = host.files
        let store = GitDiffSnapshotStore()
        let vcsService = VCSService.shared

        let lookupContext = host.lookup
        let electionBindingSource = host.bindingSource
        let visibleRoots = await files.rootRefs(scope: lookupContext.rootScope)
        let requestContext = MCPGitRequestContext(rootRefs: visibleRoots, vcsService: vcsService)
        let allRepos = await requestContext.allRepos()
        let explicitTokens = parseExplicitRepoRoots(from: args).map { tokens in
            tokens.map { token in
                token.hasPrefix("@") ? token : lookupContext.translateInputPath(token)
            }
        }
        let explicitRepoKey = args["repo_key"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hasExplicitSelector = explicitTokens != nil || !(explicitRepoKey?.isEmpty ?? true)
        let requestsArtifactPublication = args["artifacts"]?.boolValue == true
        let frozenResolution = host.reviewTarget
        let contextBuilderPolicy = MCPContextBuilderGitReviewPolicy()
        let contextBuilderOperation: MCPContextBuilderGitReviewOperation = switch op {
        case .status: .status
        case .diff: .diff
        case .log: .log
        case .show: .show
        case .blame: .blame
        }
        let contextBuilderAdmission: MCPContextBuilderGitReviewAdmission
        do {
            contextBuilderAdmission = try await contextBuilderPolicy.admit(
                resolution: frozenResolution,
                hasExplicitSelector: hasExplicitSelector,
                requestsArtifactPublication: requestsArtifactPublication,
                operation: contextBuilderOperation,
                allRepositories: allRepos,
                store: files
            )
        } catch let error as MCPContextBuilderGitReviewPolicyError {
            throw MCPError.invalidParams(error.localizedDescription)
        }

        var repos: [GitRepoDescriptor]
        if let implicitRepositories = contextBuilderAdmission.implicitRepositories {
            repos = implicitRepositories
        } else if let repoKey = explicitRepoKey, !repoKey.isEmpty {
            guard let match = allRepos.first(where: { $0.repoKey == repoKey }) else {
                let available = allRepos.map(\.repoKey).joined(separator: ", ")
                throw MCPError.invalidParams("repo_key not found: \(repoKey). Available: \(available)")
            }
            repos = [match]
        } else {
            let resolver = GitRepoTargetResolver()
            do {
                do {
                    // Identifying tokens resolve without a default; only omission or a relative token elects.
                    repos = try await resolver.resolveRepoRoots(
                        explicitRootTokens: explicitTokens,
                        allRepos: allRepos,
                        visibleRoots: visibleRoots,
                        defaultRepo: nil
                    )
                } catch is GitRepoTargetResolver.DefaultRepositoryRequired {
                    let defaultRepo = try await defaultRepository(
                        admission: contextBuilderAdmission,
                        election: WorkspaceDefaultGitRepositoryElection.Snapshot(
                            workspaceID: workspaceID,
                            declaredRepoPaths: declaredRepoPaths,
                            bindingSource: electionBindingSource,
                            lookupContext: lookupContext,
                            lookupRoots: visibleRoots
                        ),
                        vcsService: vcsService,
                        requireCurrent: host.requireCurrent
                    )
                    repos = try await resolver.resolveRepoRoots(
                        explicitRootTokens: explicitTokens,
                        allRepos: allRepos,
                        visibleRoots: visibleRoots,
                        defaultRepo: defaultRepo
                    )
                }
            } catch let error as GitRepoTargetResolverError {
                throw MCPError.invalidParams(error.message)
            }
        }

        // Explicit external worktree selectors retain the resolver's identity-based grant.
        // Regardless of selector, reject unrelated metadata before executing any Git read.
        for repo in repos {
            guard await vcsService.resolveRepoForRead(at: repo.rootURL, authorizedRoots: visibleRoots.map { URL(fileURLWithPath: $0.standardizedFullPath) } + [repo.rootURL]) != nil else {
                throw MCPError.invalidParams("Repository metadata is not authorized for this Git read.")
            }
        }

        if let publicationFence = contextBuilderAdmission.publicationFence {
            do {
                try contextBuilderPolicy.validatePublicationRepositories(
                    repos,
                    fence: publicationFence
                )
            } catch let error as MCPContextBuilderGitReviewPolicyError {
                throw MCPError.invalidParams(error.localizedDescription)
            }
            try await host.validateArtifactSelection(publicationFence.target)
        }

        // Tool-level admission is keyed by every repository touched by this request. WI-9's
        // lower-level global/per-repository subprocess controller remains independently active.
        let gitLeaseWaitClock = ContinuousClock()
        let gitLeaseWaitStart = gitLeaseWaitClock.now
        let gitAdmissionLease: MCPGitToolAdmissionController.Lease
        do {
            gitAdmissionLease = try await MCPGitToolAdmissionController.shared.acquire(
                repositoryRoots: repos.map(\.rootURL)
            )
            MCPToolConcurrencyEvidenceRecorder.shared.recordLeaseWait(
                classKey: .gitRead,
                operationIdentity: evidenceOperationIdentity,
                milliseconds: gitLeaseWaitStart.duration(to: gitLeaseWaitClock.now).mcpMilliseconds
            )
        } catch {
            MCPToolConcurrencyEvidenceRecorder.shared.recordRejection(
                classKey: .gitRead,
                operationIdentity: evidenceOperationIdentity,
                reason: .leaseWaitTermination(for: error)
            )
            throw error
        }
        defer { MCPGitToolAdmissionController.shared.release(gitAdmissionLease) }
        try await host.requireCurrent()

        // For now, use primary repo for single-repo operations
        // Multi-root execution will be implemented for operations that benefit from it (status, diff)
        MCPToolWorkCountDiagnostics.setGitRepositories(repos.map(\.repoKey))
        let primaryRepo = repos[0]
        let repoURL = primaryRepo.rootURL
        let isMultiRepo = repos.count > 1
        func buildWorktreeWarning(from worktree: Reply.WorktreeDTO?) -> String? {
            Self.worktreeWarning(from: worktree)
        }

        func combineWarnings(_ warnings: [String?]) -> String? {
            let merged = warnings.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return merged.isEmpty ? nil : merged.joined(separator: "\n")
        }

        func artifactIngressFailureDescription(
            _ status: WorkspacePublishedGitArtifactIngressOutcomeStatus
        ) -> String {
            switch status {
            case .cataloged:
                "cataloged"
            case .missingOnDisk:
                "missing on disk"
            case let .ineligible(reason):
                "ineligible: \(reason.description)"
            case .invalidRelativePath:
                "invalid relative path"
            case .outsideExpectedRoot:
                "outside the exact Git-data root"
            case .staleRoot:
                "stale Git-data root"
            case let .duplicateOf(path):
                "duplicate of \(path)"
            case let .materializationFailed(reason):
                "catalog materialization failed: \(reason)"
            }
        }

        var sourceSelectionForArtifactCommit: StoredSelection?

        func preparePublishedArtifacts(
            _ publishedSets: [GitDiffPublishedArtifactSet],
            publishedOutcomes: [MCPContextBuilderGitPublishedOutcome] = []
        ) async throws -> MCPGitArtifactReadinessPreparation {
            guard !publishedSets.isEmpty else {
                recordStagedAdvertisement(MCPGitStagedAdvertisement(
                    artifacts: [],
                    expectedSelectionRevision: nil
                ))
                return MCPGitArtifactReadinessPreparation(
                    autoSelectedAliases: [],
                    warningsBySnapshotDir: [:]
                )
            }
            let resolution: MCPContextBuilderGitReviewPolicy.PublishedArtifactRoot
            do {
                resolution = try await contextBuilderPolicy.resolvePublishedArtifactRoot(
                    using: host.ensureGitDataRoot,
                    outcomes: publishedOutcomes,
                    publishedArtifactSetCount: publishedSets.count,
                    fence: contextBuilderAdmission.publicationFence,
                    store: files
                )
            } catch let error as MCPContextBuilderGitReviewPolicyError {
                recordStagedAdvertisement(MCPGitStagedAdvertisement(
                    artifacts: [],
                    expectedSelectionRevision: nil
                ))
                throw MCPError.invalidParams(error.localizedDescription)
            }

            try await host.requireCurrent()
            try Task.checkCancellation()
            var warningParts: [String: [String]] = [:]
            let root: WorkspaceRootRef
            switch resolution {
            case let .loaded(loaded):
                root = loaded
            case let .unavailable(reason):
                for published in publishedSets {
                    warningParts[published.snapshotRef.snapshotDirRel, default: []].append(
                        "Git artifact readiness: snapshot was published, but the exact Git-data root could not be loaded (\(reason)); no primary artifact was auto-selected."
                    )
                }
                recordStagedAdvertisement(MCPGitStagedAdvertisement(
                    artifacts: [],
                    expectedSelectionRevision: nil
                ))
                return MCPGitArtifactReadinessPreparation(
                    autoSelectedAliases: [],
                    warningsBySnapshotDir: warningParts.mapValues { $0.joined(separator: "\n") }
                )
            }

            let ingress = await files.ingressPublishedGitArtifacts(
                WorkspacePublishedGitArtifactIngressRequest(
                    root: root,
                    artifacts: publishedSets.flatMap(\.orderedArtifacts)
                )
            )
            try Task.checkCancellation()

            let readinessAggregation = try await ingress.aggregateReadiness(for: publishedSets)
            let readyCandidates = readinessAggregation.selectionReadyArtifacts
            let advertisedCandidates = readinessAggregation.advertisementReadyArtifacts
            let warningLimitPerSnapshot = 20
            for (snapshotDirectory, failures) in readinessAggregation.failuresBySnapshotDirectory {
                for failure in failures.prefix(warningLimitPerSnapshot) {
                    let artifact = failure.artifact
                    let label = artifact.clientAlias ?? artifact.gitDataRelativePath
                    warningParts[snapshotDirectory, default: []].append(
                        "Git artifact readiness: \(label) was not selection-ready (\(artifactIngressFailureDescription(failure.status)))."
                    )
                }
                let omittedCount = failures.count - min(failures.count, warningLimitPerSnapshot)
                if omittedCount > 0 {
                    warningParts[snapshotDirectory, default: []].append(
                        "Git artifact readiness: \(omittedCount) additional failure(s) omitted."
                    )
                }
            }

            var autoSelectedAliases: [String] = []
            var expectedAdvertisementSelectionRevision: UInt64?
            if !readyCandidates.isEmpty {
                do {
                    let resultBox = GitArtifactCommitResultBox()
                    let candidatesToCommit = readyCandidates
                    let sourceSelection = sourceSelectionForArtifactCommit
                    try await sideEffects.submitAndWait(
                        effectClass: .gitArtifacts,
                        fingerprint: "git_primary_artifact_auto_selection"
                    ) {
                        try await host.requireCurrent()
                        let commit = try await host.commitArtifacts(candidatesToCommit, sourceSelection)
                        await resultBox.store(aliases: commit.aliases, selectionRevision: commit.selectionRevision)
                    }
                    if let commit = await resultBox.value() {
                        autoSelectedAliases = commit.aliases
                        expectedAdvertisementSelectionRevision = commit.selectionRevision
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    for snapshotRef in readinessAggregation.selectionReadySnapshotDirectories {
                        warningParts[snapshotRef, default: []].append(
                            "Git artifact readiness: cataloged primary artifacts could not be committed to the canonical tab selection (\(error.localizedDescription)); autoSelected was omitted."
                        )
                    }
                    host.logDebug?("Auto-select Git artifacts skipped: \(error.localizedDescription)")
                }
            }

            try Task.checkCancellation()
            recordStagedAdvertisement(MCPGitStagedAdvertisement(
                artifacts: advertisedCandidates,
                expectedSelectionRevision: expectedAdvertisementSelectionRevision
            ))

            return MCPGitArtifactReadinessPreparation(
                autoSelectedAliases: autoSelectedAliases,
                warningsBySnapshotDir: warningParts.mapValues { $0.joined(separator: "\n") }
            )
        }

        typealias SnapshotRef = GitDiffSnapshotStore.GitDiffSnapshotRef

        func resolveCurrentSnapshotRef(for repo: GitRepoDescriptor) throws -> SnapshotRef {
            if let currentID = store.readCurrentSnapshotID(workspaceDirectory: workspaceDirectory, repoKey: repo.repoKey, fallbackToLegacy: false) {
                return SnapshotRef(repoKey: repo.repoKey, snapshotID: currentID)
            }
            throw MCPError.invalidParams("No CURRENT snapshot available for repo: \(repo.displayName).")
        }

        func resolveSnapshotRefArgument(
            snapshotIDRaw: String?,
            snapshotDirRaw: String?,
            preferredRepo: GitRepoDescriptor?
        ) throws -> SnapshotRef {
            if let snapshotDirRaw, !snapshotDirRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let trimmed = snapshotDirRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("repos/") else {
                    throw MCPError.invalidParams("snapshot_dir must be repo-scoped (repos/<repoKey>/<snapshotID>).")
                }
                guard let ref = store.parseSnapshotRef(trimmed) else {
                    throw MCPError.invalidParams("Invalid snapshot_dir: \(snapshotDirRaw)")
                }
                return ref
            }
            guard let snapshotIDRaw else {
                throw MCPError.invalidParams("snapshot_id is required for op: \(opRaw)")
            }
            let trimmed = snapshotIDRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                throw MCPError.invalidParams("snapshot_id is required for op: \(opRaw)")
            }
            if trimmed.lowercased() == "current" {
                guard let preferredRepo else {
                    throw MCPError.invalidParams("snapshot_id 'current' requires repo_root/repo_key or a single repo context.")
                }
                return try resolveCurrentSnapshotRef(for: preferredRepo)
            }
            guard let normalized = GitDiffSnapshotStore.normalizeSnapshotID(trimmed) else {
                throw MCPError.invalidParams("Invalid snapshot_id: \(trimmed)")
            }
            if let preferredRepo {
                if (try? store.readManifest(workspaceDirectory: workspaceDirectory, repoKey: preferredRepo.repoKey, snapshotID: normalized)) != nil {
                    return SnapshotRef(repoKey: preferredRepo.repoKey, snapshotID: normalized)
                }
                throw MCPError.invalidParams("Snapshot not found: \(trimmed) in repo: \(preferredRepo.displayName)")
            }
            let refs = store.locateRepoScopedSnapshotRefs(workspaceDirectory: workspaceDirectory, snapshotID: normalized)
            if refs.count == 1 {
                return refs[0]
            }
            if refs.isEmpty {
                throw MCPError.invalidParams("Snapshot not found: \(trimmed)")
            }
            throw MCPError.invalidParams("Ambiguous snapshot_id: \(trimmed). Use snapshot_dir or repo_root/repo_key to disambiguate.")
        }

        @Sendable func looksLikeSnapshotID(_ value: String) -> Bool {
            let parts = value.split(separator: "/")
            guard parts.count == 2 else { return false }
            let datePart = parts[0]
            let timePart = parts[1]
            guard datePart.count == 10 else { return false }
            let dateChars = Array(datePart)
            guard dateChars.indices.contains(4), dateChars.indices.contains(7) else { return false }
            if dateChars[4] != "-" || dateChars[7] != "-" { return false }
            let dateDigits = dateChars.enumerated().allSatisfy { idx, ch in
                if idx == 4 || idx == 7 { return true }
                return ch.isNumber
            }
            guard dateDigits else { return false }
            let timeParts = timePart.split(separator: "-", maxSplits: 1).map(String.init)
            guard let timeDigits = timeParts.first, timeDigits.count == 4, timeDigits.allSatisfy(\.isNumber) else { return false }
            if timeParts.count == 2 {
                guard let suffix = timeParts.last, !suffix.isEmpty, suffix.allSatisfy(\.isNumber) else { return false }
            }
            return true
        }

        @Sendable func resolveCompareSpec(_ compareRaw: String) async throws -> (spec: GitDiffCompareSpec, resolved: String, input: String?) {
            try await resolveCompareSpec(compareRaw, for: primaryRepo)
        }

        @Sendable func resolveCompareSpec(_ compareRaw: String, for repo: GitRepoDescriptor) async throws -> (spec: GitDiffCompareSpec, resolved: String, input: String?) {
            let trimmed = compareRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawInput = trimmed.isEmpty ? "uncommitted" : trimmed
            let lowered = rawInput.lowercased()

            if lowered == "main" || lowered == "trunk" {
                guard let mainRef = await requestContext.mainBranchRef(for: repo.rootURL) else {
                    throw MCPError.invalidParams("compare=\"\(rawInput)\" could not be resolved. Try compare=\"origin/main\" or compare=\"mergebase:origin/main\".")
                }
                let spec = GitDiffCompareSpec.uncommittedMergeBase(base: mainRef)
                return (spec, spec.displayString, rawInput)
            }

            if lowered.hasPrefix("uncommitted:") || lowered.hasPrefix("staged:") {
                let parts = rawInput.split(separator: ":", maxSplits: 1).map(String.init)
                if parts.count == 2 {
                    let mode = parts[0].lowercased()
                    let base = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    let baseLowered = base.lowercased()
                    if baseLowered == "main" || baseLowered == "trunk" {
                        guard let mainRef = await requestContext.mainBranchRef(for: repo.rootURL) else {
                            throw MCPError.invalidParams("compare=\"\(rawInput)\" could not be resolved. Try compare=\"\(mode):origin/main\".")
                        }
                        let spec: GitDiffCompareSpec = (mode == "staged") ? .stagedMergeBase(base: mainRef) : .uncommittedMergeBase(base: mainRef)
                        return (spec, spec.displayString, rawInput)
                    }
                }
            }

            if lowered == "last" {
                // Try repo-scoped CURRENT only
                guard let currentID = store.readCurrentSnapshotID(workspaceDirectory: workspaceDirectory, repoKey: repo.repoKey, fallbackToLegacy: false) else {
                    throw MCPError.invalidParams("No CURRENT snapshot available for compare: \"last\" in repo: \(repo.displayName)")
                }
                guard let manifest = try? store.readManifest(workspaceDirectory: workspaceDirectory, repoKey: repo.repoKey, snapshotID: currentID) else {
                    throw MCPError.invalidParams("Unable to read CURRENT snapshot manifest for repo: \(repo.displayName)")
                }
                let spec = GitDiffCompareSpec.uncommitted(base: manifest.fingerprint.headSHA)
                return (spec, spec.displayString, rawInput)
            }

            // Try to resolve as snapshot ID (repo-scoped only)
            if let normalized = GitDiffSnapshotStore.normalizeSnapshotID(rawInput) {
                if let manifest = try? store.readManifest(workspaceDirectory: workspaceDirectory, repoKey: repo.repoKey, snapshotID: normalized) {
                    let spec = GitDiffCompareSpec.uncommitted(base: manifest.fingerprint.headSHA)
                    return (spec, spec.displayString, rawInput)
                }
                if looksLikeSnapshotID(normalized) {
                    throw MCPError.invalidParams("Snapshot not found for compare: \(rawInput) in repo: \(repo.displayName)")
                }
            }

            let spec = GitDiffCompareSpec.parse(rawInput)
            try spec.validateRevisionArgument()
            let resolved = spec.displayString
            let input = (resolved == rawInput) ? nil : rawInput
            return (spec, resolved, input)
        }

        /// Collect pathspecs from path/paths args
        func collectPathspecs() -> [String]? {
            var pathspecs: [String] = []
            if let single = args["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !single.isEmpty {
                pathspecs.append(lookupContext.translateInputPath(single))
            }
            if let arr = args["paths"]?.arrayValue {
                for item in arr {
                    if let p = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
                        pathspecs.append(lookupContext.translateInputPath(p))
                    }
                }
            }
            return pathspecs.isEmpty ? nil : pathspecs
        }

        switch op {
        // MARK: - Status

        case .status:
            if isMultiRepo {
                let perRepoResults = await BoundedOrderedConcurrentMap.map(
                    repos,
                    maxConcurrent: Self.maxConcurrentRepositories
                ) { repo in
                    do {
                        let status = try await requestContext.repositoryStatus(for: repo.rootURL)
                        let repoWorktree = await requestContext.worktreeDTO(for: repo.rootURL)
                        return Reply.RepoResultDTO(
                            repoRoot: repo.rootPath,
                            repoKey: repo.repoKey,
                            repoName: repo.displayName,
                            status: Self.makeStatusDTO(status),
                            worktree: repoWorktree
                        )
                    } catch {
                        return Reply.RepoResultDTO(
                            repoRoot: repo.rootPath,
                            repoKey: repo.repoKey,
                            repoName: repo.displayName,
                            error: error.localizedDescription
                        )
                    }
                }
                return Reply(op: "status", repos: perRepoResults)
            }

            let status = try await requestContext.repositoryStatus(for: repoURL)
            let primaryWorktree = await requestContext.worktreeDTO(for: repoURL)
            return Reply(
                op: "status",
                status: Self.makeStatusDTO(status),
                diff: nil, log: nil, show: nil, blame: nil,
                worktree: primaryWorktree,
                snapshotId: nil, snapshotDir: nil,
                artifacts: nil, summary: nil, oneliner: nil, inputs: nil, modeDetails: nil, inline: nil,
                warning: buildWorktreeWarning(from: primaryWorktree),
                emptyReason: nil, error: nil
            )

        // MARK: - Log

        case .log:
            let count = args["count"]?.intValue ?? 10
            let path = args["path"]?.stringValue.map { lookupContext.translateInputPath($0) }
            let logBackend = await requestContext.backend(for: repoURL)
            let commits = try await logBackend.getLogSummaries(count: count, path: path, at: repoURL)
            let logDTO = try await MCPGitToolProjection.makeLogDTO(commits)
            // Warn if multiple repos detected but log only runs on primary
            let primaryWorktree = await requestContext.worktreeDTO(for: repoURL)
            let logWarning: String? = isMultiRepo ? "Multiple repos detected; op 'log' ran against \(primaryRepo.displayName). Provide repo_root to target a specific repo." : nil
            let combinedWarning = combineWarnings([logWarning, buildWorktreeWarning(from: primaryWorktree)])
            return Reply(
                op: "log",
                status: nil,
                diff: nil,
                log: logDTO,
                show: nil, blame: nil,
                worktree: primaryWorktree,
                snapshotId: nil, snapshotDir: nil,
                artifacts: nil, summary: nil, oneliner: nil, inputs: nil, modeDetails: nil, inline: nil,
                warning: combinedWarning, emptyReason: nil, error: nil
            )

        // MARK: - Show

        case .show:
            guard let ref = args["ref"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty else {
                throw MCPError.invalidParams("ref is required for op: show")
            }
            try GitRevisionArgument.validate(ref)
            let rawShowDetail = args["detail"]?.stringValue?.lowercased() ?? "summary"
            // For show, "patches" behaves the same as "full" (single commit, no truncation needed)
            let detail = rawShowDetail == "patches" ? "full" : rawShowDetail
            let showBackend = await requestContext.backend(for: repoURL)
            let commitInfo = try await showBackend.commitInfo(ref: ref, at: repoURL)

            // Get diff for this commit
            let revspec = "\(commitInfo.id)^!"
            let contextLines = args["context_lines"]?.intValue ?? 3
            let detectRenames = args["detect_renames"]?.boolValue ?? false
            let changedFiles = try await showBackend.getChangedFilesStats(
                compare: .revspec(revspec),
                includeUntrackedWhenApplicable: false,
                detectRenames: detectRenames,
                at: repoURL
            )

            let diffText: String? = if detail == "full" {
                try await showBackend.getDiffText(
                    compare: .revspec(revspec),
                    paths: nil,
                    contextLines: contextLines,
                    detectRenames: detectRenames,
                    at: repoURL
                )
            } else {
                nil
            }
            let showDTO = try await MCPGitToolProjection.makeShowDTO(
                commitInfo: commitInfo,
                changedFiles: changedFiles,
                detail: detail,
                diffText: diffText
            )

            // Warn if multiple repos detected but show only runs on primary
            let primaryWorktree = await requestContext.worktreeDTO(for: repoURL)
            let showWarning: String? = isMultiRepo ? "Multiple repos detected; op 'show' ran against \(primaryRepo.displayName). Provide repo_root to target a specific repo." : nil
            let combinedWarning = combineWarnings([showWarning, buildWorktreeWarning(from: primaryWorktree)])
            return Reply(
                op: "show",
                status: nil, diff: nil, log: nil,
                show: showDTO,
                blame: nil,
                worktree: primaryWorktree,
                snapshotId: nil, snapshotDir: nil,
                artifacts: nil, summary: nil, oneliner: nil, inputs: nil, modeDetails: nil, inline: nil,
                warning: combinedWarning, emptyReason: nil, error: nil
            )

        // MARK: - Blame

        case .blame:
            guard let rawPath = args["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty else {
                throw MCPError.invalidParams("path is required for op: blame")
            }
            let path = lookupContext.translateInputPath(rawPath)
            var lineRange: ClosedRange<Int>?
            if let linesStr = args["lines"]?.stringValue {
                let parts = linesStr.split(separator: "-").map { Int($0.trimmingCharacters(in: .whitespaces)) }
                if parts.count == 2, let start = parts[0], let end = parts[1], start <= end {
                    lineRange = start ... end
                }
            }

            // If path is absolute, route to owning repo; otherwise use primary
            var targetRepoURL = repoURL
            var blameWarning: String? = nil
            if path.hasPrefix("/") {
                // Find owning repo by longest-prefix match
                let standardized = (path as NSString).standardizingPath
                if let owningRepo = owningRepo(forAbsolutePath: standardized, repos: repos) {
                    targetRepoURL = owningRepo.rootURL
                    if isMultiRepo, owningRepo.repoKey != primaryRepo.repoKey {
                        blameWarning = "Path routed to repo: \(owningRepo.displayName)"
                    }
                }
            } else if isMultiRepo {
                blameWarning = "Multiple repos detected; op 'blame' ran against \(primaryRepo.displayName). Provide repo_root or absolute path to target a specific repo."
            }

            let blameBackend = await requestContext.backend(for: targetRepoURL)
            let blameLines = try await blameBackend.blame(path: path, lineRange: lineRange, at: targetRepoURL)
            let blameWorktree = await requestContext.worktreeDTO(for: targetRepoURL)
            let combinedWarning = combineWarnings([blameWarning, buildWorktreeWarning(from: blameWorktree)])
            let blameDTO = try await MCPGitToolProjection.makeBlameDTO(path: path, lines: blameLines)
            return Reply(
                op: "blame",
                status: nil, diff: nil, log: nil, show: nil,
                blame: blameDTO,
                worktree: blameWorktree,
                snapshotId: nil, snapshotDir: nil,
                artifacts: nil, summary: nil, oneliner: nil, inputs: nil, modeDetails: nil, inline: nil,
                warning: combinedWarning, emptyReason: nil, error: nil
            )

        // MARK: - Diff

        case .diff:
            let compareRaw = args["compare"]?.stringValue ?? "uncommitted"
            let detail = args["detail"]?.stringValue?.lowercased() ?? "summary"
            let artifacts = args["artifacts"]?.boolValue ?? false
            let pathspecs = collectPathspecs()
            let contextLines = args["context_lines"]?.intValue ?? 3
            let detectRenames = args["detect_renames"]?.boolValue ?? false

            // For multi-root, don't auto-upgrade to full detail (could explode output)
            let effectiveDetail: String = if pathspecs?.count == 1, detail == "summary", !isMultiRepo {
                "patches"
            } else {
                detail
            }

            // detail="patches" is truncated (~300 lines); detail="full" is untruncated.
            let maxLinesForPatches: Int = effectiveDetail == "full" ? Int.max : 300

            // If artifacts requested, use the publisher
            if artifacts {
                let modeRaw = args["mode"]?.stringValue?.lowercased() ?? "standard"
                guard let mode = GitDiffPublishMode(rawValue: modeRaw) else {
                    throw MCPError.invalidParams("Invalid mode: \(modeRaw)")
                }
                let scopeRaw = args["scope"]?.stringValue?.lowercased() ?? "all"
                guard let scope = GitDiffScope(rawValue: scopeRaw) else {
                    throw MCPError.invalidParams("Invalid scope: \(scopeRaw)")
                }
                let snapshotIDOverride: String? = {
                    guard let raw = args["snapshot_id"]?.stringValue else { return nil }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty || trimmed.lowercased() == "auto" { return nil }
                    return GitDiffSnapshotStore.normalizeSnapshotID(trimmed)
                }()

                let inlineObj = args["inline"]?.objectValue
                let inlineMap = inlineObj?["map"]?.boolValue ?? true
                let inlineMode = inlineObj?["mode"]?.stringValue?.lowercased() ?? "brief"
                let inlineMaxLines = max(1, inlineObj?["max_lines"]?.intValue ?? 120)

                // Derive selected diff pathspecs from a stabilized logical selection plus its
                // physical projection. Bound logical-root descendants are translated to their
                // worktree roots for snapshot publication, while the source selection committed
                // back to the tab remains logical.
                let usesSelectedScope = scope == .selected && pathspecs == nil
                let allSelectedAbsolutePaths: [String]
                if usesSelectedScope {
                    let logicalSelection: StoredSelection
                    var bindings = host.bindingSource?.worktreeBindings ?? []
                    if let stabilize = host.stabilizedSelection {
                        let stabilized = try await stabilize()
                        logicalSelection = Self.selectionHasPublishableGitDiffCandidates(stabilized) ? stabilized : host.selection
                        sourceSelectionForArtifactCommit = logicalSelection
                        if bindings.isEmpty {
                            bindings = lookupContext.bindingProjection?.boundRootsForMetadata.map(\.binding) ?? []
                        }
                    } else {
                        logicalSelection = host.selection
                        sourceSelectionForArtifactCommit = nil
                    }
                    allSelectedAbsolutePaths = Self.selectedGitDiffPathsForPublication(
                        logicalSelection: logicalSelection,
                        physicalSelection: lookupContext.physicalizeSelection(logicalSelection),
                        worktreeBindings: bindings
                    )
                } else {
                    sourceSelectionForArtifactCommit = nil
                    allSelectedAbsolutePaths = []
                }

                let publisher = GitDiffSnapshotPublisher.shared

                // Multi-root artifact diff
                if isMultiRepo {
                    let tabID = host.tabID

                    // Group selection paths by repo
                    let pathsByRepo = usesSelectedScope ? groupAbsolutePathsByRepo(paths: allSelectedAbsolutePaths, repos: repos) : [:]
                    let outcomes = await BoundedOrderedConcurrentMap.map(
                        repos,
                        maxConcurrent: Self.maxConcurrentRepositories
                    ) { repo in
                        do {
                            let repoCompare = try await resolveCompareSpec(compareRaw, for: repo)
                            let repoWorktree = await requestContext.worktreeDTO(for: repo.rootURL)
                            let repoSelectedPaths = usesSelectedScope ? (pathsByRepo[repo] ?? []) : []
                            if let pathspecs,
                               GitDiffPathNormalization.gitPathspecs(
                                   from: pathspecs,
                                   repoRootPath: repo.rootPath
                               ).isEmpty
                            {
                                return MCPGitArtifactRepoOutcome(
                                    result: Reply.RepoResultDTO(
                                        repoRoot: repo.rootPath,
                                        repoKey: repo.repoKey,
                                        repoName: repo.displayName,
                                        worktree: repoWorktree,
                                        emptyReason: "No requested paths in this repo"
                                    ),
                                    diff: nil,
                                    manifest: nil,
                                    snapshotDir: nil,
                                    publishedArtifacts: nil
                                )
                            }
                            if usesSelectedScope, repoSelectedPaths.isEmpty {
                                return MCPGitArtifactRepoOutcome(
                                    result: Reply.RepoResultDTO(
                                        repoRoot: repo.rootPath,
                                        repoKey: repo.repoKey,
                                        repoName: repo.displayName,
                                        worktree: repoWorktree,
                                        emptyReason: "No selected paths in this repo"
                                    ),
                                    diff: nil,
                                    manifest: nil,
                                    snapshotDir: nil,
                                    publishedArtifacts: nil
                                )
                            }

                            try await host.requireCurrent()
                            let manifest = try await publisher.publish(
                                workspaceDirectory: workspaceDirectory,
                                repo: repo,
                                mode: mode,
                                compareSpec: repoCompare.spec,
                                compareDisplay: repoCompare.resolved,
                                compareInput: repoCompare.input,
                                scope: scope,
                                selectedAbsolutePaths: repoSelectedPaths,
                                pathspecs: pathspecs,
                                contextLines: contextLines,
                                detectRenames: detectRenames,
                                snapshotIDOverride: snapshotIDOverride,
                                tabID: tabID,
                                beforeWrite: host.requireCurrent
                            )
                            let snapshotID = manifest.snapshotID
                            let snapshotDirURL = store.snapshotDir(
                                workspaceDirectory: workspaceDirectory,
                                repoKey: repo.repoKey,
                                snapshotID: snapshotID
                            )
                            let snapshotDirRel = store.snapshotRelativePath(repoKey: repo.repoKey, snapshotID: snapshotID)
                            let projection = try await MCPGitToolProjection.makeArtifactProjection(
                                snapshotDirURL: snapshotDirURL,
                                snapshotDir: snapshotDirRel,
                                manifest: manifest,
                                compareDisplay: repoCompare.resolved,
                                mode: mode,
                                inlineMap: inlineMap,
                                inlineMode: inlineMode,
                                inlineMaxLines: inlineMaxLines
                            )
                            return MCPGitArtifactRepoOutcome(
                                result: Reply.RepoResultDTO(
                                    repoRoot: repo.rootPath,
                                    repoKey: repo.repoKey,
                                    repoName: repo.displayName,
                                    diff: projection.diff,
                                    worktree: repoWorktree,
                                    snapshotId: snapshotID,
                                    snapshotDir: snapshotDirRel,
                                    artifacts: projection.artifacts,
                                    summary: projection.summary,
                                    oneliner: projection.oneliner,
                                    inputs: projection.inputs,
                                    modeDetails: projection.modeDetails,
                                    inline: projection.inline,
                                    emptyReason: projection.emptyReason
                                ),
                                diff: projection.diff,
                                manifest: manifest,
                                snapshotDir: snapshotDirRel,
                                publishedArtifacts: projection.publishedArtifacts
                            )
                        } catch {
                            return MCPGitArtifactRepoOutcome(
                                result: Reply.RepoResultDTO(
                                    repoRoot: repo.rootPath,
                                    repoKey: repo.repoKey,
                                    repoName: repo.displayName,
                                    error: error.localizedDescription
                                ),
                                diff: nil,
                                manifest: nil,
                                snapshotDir: nil,
                                publishedArtifacts: nil
                            )
                        }
                    }

                    let perRepoResults = outcomes.map(\.result)
                    let collectedDiffs = outcomes.compactMap(\.diff)
                    let publishedSets = outcomes.compactMap(\.publishedArtifacts)
                    let publishedOutcomes = zip(repos, outcomes).map { repo, outcome in
                        MCPContextBuilderGitPublishedOutcome(
                            repository: repo,
                            manifest: outcome.manifest,
                            hasPublishedArtifacts: outcome.publishedArtifacts != nil
                        )
                    }
                    var manifestsBySnapshotDir: [String: GitDiffSnapshotManifest] = [:]
                    for outcome in outcomes {
                        if let snapshotDir = outcome.snapshotDir, let manifest = outcome.manifest {
                            manifestsBySnapshotDir[snapshotDir] = manifest
                        }
                    }

                    let readiness = try await preparePublishedArtifacts(
                        publishedSets,
                        publishedOutcomes: publishedOutcomes
                    )
                    let decoratedRepoResults = try await MCPGitToolProjection.decorateArtifactRepoResults(
                        perRepoResults,
                        manifestsBySnapshotDir: manifestsBySnapshotDir,
                        autoSelectedPaths: readiness.autoSelectedAliases,
                        readinessWarningsBySnapshotDir: readiness.warningsBySnapshotDir
                    )
                    let aggregate = try await MCPGitToolProjection.makeAggregateDTO(
                        from: collectedDiffs,
                        repoCount: repos.count
                    )
                    return Reply(op: "diff", repos: decoratedRepoResults, aggregate: aggregate)
                }

                // Single repo artifact diff (legacy behavior)
                let compare = try await resolveCompareSpec(compareRaw)

                // Get normalization warning (e.g., staged/unstaged degraded to uncommitted for jj)
                let normalizedResult = await requestContext.normalizeCompareSpec(compare.spec, at: repoURL)
                let artifactDiffWarning = normalizedResult.warning

                let tabID = host.tabID
                try await host.requireCurrent()
                let manifest = try await publisher.publish(
                    workspaceDirectory: workspaceDirectory,
                    repo: primaryRepo,
                    mode: mode,
                    compareSpec: compare.spec,
                    compareDisplay: compare.resolved,
                    compareInput: compare.input,
                    scope: scope,
                    selectedAbsolutePaths: allSelectedAbsolutePaths,
                    pathspecs: pathspecs,
                    contextLines: contextLines,
                    detectRenames: detectRenames,
                    snapshotIDOverride: snapshotIDOverride,
                    tabID: tabID,
                    beforeWrite: host.requireCurrent
                )

                let snapshotID = manifest.snapshotID
                let snapshotDirURL = store.snapshotDir(workspaceDirectory: workspaceDirectory, repoKey: primaryRepo.repoKey, snapshotID: snapshotID)
                let snapshotDirRel = store.snapshotRelativePath(repoKey: primaryRepo.repoKey, snapshotID: snapshotID)
                let projection = try await MCPGitToolProjection.makeArtifactProjection(
                    snapshotDirURL: snapshotDirURL,
                    snapshotDir: snapshotDirRel,
                    manifest: manifest,
                    compareDisplay: compare.resolved,
                    mode: mode,
                    inlineMap: inlineMap,
                    inlineMode: inlineMode,
                    inlineMaxLines: inlineMaxLines
                )
                let readiness = try await preparePublishedArtifacts(
                    [projection.publishedArtifacts],
                    publishedOutcomes: [MCPContextBuilderGitPublishedOutcome(
                        repository: primaryRepo,
                        manifest: manifest,
                        hasPublishedArtifacts: true
                    )]
                )
                let autoSelectedPrimaryArtifacts = readiness.autoSelectedAliases
                let primaryArtifacts = try await MCPGitToolProjection.makePrimaryArtifactsDTO(
                    snapshotDir: snapshotDirRel,
                    artifacts: projection.artifacts,
                    manifest: manifest,
                    autoSelectedPaths: autoSelectedPrimaryArtifacts
                )
                let primaryWorktree = await requestContext.worktreeDTO(for: repoURL)
                let combinedWarning = combineWarnings([
                    artifactDiffWarning,
                    buildWorktreeWarning(from: primaryWorktree),
                    readiness.warningsBySnapshotDir[snapshotDirRel]
                ])

                return Reply(
                    op: "diff",
                    status: nil,
                    diff: projection.diff,
                    log: nil, show: nil, blame: nil,
                    worktree: primaryWorktree,
                    snapshotId: snapshotID,
                    snapshotDir: snapshotDirRel,
                    artifacts: projection.artifacts,
                    primaryArtifacts: primaryArtifacts,
                    summary: projection.summary,
                    oneliner: projection.oneliner,
                    inputs: projection.inputs,
                    modeDetails: projection.modeDetails,
                    inline: projection.inline,
                    warning: combinedWarning,
                    emptyReason: projection.emptyReason,
                    error: nil
                )
            }

            // Non-artifact diff
            let engine = GitDiffEngine.shared
            let includesHunks = effectiveDetail == "patches" || effectiveDetail == "full"

            // Multi-root non-artifact diff
            if isMultiRepo {
                let outcomes = await BoundedOrderedConcurrentMap.map(
                    repos,
                    maxConcurrent: Self.maxConcurrentRepositories
                ) { repo in
                    do {
                        let repoCompare = try await resolveCompareSpec(compareRaw, for: repo)
                        let repoWorktree = await requestContext.worktreeDTO(for: repo.rootURL)
                        let buildResult = try await engine.buildSnapshotInputs(
                            compare: repoCompare.spec,
                            pathspecs: pathspecs,
                            repoURL: repo.rootURL,
                            contextLines: contextLines,
                            detectRenames: detectRenames,
                            generateDiffText: includesHunks
                        )
                        let diffDTO = try await MCPGitToolProjection.makeDiffDTO(
                            compare: repoCompare.resolved,
                            detail: effectiveDetail,
                            changedFiles: buildResult.changedFiles,
                            perFilePatches: includesHunks ? buildResult.perFile : nil,
                            maxLinesForPatches: maxLinesForPatches
                        )
                        return MCPGitDiffRepoOutcome(
                            result: Reply.RepoResultDTO(
                                repoRoot: repo.rootPath,
                                repoKey: repo.repoKey,
                                repoName: repo.displayName,
                                diff: diffDTO,
                                worktree: repoWorktree
                            ),
                            diff: diffDTO
                        )
                    } catch {
                        return MCPGitDiffRepoOutcome(
                            result: Reply.RepoResultDTO(
                                repoRoot: repo.rootPath,
                                repoKey: repo.repoKey,
                                repoName: repo.displayName,
                                error: error.localizedDescription
                            ),
                            diff: nil
                        )
                    }
                }
                let perRepoResults = outcomes.map(\.result)
                let collectedDiffs = outcomes.compactMap(\.diff)

                let aggregate = try await MCPGitToolProjection.makeAggregateDTO(
                    from: collectedDiffs,
                    repoCount: repos.count
                )
                return Reply(op: "diff", repos: perRepoResults, aggregate: aggregate)
            }

            // Single repo non-artifact diff (legacy behavior)
            let compare = try await resolveCompareSpec(compareRaw)

            // Get normalization warning (e.g., staged/unstaged degraded to uncommitted for jj)
            let normalizedResult = await requestContext.normalizeCompareSpec(compare.spec, at: repoURL)
            let diffWarning = normalizedResult.warning

            let buildResult = try await engine.buildSnapshotInputs(
                compare: compare.spec,
                pathspecs: pathspecs,
                repoURL: repoURL,
                contextLines: contextLines,
                detectRenames: detectRenames,
                generateDiffText: includesHunks
            )

            let primaryWorktree = await requestContext.worktreeDTO(for: repoURL)
            let combinedWarning = combineWarnings([diffWarning, buildWorktreeWarning(from: primaryWorktree)])
            let diffDTO = try await MCPGitToolProjection.makeDiffDTO(
                compare: compare.resolved,
                detail: effectiveDetail,
                changedFiles: buildResult.changedFiles,
                perFilePatches: includesHunks ? buildResult.perFile : nil,
                maxLinesForPatches: maxLinesForPatches
            )

            return Reply(
                op: "diff",
                status: nil,
                diff: diffDTO,
                log: nil, show: nil, blame: nil,
                worktree: primaryWorktree,
                snapshotId: nil, snapshotDir: nil,
                artifacts: nil, summary: nil, oneliner: nil, inputs: nil, modeDetails: nil, inline: nil,
                warning: combinedWarning, emptyReason: nil, error: nil
            )
        }
    }

    // MARK: - Multi-root git helpers

    /// Group absolute paths by their owning repo
    /// - Parameters:
    ///   - paths: Absolute file paths to group
    ///   - repos: Available repo descriptors
    /// - Returns: Dictionary mapping repo to its paths
    private nonisolated static func groupAbsolutePathsByRepo(
        paths: [String],
        repos: [GitRepoDescriptor]
    ) -> [GitRepoDescriptor: [String]] {
        var result: [GitRepoDescriptor: [String]] = [:]
        for repo in repos {
            result[repo] = []
        }

        for path in paths {
            let standardized = (path as NSString).standardizingPath
            // Find the repo with the longest matching prefix
            var bestMatch: GitRepoDescriptor?
            var bestLength = 0
            for repo in repos {
                if repo.contains(absolutePath: standardized) {
                    if repo.rootPath.count > bestLength {
                        bestMatch = repo
                        bestLength = repo.rootPath.count
                    }
                }
            }
            if let match = bestMatch {
                result[match, default: []].append(standardized)
            }
        }

        return result
    }

    private nonisolated static func owningRepo(forAbsolutePath path: String, repos: [GitRepoDescriptor]) -> GitRepoDescriptor? {
        var bestMatch: GitRepoDescriptor?
        var bestLength = 0
        for repo in repos {
            if repo.contains(absolutePath: path), repo.rootPath.count > bestLength {
                bestMatch = repo
                bestLength = repo.rootPath.count
            }
        }
        return bestMatch
    }

    /// Parse repo_root and repo_roots args into explicit root paths
    private nonisolated static func parseExplicitRepoRoots(from args: [String: Value]) -> [String]? {
        var roots: [String] = []

        // Single repo_root
        if let single = args["repo_root"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !single.isEmpty
        {
            roots.append(single)
        }

        // Array of repo_roots
        if let arr = args["repo_roots"]?.arrayValue {
            for item in arr {
                if let path = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !path.isEmpty
                {
                    roots.append(path)
                }
            }
        }

        return roots.isEmpty ? nil : roots
    }
}
