import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

/// App-owned runtime services box conforming directly to `AgentSessionScopeAppDelegate`.
/// Keeps app-layer sub-runtimes attached to each scope without pulling `RepoPromptApp` types
/// into `RepoPromptAgentRuntime` or maintaining a closure bag.
@MainActor
final class AgentSessionAppScopeServices: AgentSessionScopeAppDelegate {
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

    var retainedCarrierSessionID: UUID? {
        scope.executableHost?.workspaceActivation?.retainedCarrierSessionID
    }

    func applyPermissionProfileChange(to session: AgentTabSession) {
        scope.executableHost?.applyPermissionProfileChange(to: session)
    }

    func installSessionStateObservation(for session: AgentTabSession) {
        mcp.installStateObservation(for: session)
    }

    func adoptReadyApprovalPayload(for session: AgentTabSession) {
        interactionRuntime?.adoptReadyApprovalPayload(for: session)
    }

    func providerSwitchBlocksSave(for session: AgentTabSession) -> Bool {
        handoff.providerSwitchBlocksSave(for: session)
    }

    func submitDirectFollowUp(_ input: AgentDirectSendQueue.Input, to session: AgentTabSession) async {
        guard let linkExecution else { return }
        await mcp.submitDirectFollowUp(input, to: session, using: linkExecution)
    }

    func protectQueuedFiles(for session: AgentTabSession, reservationID: UUID) {
        attachments.protectQueuedFiles(session, reservationID: reservationID)
    }

    func settleQueuedFiles(for session: AgentTabSession, reservationID: UUID, sent: Bool) {
        attachments.settleQueuedFiles(session, reservationID: reservationID, sent: sent)
    }

    func pendingAttachmentSweepProtection() -> (sessionIDs: Set<UUID>, temporaryPaths: Set<String>) {
        attachments.sweepProtection
    }

    func hasPendingAttachmentRetention() -> Bool {
        attachments.hasPendingRetention
    }

    func hasPendingAttachmentRetention(for session: AgentTabSession) -> Bool {
        attachments.hasPendingRetention(for: session)
    }

    func hasPendingWorktreeTransitions() -> Bool {
        worktrees.pendingTransitions != 0
    }

    func hasPendingInteractionEffects() -> Bool {
        interactionRuntime?.hasPendingEffects == true
    }

    func hasPendingInteractionEffects(for session: AgentTabSession) -> Bool {
        interactionRuntime?.hasPendingEffects(for: session) == true
    }

    func hasPendingLinkSendOrStopEffects() -> Bool {
        linkExecution?.pendingSendEffects.isEmpty == false
            || linkExecution?.pendingStopEffects.isEmpty == false
    }

    func hasPendingLinkSelfCompactEffects() -> Bool {
        linkExecution?.pendingSelfCompactEffects.isEmpty == false
    }

    func hasPendingLinkEffects(forSessionIdentity identity: ObjectIdentifier) -> Bool {
        linkExecution?.pendingSendEffects.values.contains(where: { $0.sessionIdentity == identity }) == true
            || linkExecution?.pendingStopEffects.values.contains(where: { $0.sessionIdentity == identity }) == true
    }

    func hasInstalledLinkOrExecutionOwner() -> Bool {
        linkExecution != nil || execution != nil
    }

    func providerSwitchTerminalIsSettled(for session: AgentTabSession) -> Bool {
        execution?.providerSwitchTerminalIsSettled(session) == true
    }

    func hasBlockingContextBuilderRun(forSessionIdentity identity: ObjectIdentifier) -> Bool {
        scope.executableHost?.route.contextBuilderRuns.values.contains(where: { $0.blocksSettlement(of: identity) }) == true
    }

    func shouldCheckDetachedFinalSaveFailureOnSettlement() -> Bool {
        guard let activation = scope.executableHost?.workspaceActivation else { return false }
        return activation.savedCarrierSessionID == nil
    }

    func onObservedMCPStateChange(for session: AgentTabSession) {
        mcp.handleObservedMCPStateChange(for: session)
    }

    func onSignalMCPInstructionDelivered(for session: AgentTabSession) async {
        await mcp.signalMCPInstructionDelivered(for: session)
    }

    func drainAttachmentRetention() async {
        await attachments.waitForRetention()
    }

    func drainAttachmentRetention(for session: AgentTabSession) async {
        await attachments.waitForRetention(for: session)
    }

    func drainInteractionEffects() async {
        await interactionRuntime?.drainPendingEffects()
    }

    func drainInteractionEffects(for session: AgentTabSession) async {
        await interactionRuntime?.drainPendingEffects(for: session)
    }

    func drainLinkSendAndStopEffects() async {
        await linkExecution?.drainPendingSendEffects()
        await linkExecution?.drainPendingStopEffects()
    }

    func drainLinkSendEffects(for session: AgentTabSession) async {
        await linkExecution?.drainPendingSendEffects(for: session)
    }

    func drainLinkStopEffects(for session: AgentTabSession) async {
        await linkExecution?.drainPendingStopEffects(for: session)
    }

    func drainWorktreeTransitions() async {
        await worktrees.waitForTransitions()
    }
}

extension AgentSessionRuntimeStore.WriterReceipt {
    func currentExecutableHost(for session: AgentTabSession) -> AgentSessionRuntimeHost? {
        currentExecutableHostHandle(for: session) as? AgentSessionRuntimeHost
    }
}

@MainActor
extension AgentSessionRuntimeStore {
    static let shared = AgentSessionRuntimeStore()

    convenience init() {
        AgentSessionDataServiceAppIntegration.installHooks()
        self.init(
            deletionStatus: { AgentSessionDeletionRegistry.shared.deletionStatus(forSessionID: $0) },
            reconcileContextWindow: { AgentTabSession.reconcileAppContextWindow($0) },
            configureScope: { _ = $0.appServices }
        )
    }

    var retainedExecutionHosts: [AgentSessionRuntimeHost] {
        retainedExecutableHosts.compactMap { $0 as? AgentSessionRuntimeHost }
    }
}

@MainActor
extension AgentSessionRuntimeStore.Scope {
    var appServices: AgentSessionAppScopeServices {
        if let existing = appDelegate as? AgentSessionAppScopeServices {
            return existing
        }
        AgentSessionDataServiceAppIntegration.installHooks()
        let services = AgentSessionAppScopeServices(scope: self)
        appDelegate = services
        return services
    }

    var executableHost: AgentSessionRuntimeHost? {
        executableHostHandle as? AgentSessionRuntimeHost
    }

    func installExecutableHost(_ host: AgentSessionRuntimeHost) {
        precondition(host.scope === self && executableHostHandle == nil)
        _ = appServices
        installExecutableHostHandle(host)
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
        commands: any AgentSessionLinkExecutionCommands,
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
