import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

/// App-owned runtime services box held behind `AgentSessionRuntimeStore.Scope.appServicesStorage`.
/// Keeps app-layer sub-runtimes attached to each scope without pulling `RepoPromptApp` types
/// into `RepoPromptAgentRuntime`.
@MainActor
final class AgentSessionAppScopeServices {
    private unowned let scope: AgentSessionRuntimeStore.Scope

    let usage = AgentSessionUsageRuntime()
    var interactionRuntime: AgentSessionInteractionRuntime?
    var execution: AgentModeRunService?
    var linkExecution: AgentSessionLinkExecutionRuntime?
    var providerInputRuntime: AgentSessionProviderInputRuntime?
    lazy var startup = AgentSessionRunStartRuntime(scope: scope)
    lazy var stream = AgentSessionStreamRuntime(scope: scope)
    lazy var mcp = AgentSessionMCPRuntime(scope: scope)
    lazy var attachments = AgentSessionAttachmentRuntime(scope: scope)
    lazy var handoff = AgentSessionHandoffRuntime(scope: scope)
    lazy var administration = AgentSessionAdministrationRuntime(scope: scope)
    lazy var worktrees = AgentSessionWorktreeRuntime(scope: scope)

    init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
    }
}

extension AgentSessionRuntimeStore.WriterReceipt {
    func currentExecutableHost(for session: AgentTabSession) -> AgentSessionRuntimeHost? {
        currentExecutableHostStorage(for: session) as? AgentSessionRuntimeHost
    }
}

@MainActor
extension AgentSessionRuntimeStore {
    static let shared = AgentSessionRuntimeStore()

    convenience init() {
        AgentSessionDataServiceAppIntegration.installHooks()
        self.init(
            deletionStatus: { AgentSessionDeletionRegistry.shared.deletionStatus(forSessionID: $0) },
            reconcileContextWindow: AgentTabSession.reconcileAppContextWindow,
            configureScope: { $0.installAppHooksIfNeeded() }
        )
    }

    var retainedExecutionHosts: [AgentSessionRuntimeHost] {
        retainedExecutionHostStorage.compactMap { $0 as? AgentSessionRuntimeHost }
    }
}

@MainActor
extension AgentSessionRuntimeStore.Scope {
    var appServices: AgentSessionAppScopeServices {
        if let existing = appServicesStorage as? AgentSessionAppScopeServices {
            return existing
        }
        AgentSessionDataServiceAppIntegration.installHooks()
        let services = AgentSessionAppScopeServices(scope: self)
        appServicesStorage = services
        installAppHooksIfNeeded(using: services)
        return services
    }

