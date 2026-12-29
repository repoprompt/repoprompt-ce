import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore

extension AgentSessionRuntimeHost {
    /// Checks the command's own workspace before it can publish any input.
    func requireComposerWorkspace(_ claim: AgentSessionComposerSubmitClaim) async throws {
        guard scope.submissions.isCurrent(claim),
              let activation = workspaceActivation, activation.isCurrent,
              let workspaceID = activation.key.owner.workspaceID,
              let snapshot = await activation.authority.canonicalWorkspaceSnapshot(workspaceID)
        else { throw WorkspaceOpeningAvailability.documentUnavailable }
        try await WorkspaceOpeningAvailability.requireAvailable(snapshot)
        guard let current = await activation.authority.canonicalWorkspaceSnapshot(workspaceID),
              current.isInSameTabOrPlacementLineage(as: snapshot, contextID: claim.sourceSession.tabID),
              current.health.acceptsMutations,
              activation.isCurrent, workspaceActivation === activation, scope.submissions.isCurrent(claim)
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
    }

    /// Input may be captured by the originating creation command before its first save. This
    /// does not authorize startup, which still requires restored admission and its own resources.
    func captureCanonicalInput(
        session: AgentTabSession, command: AgentSessionRuntimeStore.Command?
    ) async throws -> AgentSessionProviderInputRuntime.InitialThreadInput {
        guard let command, command.writer.scope === scope, command.writer.session === session,
              let activation = workspaceActivation, activation.isCurrent, !route.isClosing
        else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        try command.requireCurrent()
        let input = try await activation.captureInput(command: command, route: route)
        try command.requireCurrent()
        guard input.workspace.isCurrent() else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        return input
    }

    /// Compose the actual link/input/start owners before adding any sessions. No required command
    /// calls a presenter; attachment later consumes the already-installed scope runtime.
    @discardableResult
    func installCanonicalLinkExecution(
        skillCatalog: AgentSkillCatalog, perfRecorder: any AgentModePerfRecording,
        diagnostics: any AgentSessionLinkCatalogEventSink
    ) throws -> AgentSessionLinkExecutionRuntime {
        guard let activation = workspaceActivation, activation.isCurrent, !route.isClosing,
              scope.sessions.isEmpty, scope.linkExecution == nil
        else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let input = scope.providerInput(skillCatalog: skillCatalog, perfRecorder: perfRecorder)
        let runtime = scope.makeLinkExecution(
            routeID: routeID,
            commands: CanonicalHostLinkExecutionCommands(
                host: self,
                scope: scope,
                route: route,
                activation: activation,
                input: input
            ),
            diagnostics: diagnostics
        )
        runtime.codexCoordinator = codexCoordinator
        runtime.perfRecorder = perfRecorder
        runtime.activeMCPToolProbe = { [tools = route.toolExecutionRuntime] in tools.hasActiveToolExecutions(runID: $0) }
        installCanonicalContinuationLauncher()
        return runtime
    }

    func makeCanonicalInputEnvironment() -> @MainActor (AgentTabSession) -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment {
        { [weak self, modelRouterSettingsStore, tools = route.toolExecutionRuntime] session in
            guard let self else {
                return .init(workspaceID: nil, resourcesAreCurrent: { false }, settings: modelRouterSettingsStore, tools: tools)
            }
            return canonicalInputEnvironment(for: session)
        }
    }

    func canonicalInputEnvironment(for session: AgentTabSession) -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment {
        .init(
            workspaceID: workspaceActivation?.key.owner.workspaceID,
            resourcesAreCurrent: { [weak self] in
                guard let self else { return false }
                return workspaceActivation?.isCurrent == true && !route.isClosing && scope.sessions[session.tabID] === session
            }, settings: modelRouterSettingsStore, tools: route.toolExecutionRuntime,
            validateResources: { [weak self] command in
                guard let self else { return false }
                do {
                    let input = try await captureCanonicalInput(session: session, command: command)
                    return await input.workspace.validate()
                } catch { return false }
            },
            captureProviderLaunchInput: { [weak self] command in
                guard let self, command.writer.session === session else {
                    throw AgentHostWorkspaceResources.Failure.authorityUnavailable
                }
                let resources = try await captureStartupResources(for: command)
                return try await resources.captureProviderLaunchInput(for: command)
            }
        )
    }
}

@MainActor
private final class CanonicalHostLinkExecutionCommands: AgentSessionLinkExecutionCommands {
    private weak var host: AgentSessionRuntimeHost?
    private weak var scope: AgentSessionRuntimeStore.Scope?
    private let route: MCPHostRouteResources
    private let activation: AgentSessionHostWorkspaceActivation
    let input: AgentSessionProviderInputRuntime
    var workspaceCaptureOrder: AgentSessionProviderInputRuntime.WorkspaceCaptureOrder {
        .beforeSkillExpansion
    }

    init(
        host: AgentSessionRuntimeHost,
        scope: AgentSessionRuntimeStore.Scope,
        route: MCPHostRouteResources,
        activation: AgentSessionHostWorkspaceActivation,
        input: AgentSessionProviderInputRuntime
    ) {
        self.host = host
        self.scope = scope
        self.route = route
        self.activation = activation
        self.input = input
    }

    func isAvailable() -> Bool {
        activation.isCurrent && !route.isClosing
    }

    func modelAvailability() -> AgentModelCatalog.AvailabilityContext? {
        activation.modelAvailability
    }

    func workspaceID(_ session: AgentTabSession) -> UUID? {
        guard scope?.sessions[session.tabID] === session, activation.isCurrent else { return nil }
        return activation.key.owner.workspaceID
    }

    func inputWorkspace(
        _ session: AgentTabSession,
        _ command: AgentSessionRuntimeStore.Command?
    ) async throws -> AgentSessionProviderInputRuntime.WorkspaceSource? {
        guard let host else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        return try await host.captureCanonicalInput(session: session, command: command).workspace
    }

    func initialThreadInput(
        _ session: AgentTabSession,
        _ command: AgentSessionRuntimeStore.Command?
    ) async throws -> AgentSessionProviderInputRuntime.InitialThreadInput? {
        guard let host else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        return try await host.captureCanonicalInput(session: session, command: command)
    }

    func modelDisplayName(_ session: AgentTabSession) -> String {
        guard let availability = activation.modelAvailability else { return session.selectedModelRaw }
        return AgentModelCatalog.displayName(
            for: session.selectedModelRaw,
            agentKind: session.selectedAgent,
            availability: availability,
            includeEffortSuffix: false
        )
    }

    func start(
        _ command: AgentSessionRuntimeStore.Command,
        _ initialMessage: String,
        _ attachments: [AgentFileAttachment],
        _ directStartOptions: AgentDirectRunStartOptions,
        _ startOutcome: AgentRunStartOutcomeRecorder?,
        _ providerSwitchPreparation: AgentProviderSwitchSendPreparation?
    ) async -> CodexAgentModeCoordinator.NativeSendOutcome? {
        guard let host else {
            startOutcome?.recordStartFailure(message: "The originating execution host is unavailable.")
            return nil
        }
        return await host.startCanonicalRequest(
            command: command,
            message: initialMessage,
            attachments: attachments,
            options: directStartOptions,
            outcome: startOutcome,
            providerSwitchPreparation: providerSwitchPreparation
        )
    }

    func managedInputEnvironment(_ session: AgentTabSession) -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment? {
        host?.canonicalInputEnvironment(for: session)
    }
}
