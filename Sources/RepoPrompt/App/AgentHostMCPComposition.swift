import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptMCPToolOutput
import RepoPromptSettingsCore

private extension MCPIndependentHostCapabilities.HostAgentManageOperation {
    @MainActor
    static func prepared(_ args: [String: Value]) async throws -> Self {
        guard let raw = AgentMCPToolHelpers.normalizedString(args["op"]),
              let operation = Self(rawValue: raw.lowercased())
        else {
            throw MCPError.invalidRequest("This independent Agent route requires agent_manage op list_agents or list_workflows")
        }
        if operation == .listWorkflows { try await AgentWorkflowReference.prepareCatalog() }
        return operation
    }
}

extension AgentSessionRuntimeHost {
    /// Install the route's catalog independently of session startup. An activation contributes
    /// its exact root lease; two activations sharing a route can reuse the same catalog, never
    /// each other's lease or run adapter.
    func registerHostCatalog(service: MCPService) async throws {
        // An independent host can start before global registration. Recheck its lease after the wait.
        await MCPCanonicalToolSchemaCache.prepareForUse()
        try Task.checkCancellation()
        guard let activation = workspaceActivation, activation.owns(scope: scope, route: route),
              let workspaceID = activation.key.owner.workspaceID, activation.workspaceLease?.rootsAreCurrent == true
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        try await route.registerHostCapabilities(service: service, workspaceID: workspaceID)
        guard activation.owns(scope: scope, route: route), !Task.isCancelled else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
    }
}

