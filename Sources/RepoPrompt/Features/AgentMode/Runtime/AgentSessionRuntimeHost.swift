import Combine
import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared

/// The executable composition owns the live scope and provider coordinators. Presentation
/// consumes these same objects; it cannot create a second writer or provider lifecycle.
@MainActor
final class AgentSessionRuntimeHost: AgentSessionExecutableHost {
    enum RunRoutingCleanup: ClaudeControllerRoutingCleanupToken {
        case registered([MCPRunRoutingCleanupReceipt])
        /// Compatibility adapter only; an independent host may never construct this fallback.
        case legacyWindow(runID: UUID)
    }

    typealias RunRoutingCleaner = (_ cleanup: RunRoutingCleanup, _ routeID: Int, _ reason: String) async -> Void
    typealias RunToolCanceller = (_ runID: UUID, _ reason: String?) -> Int
    typealias CodexAgentRunWaitDrain = @MainActor (
        _ runID: UUID, _ runAttemptID: UUID?, _ source: String, _ steeringMessage: String?
    ) async -> Bool
    nonisolated static let childAgentRunWaitDrainTimeoutSeconds: TimeInterval = 2.0

    let route: MCPHostRouteResources
    private let releaseExecutionRoute: (@MainActor () async -> Void)?
    var routeID: Int {
        route.identity.routeID
    }

    let runRoutingCleaner: RunRoutingCleaner
    let runToolCanceller: RunToolCanceller
    let scope = AgentSessionRuntimeStore.shared.makeScope()
    let codexCoordinator: CodexAgentModeCoordinator
    let claudeCoordinator: ClaudeAgentModeCoordinator
    let providerBindingService: AgentModeProviderBindingService
    private var providerPermissionObservation: AnyCancellable?
    let providerResources: AgentRunProviderComposition
    let modelRouterSettingsStore: GlobalSettingsStore
    let claudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory?
    private(set) lazy var workspaceSwitchCleanup = AgentModeWorkspaceSwitchCleanupProvider(
        codexCoordinator: codexCoordinator, claudeCoordinator: claudeCoordinator
    )
    private(set) var workspaceActivation: AgentSessionHostWorkspaceActivation?
    private(set) var retainedControlRegistration: AgentRunSessionStore.Registration?

    func retainControlRegistration(
        _ registration: AgentRunSessionStore.Registration,
        onReleased: @escaping @MainActor @Sendable () -> Void
    ) {
        guard workspaceActivation?.retainedCarrierSessionID == registration.sessionID,
              retainedControlRegistration != registration else { return }
        retainedControlRegistration = registration
        let release: @MainActor @Sendable (AgentRunSessionStore.Registration) -> Void = { [weak self] registration in
            guard let self, retainedControlRegistration == registration else { return }
            retainedControlRegistration = nil
            scope.presentation.notifyTranscriptReaders()
            onReleased()
        }
        let store = route.agentRunSessionStore
        Task {
            let observing = await store.observeRegistrationEnd(registration) { registration in
                await release(registration)
            }
            if !observing { release(registration) }
        }
    }

    private(set) lazy var originatingContextSource: MCPHostRouteResources.ProviderContextSource = { [weak self] runID, tabID in
        self?.captureProviderContext(runID: runID, tabID: tabID)
    }

    /// Install immutable activation/resource ownership before making any visible session. A
    /// later activation must compose another host; it cannot retarget this host's old requests.
    func installWorkspaceActivation(
        _ activation: AgentSessionHostWorkspaceActivation,
        attachmentWorkspaceDirectory: URL, suppressesAttachmentPersistence: Bool
    ) async throws {
        guard workspaceActivation == nil, scope.sessions.isEmpty, scope.attachments.configuration == nil,
              activation.isPresenterCurrent, activation.authority.windowID == routeID, !route.isClosing,
              let workspaceID = activation.key.owner.workspaceID
        else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let storage = AgentSessionPersistenceRuntime.CanonicalStorage(workspaceID: workspaceID) { id in
            guard let snapshot = await activation.authority.canonicalWorkspaceSnapshot(id), snapshot.health != .removed,
                  let workspace = try? await WorkspaceFileDecodeCache.shared.documentPreparation.sessionWorkspace(from: snapshot.document),
                  workspace.id == id else { return nil }
            return workspace
        }
        let attachments = try await AgentSessionStorageInputs.canonicalAttachmentConfiguration(
            storage: storage, workspaceDirectory: attachmentWorkspaceDirectory,
            isSuppressed: suppressesAttachmentPersistence,
            resourcesAreCurrent: { [route] in activation.isCurrent && !route.isClosing }
        )
        try Task.checkCancellation()
        guard workspaceActivation == nil, scope.sessions.isEmpty, scope.attachments.configuration == nil,
              activation.isPresenterCurrent, !route.isClosing
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        workspaceActivation = activation
        do {
            try activation.bind(to: self)
        } catch {
            workspaceActivation = nil
            throw error
        }
        scope.attachments.configuration = attachments
        if route.identity.kind == .independent {
            codexCoordinator.installOriginatingContextSource(originatingContextSource)
        }
        installCanonicalContinuationLauncher()
    }

