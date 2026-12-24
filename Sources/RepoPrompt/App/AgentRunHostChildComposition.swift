import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// App wiring only. This creates a child route and empty scope; publishing a carrier and
/// admitting a provider still belong to the exact workspace and session transactions.
@MainActor
enum AgentRunHostChildComposition {
    static func compose(
        from parent: AgentRunHostAdmission, childSessionID: UUID,
        displayName: @escaping @MainActor (UUID) -> String
    ) async throws -> AgentSessionRuntimeHost {
        guard parent.rootLease.fileAccess.permitsWorkspaceFiles else {
            throw MCPFileToolAuthorityFailure.unavailable
        }
        let workspace = try await parent.canonicalWorkspace()
        guard !workspace.isSystemWorkspace, !AppLaunchConfiguration.current.suppressesAgentSessionPersistence,
              parent.sourceIsCurrent,
              let routeResources = parent.host.route.makeChildExecutionRoute(),
              let execution = routeResources.owner.acquire(.execution)
        else { throw MCPFileToolAuthorityFailure.unavailable }
        let route = routeResources.owner.route
        let source = parent.host
        let settings = source.modelRouterSettingsStore
        let diagnostics = AppAgentSessionLinkCatalogEventSink()
        let perf = AppAgentModePerfRecorder()
        let paths = AgentSessionRuntimeHost.makeSessionWorkspaceProviders {
            StandardizedPath.canonicalWorkspaceRootPaths(workspace.repoPaths).first
        }
        let child = AgentSessionRuntimeHost(
            route: route, executionRouteLease: execution, workspacePath: paths.sessionWorkspacePath,
            runtimeWorkspacePaths: paths.codexRuntimeWorkspacePaths,
            connectionPolicyInstaller: AgentSessionRuntimeHost.defaultConnectionPolicyInstaller,
            modelRouterSettingsStore: settings, catalogDiagnosticsSink: diagnostics, perfRecorder: perf,
            providerResources: source.providerResources, claudeControllerFactory: source.claudeControllerFactory
        )
        await routeResources.owner.requestTerminalDisposal()
        do {
            try await parent.requireCurrent()
            let activation = try await parent.activation.makeChildActivation(routeID: child.routeID, workspace: workspace, childSessionID: childSessionID)
            let storage = AgentSessionStorageInputs(
                workspaceID: workspace.id, workspaceWithID: { $0 == workspace.id ? workspace : nil },
                displayName: { displayName($0) }, isSuppressed: { AppLaunchConfiguration.current.suppressesAgentSessionPersistence },
                attachmentWorkspaceDirectory: { FileManager.default.temporaryDirectory }
            )
            let canonical = AgentSessionPersistenceRuntime.CanonicalStorage(workspaceID: workspace.id) { id in
                guard let snapshot = await activation.authority.canonicalWorkspaceSnapshot(id),
                      snapshot.document.workspaceID == id, snapshot.health != .removed else { return nil }
                return try? await WorkspaceFileDecodeCache.shared.documentPreparation.sessionWorkspace(from: snapshot.document)
            }
            let persistence = storage.persistenceComposition(scope: child.scope, canonicalStorage: canonical)
            persistence.canonicalDisplayName = { workspace, tabID in
                guard let workspace = workspace as? WorkspaceModel else { return nil }
                let tab = workspace.composeTabs.first { $0.id == tabID }
                    ?? workspace.stashedTabs.first { $0.tab.id == tabID }?.tab
                return tab.map { AgentSessionRestoreSupport.normalizedSessionTitle($0.name) }
            }
            child.scope.persistence.composition = persistence
            do {
                try await child.installWorkspaceActivation(
                    activation, attachmentWorkspaceDirectory: FileManager.default.temporaryDirectory,
                    suppressesAttachmentPersistence: false
                )
            } catch {
                await activation.release()
                throw error
            }
            try await parent.requireCurrent()
            try await activation.retainHostFileResources(rootIDs: parent.rootLease.roots.map(\.id))
            try child.installHostRunExecution(
                sessionTitle: { [weak activation, weak child] session in
                    if let activation,
                       let endpoint = child?.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: session.tabID),
                       let title = activation.executionSessionTitle(for: endpoint)
                    {
                        return title
                    }
                    return displayName(session.tabID)
                }, settings: settings, perf: perf, diagnostics: diagnostics
            )
            try await child.registerHostCatalog(service: routeResources.transport)
            try await parent.requireCurrent()
            child.scope.retainExecutableHost()
            return child
        } catch {
            child.beginRetirement().startIfNeeded()
            throw error
        }
    }
}

extension AgentHostSessionCreation {
    private final class CarrierTitle {
        var value = "Agent Session"
    }

    static func publish(
        from source: AgentRunHostAdmission, name: String? = nil, bindingEmptyTabID: UUID? = nil
    ) async throws -> AgentHostSessionCreation {
        try source.requireSpawnSource()
        let allocation = AgentSessionCreationClaim(workspaceID: source.workspaceID)
        let title = CarrierTitle()
        let host = try await AgentRunHostChildComposition.compose(from: source, childSessionID: allocation.sessionID) { _ in title.value }
        do {
            return try await publish(
                on: host, allocation: allocation, kind: .child(parentID: source.source.identity.sessionID),
                name: name, bindingEmptyTabID: bindingEmptyTabID, connectionID: source.connection.connectionID,
                validateSource: { await (try? source.canonicalSnapshot()) != nil },
                sourceIsCurrent: { source.sourceIsCurrent }, provesSource: source.provesCanonicalCarrier(in:),
                didPublishTab: { title.value = $0.name }
            )
        } catch let failure as PublicationFailure {
            let detail = AgentSessionLaneAdmissionFailure(result: failure.result)
            throw MCPError.invalidParams("The workspace could not record the child session (\(detail?.category ?? "workspace_changed")). No provider was started.")
        }
    }