extension MCPHostRouteResources {
    func registerHostCapabilities(service: MCPService, workspaceID: UUID) async throws {
        guard identity.kind == .independent,
              await ensureRegistered(workspaceID: workspaceID, contextID: nil, revision: 0) != nil
        else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        if usesHostCapabilities, await hasActiveCatalog() {
            guard hasHostTransport(service) else { throw RegistrationFailure.differentCatalog }
            return
        }
        let history = MCPHistoryToolProvider(workspaceLocations: historyWorkspaceLocations)
        let fileTools = MCPIndependentHostCapabilities.fileTools
        let binder = makeToolBinder(
            service: service,
            validateInvocation: { invocation, routeID, owner in
                await ServerNetworkManager.shared.validateToolInvocationContext(
                    invocation, expectedWindowID: routeID, expectedServerViewModelIdentity: owner
                )
            }, independentFileReads: fileTools, independentHostTools: MCPIndependentHostCapabilities.hostTools,
            captureIndependentOrigin: { [weak self] invocation in
                guard let origin = self?.canonicalHostInvocation(invocation.metadata) else { return nil }
                let session = origin.command.writer.session
                guard let endpoint = origin.host.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: session.tabID),
                      let runID = session.runID, let attemptID = session.activeRunAttemptID else { return nil }
                return .init(
                    endpoint: endpoint, runID: runID, runAttemptID: attemptID,
                    wakeAdmission: invocation.toolName == MCPWindowToolName.selfConfigureWake ? .init(session: session) : nil
                )
            }, captureIndependentWaitInput: { endpoint in
                AgentSessionLinkRuntimeBridge.shared.captureWaitInput(for: endpoint)
            }, windowExecution: { _, _, _, _ in throw MCPError.invalidRequest("This Agent route has no presenter") }
        )
        let worktrees = MCPWorktreeToolProvider(runtime: binder, canonicalCommand: { [weak self] invocation in
            self?.canonicalHostInvocation(invocation.metadata)?.command
        })
        let definitions = try MCPAppToolGroup.orderedToolNames.map { name in
            guard let definition = MCPDomainCanonicalToolDefinitions.definition(named: name) else {
                throw MCPAppToolCatalogMaterializationError.missingCanonicalTools([name])
            }
            return definition
        }
        let bindings = definitions.map { definition in
            MCPDomainToolBinding(definition: definition) { [weak self] args in
                let name = definition.name
                func refuseSupersededOrigin() async throws -> Value {
                    guard name == MCPWindowToolName.fileActions else { throw MCPFileToolAuthorityFailure.superseded }
                    // Preserve the same pre-effect receipt when the route disappears before host dispatch.
                    return try await MCPFileActionExecution.reply(args: args) { _, _, _, _, _, _ in
                        throw MCPFileToolAuthorityFailure.superseded
                    }
                }
                guard let self else { return try await refuseSupersededOrigin() }
                let invocation = try MCPInvocationContextBridge.require(toolName: name, expectedWindowID: identity.routeID)
                if let discovery = await discoveryRun(invocation.metadata) {
                    return try await discovery.execute(name: name, args: args, invocation: invocation)
                }
                if name == MCPWindowToolName.history { return try await history.execute(args: args) }
                guard let origin = await canonicalHostInvocation(invocation.metadata) else { return try await refuseSupersededOrigin() }
                let host = origin.host
                if fileTools.contains(name) {
                    guard let lease = await host.workspaceActivation?.catalogFileLease else { throw MCPFileToolAuthorityFailure.unavailable }
                    guard let binding = await host.makeHostFileReadResources(lease).binding(named: name, route: self) else {
                        throw MCPFileToolAuthorityFailure.unavailable
                    }
                    return try await binding(args)
                }
                guard let tool = MCPIndependentHostCapabilities.HostTool(rawValue: name) else {
                    throw MCPError.invalidRequest("Tool \(name) is not available through this independent Agent route")
                }
                switch tool {
                case .manageSelection:
                    return try await host.executeHostSelection(args: args, invocation: invocation)
                case .contextBuilder:
                    return try await host.executeHostContextBuilder(args, invocation: invocation)
                case .askOracle, .oracleChatLog:
                    return try await host.executeHostOracle(name: name, args: args, invocation: invocation)
                case .git:
                    return try await host.executeHostGit(args, invocation: invocation)
                case .fileActions:
                    return try await host.executeHostFileActions(args, invocation: invocation)
                case .applyEdits:
                    return try await host.executeHostApplyEdits(args, invocation: invocation)
                case .askUser:
                    return try await host.executeHostAskUser(args, invocation: invocation)
                case .agentSelf:
                    return try await host.executeHostSelf(args, invocation: invocation)
                case .selfNoop:
                    return await host.executeHostSelfNoop(args, invocation: invocation)
                case .selfConfigureWake:
                    return try await host.executeHostSelfConfigureWake(args, invocation: invocation)
                case .setStatus:
                    return try await host.executeHostSetStatus(args, invocation: invocation)
                case .agentSessionLink:
                    return try await host.executeHostSessionLink(args, invocation: invocation)
                case .becomeOverseer:
                    return try await host.executeHostBecomeOverseer(args, invocation: invocation)
                case .agentManage:
                    return try await host.executeHostAgentManage(args, invocation: invocation)
                case .agentRun:
                    return try await AgentRunHostAdmission(host: host, invocation: invocation).executeAgentRun(args)
                case .manageWorktree:
                    return try await Value(worktrees.executeManageWorktree(args: args, invocationContext: invocation))
                case .sessionAdmin:
                    return try await host.executeHostSessionAdmin(args, invocation: invocation)
                }
            }
        }
        let interactions = DomainLongRunningInteractionAdapter(
            isAvailable: { [weak self] request in
                guard let invocation = try? MCPInvocationContextBridge.require(toolName: MCPWindowToolName.askUser),
                      let connectionID = invocation.connectionID, request.clientID == connectionID else { return false }
                return await self?.hostQuestionOwner(invocation.metadata) != nil
            }, resolveDefaultTimeoutSeconds: { [weak self] request in
                let invocation = try MCPInvocationContextBridge.require(toolName: MCPWindowToolName.askUser)
                guard let connectionID = invocation.connectionID, request.clientID == connectionID,
                      let host = await self?.hostQuestionOwner(invocation.metadata)
                else {
                    throw MCPError.invalidParams("The originating Agent question owner is unavailable")
                }
                if let timeout = await (self?.discoveryRun(invocation.metadata) as? AppHostContextBuilderRun)?.authority.configuration.runBehavior.questionTimeoutSeconds {
                    return timeout
                }
                return await host.hostQuestionTimeout()
            }, cancel: { requestID in
                await MCPAskUserPresentationCoordinator.shared.cancel(requestID: requestID)
            }
        )
        do {
            _ = try await registerCatalog(MCPAppToolCatalogRegistration(
                windowID: identity.routeID, routeToolSupport: MCPIndependentHostCapabilities.independentRouteToolSupport, providers: [], sharedBindings: bindings, runtime: binder,
                hostInteractionAdapter: interactions, hostTransport: service, hostModelEndpoint: { [weak self] metadata in
                    self?.canonicalHostCatalogObserver(metadata)
                }
            ))
        } catch RegistrationFailure.differentCatalog {
            guard usesHostCapabilities, await hasActiveCatalog(), hasHostTransport(service) else {
                throw RegistrationFailure.differentCatalog
            }
        }
    }

    private func hostQuestionOwner(_ metadata: MCPRequestMetadata) async -> AgentSessionRuntimeHost? {
        if let discovery = discoveryRun(metadata) as? AppHostContextBuilderRun {
            return discovery.toolSupport.supports(toolName: MCPWindowToolName.askUser) ? discovery.host : nil
        }
        guard let origin = canonicalHostInvocation(metadata),
              await origin.host.hostInteractionCommand(metadata) != nil else { return nil }
        return origin.host
    }
}