    func captureStartupResources(
        for command: AgentSessionRuntimeStore.Command
    ) async throws -> AgentSessionHostStartupResources {
        try command.requireCurrent()
        guard command.writer.scope === scope, let activation = workspaceActivation,
              activation.isCurrent, !route.isClosing
        else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let captured = try await activation.capture(command: command, route: route)
        try Task.checkCancellation()
        try command.requireCurrent()
        guard activation.isCurrent, !route.isClosing else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        return captured
    }

    /// Lifetime policy stays with the caller. This composes explicit resource release onto the
    /// existing exact drain, never onto presentation detach or Stop.
    func beginRetirement(adapters: AgentSessionHostDrainRuntime.Adapters) -> AgentSessionHostDrainRuntime {
        AgentSessionHostDrainRuntime.begin(scope: scope, owner: self, adapters: adapters, releaseResources: { [self] in
            await releaseOwnedResources()
        })
    }

    /// Only for a factory candidate that has never been published or admitted. Once the link
    /// runtime exists, join its real effect producers even if the candidate has no sessions.
    func discardUnpublishedVisibleCandidate() async {
        precondition(scope.sessions.isEmpty && scope.retainedDrain == nil)
        precondition(!AgentSessionRuntimeStore.shared.retainedExecutionHosts.contains { $0 === self })
        if scope.linkExecution != nil {
            beginRetirement().startIfNeeded()
            return
        }
        scope.beginRetirement()
        guard scope.releaseUnpublishedWriterClaims() else {
            preconditionFailure("An unpublished candidate cannot own admitted effects")
        }
        await releaseOwnedResources()
    }

    private func releaseOwnedResources() async {
        if let releaseExecutionRoute {
            await workspaceActivation?.release()
            await releaseExecutionRoute()
        } else {
            await route.close()
            await workspaceActivation?.release()
        }
    }

    /// The legacy launch projection is shared by the app composition root and injected fixtures.
    /// Canonical request-local launch inputs replace its fallback at executable-host activation.
    static func makeSessionWorkspaceProviders(
        fallbackWorkspacePath: @escaping () -> String?
    ) -> (
        sessionWorkspacePath: (AgentTabSession) throws -> String?,
        codexRuntimeWorkspacePaths: (AgentTabSession) throws -> CodexRuntimeWorkspacePaths
    ) {
        (
            sessionWorkspacePath: { session in
                try AgentWorktreeRuntimeWorkspaceResolver.effectiveWorkspacePath(
                    bindings: session.worktreeBindings, fallbackWorkspacePath: fallbackWorkspacePath()
                )
            },
            codexRuntimeWorkspacePaths: { session in
                try AgentWorktreeRuntimeWorkspaceResolver.codexRuntimeWorkspacePaths(
                    bindings: session.worktreeBindings, fallbackWorkspacePath: fallbackWorkspacePath()
                )
            }
        )
    }

