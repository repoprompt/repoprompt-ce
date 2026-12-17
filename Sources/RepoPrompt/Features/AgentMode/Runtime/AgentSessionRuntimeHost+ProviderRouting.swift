import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer

extension MCPHostRouteResources {
    struct HostInvocation {
        let host: AgentSessionRuntimeHost
        let command: AgentSessionRuntimeStore.Command
    }

    /// A connection's immutable writer receipt, not the presentation or a tab-only lookup,
    /// identifies the activation. A same-ID replacement cannot use the old registration.
    func canonicalHostInvocation(_ metadata: MCPRequestMetadata) -> HostInvocation? {
        guard let (host, connection) = canonicalHostConnection(metadata),
              let command = host.hostFileCommand(connection) else { return nil }
        return .init(host: host, command: command)
    }

    /// Recheck the original tool route after the domain link authorization hop.
    /// Neither a new socket for the same session nor a reused socket for a new
    /// run owns the suspended message.
    func captureOverseerMessageOrigin(
        _ invocation: ToolInvocationContext, windowRuntime: AgentSessionLinkExecutionRuntime? = nil
    ) -> (@MainActor (DomainAgentSessionLinkEndpointIdentity) -> Bool)? {
        guard invocation.toolName == MCPWindowToolName.agentSessionLink else { return nil }
        return captureOverseerOrigin(invocation, windowRuntime: windowRuntime)
    }

    func captureWorkspaceOpenOrigin(
        _ invocation: ToolInvocationContext
    ) -> (@MainActor @Sendable (DomainAgentSessionLinkEndpointIdentity) -> Bool)? {
        guard identity.kind == .independent, invocation.toolName == MCPWindowToolName.sessionAdmin,
              invocation.dispatchAuthorization?.runRoutingRegistrationID != nil else { return nil }
        return captureOverseerOrigin(invocation, windowRuntime: nil)
    }

    private func captureOverseerOrigin(
        _ invocation: ToolInvocationContext, windowRuntime: AgentSessionLinkExecutionRuntime?
    ) -> (@MainActor @Sendable (DomainAgentSessionLinkEndpointIdentity) -> Bool)? {
        guard case .network = invocation.origin, !isClosing,
              let auth = invocation.dispatchAuthorization,
              let window = auth.windowIdentity, window.windowID == identity.routeID,
              window.catalogRegistrationHandle == catalogHandle,
              let connectionID = invocation.connectionID, connectionID == auth.connectionID,
              let original = runRouteBindings.tabContextByConnectionID[connectionID],
              original.windowID == identity.routeID, invocation.metadata.windowID == identity.routeID,
              let runID = original.runID, let sessionID = original.activeAgentSessionID,
              original.savedCarrierSessionID == nil || original.savedCarrierSessionID == sessionID,
              let sender = overseerSender(original, metadata: invocation.metadata, windowRuntime: windowRuntime),
              sender.endpoint.windowID == original.windowID, sender.endpoint.workspaceID == original.workspaceID,
              sender.endpoint.tabID == original.tabID, sender.endpoint.sessionID == sessionID
        else { return nil }
        return { [weak self, weak windowRuntime] target in
            guard let self, !self.isClosing,
                  catalogHandle == window.catalogRegistrationHandle, target == sender.endpoint,
                  fileReadContextIsCurrent(original, connectionID: connectionID),
                  runRouteBindings.cleanupOwnership(for: connectionID)?.policyID == auth.runRoutingRegistrationID,
                  runRouteBindings.hasCurrentMapping(runID: runID, connectionID: connectionID, expectedTabID: target.tabID),
                  let current = overseerSender(original, metadata: invocation.metadata, windowRuntime: windowRuntime),
                  current.endpoint == sender.endpoint, current.writer == sender.writer
            else { return false }
            return ServerNetworkManager.shared.connectionLifecycleState.isLive(
                connectionID: connectionID, generation: auth.lifecycleGeneration
            )
        }
    }

    private func overseerSender(
        _ tab: MCPTabContextSnapshot, metadata: MCPRequestMetadata,
        windowRuntime: AgentSessionLinkExecutionRuntime?
    ) -> ModelEndpoint? {
        switch identity.kind {
        case .independent:
            guard let origin = canonicalHostInvocation(metadata),
                  let endpoint = origin.host.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: tab.tabID)
            else { return nil }
            return .init(endpoint: endpoint, writer: origin.command.identity)
        case .legacyWindow:
            guard let windowRuntime,
                  let endpoint = windowRuntime.agentSessionLinkObserverEndpoint(tabID: tab.tabID),
                  let command = windowRuntime.admit(endpoint: endpoint),
                  command.writer.session.runID == tab.runID,
                  tab.runAttemptIDAtBinding.map({ $0 == command.writer.session.activeRunAttemptID }) ?? true
            else { return nil }
            return .init(endpoint: endpoint, writer: command.identity)
        }
    }

    private func canonicalHostConnection(_ metadata: MCPRequestMetadata) -> (AgentSessionRuntimeHost, FileReadConnection)? {
        guard identity.kind == .independent, let connection = try? fileReadConnection(metadata: metadata),
              let original = connection.writerAtBinding,
              case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                  sessionID: original.sessionID, expectedWorkspaceID: original.workspaceID
              ), writer.identity == original,
              let host = writer.scope.executableHost, host.route === self
        else { return nil }
        return (host, connection)
    }

    func canonicalHostCatalogObserver(_ metadata: MCPRequestMetadata) -> ModelEndpoint? {
        guard let (host, connection) = canonicalHostConnection(metadata) else { return nil }
        return host.hostCatalogObserver(connection)
    }
}