    func prepareWorktree(
        _ request: AgentMCPStartWorktreeCoordinator.Request, from source: AgentRunHostAdmission,
        expiry: AgentRunStartExpiry? = nil
    ) async throws -> String? {
        try await AgentRunHostStartTransaction.prepareWorktree(
            request, for: .newSession, from: source, host: host, command: command, stopFence: stopFence, expiry: expiry,
            requireTarget: {
                try self.requireProvisionalPlacement()
            }
        )
    }
}

extension AgentRunHostStartTransaction {
    /// The child, whether fresh or restored, receives inherited roots only from this source.
    static func prepareWorktree(
        _ request: AgentMCPStartWorktreeCoordinator.Request,
        for target: AgentMCPStartWorktreeCoordinator.Request.Target, from source: AgentRunHostAdmission,
        host: AgentSessionRuntimeHost, command: AgentSessionRuntimeStore.Command, stopFence: AgentRunStartStopFence,
        expiry: AgentRunStartExpiry? = nil,
        validatesCarrier: @escaping @MainActor (DomainWorkspaceSnapshot) -> Bool = { _ in true },
        proposedParentID: UUID? = nil,
        requireTarget: @escaping @MainActor () throws -> Void
    ) async throws -> String? {
        let workspace = try await source.canonicalWorkspace()
        func canonicalPaths(_ paths: [String]) -> Set<String> {
            Set(paths.compactMap { StandardizedPath.canonicalWorkspaceRootPath($0) })
        }
        // Each independently restored target owns a different file store. Match canonical
        // paths, not store-local IDs; both exact leases must still survive every await.
        guard let activation = host.workspaceActivation, let lease = activation.catalogFileLease,
              source.workspaceID == command.identity.workspaceID,
              canonicalPaths(lease.roots.map(\.fullPath)) == canonicalPaths(source.rootLease.roots.map(\.fullPath))
        else { throw MCPFileToolAuthorityFailure.superseded }
        let writer = command.writer
        let session = writer.session
        let fallbackPath = StandardizedPath.canonicalWorkspaceRootPaths(
            workspace.isSystemWorkspace ? [] : workspace.repoPaths
        ).first
        func requireCurrent() async throws {
            try expiry?.throwIfExpired()
            let snapshot = try await source.canonicalSnapshot()
            try command.requireCurrent()
            try requireTarget()
            guard stopFence.permitsStart(of: session),
                  source.sourceIsCurrent, lease.rootsAreCurrent, host.workspaceActivation === activation,
                  activation.owns(scope: host.scope, route: host.route),
                  snapshot.document.metadata.canonicalLoadableRepoPaths
                  == StandardizedPath.canonicalWorkspaceRootPaths(workspace.isSystemWorkspace ? [] : workspace.repoPaths),
                  activation.executionTab(in: snapshot, command: command) != nil, validatesCarrier(snapshot)
            else { throw MCPFileToolAuthorityFailure.superseded }
        }
        try await requireCurrent()
        if request.inheritsParentWorktreeBindings(for: target) {
            let inherited = source.connection.lookupSource.worktreeBindings
            guard (session.parentSessionID ?? proposedParentID) == source.source.identity.sessionID else {
                throw MCPError.invalidParams("agent_run.start could not confirm the routed parent for worktree inheritance.")
            }
            if session.worktreeBindings.isEmpty {
                _ = try await host.scope.worktrees.transition(
                    inherited, command: command, intent: .initialSend, revalidateAuthority: requireCurrent
                )
            } else if session.worktreeBindings != inherited {
                throw MCPError.invalidParams("agent_run.start child worktree bindings conflict with the routed source.")
            }
        }
        let coordinator = AgentMCPStartWorktreeCoordinator(
            operationName: "agent_run.start", vcsService: .shared, gitTargetResolver: .init(),
            startupPhaseEventSink: AppWorktreeStartupPhaseEventSink()
        )
        try await coordinator.prepare(request: request, authority: .init(
            sessionID: command.identity.sessionID, files: lease.resources.files,
            requireCurrent: requireCurrent, roots: { (fallbackPath, lease.roots) }, primaryRoot: { fallbackPath },
            bindings: { session.worktreeBindings }, transition: { bindings, context, hints in
                _ = try await host.scope.worktrees.transition(
                    bindings, command: command, intent: .initialSend, startupContext: context,
                    initializationHintsByBindingID: hints, revalidateAuthority: requireCurrent
                )
            },
            // Canonical transitions publish the root projection with the binding. If those
            // exact roots did not survive, refuse rather than installing an unfenced fallback.
            materialize: { _ in false }
        ))
        try await requireCurrent()
        return try AgentWorktreeRuntimeWorkspaceResolver.effectiveWorkspacePath(
            bindings: session.worktreeBindings, fallbackWorkspacePath: fallbackPath
        )
    }
}