    nonisolated static func defaultConnectionPolicyInstaller(
        clientName: String, windowID: Int, restrictedTools: Set<String>, oneShot: Bool,
        reason: String?, ttl: TimeInterval, tabID: UUID?, runID: UUID?, additionalTools: Set<String>?,
        purpose: MCPRunPurpose, taskLabelKind: AgentModelCatalog.TaskLabelKind? = nil,
        allowsAgentExternalControlTools: Bool = false, requiresExpectedAgentPID: Bool = false
    ) async {
        await ServerNetworkManager.shared.installClientConnectionPolicy(
            for: clientName, windowID: windowID, restrictedTools: restrictedTools, oneShot: oneShot,
            reason: reason, ttl: ttl, tabID: tabID, runID: runID, additionalTools: additionalTools,
            purpose: purpose, taskLabelKind: taskLabelKind,
            allowsAgentExternalControlTools: allowsAgentExternalControlTools,
            requiresExpectedAgentPID: requiresExpectedAgentPID
        )
    }

    init(
        route: MCPHostRouteResources,
        executionRouteLease: MCPHostRouteResources.LeaseOwner.Lease? = nil,
        workspacePath: @escaping (AgentTabSession) throws -> String?,
        runtimeWorkspacePaths: @escaping (AgentTabSession) throws -> CodexRuntimeWorkspacePaths,
        connectionPolicyInstaller: @escaping AgentRunExecutionContracts.ConnectionPolicyInstaller,
        modelRouterSettingsStore: GlobalSettingsStore,
        catalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink,
        perfRecorder: any AgentModePerfRecording, providerResources: AgentRunProviderComposition? = nil,
        claudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory? = nil
    ) {
        precondition(route.isLeaseManaged == (executionRouteLease != nil), "A leased route requires an execution lease")
        let releaseExecutionRoute = executionRouteLease?.transferToExecutionHost(on: route)
        precondition(executionRouteLease == nil || releaseExecutionRoute != nil, "Transfer the execution lease synchronously at acquisition")
        self.route = route
        self.releaseExecutionRoute = releaseExecutionRoute
        self.modelRouterSettingsStore = modelRouterSettingsStore
        self.claudeControllerFactory = claudeControllerFactory
        let routeID = route.identity.routeID
        let tools = route.toolExecutionRuntime
        runRoutingCleaner = Self.cleanRunRouting
        runToolCanceller = { tools.cancelActiveToolsForRun(runID: $0, reason: $1) }
        let providerBindingService = AgentModeProviderBindingService()
        self.providerBindingService = providerBindingService
        self.providerResources = providerResources ?? .live()
        codexCoordinator = CodexAgentModeCoordinator(
            windowID: routeID,
            routingOwner: route.identity.kind == .independent ? route : nil,
            runtimeWorkspacePathsProvider: runtimeWorkspacePaths,
            codexControllerFactory: { runID, tabID, routeID, workspacePaths, permissionProfile, _, computerUseEnabled, capabilities, contextWindowSelection in
                let client = CodexAppServerClient(provisionsRepoPromptMCPOnStart: false)
                let options = CodexNativeSessionController.Options.agentModeDefault(
                    approvalPolicyProvider: { permissionProfile.codexApprovalPolicy },
                    sandboxModeProvider: { permissionProfile.codexSandboxMode },
                    approvalReviewerProvider: { permissionProfile.codexApprovalReviewer },
                    shellToolEnabled: permissionProfile == .mcpSafeDefaults ? true : nil,
                    suppressThirdPartyMCPServers: permissionProfile.codexSuppressesThirdPartyMCPServers,
                    capabilitiesProvider: { capabilities },
                    goalSupportEnabledProvider: { CodexGoalSupport.isEnabled },
                    reasoningSummariesEnabledProvider: { CodexReasoningSummaries.isEnabled },
                    memoriesEnabledProvider: { CodexMemories.isEnabled },
                    computerUseEnabledProvider: { computerUseEnabled },
                    contextWindowSelection: contextWindowSelection,
                    readsUserConfiguredRequestPermissions: permissionProfile == .userConfigured
                )
                return CodexNativeSessionController(
                    client: client,
                    runID: runID,
                    tabID: tabID,
                    windowID: routeID,
                    workspacePaths: workspacePaths,
                    options: options,
                    clientShutdownBehavior: .stopOnShutdown,
                    expectedMCPClientName: AgentProviderKind.codexExec.mcpClientNameHint,
                    perfRecorder: perfRecorder
                )
            },
            connectionPolicyInstaller: connectionPolicyInstaller,
            shouldManageCodexTooling: true,
            codexCapabilitiesForLaunch: { isMCPRelated in
                providerBindingService.codexCapabilitiesForLaunch(isMCPRelated: isMCPRelated)
            },
            codexHookApprovalSettings: GlobalSettingsStore.shared,
            activeToolQuery: { runID in tools.hasActiveToolExecutions(runID: runID) },
            activeAgentRunWaitQuery: { runID in tools.hasActiveChildAgentRunWaits(runID: runID) },
            stallWatchdogProbeThreshold: 90,
            stallWatchdogRecoveryThreshold: 300,
            catalogDiagnosticsSink: catalogDiagnosticsSink,
            perfRecorder: perfRecorder,
            initialLastUsedReasoningEffort: CodexAgentToolPreferences.lastUsedReasoningEffort(),
            initialLastUsedReasoningEffortsByModelSlug: CodexAgentToolPreferences.lastUsedReasoningEffortsByModelSlug()
        )
        claudeCoordinator = ClaudeAgentModeCoordinator(
            windowID: routeID,
            workspacePathProvider: workspacePath,
            claudeControllerFactory: claudeControllerFactory,
            awaitNoActiveMCPTools: { runID in try await tools.awaitNoActiveToolExecutions(runID: runID) },
            mcpRunActivity: { tools.runActivity(runID: $0) },
            hasActiveChildAgentRunWaits: { runID in tools.hasActiveChildAgentRunWaits(runID: runID) },
            autoEffortConfigurationProvider: { modelRouterSettingsStore.autoEffortConfiguration() }
        )
        scope.installExecutableHost(self)
        codexCoordinator.setActiveAgentRunWaitDrain(makeChildAgentRunWaitDrain())
        observeProviderPermissionPreferences()
    }