extension AgentSessionRuntimeHost {
    /// Preserve managed-lane forwarding without carrying child-only arguments or picking a window.
    func forwardHostAgentRunSteer(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        try Task.checkCancellation()
        try AgentRunMCPToolService.requireOversightSteerArguments(args)
        guard ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.agentSessionLink) else {
            throw MCPError.invalidParams("Oversight steering is disabled. Enable agent_session_link in tool settings, then use its steer operation under a Manage link.")
        }
        var forwarded: [String: Value] = [
            "op": .string("steer"),
            "idempotency_key": args["idempotency_key"] ?? .string(UUID().uuidString)
        ]
        forwarded["session_id"] = args["session_id"]
        forwarded["message"] = args["message"]
        return try await executeHostSessionLink(forwarded, invocation: invocation)
    }

    func executeHostAgentManage(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        let operation = try await MCPIndependentHostCapabilities.HostAgentManageOperation.prepared(args)
        guard let command = await hostInteractionCommand(invocation.metadata) else { throw MCPFileToolAuthorityFailure.superseded }
        switch operation {
        case .listWorkflows:
            guard args["roles_only"] == nil else { throw MCPError.invalidParams("roles_only applies to list_agents.") }
            return AgentManageMCPToolService.listWorkflows(
                AgentWorkflowStore.shared.allWorkflows, routeToolSupport: effectiveWorkflowRouteToolSupport,
                sessionPolicy: command.writer.session.workflowSessionPolicy,
                disabledToolNames: ToolAvailabilityStore.shared.effectiveDisabledTools
            )
        case .listAgents:
            return try await listHostAgents(args, invocation: invocation, command: command)
        }
    }

    private func listHostAgents(
        _ args: [String: Value],
        invocation: ToolInvocationContext,
        command: AgentSessionRuntimeStore.Command
    ) async throws -> Value {
        let rolesOnly: Bool
        if let value = args["roles_only"] {
            guard let parsed = AgentMCPToolHelpers.parseBool(value) else { throw MCPError.invalidParams("roles_only must be a boolean value.") }
            rolesOnly = parsed
        } else { rolesOnly = false }
        guard let activation = workspaceActivation,
              let availability = activation.modelAvailability else { throw MCPFileToolAuthorityFailure.superseded }
        let captured = try await captureStartupResources(for: command)
        let workspaceID = command.identity.workspaceID
        let root = try captured.workspace.resolve(bindings: command.writer.session.worktreeBindings)
        let reply = try await AgentManageMCPToolService.listAgents(
            availability: availability, workspaceID: workspaceID, openCodeWorkspacePath: root,
            rolesOnly: rolesOnly, restrictedDiscovery: modelRouterSettingsStore.effectiveAgentModelsProfile(workspaceID: workspaceID).restrictMCPAgentDiscoveryToRoleLabels
        )
        guard await captured.validate(), await hostInteractionCommand(invocation.metadata)?.identity == command.identity else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        return reply
    }

    func hostQuestionTimeout() -> TimeInterval {
        modelRouterSettingsStore.contextBuilderBehaviorSettings().questionTimeoutSeconds
    }
}