    func installAppHooksIfNeeded(using services: AgentSessionAppScopeServices? = nil) {
        let resolved: AgentSessionAppScopeServices
        if let services {
            resolved = services
        } else if let existing = appServicesStorage as? AgentSessionAppScopeServices {
            resolved = existing
        } else {
            let created = AgentSessionAppScopeServices(scope: self)
            appServicesStorage = created
            resolved = created
        }
        appHooks = AgentSessionRuntimeStore.ScopeAppHooks()
        appHooks.applyPermissionProfileChange = { [weak self] session in
            self?.executableHost?.applyPermissionProfileChange(to: session)
        }
        appHooks.installSessionStateObservation = { [weak resolved] session in
            resolved?.mcp.installStateObservation(for: session)
        }
        appHooks.adoptReadyApprovalPayload = { [weak resolved] session in
            resolved?.interactionRuntime?.adoptReadyApprovalPayload(for: session)
        }
        appHooks.providerSwitchBlocksSave = { [weak resolved] session in
            resolved?.handoff.providerSwitchBlocksSave(for: session) == true
        }
        appHooks.protectQueuedFiles = { [weak resolved] session, id in
            resolved?.attachments.protectQueuedFiles(session, reservationID: id)
        }
        appHooks.pendingAttachmentSweepProtection = { [weak resolved] in
            resolved?.attachments.sweepProtection ?? ([], [])
        }
        appHooks.hasPendingAttachmentRetention = { [weak resolved] in
            resolved?.attachments.hasPendingRetention == true
        }
        appHooks.hasPendingAttachmentRetentionForSession = { [weak resolved] session in
            resolved?.attachments.hasPendingRetention(for: session) == true
        }
        appHooks.hasPendingWorktreeTransitions = { [weak resolved] in
            (resolved?.worktrees.pendingTransitions ?? 0) != 0
        }
        appHooks.hasPendingInteractionEffects = { [weak resolved] in
            resolved?.interactionRuntime?.hasPendingEffects == true
        }
        appHooks.hasPendingInteractionEffectsForSession = { [weak resolved] session in
            resolved?.interactionRuntime?.hasPendingEffects(for: session) == true
        }
        appHooks.hasPendingLinkSendOrStopEffects = { [weak resolved] in
            resolved?.linkExecution?.pendingSendEffects.isEmpty == false
                || resolved?.linkExecution?.pendingStopEffects.isEmpty == false
        }
        appHooks.hasPendingLinkSelfCompactEffects = { [weak resolved] in
            resolved?.linkExecution?.pendingSelfCompactEffects.isEmpty == false
        }
        appHooks.hasPendingLinkEffectsForSession = { [weak resolved] identity in
            resolved?.linkExecution?.pendingSendEffects.values.contains(where: { $0.sessionIdentity == identity }) == true
                || resolved?.linkExecution?.pendingStopEffects.values.contains(where: { $0.sessionIdentity == identity }) == true
        }
        appHooks.hasInstalledLinkOrExecutionOwner = { [weak resolved] in
            resolved?.linkExecution != nil || resolved?.execution != nil
        }
        appHooks.providerSwitchTerminalIsSettled = { [weak resolved] session in
            resolved?.execution?.providerSwitchTerminalIsSettled(session) == true
        }
        appHooks.hasBlockingContextBuilderRun = { [weak self] identity in
            self?.executableHost?.route.contextBuilderRuns.values.contains(where: { $0.blocksSettlement(of: identity) }) == true
        }
        appHooks.shouldCheckDetachedFinalSaveFailureOnSettlement = { [weak self] in
            guard let activation = self?.executableHost?.workspaceActivation else { return false }
            return activation.savedCarrierSessionID == nil
        }
        appHooks.onObservedMCPStateChange = { [weak resolved] session in
            resolved?.mcp.handleObservedMCPStateChange(for: session)
        }
        appHooks.onSignalMCPInstructionDelivered = { [weak resolved] session in
            await resolved?.mcp.signalMCPInstructionDelivered(for: session)
        }
        appHooks.drainAttachmentRetention = { [weak resolved] in
            await resolved?.attachments.waitForRetention()
        }
        appHooks.drainAttachmentRetentionForSession = { [weak resolved] session in
            await resolved?.attachments.waitForRetention(for: session)
        }
        appHooks.drainInteractionEffects = { [weak resolved] in
            await resolved?.interactionRuntime?.drainPendingEffects()
        }
        appHooks.drainInteractionEffectsForSession = { [weak resolved] session in
            await resolved?.interactionRuntime?.drainPendingEffects(for: session)
        }
        appHooks.drainLinkSendAndStopEffects = { [weak resolved] in
            await resolved?.linkExecution?.drainPendingSendEffects()
            await resolved?.linkExecution?.drainPendingStopEffects()
        }
        appHooks.drainLinkSendEffectsForSession = { [weak resolved] session in
            await resolved?.linkExecution?.drainPendingSendEffects(for: session)
        }
        appHooks.drainLinkStopEffectsForSession = { [weak resolved] session in
            await resolved?.linkExecution?.drainPendingStopEffects(for: session)
        }
        appHooks.drainWorktreeTransitions = { [weak resolved] in
            await resolved?.worktrees.waitForTransitions()
        }
    }

    var executableHost: AgentSessionRuntimeHost? {
        executableHostStorage as? AgentSessionRuntimeHost
    }

    func installExecutableHost(_ host: AgentSessionRuntimeHost) {
        precondition(host.scope === self && executableHostStorage == nil)
        _ = appServices
        installExecutableHostStorage(host)
    }

    var usage: AgentSessionUsageRuntime {
        appServices.usage
    }

    var installedInteractions: AgentSessionInteractionRuntime? {
        appServices.interactionRuntime
    }

    var execution: AgentModeRunService? {
        appServices.execution
    }

    var linkExecution: AgentSessionLinkExecutionRuntime? {
        appServices.linkExecution
    }

    var installedProviderInput: AgentSessionProviderInputRuntime? {
        appServices.providerInputRuntime
    }

    var startup: AgentSessionRunStartRuntime {
        appServices.startup
    }

    var stream: AgentSessionStreamRuntime {
        appServices.stream
    }

    var mcp: AgentSessionMCPRuntime {
        appServices.mcp
    }

    var attachments: AgentSessionAttachmentRuntime {
        appServices.attachments
    }

    var handoff: AgentSessionHandoffRuntime {
        appServices.handoff
    }

    var administration: AgentSessionAdministrationRuntime {
        appServices.administration
    }

    var worktrees: AgentSessionWorktreeRuntime {
        appServices.worktrees
    }

    func interactions(routeID: Int, approvalStore: ApplyEditsApprovalStore) -> AgentSessionInteractionRuntime {
        let services = appServices
        if let interactionRuntime = services.interactionRuntime {
            precondition(interactionRuntime.routeID == routeID && interactionRuntime.approvalStore === approvalStore)
            return interactionRuntime
        }
        let runtime = AgentSessionInteractionRuntime(scope: self, routeID: routeID, approvalStore: approvalStore)
        services.interactionRuntime = runtime
        return runtime
    }