    /// Retain the execution owner, not its presenter. A missing presentation is neither a
    /// drained child wait nor authority to attribute steering to a replacement run attempt.
    func makeChildAgentRunWaitDrain(timeoutSeconds: TimeInterval = childAgentRunWaitDrainTimeoutSeconds) -> CodexAgentRunWaitDrain {
        { [weak scope, tools = route.toolExecutionRuntime] runID, runAttemptID, source, steeringMessage in
            // A coordinator belongs to scope.execution. Retain scope only while this drain
            // actually runs, rather than forming an installed coordinator/execution cycle.
            let scope = scope
            return await tools.wakeAndDrainAgentRunWaitersOwnedByActiveRun(
                runID: runID, source: source, steeringMessage: steeringMessage,
                timeoutSeconds: timeoutSeconds,
                steeringOriginRunID: {
                    guard scope?.sessions.values.contains(where: {
                        $0.runID == runID && $0.activeRunAttemptID == runAttemptID && $0.runState.isActive
                    }) == true else { return nil }
                    return runID
                },
                publicationForSessionID: { scope?.mcp.waitPublication(sessionID: $0) }
            )
        }
    }

    func makeClaudeCapabilities(
        links: AgentSessionLinkExecutionRuntime,
        inputEnvironmentForSession: @escaping @MainActor (AgentTabSession) -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment,
        sessionTitle: @escaping @MainActor (AgentTabSession) -> String
    ) -> ClaudeAgentModeCoordinator.HostCapabilities {
        let inputEnvironmentForSession = workspaceActivation == nil ? inputEnvironmentForSession : makeCanonicalInputEnvironment()
        let persistence = scope.persistence
        let handoff = scope.handoff
        var capabilities = ClaudeAgentModeCoordinator.HostCapabilities(
            isSessionCurrent: { [weak scope] session in scope?.sessions[session.tabID] === session },
            requestUIRefresh: { [weak scope] session, urgent in
                guard let scope, scope.sessions[session.tabID] === session else { return }
                session.noteMonitorObservationInputsChanged()
                scope.mcp.handleObservedMCPStateChange(for: session)
                scope.presentation.makeRunHooks().requestUIRefresh(session, urgent)
            },
            scheduleSave: { persistence.scheduleSave(for: $0) },
            stageClaudeResumeRecoveryHandoff: { session in
                await links.prepareResumeRecoveryHandoff(
                    for: session, sourceTitle: sessionTitle(session), environment: inputEnvironmentForSession(session)
                ).permitsFreshSession
            },
            prependPendingHandoff: { handoff.prependPendingHandoffIfNeeded($0, session: $1) },
            qualifyAgentSessionLinkProviderInputRoute: { session, routeWait in
                await links.qualifyProviderInputRoute(for: session, routeWait: routeWait)
            },
            hasCurrentAgentSessionLinkProviderInputRoute: { session, qualification in
                links.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: qualification)
            },
            decorateAgentSessionLinkPrompt: { text, session, dispatchID in
                links.agentSessionLinkDecoratedProviderText(text, session: session, dispatchID: dispatchID)
            },
            acquireAgentSessionLinkPhysicalDispatch: { session, dispatchID in
                links.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: dispatchID)
            },
            recordAgentSessionLinkPhysicalDispatchNotAttempted: { session, dispatchID in
                links.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: dispatchID)
            },
            recordAgentSessionLinkPhysicalDispatchFailure: { session, dispatchID in
                links.agentSessionLinkRecordPhysicalDispatchFailure(for: session, dispatchID: dispatchID)
            },
            proveLocalInput: { session, claim in
                await links.agentSessionLinkProveProviderInput(for: session, claim: claim)
            },
            handoffLocalInput: { session, dispatchID, claim, proof in
                links.agentSessionLinkHandoffProviderInput(for: session, dispatchID: dispatchID, claim: claim, proof: proof)
            },
            acceptAgentSessionLinkPromptClaim: { session, context, claim in
                links.acceptAgentSessionLinkDispatch(session: session, context: context, claim: claim)
            },
            observationContextLoad: { session in
                session.observationContextLoad
            }
        )
        capabilities.sessionRuntime = scope
        capabilities.legacyRunRoutingCleanup = { [route] runID in
            route.identity.kind == .independent ? nil : .legacyWindow(runID: runID)
        }
        capabilities.prepareAdoptedRunRoute = { [weak scope, route] session, runID, attemptID, cleanup in
            switch cleanup {
            case let .legacyWindow(legacyRunID):
                return route.identity.kind != .independent && legacyRunID == runID ? .unchanged : .refused
            case let .registered(receipts):
                guard session.runID == runID, !route.isClosing, let scope,
                      let command = try? scope.admit(session: session),
                      receipts.contains(where: { !$0.isConsumed && $0.routeOwner === route && $0.routeID == route.identity.routeID && $0.runID == runID })
                else { return .refused }
                // Owning a still-pending cleanup receipt does not mean the process has opened
                // MCP. Leave its route absent; turn adoption cannot issue a connection or grant.
                guard route.runRouteBindings.connectionID(forRunID: runID) != nil else { return .unchanged }
                return route.renewAdoptedProviderAttempt(
                    runID: runID, tabID: session.tabID, writer: command.identity, attemptID: attemptID, receipts: receipts
                ) ? .renewed : .refused
            }
        }
        capabilities.cleanupProviderRun = { [route, runToolCanceller, runRoutingCleaner] cleanup in
            await Self.performRunRoutingCleanup(
                cleanup, route: route, reason: "claudeNative.providerInitiated",
                cancelLegacyTools: runToolCanceller, cleaner: runRoutingCleaner
            )
        }
        return capabilities
    }

    nonisolated static func cleanRunRouting(_ cleanup: RunRoutingCleanup, routeID: Int, reason: String) async {
        _ = reason
        switch cleanup {
        case let .registered(receipts):
            for receipt in receipts {
                await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receipt)
            }
        case let .legacyWindow(runID):
            await ServerNetworkManager.shared.cleanupRunRoutingState(for: runID, windowID: routeID, includingObserversAndWaiter: true)
        }
    }

    private static func performRunRoutingCleanup(
        _ cleanup: RunRoutingCleanup, route: MCPHostRouteResources, reason: String,
        cancelLegacyTools: RunToolCanceller, cleaner: RunRoutingCleaner
    ) async {
        switch cleanup {
        case let .registered(receipts):
            precondition(!receipts.isEmpty && receipts.allSatisfy { $0.routeOwner === route }, "Cleanup must retain this exact route's registrations")
        case let .legacyWindow(runID):
            precondition(route.identity.kind != .independent, "Independent routing requires originating cleanup receipts")
            _ = cancelLegacyTools(runID, reason)
        }
        await cleaner(cleanup, route.identity.routeID, reason)
    }

    func cleanupRunRouting(_ cleanup: RunRoutingCleanup, reason: String) async {
        await Self.performRunRoutingCleanup(cleanup, route: route, reason: reason, cancelLegacyTools: runToolCanceller, cleaner: runRoutingCleaner)
    }

    /// Bound/restored startup only. Fresh allocation and cold hydration keep their existing
    /// preparation owners; this path never obtains either authority from a presentation.
    func makeStartupEnvironment(resources: AgentSessionHostStartupResources) throws -> AgentSessionRunStartRuntime.Environment {
        guard resources.origin.writer.scope === scope, resources.isCurrent,
              let execution = scope.execution, let links = scope.linkExecution, links.routeID == routeID
        else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let composition = AgentModeRunComposition(execution: execution, resources: providerResources, workspace: resources.workspace)
        return .init(
            currentWorkspaceID: { resources.context.workspaceID },
            prepareSession: { _ in }, // Already-restored command required by resource construction and every admission.
            availabilityFailure: resources.availabilityFailure,
            bindSession: { session in
                guard resources.origin.writer.session === session, resources.isCurrent else { return nil }
                return .init(sessionID: resources.origin.writer.identity.sessionID, creation: nil)
            },
            providerSwitchRefusal: { AgentSessionLinkExecutionRuntime.providerSwitchStartRefusal($0).message },
            input: links.commands.input,
            workspacePaths: { resources.workspacePaths },
            inputWorkspace: resources.inputWorkspace,
            initialThreadInput: resources.initialThreadInput,
            composition: { composition }, hostResources: resources
        )
    }

    func makeStartupLaunch(resources: AgentSessionHostStartupResources) throws -> AgentSessionRunContinuationRuntime.Launch {
        let environment = try makeStartupEnvironment(resources: resources)
        guard let links = scope.linkExecution else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        return .init { [startup = scope.startup, claudeCoordinator] session, instruction, outcome in
            _ = await startup.start(
                session: session, initialMessage: instruction.providerText,
                attachments: instruction.followUpAttachments, taggedFileAttachments: instruction.followUpTags,
                directStartOptions: instruction.followUpOptions,
                startOutcome: outcome, claudeCoordinator: claudeCoordinator, links: links, environment: environment
            )
        }
    }

    func installCodexRuntime(
        _ coordinator: CodexAgentModeCoordinator,
        routeID: Int,
        approvalStore: ApplyEditsApprovalStore,
        links: AgentSessionLinkExecutionRuntime,
        mcpServerEnabler: @escaping AgentRunExecutionContracts.MCPServerEnabler,
        modelRouterSettingsStore: GlobalSettingsStore
    ) {
        let interactions = scope.interactions(routeID: routeID, approvalStore: approvalStore)
        coordinator.installInteractionRuntime(interactions)
        interactions.observer = coordinator
        coordinator.installPersistenceRuntime(scope.persistence)
        coordinator.installAttachmentRuntime(scope.attachments)
        coordinator.installMCPRuntime(scope.mcp)
        coordinator.installUsageRuntime(scope.usage)
        coordinator.installPresentationRuntime(scope.presentation)
        coordinator.installLinkExecutionRuntime(links)
        coordinator.installExecutionServices(
            drafts: scope.drafts, mcpServerEnabler: mcpServerEnabler,
            modelRouterSettingsStore: modelRouterSettingsStore
        )
    }

    func makeExecution(
        dependencies: AgentModeRunService.Dependencies,
        inputEnvironmentForSession: @escaping @MainActor (AgentTabSession) -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment,
        sessionTitle: @escaping @MainActor (AgentTabSession) -> String,
        prepareLaunch: @escaping @MainActor () -> AgentSessionRunContinuationRuntime.Launch?,
        perfRecorder: any AgentModePerfRecording
    ) -> AgentModeRunService {
        let inputEnvironmentForSession = workspaceActivation == nil ? inputEnvironmentForSession : makeCanonicalInputEnvironment()
        guard let interactions = scope.installedInteractions, let links = scope.linkExecution else {
            preconditionFailure("Compose interaction and link runtimes before run execution")
        }
        links.codexCoordinator = codexCoordinator
        links.activeMCPToolProbe = { [tools = route.toolExecutionRuntime] in tools.hasActiveToolExecutions(runID: $0) }
        let persistence = scope.persistence
        let publication = scope.mcp
        let observation = scope.observation
        let prepareContinuation: @MainActor (AgentTabSession) -> AgentSessionRunContinuationRuntime.Launch? = if workspaceActivation != nil {
            { [weak self] in self?.makeCanonicalContinuationLaunch(for: $0) }
        } else {
            { _ in prepareLaunch() }
        }
        let hooks = AgentModeRunService.Hooks(
            usage: scope.usage.makeRunHooks(scheduleSave: { persistence.scheduleSave(for: $0) }),
            attachments: scope.attachments.makeRunHooks(),
            presentation: scope.presentation.makeRunHooks(),
            bindingObservation: publication.makeBindingObservationHooks(
                providerResolvedDefaultModel: { [handoff = scope.handoff] session, rowID, previousModel, ownership in
                    handoff.providerSwitchSummaryResolvedSourceModel(
                        session, rowID: rowID, previousModel: previousModel, ownership: ownership
                    )
                }
            ),
            queuedWorkRecovery: scope.drafts.makeRunHooks(),
            persistence: persistence.makeRunHooks(),
            transcript: scope.stream.makeRunHooks(),
            providerInput: links.makeProviderInputHooks(environmentForSession: inputEnvironmentForSession, sessionTitle: sessionTitle),
            interactions: interactions.makeRunHooks(),
            terminalSettlement: .init(
                prepareTerminalPublication: { await observation.prepareTerminalPublicationAsync(for: $0, terminalState: $1) },
                makeTerminalPublicationEnvelope: { session, ownership, terminalState, providerRunID, failureReason in
                    publication.makeTerminalPublicationEnvelope(
                        for: session, ownership: ownership, terminalState: terminalState,
                        providerRunID: providerRunID, failureReason: failureReason
                    )
                },
                publishTerminalCommit: { session, revision, successorKind in
                    await links.drainPendingSendEffects(for: session)
                    return await publication.publishTerminalCommit(revision, successorKind: successorKind, for: session)
                },
                onSelfCompactTerminalSettled: { [worktrees = scope.worktrees, handoff = scope.handoff] session, revision, result, teardownSettled in
                    links.agentSelfCompactTerminalSettled(
                        session: session, revision: revision, publication: result, teardownSettled: teardownSettled
                    )
                    links.providerSwitchRunSettled(session, revision: revision, publication: result)
                    handoff.settleProviderSwitchSummary(session)
                    worktrees.selfWorktreeRelocationTerminalSettled(
                        session: session, revision: revision, publication: result, teardownSettled: teardownSettled
                    )
                }
            ),
            continuation: scope.continuation.makeRunHooks(prepareSessionLaunch: prepareContinuation),
            prepareForCancellation: { session, intent, origin in
                interactions.prepareRunCancellation(session: session, intent: intent, origin: origin, links: links)
            },
            oracleCancellationDrain: { $0.oracleBackgroundDrain }
        )
        let toolTrackingHooks = scope.stream.makeToolTrackingHooks()
        claudeCoordinator.toolTrackingHooks = toolTrackingHooks
        scope.stream.codexCoordinator = codexCoordinator
        precondition(dependencies.windowID == routeID, "Execution must use the composed host route")
        var dependencies = dependencies
        dependencies.routingOwner = route.identity.kind == .independent ? route : nil
        if route.identity.kind == .independent {
            dependencies.originatingContextSource = { [weak self, originatingContextSource] in
                guard let self else { return originatingContextSource }
                return workspaceActivation == nil ? nil : originatingContextSource
            }
        } else {
            dependencies.originatingContextSource = nil
        }
        let execution = AgentModeRunService(
            dependencies: dependencies,
            hooks: hooks,
            toolTrackingHooks: toolTrackingHooks,
            antigravityHostIsDrained: { [tools = route.toolExecutionRuntime, windowID = routeID] runID in
                !tools.hasActiveToolExecutions(runID: runID)
                    && !ServerNetworkManager.shared.hasPendingToolCardObservations(windowID: windowID, runID: runID)
            },
            perfRecorder: perfRecorder
        )
        installWorktreeEffects(
            execution: execution, links: links, interactions: interactions,
            environment: inputEnvironmentForSession, sessionTitle: sessionTitle
        )
        installCanonicalContinuationLauncher()
        return execution
    }

    #if DEBUG
        /// Existing fixtures keep their injected provider controllers, but use the same scope owner.
        init(
            route: MCPHostRouteResources,
            codexCoordinator: CodexAgentModeCoordinator, claudeCoordinator: ClaudeAgentModeCoordinator,
            providerResources: AgentRunProviderComposition,
            runRoutingCleaner: @escaping RunRoutingCleaner, runToolCanceller: @escaping RunToolCanceller,
            activeAgentRunWaitDrain: CodexAgentRunWaitDrain? = nil,
            providerBindingService: AgentModeProviderBindingService? = nil
        ) {
            precondition(!route.isLeaseManaged, "Inject leased hosts through the production initializer")
            self.route = route
            releaseExecutionRoute = nil
            self.runRoutingCleaner = runRoutingCleaner
            self.runToolCanceller = runToolCanceller
            self.codexCoordinator = codexCoordinator
            self.claudeCoordinator = claudeCoordinator
            self.providerResources = providerResources
            modelRouterSettingsStore = .shared
            claudeControllerFactory = nil
            self.providerBindingService = providerBindingService ?? AgentModeProviderBindingService()
            scope.installExecutableHost(self)
            codexCoordinator.setActiveAgentRunWaitDrain(activeAgentRunWaitDrain ?? makeChildAgentRunWaitDrain())
            observeProviderPermissionPreferences()
        }
    #endif
}

