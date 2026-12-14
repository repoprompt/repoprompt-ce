import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension AgentSessionRuntimeHost {
    func executeHostGit(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        let connection = try route.fileReadConnection(metadata: invocation.metadata)
        let route = route
        let provider = MCPDomainReadToolProvider(resolveContext: { _, _ in
            let handle = try await route.fileReadHandle(for: connection)
            return .init(handle: handle, connectionID: handle.connectionID)
        }, refreshContext: { handle in
            guard let coordinator = route.coordinator else { throw MCPFileToolAuthorityFailure.unavailable }
            return try await coordinator.refreshReadContext(handle)
        }, backend: .init { [weak self] _, domain, args, effects in
            guard let self else { throw MCPFileToolAuthorityFailure.superseded }
            return try await executeHostGit(args, invocation: invocation, domain: domain, effects: effects)
        }, sideEffects: route.readSideEffectCoordinator)
        guard let binding = provider.binding(named: MCPWindowToolName.git) else { throw MCPFileToolAuthorityFailure.unavailable }
        return try await binding(args)
    }

    private func executeHostGit(
        _ args: [String: Value], invocation: ToolInvocationContext,
        domain: DomainReadInvocationContext, effects: MCPDomainReadSideEffectEmitter
    ) async throws -> Value {
        let origin = try await captureHostFileInvocation(invocation)
        let snapshot = origin.lease.snapshot
        guard let activation = workspaceActivation, let handle = domain.handle,
              handle.context == origin.connection.context, handle.runtimeID == route.domainRuntimeIdentity.runtimeID,
              handle.runtimeGeneration == route.domainRuntimeIdentity.lifecycleGeneration,
              handle.workspaceRevision == snapshot.revisions.workingRevision
        else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
        let directory = WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: route.workspaceStorageDirectory)
        let files = origin.lease.resources.files
        let requireCurrent = origin.requireCurrent
        let settingsStore = modelRouterSettingsStore
        let identity = WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: origin.tab.id)
        var gitRootRetentions: [(root: WorkspaceRootRef, retention: WorkspaceFileContextStore.RootRetention)] = []
        let advertisements = origin.discovery?.gitArtifactAdvertisements ?? activation.gitArtifactAdvertisements
        let config = MCPGitToolProvider.HostExecution(
            workspaceID: workspace.id, workspaceDirectory: directory, repoPaths: workspace.repoPaths,
            tabID: origin.tab.id, selection: origin.tab.selection, lookup: origin.lookup,
            bindingSource: origin.connection.lookupSource, reviewTarget: origin.discovery?.workspaceContext.reviewTargetResolution, files: files, requireCurrent: requireCurrent,
            validateArtifactSelection: { target in
                guard let discovery = origin.discovery, discovery.workspaceContext.reviewTargetResolution == .available(target) else { throw MCPFileToolAuthorityFailure.superseded }
                _ = try await discovery.workspaceContext.authorizeFinalReviewSelection(
                    origin.tab.selection, workspaceID: workspace.id, tabID: origin.tab.id, selectionRevision: origin.contextRevision(in: snapshot), store: files
                )
                try await requireCurrent()
                guard discovery.tab.selection == origin.tab.selection else { throw MCPFileToolAuthorityFailure.superseded }
            }, ensureGitDataRoot: {
                try await requireCurrent()
                guard !workspace.isSystemWorkspace else { throw MCPFileToolAuthorityFailure.unavailable }
                let path = directory.appendingPathComponent("_git_data", isDirectory: true).path
                let retained = try await files.loadOrJoinGitDataRoot(
                    path: path, fileSystemSettings: settingsStore.fileSystemSettingsSnapshot()
                )
                gitRootRetentions.append(retained)
                try await requireCurrent()
                return retained.root
            }, commitArtifacts: { candidates in
                let current = try await origin.currentWorkspace()
                let merge = WorkspaceGitDiffArtifactSelectionService().mergePrimaryArtifacts(existing: origin.tab.selection, candidates: candidates)
                let committed = try await self.commitToolSelection(
                    merge.selection, origin: origin, in: current, validatesOrigin: {
                        do { try await requireCurrent()
                            return true
                        } catch { return false }
                    }
                )
                origin.selectionCommit.snapshot = committed ?? current
                origin.selectionCommit.selection = merge.selection
                let revision = (committed ?? current).revisions.workingRevision
                return .init(aliases: merge.newlyAddedArtifacts.compactMap(\.clientAlias), selectionRevision: revision)
            }, advertiseArtifacts: { artifacts, expectedRevision in
                try await requireCurrent()
                guard !artifacts.isEmpty else {
                    advertisements.invalidate(identity: identity)
                    return
                }
                #if DEBUG
                    await activation.test_beforeGitArtifactAdvertisement?()
                #endif
                let workspaceRevision = (origin.selectionCommit.snapshot ?? snapshot).revisions.workingRevision
                guard expectedRevision.map({ $0 == workspaceRevision }) ?? true,
                      let capability = await Self.hostGitArtifactCapability(for: origin, directory: directory)
                else { throw MCPFileToolAuthorityFailure.superseded }
                try await requireCurrent()
                let root = capability.gitDataRoot
                guard let index = gitRootRetentions.firstIndex(where: { $0.root == root }),
                      gitRootRetentions[index].retention.rootLifetimesAreCurrent
                else { throw MCPFileToolAuthorityFailure.superseded }
                _ = try advertisements.replace(identity: identity, capability: capability, artifacts: artifacts)
                origin.discovery?.workspaceContext.adoptPublishedCapability(capability)
                if activation.adoptAdvertisedGitRoot(id: root.id, retention: gitRootRetentions[index].retention) {
                    gitRootRetentions.remove(at: index)
                }
            }
        )
        let result: Result<Value, Error>
        do {
            result = try await .success(MCPGitToolProvider().executeDomainRead(
                context: domain, appContext: nil, args: args, sideEffects: effects, host: config
            ))
        } catch {
            result = .failure(error)
        }
        // A coordinator-owned advertisement can outlive its cancelled caller.
        // Remove its access to unclaimed receipts before releasing them across an actor hop.
        let unclaimedRetentions = gitRootRetentions
        gitRootRetentions.removeAll()
        for retained in unclaimedRetentions {
            await files.releaseRootRetention(retained.retention)
        }
        return try result.get()
    }

    func readHostSelectedGitArtifact(
        requested: String, translated: String, start: Int?, count: Int?, lookup: WorkspaceLookupContext,
        worktreeScope: ToolResultDTOs.WorktreeScopeDTO? = nil
    ) async throws -> ToolResultDTOs.ReadFileReply? {
        let paths = Set([requested, translated].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        let usesAlias = paths.contains { $0 == "_git_data" || $0.hasPrefix("_git_data/") }
        guard usesAlias || paths.contains(where: { $0.hasPrefix("/") && $0.contains("/_git_data/") }) else { return nil }
        let invocation = try MCPInvocationContextBridge.require(toolName: MCPWindowToolName.readFile, expectedWindowID: routeID)
        let origin = try await captureHostFileInvocation(invocation)
        let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: origin.lease.snapshot.document.documentBytes)
        let directory = WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: route.workspaceStorageDirectory)
        let artifactRoot = directory.appendingPathComponent("_git_data", isDirectory: true).standardizedFileURL.path
        guard usesAlias || paths.contains(where: { StandardizedPath.isDescendant($0, of: artifactRoot) }) else { return nil }
        let denied = MCPError.invalidParams("Cannot read '\(requested)'. Git-data artifacts must already be selected and authorized.")
        guard let capability = await Self.hostGitArtifactCapability(for: origin, directory: directory) else { throw denied }
        let authorization = await SelectedGitDiffArtifactAuthorizationService().authorize(.init(
            physicalSelection: lookup.physicalizeSelection(origin.tab.selection), capability: capability, store: origin.lease.resources.files
        ))
        guard let entry = authorization.entries.first(where: {
            let path = $0.file.standardizedFullPath
            return paths.contains(path) || authorization.displayAliasesByAbsolutePath[path].map(paths.contains) == true
        }), let content = entry.loadedContent,
        let alias = authorization.displayAliasesByAbsolutePath[entry.file.standardizedFullPath]
        else { throw denied }
        let prepared = await WorkspaceInteractiveReadProcessor.prepareOffActor(content)
        do {
            let reply = try await MCPReadFileToolProjection.makeReply(
                preparedContent: prepared, startLine1Based: start, lineCount: count, displayPath: alias,
                worktreeScope: worktreeScope
            )
            try await origin.requireCurrent()
            return reply.reply
        } catch WorkspaceInteractiveReadRangeError.limitWithNegativeStart {
            throw MCPError.invalidParams("limit parameter is not allowed with negative start_line. Use start_line=-N to read the last N lines.")
        } catch WorkspaceInteractiveReadRangeError.zeroStart {
            throw MCPError.invalidParams("start_line must be positive (1-based) or negative (tail-like behavior)")
        }
    }

    func hostGitArtifactCapability(for origin: HostFileInvocation) async throws -> SelectedGitArtifactCapability? {
        let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: origin.lease.snapshot.document.documentBytes)
        let directory = WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: route.workspaceStorageDirectory)
        return await Self.hostGitArtifactCapability(for: origin, directory: directory)
    }

    private static func hostGitArtifactCapability(for origin: HostFileInvocation, directory: URL) async -> SelectedGitArtifactCapability? {
        if let capability = origin.discovery?.workspaceContext.reviewGitContext.artifactCapability { return capability }
        let snapshot = origin.lease.snapshot
        return await FrozenPromptGitReviewContext.make(
            workspaceID: snapshot.document.workspaceID, workspaceDirectoryPath: directory.path,
            workspaceRootPaths: snapshot.document.metadata.repoPaths, tabID: origin.tab.id,
            sessionID: origin.command.identity.sessionID, bindings: origin.connection.lookupSource.worktreeBindings,
            base: "HEAD", store: origin.lease.resources.files
        ).artifactCapability
    }
}