extension AgentSessionRuntimeHost {
    func hostInteractionCommand(_ metadata: MCPRequestMetadata) async -> AgentSessionRuntimeStore.Command? {
        if let discovery = route.discoveryRun(metadata) as? AppHostContextBuilderRun, discovery.host === self, discovery.toolSupport.supports(toolName: MCPWindowToolName.askUser),
           await (try? discovery.origin.requireCurrent()) != nil { return discovery.origin.command }
        guard let connectionID = metadata.connectionID,
              let connection = try? route.fileReadConnection(metadata: metadata),
              let original = hostFileCommand(connection),
              await ServerNetworkManager.shared.runPurpose(for: connectionID) == .agentModeRun,
              hostFileCommand(connection)?.identity == original.identity else { return nil }
        return original
    }

    func executeHostSelfNoop(_ args: [String: Value], invocation: ToolInvocationContext) async -> Value {
        if let origin = AgentSelfMCPCallOrigin.current, let links = scope.linkExecution {
            links.enterSelfNoopBody(origin: origin, invocationID: invocation.invocationID, argumentsAreEmpty: args.isEmpty)
            let endpoint = await hostObserverEndpoint(invocation.metadata)
            links.acceptSelfNoopBody(origin: origin, endpoint: endpoint, invocationID: invocation.invocationID)
        }
        return AgentSelfNoopTool.acknowledgement
    }

    func executeHostSelfConfigureWake(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        try await AgentSelfMCPToolService.configureWake(
            args: args,
            captureCallOrigin: { AgentSelfMCPCallOrigin.current },
            captureRequestMetadata: { invocation.metadata },
            resolveWakeRoute: { [weak self] metadata, origin in
                guard let self, !route.isClosing, let links = scope.linkExecution,
                      let connectionID = metadata.connectionID,
                      let token = await ServerNetworkManager.shared.authoritativeRunCatalogRouteToken(
                          runID: origin.runID, windowID: origin.endpoint.windowID, tabID: origin.endpoint.tabID
                      ), token.connectionID == connectionID, token.observerEndpoint == origin.endpoint,
                      routeID == origin.endpoint.windowID,
                      workspaceActivation?.isCurrent == true
                else { return nil }
                return .init { [weak self] patch, settings, outbound in
                    await links.agentSelfConfigureWake(
                        patch: patch, origin: origin, settings: settings, outbound: outbound
                    ) { [weak self] in
                        guard let self else { return false }
                        return !route.isClosing && workspaceActivation?.isCurrent == true
                            && route.runRouteBindings.hasCurrentCatalogRouteToken(token, expectedTabID: origin.endpoint.tabID)
                    }
                }
            },
            authority: AgentSessionLinkRuntimeBridge.sharedLinkAuthority
        )
    }