extension AgentSessionRuntimeHost {
    private func observeProviderPermissionPreferences() {
        guard let secureStore = providerBindingService.preferences.securePermissions else { return }
        providerPermissionObservation = NotificationCenter.default
            .publisher(for: .agentPermissionSecureStoreDidChange, object: secureStore)
            .compactMap { @Sendable notification -> AgentProviderBindingID? in
                let domain = notification.userInfo?[AgentPermissionSecureStoreNotificationKey.domain] as? String
                switch domain.flatMap(AgentPermissionSecureDomain.init(rawValue:)) {
                case .claude: return .claude
                case .antigravity: return .antigravity
                default: return nil
                }
            }
            .sink { @Sendable [weak self] providerID in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.handleSecureProviderPermissionChange(providerID) }
                } else {
                    Task { @MainActor [weak self] in self?.handleSecureProviderPermissionChange(providerID) }
                }
            }
    }

    private func handleSecureProviderPermissionChange(_ providerID: AgentProviderBindingID) {
        providerBindingService.bumpRevision(for: providerID)
        applyProviderPermissionPreferenceChange(providerID)
    }

    func applyProviderPermissionPreferenceChange(_ providerID: AgentProviderBindingID) {
        for session in scope.sessions.values where session.selectedAgent.providerBindingID == providerID && session.permissionProfile == .userConfigured {
            applyProviderPermissionChange(to: session, allowPrivilegeIncrease: true)
        }
    }

    func applyPermissionProfileChange(to session: AgentTabSession) {
        applyProviderPermissionChange(to: session, allowPrivilegeIncrease: false)
    }

    private func applyProviderPermissionChange(to session: AgentTabSession, allowPrivilegeIncrease: Bool) {
        guard let membership = scope.membership(of: session), membership.isCurrent else { return }
        switch session.selectedAgent.providerBindingID {
        case .claude:
            claudeCoordinator.handlePermissionPreferencesChanged(for: session, allowPrivilegeIncrease: allowPrivilegeIncrease)
        case .antigravity:
            providerBindingService.applyAntigravityPermissionPreferences(
                to: session, scope: scope, membership: membership.identity, allowPrivilegeIncrease: allowPrivilegeIncrease
            )
        default:
            break
        }
    }

    var effectiveWorkflowRouteToolSupport: MCPRouteToolSupport {
        if route.identity.kind != .independent, workspaceActivation == nil {
            #if DEBUG
                return .unrestricted
            #else
                return .none
            #endif
        }
        guard !route.isClosing else { return .none }
        return route.catalogRouteToolSupport ?? MCPIndependentHostCapabilities.independentRouteToolSupport
    }
}