extension AgentSessionRuntimeHost {
    /// Route registration contributes the original writer incarnation; workspace/tab identifiers
    /// alone are insufficient when the carrier displays another transcript.
    func hostFileCommand(_ connection: MCPHostRouteResources.FileReadConnection) -> AgentSessionRuntimeStore.Command? {
        guard let command = hostBoundRouteCommand(connection), let runID = connection.runID,
              connection.runAttemptIDAtBinding.map({ $0 == command.writer.session.activeRunAttemptID }) ?? true
        else { return nil }
        let session = command.writer.session
        if let origin = AgentSelfMCPCallOrigin.current {
            guard origin.runID == runID, origin.runAttemptID == session.activeRunAttemptID,
                  scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: session.tabID) == origin.endpoint else { return nil }
        }
        return command
    }

    /// Idle catalog discovery persists on the same registered process. This projection
    /// cannot become an invocation command or bless an already-started successor attempt.
    func hostCatalogObserver(_ connection: MCPHostRouteResources.FileReadConnection) -> MCPHostRouteResources.ModelEndpoint? {
        guard let command = hostBoundRouteCommand(connection) else { return nil }
        let session = command.writer.session
        let matchesAttempt = connection.runAttemptIDAtBinding.map { $0 == session.activeRunAttemptID } ?? true
        guard matchesAttempt || (session.activeRunAttemptID == nil && !session.runState.isActive),
              let endpoint = scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: session.tabID)
        else { return nil }
        return .init(endpoint: endpoint, writer: command.identity)
    }

    private func hostBoundRouteCommand(_ connection: MCPHostRouteResources.FileReadConnection) -> AgentSessionRuntimeStore.Command? {
        guard let sessionID = connection.lookupSource.activeAgentSessionID, let runID = connection.runID,
              let activation = workspaceActivation, activation.owns(scope: scope, route: route),
              activation.savedCarrierSessionID == connection.savedCarrierSessionID,
              route.fileReadConnectionIsCurrent(connection),
              let session = scope.sessions[connection.context.contextID], session.runID == runID,
              let command = try? scope.admit(session: session, expectedWorkspaceID: connection.context.workspaceID),
              command.identity == connection.writerAtBinding, command.identity.sessionID == sessionID,
              connection.lookupSource.worktreeBindingState.bindings == session.worktreeBindings else { return nil }
        return command
    }

    /// Policy issuance captures the originating writer and startup before the provider connects.
    /// The returned resolver may read fresh canonical bytes only for that same carrier.
    func captureProviderContext(runID: UUID, tabID: UUID?) -> MCPHostRouteResources.ProviderContextResolver? {
        guard let activation = workspaceActivation, activation.owns(scope: scope, route: route),
              let workspaceID = activation.key.owner.workspaceID
        else { return nil }
        let matches = scope.sessions.values.filter { $0.runID == runID }
        guard matches.count == 1, let session = matches.first,
              tabID.map({ $0 == session.tabID }) ?? true,
              let command = try? scope.admit(session: session, expectedWorkspaceID: workspaceID),
              let writer = AgentSessionRuntimeStore.WriterReceipt(command)
        else { return nil }

        let attemptID = session.activeRunAttemptID
        let idleStartup = attemptID == nil ? codexCoordinator.captureProviderStartupClaim(for: session) : nil
        guard attemptID != nil || idleStartup != nil else { return nil }
        let stopFence = AgentRunStartStopFence(session: session)
        let bindings = session.worktreeBindings
        let writerIdentity = command.identity
        let sessionID = writerIdentity.sessionID
        let context = DomainContextIdentity(workspaceID: workspaceID, contextID: session.tabID)
        let routeID = route.identity.routeID
        let isCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak activation, weak session] in
            guard let self, let activation, let session else { return false }
            return !Task.isCancelled && activation.owns(scope: scope, route: route)
                && writer.disposition(for: session) == .current && stopFence.permitsStart(of: session)
                && session.runID == runID && session.activeRunAttemptID == attemptID
                && (idleStartup?() ?? true) && session.worktreeBindings == bindings
        }
        guard isCurrent() else { return nil }

        return { [weak activation] in
            guard isCurrent(), let activation,
                  let workspace = await activation.authority.canonicalWorkspaceSnapshot(workspaceID),
                  workspace.health != .removed, isCurrent()
            else { return nil }
            guard let tab = activation.executionTab(in: workspace, workspaceID: workspaceID, tabID: context.contextID, sessionID: sessionID),
                  isCurrent() else { return nil }
            let revision = workspace.contexts.first(where: { $0.metadata.identity == context })?.revisions.workingRevision
                ?? workspace.revisions.workingRevision
            var snapshot = MCPTabContextSnapshot(
                tabID: tab.id, windowID: routeID, workspaceID: workspaceID, promptText: tab.promptText,
                selection: tab.selection, selectionRevision: revision,
                selectedMetaPromptIDs: tab.selectedMetaPromptIDs,
                selectedContextBuilderPromptIDs: tab.contextBuilder.selectedContextBuilderPromptIDs,
                tabName: tab.name, runID: runID, activeAgentSessionID: sessionID,
                worktreeBindings: bindings, explicitlyBound: false
            )
            snapshot.savedCarrierSessionID = activation.savedCarrierSessionID
            snapshot.runAttemptIDAtBinding = attemptID
            snapshot.modelWriterAtBinding = .captured(writerIdentity)
            return .init(snapshot: snapshot, isCurrent: isCurrent, validateCarrier: { [weak activation] in
                guard isCurrent(), let latest = await activation?.authority.canonicalWorkspaceSnapshot(workspaceID),
                      latest.health != .removed else { return false }
                return activation?.executionTab(in: latest, workspaceID: workspaceID, tabID: context.contextID, sessionID: sessionID) != nil && isCurrent()
            })
        }
    }
}