    func executeHostSetStatus(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        guard let connectionID = invocation.metadata.connectionID,
              await ServerNetworkManager.shared.runPurpose(for: connectionID) == .agentModeRun,
              let connection = try? route.fileReadConnection(metadata: invocation.metadata),
              let command = hostFileCommand(connection),
              let activation = workspaceActivation
        else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        let session = command.writer.session
        if session.subscriptionAccountBinding.blocksProviderOperations {
            throw MCPError.invalidParams(AgentSessionSubscriptionBinding.notRunnableMessage)
        }
        let rawName = args["session_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedName: String? = if let rawName, !rawName.isEmpty {
            AgentSession.validatedName(rawName)
        } else {
            nil
        }
        let tabID = session.tabID
        let validatesOrigin: @MainActor @Sendable () async -> Bool = { [weak self] in
            guard let self,
                  await ServerNetworkManager.shared.validateToolInvocationContext(
                      invocation, expectedWindowID: routeID, expectedServerViewModelIdentity: ObjectIdentifier(route)
                  )
            else { return false }
            return !Task.isCancelled && hostFileCommand(connection)?.identity == command.identity
                && command.isCurrent && workspaceActivation === activation
                && activation.owns(scope: scope, route: route)
        }
        guard await validatesOrigin() else {
            throw MCPFileToolAuthorityFailure.superseded
        }

        var appliedName: String?
        if let requestedName {
            let outcome = try await activation.commitHostTabNameIfDefault(
                requestedName,
                command: command,
                connectionID: connectionID,
                validatesOrigin: validatesOrigin
            )
            switch outcome {
            case .unchanged:
                break
            case let .applied(snapshot, name):
                appliedName = name
                if let snapshot {
                    WindowStatesManager.shared.sessionLinkHost.publishCanonicalOversightMetadata([snapshot])
                } else if let endpoint = scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: tabID) {
                    AgentSessionLinkRuntimeBridge.shared.noteCanonicalOversightTitlesChanged([endpoint])
                }
                // A committed rename survives a rebind. Do not enqueue side effects on a successor.
                guard command.isCurrent, workspaceActivation === activation,
                      activation.owns(scope: scope, route: route),
                      hostFileCommand(connection)?.identity == command.identity
                else { throw MCPFileToolAuthorityFailure.superseded }
                session.isDirty = true
                scope.persistence.scheduleSave(for: tabID)
                scope.mcp.handleObservedMCPStateChange(for: session)
                codexCoordinator.scheduleCodexThreadNameSyncIfPossible(
                    for: session,
                    name: name,
                    explicitThreadID: session.codexConversationID,
                    source: "executeHostSetStatus"
                )
            }
        }