    func installExecution(_ execution: AgentModeRunService) {
        let services = appServices
        precondition(services.execution == nil, "Execution is installed once by its runtime host.")
        services.execution = execution
    }

    #if DEBUG
        func test_replaceExecution(_ execution: AgentModeRunService) {
            precondition(sessions.values.allSatisfy { $0.activeRunOwnership == nil })
            appServices.execution = execution
        }
    #endif

    func makeLinkExecution(
        routeID: Int,
        commands: AgentSessionLinkExecutionRuntime.Commands,
        diagnostics: any AgentSessionLinkCatalogEventSink
    ) -> AgentSessionLinkExecutionRuntime {
        let services = appServices
        // Host composition installs once. Presentation attachment must use `linkExecution`,
        // never replace its command authority or reset pending claims/tasks.
        precondition(services.linkExecution == nil, "Link execution is installed once by its runtime host.")
        let runtime = AgentSessionLinkExecutionRuntime(scope: self, routeID: routeID, commands: commands, diagnostics: diagnostics)
        services.linkExecution = runtime
        return runtime
    }

    /// Install once from host composition. The legacy VM has an immutable private scope,
    /// catalog and recorder; presentation attachment must reuse this service, not reconfigure it.
    func providerInput(skillCatalog: AgentSkillCatalog, perfRecorder: any AgentModePerfRecording) -> AgentSessionProviderInputRuntime {
        let services = appServices
        if let providerInputRuntime = services.providerInputRuntime {
            precondition(providerInputRuntime.skillCatalog === skillCatalog)
            return providerInputRuntime
        }
        let runtime = AgentSessionProviderInputRuntime(skillCatalog: skillCatalog, perfRecorder: perfRecorder)
        services.providerInputRuntime = runtime
        return runtime
    }
}

extension AgentSessionPersistenceRuntime.CanonicalStorage {
    init(workspaceID: UUID, contexts: DomainContextStore) {
        self.init(workspaceID: workspaceID) { id in
            guard id == workspaceID, let snapshot = await contexts.workspaceSnapshot(id), snapshot.health != .removed,
                  let workspace = try? WorkspaceModel.sessionWorkspace(from: snapshot.document),
                  workspace.id == id else { return nil }
            return workspace
        }
    }
}

@MainActor
extension AgentSessionPersistenceRuntime {
    var observeRetainedVisibleDrain: ((AgentSessionHostDrainRuntime) -> Void)? {
        get { observeRetainedVisibleDrainStorage as? (AgentSessionHostDrainRuntime) -> Void }
        set {
            observeRetainedVisibleDrainStorage = newValue
            if let observer = newValue {
                retainDetachedFinalSaveFailure = { message, writer in
                    guard let host = writer.scope.executableHost else { return }
                    let drain = host.beginRetirement()
                    drain.retainObservedFinalSaveFailure(message, for: writer)
                    observer(drain)
                }
            } else {
                retainDetachedFinalSaveFailure = nil
            }
        }
    }
}

@MainActor
extension AgentSessionPresentationRuntime {
    var monitorPropsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentMonitorPillProps] {
        get {
            monitorProjectionStorage.compactMapValues { $0 as? AgentMonitorPillProps }
        }
        set {
            var mapped: [DomainAgentSessionLinkEndpointIdentity: Any] = [:]
            for (key, value) in newValue {
                mapped[key] = value
            }
            monitorProjectionStorage = mapped
        }
    }

    func monitorProps(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentMonitorPillProps? {
        monitorProjectionStorage[endpoint] as? AgentMonitorPillProps
    }

    @discardableResult
    func storeMonitorProjection(
        _ props: AgentMonitorPillProps, for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        let superseded = monitorProjectionStorage.keys.filter { $0.tabID == endpoint.tabID && $0 != endpoint }
        let existing = monitorProps(for: endpoint)
        guard !superseded.isEmpty || existing != props else { return false }
        for stale in superseded {
            monitorProjectionStorage.removeValue(forKey: stale)
        }
        monitorProjectionStorage[endpoint] = props
        return true
    }
}

/// Canonical ownership is a property of the execution host. Window and MCP
/// routing use the same check and never infer ownership from presentation alone.
@MainActor
extension AgentSessionRuntimeStore.Writer {
    var currentCanonicalHost: AgentSessionRuntimeHost? {
        guard isCurrent, !scope.isRetiring,
              let host = scope.executableHost, host.route.identity.kind == .independent, !host.route.isClosing,
              let activation = host.workspaceActivation, activation.isCurrent,
              activation.owns(scope: scope, route: host.route)
        else { return nil }
        return host
    }

    var hasDetachedCanonicalHost: Bool {
        currentCanonicalHost != nil && !scope.sessions.values.contains { scope.presentation.hasPresenter(for: $0) }
    }
}