        var result: [String: Value] = [
            "ok": .bool(true),
            "context_id": .string(tabID.uuidString),
            "session_name_applied": .bool(appliedName != nil)
        ]
        if let appliedName {
            result["session_name"] = .string(appliedName)
        }
        return .object(result)
    }

    func executeHostSelf(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        try await AgentSelfMCPToolService.execute(
            args: args, isEnabled: { ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.agentSelf) }
        ) {
            guard let origin = AgentSelfMCPCallOrigin.current,
                  let endpoint = await hostObserverEndpoint(invocation.metadata), endpoint == origin.endpoint,
                  endpoint.hasResolvedPersistentBinding, let links = scope.linkExecution
            else { throw AgentSelfMCPToolService.unavailableError }
            return .init(
                read: { links.agentSelfContextSnapshot(endpoint: endpoint, origin: origin) },
                compact: { await links.agentSelfCompactMCPAdmission(endpoint: endpoint, origin: origin, note: $0, idempotencyKey: $1) }
            )
        }
    }

    func executeHostAskUser(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        guard let command = await hostInteractionCommand(invocation.metadata), let interactions = scope.installedInteractions else {
            throw MCPError.invalidParams("The originating Agent question owner is unavailable")
        }
        let parsed = try MCPAskUserToolProvider.parseAskUserInteraction(
            args: args, defaultTimeout: DomainInteractionPresentationContext.deadline?.originalTimeoutSeconds ?? hostQuestionTimeout()
        )
        let result = try await MCPAskUserToolProvider.withAgentQuestionPresentation(
            requestID: DomainInteractionPresentationContext.requestID
        ) { [weak self] in
            guard let self, await hostInteractionCommand(invocation.metadata)?.identity == command.identity,
                  await ServerNetworkManager.shared.validateToolInvocationContext(
                      invocation, expectedWindowID: routeID, expectedServerViewModelIdentity: ObjectIdentifier(route)
                  ) else { throw MCPFileToolAuthorityFailure.superseded }
            return try await interactions.askUser(command: command, interaction: parsed.interaction)
        }
        return MCPAskUserToolProvider.askUserResponseValue(result, includeLegacyResponse: parsed.includeLegacyResponse)
    }

    func executeHostSessionAdmin(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        let bridge = AgentSessionLinkRuntimeBridge.shared
        return try await SessionAdminMCPToolService(
            captureRequestMetadata: { invocation.metadata },
            requireTargetWindow: { throw SessionAdminMCPToolService.unavailableError },
            resolveObserverEndpoint: { _, _ in nil }, scopes: { bridge.delegationScopes },
            administration: { bridge.sessionAdministrationFrontDoor },
            openWorkspace: { [self] selector, endpoint, _, metadata in
                guard let opener = workspaceOpener(invocation) else { return OverseerWorkspaceOpen.ineligible }
                return try await opener.execute(selector: selector, endpoint: endpoint, metadata: metadata)
            },
            resolveCanonicalObserverEndpoint: { [weak self] in await self?.hostObserverEndpoint($0) }
        ).execute(args: args)
    }

    private func workspaceOpener(_ invocation: ToolInvocationContext) -> OverseerWorkspaceOpen? {
        guard let ownsOrigin = route.captureWorkspaceOpenOrigin(invocation),
              let origin = route.canonicalHostInvocation(invocation.metadata), origin.host === self,
              let activation = workspaceActivation, let attempt = origin.command.writer.session.activeRunAttemptID
        else { return nil }
        let session = origin.command.writer.session
        let stopGeneration = session.stopState.cancellationGeneration
        let attachment = scope.presentation.admissionAttachment(for: session)
        let window = attachment.flatMap { attachment in
            WindowStatesManager.shared.allWindows.first {
                !$0.isClosing && $0.nsWindow != nil && $0.agentModeViewModel.presentsRuntimeScope(scope)
                    && $0.agentModeViewModel.runPresentationAttachments[ObjectIdentifier(session)] == attachment
            }
        }
        return OverseerWorkspaceOpen(
            route: route, window: window, client: activation.authority,
            callerIsCurrent: { [self] endpoint in
                !scope.isRetiring && route.hasCurrentModelCatalogRoute && ownsOrigin(endpoint)
                    && scope.sessions[endpoint.tabID] === session && scope.executableHost === self
                    && session.activeRunAttemptID == attempt && session.runState.isActive
                    && session.stopState.cancellationGeneration == stopGeneration
                    && !session.stopState.isStopping(binding: session.persistentSessionBindingIdentity)
            },
            presentationIsCurrent: { [self] in
                guard let window, let attachment else { return false }
                return window.agentModeViewModel.presentsRuntimeScope(scope)
                    && window.agentModeViewModel.runPresentationAttachments[ObjectIdentifier(session)] == attachment
                    && scope.presentation.admissionAttachment(for: session) == attachment
            }
        )
    }

    private func hostObserverEndpoint(_ metadata: MCPRequestMetadata) async -> DomainAgentSessionLinkEndpointIdentity? {
        guard let command = await hostInteractionCommand(metadata) else { return nil }
        return scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: command.writer.session.tabID)
    }

    func executeHostBecomeOverseer(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        try await BecomeOverseerMCPToolService(
            captureRequestMetadata: { invocation.metadata },
            resolveObserverEndpoint: { [weak self] in await self?.hostObserverEndpoint($0) }
        ).execute(args: args)
    }

    func executeHostSessionLink(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        let resolve: (MCPRequestMetadata) async -> DomainAgentSessionLinkEndpointIdentity? = { [weak self] in await self?.hostObserverEndpoint($0) }
        return try await AgentSessionLinkMCPToolService(
            toolName: MCPWindowToolName.agentSessionLink, captureRequestMetadata: { invocation.metadata },
            requireTargetWindow: { throw MCPError.invalidRequest("This Agent route has no presenter") },
            resolveObserverEndpoint: { _, _ in nil }, withHeartbeat: { connectionID, tool, stage, message, operation in
                try await MCPToolHeartbeat.runProgress(
                    connectionID: connectionID, tool: tool, stage: stage, message: message,
                    invocation: invocation, operation: operation
                )
            }, resolveCanonicalObserverEndpoint: resolve, resolveModelObserverEndpoint: resolve,
            captureMessageOrigin: { [route] in route.captureOverseerMessageOrigin(invocation) }
        ).execute(args: args)
    }
}
