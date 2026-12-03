import Foundation
import MCP
import OSLog
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

@MainActor
final class ClaudeAgentModeCoordinator {
    static let inputNotSentMessage = "Claude dispatch was cancelled or its configuration changed. No message was sent; retry the turn."
    static let unexpectedStreamEndMessage = "Claude events stream ended unexpectedly. The run may need to be restarted."

    static func mcpInitializationFailureMessage(sessionID: String?) -> String {
        "RepoPrompt MCP failed to initialize for Claude (session \(sessionID ?? "unknown"))."
    }

    typealias ClaudeControllerFactory = (
        _ runID: UUID,
        _ tabID: UUID,
        _ windowID: Int,
        _ launchSettings: ControllerLaunchSettings
    ) -> any NativeAgentRuntimeControlling

    /// Closure that waits until the given runID has zero active MCP tool executions.
    /// Throws `CancellationError` if the calling Task is cancelled.
    typealias MCPToolIdleWaiter = (_ runID: UUID) async throws -> Void
    typealias MCPToolEndedCountProvider = (_ runID: UUID) -> Int
    typealias MCPActiveToolQuery = (_ runID: UUID) -> Bool
    typealias ActiveAgentRunWaitQuery = (_ runID: UUID) -> Bool

    enum NativeSessionIntent: Equatable {
        case runAttempt(ownership: AgentRunOwnership, runID: UUID)
        case reconnect(
            runID: UUID,
            providerSessionID: String,
            currency: AgentModeViewModel.PersistentBindingTransitionToken
        )

        var runID: UUID {
            switch self {
            case let .runAttempt(_, runID), let .reconnect(runID, _, _):
                runID
            }
        }

        var allowsFreshStartRecovery: Bool {
            if case .runAttempt = self {
                return true
            }
            return false
        }

        @MainActor
        func isCurrent(for session: AgentTabSession) -> Bool {
            switch self {
            case let .runAttempt(ownership, runID):
                session.isCurrentRunAttemptForCurrentBinding(
                    ownership,
                    expectedRunID: runID
                )
            case let .reconnect(runID, providerSessionID, currency):
                session.persistentBindingTransitionToken() == currency
                    && session.activeRunOwnership == nil
                    && session.runID == runID
                    && session.providerSessionID == providerSessionID
            }
        }
    }

    enum EnsureSessionOutcome: Equatable {
        case ready
        case failed(message: String)
        case superseded
    }

    enum NativeSendOutcome: Equatable {
        case sent
        case failed(message: String)
        case superseded
    }

    struct HostCapabilities {
        let isSessionCurrent: @MainActor (_ session: AgentTabSession) -> Bool
        let requestUIRefresh: @MainActor (_ session: AgentTabSession, _ urgent: Bool) -> Void
        let scheduleSave: @MainActor (_ session: AgentTabSession) -> Void
        var cleanupProviderRun: @MainActor (AgentSessionRuntimeHost.RunRoutingCleanup) async -> Void = { _ in }
        var legacyRunRoutingCleanup: @MainActor (UUID) -> AgentSessionRuntimeHost.RunRoutingCleanup? = { .legacyWindow(runID: $0) }
        var prepareAdoptedRunRoute: @MainActor (AgentTabSession, UUID, UUID, AgentSessionRuntimeHost.RunRoutingCleanup) -> AdoptedRunRoutePreparation = { _, runID, _, cleanup in
            guard case let .legacyWindow(ownerRunID) = cleanup, ownerRunID == runID else { return .refused }
            return .unchanged
        }

        weak var sessionRuntime: AgentSessionRuntimeStore.Scope?
        let stageClaudeResumeRecoveryHandoff: @MainActor (_ session: AgentTabSession) async -> Bool
        let prependPendingHandoff: @MainActor (_ text: String, _ session: AgentTabSession) -> String
        /// `routeWait` is non-nil only for a controller this send launched; see
        /// `AgentModeViewModel.qualifyProviderInputRoute(for:routeWait:)`.
        let qualifyAgentSessionLinkProviderInputRoute: @MainActor (
            _ session: AgentTabSession,
            _ routeWait: AgentSessionLinkExecutionRuntime.ProviderInputRouteWait?
        ) async -> AgentSessionLinkExecutionRuntime.ProviderInputRouteReadiness
        let hasCurrentAgentSessionLinkProviderInputRoute: @MainActor (
            _ session: AgentTabSession,
            _ qualification: AgentSessionLinkExecutionRuntime.ProviderInputRouteReadiness
        ) -> Bool
        let decorateAgentSessionLinkPrompt: @MainActor (
            _ text: String,
            _ session: AgentTabSession,
            _ dispatchID: AgentSessionLinkPromptDispatchID
        ) -> AgentSessionLinkDecoratedProviderText
        let acquireAgentSessionLinkPhysicalDispatch: @MainActor (
            _ session: AgentTabSession,
            _ dispatchID: AgentSessionLinkPromptDispatchID
        ) -> Bool
        let recordAgentSessionLinkPhysicalDispatchNotAttempted: @MainActor (
            _ session: AgentTabSession,
            _ dispatchID: AgentSessionLinkPromptDispatchID
        ) -> Void
        let recordAgentSessionLinkPhysicalDispatchFailure: @MainActor (
            _ session: AgentTabSession,
            _ dispatchID: AgentSessionLinkPromptDispatchID
        ) -> Void
        let proveLocalInput: @MainActor (AgentTabSession, AgentSessionLinkOutboundPromptClaim?) async -> AgentSessionLinkProviderInputRelease.Proof
        let handoffLocalInput: @MainActor (AgentTabSession, AgentSessionLinkPromptDispatchID, AgentSessionLinkOutboundPromptClaim?, AgentSessionLinkProviderInputRelease.Proof) -> AgentSessionLinkProviderInputRelease.ReleasedDispatchContext
        let acceptAgentSessionLinkPromptClaim: @MainActor (AgentTabSession, AgentSessionLinkDispatchContext?, AgentSessionLinkOutboundPromptClaim?) -> Void

        init(
            isSessionCurrent: @escaping @MainActor (_ session: AgentTabSession) -> Bool,
            requestUIRefresh: @escaping @MainActor (_ session: AgentTabSession, _ urgent: Bool) -> Void,
            scheduleSave: @escaping @MainActor (_ session: AgentTabSession) -> Void,
            stageClaudeResumeRecoveryHandoff: @escaping @MainActor (_ session: AgentTabSession) async -> Bool,
            prependPendingHandoff: @escaping @MainActor (_ text: String, _ session: AgentTabSession) -> String,
            qualifyAgentSessionLinkProviderInputRoute: @escaping @MainActor (
                _ session: AgentTabSession,
                _ routeWait: AgentSessionLinkExecutionRuntime.ProviderInputRouteWait?
            ) async -> AgentSessionLinkExecutionRuntime.ProviderInputRouteReadiness = { _, _ in .notRequired },
            hasCurrentAgentSessionLinkProviderInputRoute: @escaping @MainActor (
                _ session: AgentTabSession,
                _ qualification: AgentSessionLinkExecutionRuntime.ProviderInputRouteReadiness
            ) -> Bool = { _, _ in true },
            decorateAgentSessionLinkPrompt: @escaping @MainActor (
                _ text: String,
                _ session: AgentTabSession,
                _ dispatchID: AgentSessionLinkPromptDispatchID
            ) -> AgentSessionLinkDecoratedProviderText,
            acquireAgentSessionLinkPhysicalDispatch: @escaping @MainActor (
                _ session: AgentTabSession,
                _ dispatchID: AgentSessionLinkPromptDispatchID
            ) -> Bool,
            recordAgentSessionLinkPhysicalDispatchNotAttempted: @escaping @MainActor (
                _ session: AgentTabSession,
                _ dispatchID: AgentSessionLinkPromptDispatchID
            ) -> Void,
            recordAgentSessionLinkPhysicalDispatchFailure: @escaping @MainActor (
                _ session: AgentTabSession,
                _ dispatchID: AgentSessionLinkPromptDispatchID
            ) -> Void,
            proveLocalInput: @escaping @MainActor (AgentTabSession, AgentSessionLinkOutboundPromptClaim?) async -> AgentSessionLinkProviderInputRelease.Proof = { _, claim in await AgentSessionLinkProviderInputRelease.prove(claim) { _ in false } },
            handoffLocalInput: @escaping @MainActor (AgentTabSession, AgentSessionLinkPromptDispatchID, AgentSessionLinkOutboundPromptClaim?, AgentSessionLinkProviderInputRelease.Proof) -> AgentSessionLinkProviderInputRelease.ReleasedDispatchContext = { _, _, claim, proof in AgentSessionLinkProviderInputRelease.handoff(original: claim, proof: proof, current: { claim.map { .claimed($0) } ?? .nothingOwed }, isPending: { _ in false }, consume: { _ in false }) },
            acceptAgentSessionLinkPromptClaim: @escaping @MainActor (AgentTabSession, AgentSessionLinkDispatchContext?, AgentSessionLinkOutboundPromptClaim?) -> Void
        ) {
            self.isSessionCurrent = isSessionCurrent
            self.requestUIRefresh = requestUIRefresh
            self.scheduleSave = scheduleSave
            self.stageClaudeResumeRecoveryHandoff = stageClaudeResumeRecoveryHandoff
            self.prependPendingHandoff = prependPendingHandoff
            self.qualifyAgentSessionLinkProviderInputRoute = qualifyAgentSessionLinkProviderInputRoute
            self.hasCurrentAgentSessionLinkProviderInputRoute = hasCurrentAgentSessionLinkProviderInputRoute
            self.proveLocalInput = proveLocalInput
            self.handoffLocalInput = handoffLocalInput
            self.decorateAgentSessionLinkPrompt = decorateAgentSessionLinkPrompt
            self.acquireAgentSessionLinkPhysicalDispatch = acquireAgentSessionLinkPhysicalDispatch
            self.recordAgentSessionLinkPhysicalDispatchNotAttempted = recordAgentSessionLinkPhysicalDispatchNotAttempted
            self.recordAgentSessionLinkPhysicalDispatchFailure = recordAgentSessionLinkPhysicalDispatchFailure
            self.acceptAgentSessionLinkPromptClaim = acceptAgentSessionLinkPromptClaim
        }

        static var noOp: Self {
            Self(
                isSessionCurrent: { _ in true },
                requestUIRefresh: { _, _ in },
                scheduleSave: { _ in },
                stageClaudeResumeRecoveryHandoff: { _ in false },
                prependPendingHandoff: { text, _ in text },
                qualifyAgentSessionLinkProviderInputRoute: { _, _ in .notRequired },
                hasCurrentAgentSessionLinkProviderInputRoute: { _, _ in true },
                decorateAgentSessionLinkPrompt: { text, _, _ in
                    .init(text: text, claim: nil, mustAbortDispatch: false)
                },
                acquireAgentSessionLinkPhysicalDispatch: { _, _ in true },
                recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
                recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in },
                acceptAgentSessionLinkPromptClaim: { _, _, _ in }
            )
        }
    }

    private enum SteeringInterruptSafePointResult {
        case ready
        case cancelled
        case timedOut(
            snapshot: ClaudeAgentToolTrackingHandler.ExplicitProviderToolResultAckSnapshot,
            localCount: Int,
            stillActive: Bool
        )
    }

    private enum ControllerLifecycleError: Error {
        case superseded
    }

    struct DetachedClaudeController {
        fileprivate let controller: any NativeAgentRuntimeControlling
        fileprivate let toolHandler: ClaudeAgentToolTrackingHandler?
        /// The Claude runtime context epoch captured when this controller was
        /// detached; travels with the owner so a late transfer registration
        /// cannot inherit a successor cancellation's epoch.
        fileprivate let contextEpoch: UUID?
        fileprivate var pendingPermissionIDs: [String] = []
    }

    struct ControllerLaunchSettings: Equatable {
        let runtimeVariant: ClaudeCodeRuntimeVariant
        let workspacePath: String?
        var permissionMode: String?
        let allowNativeBashTool: Bool?
        let mcpStrictMode: Bool?
        var allowsSessionToolGrants = true
    }

    private static let logger = Logger(subsystem: "com.repoprompt.agents", category: "ClaudeSteering")
    private static let flagSettingsLogger = Logger(subsystem: "com.repoprompt.agents", category: "ClaudeFlagSettings")

    private var controllerListeners: [UUID: ClaudeControllerEventListener] = [:]
    private weak var providerBindingService: AgentModeProviderBindingService?
    private var hostCapabilities: HostCapabilities = .noOp
    private let windowID: Int
    private let workspacePathProvider: (AgentTabSession) throws -> String?
    private let claudeControllerFactory: ClaudeControllerFactory
    private let awaitNoActiveMCPTools: MCPToolIdleWaiter?
    private let toolEndedCount: MCPToolEndedCountProvider
    private let hasActiveMCPTools: MCPActiveToolQuery
    private let hasActiveChildAgentRunWaits: ActiveAgentRunWaitQuery
    private let steeringInterruptSafePointTimeoutSeconds: TimeInterval
    private let autoEffortConfigurationProvider: @MainActor () -> AutoEffortConfiguration
    /// Longest single wait for the exact oversight route of a controller this send launched.
    private var providerInputRouteWaitTimeoutSeconds: TimeInterval
    /// Cap on the total route waiting one send may do across its controller attempts.
    private var providerInputRouteTotalWaitBudgetSeconds: TimeInterval

    /// Per-tab tool tracking handler for Claude sessions.
    /// Each tab gets its own handler instance to isolate correlation state across concurrent sessions.
    private var toolHandlerByTabID: [UUID: ClaudeAgentToolTrackingHandler] = [:]
    /// Tracks only a temporary Auto effort applied to this exact live controller.
    /// The next ordinary turn restores the user's manual effort before dispatch.
    private var appliedAutoEffortByTabID: [UUID: (controllerID: ObjectIdentifier, effort: ClaudeCodeEffortLevel)] = [:]
    private var controllerLaunchSettingsByTabID: [UUID: ControllerLaunchSettings] = [:]
    private var permissionUpdatesByTabID: [UUID: (id: UUID, task: Task<Void, Never>)] = [:]
    private var controllerRetirementGenerationByTabID: [UUID: UUID] = [:]
    private var pendingResumeTransferTasksByTabID: [UUID: Task<NativeAgentRuntimeSessionRef, Never>] = [:]
    private var pendingResumeTransferGenerationByTabID: [UUID: UUID] = [:]
    private var pendingResumeTransferEpochByTabID: [UUID: UUID] = [:]
    private var claudeRuntimeEpochByTabID: [UUID: UUID] = [:]
    private var retiredResumeTransferTasksByTabID: [UUID: [Task<NativeAgentRuntimeSessionRef, Never>]] = [:]
    /// Exact retirements of withdrawn pending providers, retained until they finish so a later
    /// teardown-completed cancellation can still join them after the listener was detached.
    private var withdrawnProviderRetirementsByTabID: [UUID: [Task<NativeAgentRuntimeSessionRef, Never>]] = [:]
    var toolTrackingHooks: AgentToolTrackingHooks = .noOp {
        didSet {
            for handler in toolHandlerByTabID.values {
                handler.hooks = toolTrackingHooks
            }
        }
    }

    init(
        windowID: Int,
        workspacePathProvider: @escaping (AgentTabSession) throws -> String?,
        claudeControllerFactory: ClaudeControllerFactory? = nil,
        awaitNoActiveMCPTools: MCPToolIdleWaiter? = nil,
        toolEndedCount: @escaping MCPToolEndedCountProvider = { _ in 0 },
        hasActiveMCPTools: @escaping MCPActiveToolQuery = { _ in false },
        hasActiveChildAgentRunWaits: @escaping ActiveAgentRunWaitQuery = { _ in false },
        steeringInterruptSafePointTimeoutSeconds: TimeInterval = 2.0,
        autoEffortConfigurationProvider: @escaping @MainActor () -> AutoEffortConfiguration = { GlobalSettingsStore.shared.autoEffortConfiguration() },
        providerInputRouteWaitTimeoutSeconds: TimeInterval = 10,
        providerInputRouteTotalWaitBudgetSeconds: TimeInterval = 15
    ) {
        self.windowID = windowID
        self.workspacePathProvider = workspacePathProvider
        self.claudeControllerFactory = claudeControllerFactory ?? Self.makeDefaultController
        self.awaitNoActiveMCPTools = awaitNoActiveMCPTools
        self.toolEndedCount = toolEndedCount
        self.hasActiveMCPTools = hasActiveMCPTools
        self.hasActiveChildAgentRunWaits = hasActiveChildAgentRunWaits
        self.steeringInterruptSafePointTimeoutSeconds = steeringInterruptSafePointTimeoutSeconds
        self.autoEffortConfigurationProvider = autoEffortConfigurationProvider
        self.providerInputRouteWaitTimeoutSeconds = providerInputRouteWaitTimeoutSeconds
        self.providerInputRouteTotalWaitBudgetSeconds = providerInputRouteTotalWaitBudgetSeconds
    }

    private static func makeDefaultController(
        runID: UUID,
        tabID: UUID,
        windowID: Int,
        launchSettings: ControllerLaunchSettings
    ) -> any NativeAgentRuntimeControlling {
        let coreConfig = ClaudeCodeAgentConfig.agentMode(
            runtimeVariant: launchSettings.runtimeVariant,
            permissionMode: launchSettings.permissionMode,
            allowNativeBashTool: launchSettings.allowNativeBashTool,
            mcpStrictMode: launchSettings.mcpStrictMode
        )
        let runtimeConfig = ClaudeCompatiblePluginBridge.runtimeConfig(from: coreConfig, mode: .agentMode)
        return ClaudeCompatibleNativeSessionAdapter(runtimeConfig: runtimeConfig, routingIdentity: (runID, windowID)) {
            ClaudeNativeProcessSessionController(
                host: ClaudeNativeSessionAppHost(),
                runID: runID,
                tabID: tabID,
                windowID: windowID,
                workspacePath: launchSettings.workspacePath,
                config: coreConfig,
                allowsSessionToolGrants: launchSettings.allowsSessionToolGrants
            )
        }
    }

    @discardableResult
    private func updateProviderSessionIDIfNeeded(
        _ candidate: String?,
        for session: AgentTabSession,
        scheduleSave: Bool = true
    ) -> Bool {
        guard let candidate = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !candidate.isEmpty,
              session.providerSessionID != candidate
        else {
            return false
        }
        session.providerSessionID = candidate
        session.providerCleanupHandle = ProviderConversationCleanupHandle.resolved(
            provider: session.selectedAgent.rawValue,
            explicit: nil,
            providerSessionID: candidate,
            codexConversationID: session.codexConversationID,
            codexRolloutPath: session.codexRolloutPath
        )
        guard scheduleSave else { return true }
        session.isDirty = true
        hostCapabilities.scheduleSave(session)
        return true
    }

    func installHostCapabilities(
        _ hostCapabilities: HostCapabilities,
        providerBindingService: AgentModeProviderBindingService
    ) {
        self.hostCapabilities = hostCapabilities
        self.providerBindingService = providerBindingService
    }

    func stop() {
        controllerLaunchSettingsByTabID.removeAll()
        controllerRetirementGenerationByTabID.removeAll()
        let resumeTransferTasks = Array(pendingResumeTransferTasksByTabID.values)
            + retiredResumeTransferTasksByTabID.values.flatMap(\.self)
        resumeTransferTasks.forEach { $0.cancel() }
        pendingResumeTransferTasksByTabID.removeAll()
        pendingResumeTransferGenerationByTabID.removeAll()
        pendingResumeTransferEpochByTabID.removeAll()
        claudeRuntimeEpochByTabID.removeAll()
        retiredResumeTransferTasksByTabID.removeAll()
    }

    /// Detaches every tab-scoped Claude tool tracker from the coordinator map without blocking.
    ///
    /// Call from workspace-switch discard before the foreground session map is cleared so
    /// recycled tab IDs do not inherit stale tracking state. Do not call from `stop()`, which
    /// also runs when agent mode UI is hidden while sessions remain alive.
    func detachAllClaudeToolTrackingHandlersForWorkspaceSwitch() {
        let handlers = toolHandlerByTabID
        toolHandlerByTabID.removeAll()
        for (tabID, handler) in handlers {
            let session = AgentTabSession(tabID: tabID)
            Task { await handler.stopTracking(for: session) }
        }
    }

    #if DEBUG
        func test_installEventListener(for session: AgentTabSession) async -> ClaudeControllerEventListener? {
            guard let controller = session.claudeController else { return nil }
            await reconcileEventListener(for: session, controller: controller)
            return controllerListeners[session.tabID]
        }
    #endif

    func notifySteeringSettlement(session: AgentTabSession, protectedIDs: Set<UUID>, inputWasAttempted: Bool = false) {
        controllerListeners[session.tabID]?.subscription?.append(.steeringReleased(protectedIDs: protectedIDs, inputWasAttempted: inputWasAttempted))
    }

    func recheckSteeringSettlement(session: AgentTabSession) {
        controllerListeners[session.tabID]?.subscription?.append(.settlementRecheck)
    }

    func pendingProviderAdoption(for session: AgentTabSession) -> Task<Void, Never>? {
        controllerListeners[session.tabID]?.adoptionTask
    }

    func reserveEventsForHostPreparation(for session: AgentTabSession) -> ClaudeAttemptEventReservation? {
        let listener = eventListener(for: session)
        guard listener.isCurrent(), let subscription = listener.reserve() else { return nil }
        return (listener, subscription)
    }

    func reserveEvents(for session: AgentTabSession) -> ClaudeAttemptEventReservation? {
        reserveEventsForHostPreparation(for: session)
    }

    enum AdoptedRunRoutePreparation {
        case unchanged, renewed, refused
    }

    func prepareAdoptedRunRoute(session: AgentTabSession, runID: UUID, attemptID: UUID, cleanup: AgentSessionRuntimeHost.RunRoutingCleanup) -> AdoptedRunRoutePreparation {
        hostCapabilities.prepareAdoptedRunRoute(session, runID, attemptID, cleanup)
    }

    func cleanupAdoptedRun(session: AgentTabSession, runID: UUID, cleanup: AgentSessionRuntimeHost.RunRoutingCleanup) async {
        guard !ClaudeIntegratedAgentModeRunner.cancellationPreservesRunRoute(session: session, runID: runID) else { return }
        await hostCapabilities.cleanupProviderRun(cleanup)
    }

    func hasPendingProviderAdoption(for session: AgentTabSession) -> Bool {
        guard session.activeRunOwnership == nil, let listener = controllerListeners[session.tabID] else { return false }
        return listener.isBusy || listener.adoptionTask != nil
    }

    /// Withdraws a pending provider adoption, if any, and returns a join over every withdrawn
    /// provider retirement for this tab that is still running — including ones withdrawn by an
    /// earlier publication-only cancellation — or `nil` when there is nothing to join.
    @discardableResult
    func cancelPendingProviderAdoption(for session: AgentTabSession) -> (@MainActor () async -> Void)? {
        if hasPendingProviderAdoption(for: session) {
            if session.activeRunOwnership == nil {
                session.mcpFollowUpRunPending = false
                if !session.runLifecycle.terminalCommitInProgress { session.runState = .cancelled }
            }
            let runID = session.runID
            let cleanup = controllerListeners[session.tabID]?.routingCleanup
            let detached = prepareClaudeCancelSync(session)
            if let retirement = beginClaudeResumeTransferIfNeeded(for: session, oldController: detached) {
                retainWithdrawnProviderRetirement(retirement, tabID: session.tabID)
            }
            if let runID, let cleanup { Task { await self.cleanupAdoptedRun(session: session, runID: runID, cleanup: cleanup) } }
        }
        let retirements = withdrawnProviderRetirementsByTabID[session.tabID] ?? []
        guard !retirements.isEmpty else { return nil }
        return {
            for task in retirements {
                _ = await task.value
            }
        }
    }

    private func retainWithdrawnProviderRetirement(
        _ retirement: Task<NativeAgentRuntimeSessionRef, Never>,
        tabID: UUID
    ) {
        withdrawnProviderRetirementsByTabID[tabID, default: []].append(retirement)
        Task { @MainActor [weak self] in
            _ = await retirement.value
            guard let self else { return }
            withdrawnProviderRetirementsByTabID[tabID]?.removeAll { $0 == retirement }
            if withdrawnProviderRetirementsByTabID[tabID]?.isEmpty == true {
                withdrawnProviderRetirementsByTabID[tabID] = nil
            }
        }
    }

    func hasPendingProviderWork(for session: AgentTabSession) -> Bool {
        controllerListeners[session.tabID]?.isBusy == true
    }

    private func eventListener(for session: AgentTabSession) -> ClaudeControllerEventListener {
        if let listener = controllerListeners[session.tabID], listener.isCurrent() { return listener }
        controllerListeners.removeValue(forKey: session.tabID)?.retire()
        let binding = session.persistentSessionBindingIdentity
        let runID = session.runID
        let bindingGeneration = session.bindingTransitionGeneration
        let listener = ClaudeControllerEventListener { [weak self, weak session] in
            guard let self, let session else { return false }
            return hostCapabilities.isSessionCurrent(session) && session.persistentSessionBindingIdentity == binding
                && session.runID == runID && session.bindingTransitionGeneration == bindingGeneration
                && !session.bindingTransitionInProgress
        }
        listener.routingCleanup = runID.flatMap(hostCapabilities.legacyRunRoutingCleanup)
        controllerListeners[session.tabID] = listener
        listener.onBusyChanged = { [weak self, weak session, weak listener] in
            guard let self, let session, let listener else { return }
            if listener.isBusy, session.activeRunOwnership == nil {
                session.mcpFollowUpRunPending = true
            }
            hostCapabilities.requestUIRefresh(session, false)
        }
        listener.onProviderTurn = { [weak self, weak session, weak listener] id in
            guard let self, let session, let listener else { return }
            let fence = AgentRunStartStopFence(session: session)
            if session.activeRunOwnership == nil {
                session.mcpFollowUpRunPending = true
                hostCapabilities.requestUIRefresh(session, false)
            }
            let installation = listener.installationWitness
            let controller = session.claudeController
            listener.adoptionTask = Task { [weak self, weak session, weak listener] in
                guard let self, let session, let listener else { return }
                let adoption = await hostCapabilities.sessionRuntime?.adoptClaudeProviderTurn(session: session, listener: listener, turnID: id, fence: fence) ?? .superseded
                guard listener.hasInstallation(installation) else { return }
                listener.adoptionTask = nil
                let superseded: Bool = switch adoption {
                case .superseded: true
                case let .refused(writer): !writer.isCurrent
                case .accepted: false
                }
                if superseded {
                    // Retire only the captured, unadopted transport. No session failure,
                    // payload save, follow-up flag or replacement controller is touched.
                    guard listener.subscription == nil, listener.pendingProviderTurnID == id,
                          session.activeRunOwnership == nil || session.claudeController.map(ObjectIdentifier.init) != controller.map(ObjectIdentifier.init)
                    else { return }
                    var detached: DetachedClaudeController?
                    if let controller, sessionOwnsClaudeController(controller, for: session) {
                        // Shutdown is terminal for the production adapter. Detach the exact old
                        // controller before suspending, but never detach a successor's listener.
                        guard controllerListeners[session.tabID] === listener else { return }
                        detached = detachClaudeController(controller, from: session, removeToolTracking: true, preservingAttemptEvents: false)
                    }
                    if controllerListeners[session.tabID] === listener { controllerListeners.removeValue(forKey: session.tabID) }
                    listener.onBusyChanged = nil
                    listener.isCurrent = { false }
                    listener.retire()
                    if let retirement = beginClaudeResumeTransferIfNeeded(for: session, oldController: detached, captureProviderSessionID: false) {
                        // Reuse the existing start/Stop joins without handing an unadopted
                        // producer's conversation identity to a reacquired writer.
                        retainWithdrawnProviderRetirement(retirement, tabID: session.tabID)
                        _ = await retirement.value
                    } else {
                        await controller?.shutdown()
                    }
                    return
                }
                guard listener.isCurrent(), controllerListeners[session.tabID] === listener else { return }
                if case let .refused(writer) = adoption, listener.pendingProviderTurnID == id {
                    refuseProviderTurn(session, listener: listener, writer: writer)
                }
            }
        }
        listener.onIdleEvent = { [weak self, weak session, weak listener] event in
            guard let self, let session, let listener, listener.isCurrent() else { return }
            switch event {
            case let .runtimeInit(status):
                if observeRuntimeInit(status, session: session) { hostCapabilities.requestUIRefresh(session, false) }
                if status.isRepoPromptServerFailed { scheduleIdleFailure(session, listener: listener, error: Self.mcpInitializationFailureMessage(sessionID: status.sessionID)) }
            case let .error(message): scheduleIdleFailure(session, listener: listener, error: message)
            default: break
            }
        }
        listener.onStreamEnd = { [weak self, weak session, weak listener] endingInstallation in
            guard let self, let session, let listener, let controller = session.claudeController else { return }
            let handle = await controller.eventStreamHandle
            guard listener.isCurrent(), listener.hasInstallation(endingInstallation), controllerListeners[session.tabID] === listener,
                  sessionOwnsClaudeController(controller, for: session) else { return }
            if !listener.matches(controller: controller, handle: handle) {
                listener.install(controller: controller, handle: handle)
                return
            }
            listener.subscription?.finish()
            if listener.subscription == nil {
                scheduleIdleFailure(session, listener: listener, error: Self.unexpectedStreamEndMessage)
            }
        }
        return listener
    }

    private func reconcileEventListener(for session: AgentTabSession, controller: any NativeAgentRuntimeControlling) async {
        await controller.ensureEventsStreamReady()
        let handle = await controller.eventStreamHandle
        guard hostCapabilities.isSessionCurrent(session), sessionOwnsClaudeController(controller, for: session) else { return }
        eventListener(for: session).install(controller: controller, handle: handle)
    }

    /// Records runtime-init state for both host-run and self-started (idle) events. Every init
    /// recomputes the effective window, including one repeating the last cap: a reset conversation
    /// or replaced process must not keep a stale or missing window. Returns `true` when the window
    /// changed, so the host can refresh its presentation.
    @discardableResult
    func observeRuntimeInit(_ status: NativeAgentRuntimeRuntimeInitStatus, session: AgentTabSession) -> Bool {
        if let id = status.sessionID, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updateProviderSessionIDIfNeeded(id, for: session)
        }
        session.claudeAutoCompactWindowTokens = status.autoCompactWindowTokens
        guard session.selectedAgent.usesClaudeNativeRuntime else { return false }
        return ClaudeContextUsageEstimator.reconcileContextWindow(session: session, createsUsage: true)
    }

    private func scheduleIdleFailure(_ session: AgentTabSession, listener: ClaudeControllerEventListener, error: String) {
        guard listener.runtimeFailure == nil else { return }
        listener.runtimeFailure = error
        let installation = listener.installationWitness
        Task { [weak self, weak session, weak listener] in
            guard let self, let session, let listener else { return }
            await listener.awaitTerminalPublication()
            guard listener.isCurrent(), listener.hasInstallation(installation) else { return }
            if let subscription = listener.subscription {
                subscription.append(.native(.error(error)))
                subscription.finish()
            } else {
                retireIdleController(session, listener: listener, error: error)
            }
        }
    }

    private func retireIdleController(_ session: AgentTabSession, listener: ClaudeControllerEventListener, error: String) {
        guard controllerListeners[session.tabID] === listener, listener.isCurrent() else { return }
        session.appendItem(.error(error, sequenceIndex: session.nextSequenceIndex))
        session.runState = .failed
        hostCapabilities.scheduleSave(session)
        let runID = session.runID
        let cleanup = listener.routingCleanup
        let detached = prepareClaudeCancelSync(session)
        beginClaudeResumeTransferIfNeeded(for: session, oldController: detached)
        if let runID, let cleanup { Task { await self.cleanupAdoptedRun(session: session, runID: runID, cleanup: cleanup) } }
        hostCapabilities.requestUIRefresh(session, true)
    }

    private func refuseProviderTurn(_ session: AgentTabSession, listener: ClaudeControllerEventListener, writer: AgentSessionRuntimeStore.Writer) {
        guard writer.session === session, writer.isCurrent,
              listener.isCurrent(), controllerListeners[session.tabID] === listener else { return }
        // Retiring this exact controller cancels every pending permission without authorizing tools.
        session.mcpFollowUpRunPending = false
        retireIdleController(session, listener: listener, error: "RepoPrompt stopped Claude work because it could not attach it to this session.")
    }

    func hasTurnInFlight(for session: AgentTabSession) async -> Bool {
        guard let controller = session.claudeController else { return false }
        return await controller.hasTurnInFlight
    }

    func scheduleApplyCurrentClaudeModelAndEffortIfPossible(
        for session: AgentTabSession,
        reason: String
    ) {
        guard session.selectedAgent.usesClaudeNativeRuntime,
              session.claudeController != nil
        else {
            return
        }
        Task { @MainActor [weak self, weak session] in
            guard let self, let session else { return }
            await applyCurrentClaudeModelAndEffortIfPossible(for: session, reason: reason)
        }
    }

    func applyCurrentClaudeModelAndEffortIfPossible(
        for session: AgentTabSession,
        reason: String
    ) async {
        guard session.selectedAgent.usesClaudeNativeRuntime,
              let controller = session.claudeController
        else {
            return
        }
        let model = effectiveClaudeModel(for: session)
        let effortLevel = currentClaudeEffortLevel(for: session)
        do {
            try await controller.applyModelAndEffort(model: model, effortLevel: effortLevel)
            if session.claudeController.map(ObjectIdentifier.init) == ObjectIdentifier(controller) {
                appliedAutoEffortByTabID.removeValue(forKey: session.tabID)
            }
            Self.flagSettingsLogger.debug(
                "Applied Claude flag settings for tab=\(session.tabID.uuidString, privacy: .public) reason=\(reason, privacy: .public) model=\(model ?? "default", privacy: .public) effort=\(effortLevel.rawValue, privacy: .public)"
            )
        } catch {
            Self.flagSettingsLogger.error(
                "Failed applying Claude flag settings for tab=\(session.tabID.uuidString, privacy: .public) reason=\(reason, privacy: .public) model=\(model ?? "default", privacy: .public) effort=\(effortLevel.rawValue, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
        }
    }

    func bindingQuietDeclarationObservations(
        _ binding: AgentRunTerminalSessionBinding, session: AgentTabSession,
        owner: AgentRunOwnership, runID: UUID
    ) -> AgentRunTerminalSessionBinding {
        #if DEBUG
            if session.test_flushQuietToolObservations != nil { return binding }
        #endif
        var binding = binding
        binding.hooks.flushQuietToolObservations = { [weak self, weak session] in
            guard let self, let session, session.isCurrentRunAttemptForCurrentBinding(owner, expectedRunID: runID),
                  session.quietLedger.acceptedDeclarationInvocationID(owner: owner) != nil,
                  !hasActiveMCPTools(runID),
                  !ServerNetworkManager.shared.hasPendingToolCardObservations(windowID: windowID, runID: runID),
                  let handler = toolHandlerByTabID[session.tabID] else { return false }
            // Returned MCP calls may have enqueued their first host callback without delivering it.
            // Drain that existing FIFO before requiring its exact native/host join at the second cut.
            await handler.waitForPendingEventDeliveries()
            return true
        }
        binding.hooks.quietToolObservationsAreComplete = { [weak self, weak session] in
            guard let self, let session, session.isCurrentRunAttemptForCurrentBinding(owner, expectedRunID: runID),
                  let id = session.quietLedger.acceptedDeclarationInvocationID(owner: owner),
                  !hasActiveMCPTools(runID),
                  !ServerNetworkManager.shared.hasPendingToolCardObservations(windowID: windowID, runID: runID),
                  let handler = toolHandlerByTabID[session.tabID] else { return false }
            return handler.hasCompleteExactAssociation(hostInvocationID: id, owner: owner, session: session)
                && session.quietLedger.declarationMaySeal(owner: owner, canonicalInvocations: [id])
        }
        return binding
    }

    func ensureClaudeToolTrackingIfNeeded(for session: AgentTabSession, runID: UUID) async {
        let handler = toolHandler(for: session)
        await handler.startTracking(runID: runID, session: session, clientNameHint: session.selectedAgent.mcpClientNameHint)
    }

    #if DEBUG
        func testToolTrackingHandler(for session: AgentTabSession) -> ClaudeAgentToolTrackingHandler {
            toolHandler(for: session)
        }
    #endif

    private func toolHandler(for session: AgentTabSession) -> ClaudeAgentToolTrackingHandler {
        if let existing = toolHandlerByTabID[session.tabID] {
            existing.hooks = toolTrackingHooks
            return existing
        }
        let handler = ClaudeAgentToolTrackingHandler(hooks: toolTrackingHooks)
        toolHandlerByTabID[session.tabID] = handler
        return handler
    }

    private func intentIsCurrent(
        _ intent: NativeSessionIntent,
        for session: AgentTabSession,
        providerLaunchInput: AgentProviderLaunchInput? = nil
    ) -> Bool {
        hostCapabilities.isSessionCurrent(session)
            && session.operationAdmissionFailureMessage == nil
            && intent.isCurrent(for: session)
            && providerLaunchInput?.isCurrent(for: session) != false
    }

    func runAttemptIsCurrent(
        _ ownership: AgentRunOwnership,
        runID: UUID,
        for session: AgentTabSession
    ) -> Bool {
        intentIsCurrent(
            .runAttempt(ownership: ownership, runID: runID),
            for: session
        )
    }

    func handlePermissionPreferencesChanged(for session: AgentTabSession, allowPrivilegeIncrease: Bool = true) {
        guard session.selectedAgent.usesClaudeNativeRuntime, let controller = session.claudeController,
              let launch = controllerLaunchSettingsByTabID[session.tabID] else { return }

        let runtime = effectiveClaudeRuntimePermission(for: session)
        let mode = effectiveClaudePermissionResolution(
            for: session, selectedModelRaw: session.selectedModelRaw, runtimePermission: runtime
        ).effectiveMode
        let disablesBash = runtime.allowNativeBashTool == false && launch.allowNativeBashTool != false
        let enablesStrictMCP = runtime.mcpStrictMode == true && launch.mcpStrictMode != true
        let profileChangesMode = !allowPrivilegeIncrease
            && (launch.permissionMode != mode || permissionUpdatesByTabID[session.tabID] != nil)
        let policy = NativeAgentRuntimePermissionPolicy(
            mode: mode,
            allowsSessionToolGrants: session.permissionProfile != .mcpSafeDefaults,
            requiresRestart: disablesBash || enablesStrictMCP || profileChangesMode
        )
        guard let revision = controller.stagePermissionPolicy(policy) else { return }

        let tabID = session.tabID
        let updateID = UUID()
        let task = Task { [weak self, weak session] in
            let applied = await controller.applyStagedPermissionPolicy(revision: revision)
            guard let self, permissionUpdatesByTabID[tabID]?.id == updateID else { return }
            defer {
                if permissionUpdatesByTabID[tabID]?.id == updateID {
                    permissionUpdatesByTabID.removeValue(forKey: tabID)
                }
            }
            guard applied, let session, sessionOwnsClaudeController(controller, for: session) else { return }
            controllerLaunchSettingsByTabID[tabID]?.permissionMode = mode
            controllerLaunchSettingsByTabID[tabID]?.allowsSessionToolGrants = policy.allowsSessionToolGrants

            guard allowPrivilegeIncrease, ClaudeAgentToolPreferences.PermissionLevel.from(permissionMode: mode) == .fullAccess,
                  let approval = session.pendingApproval, case let .claudeControl(receipt) = approval.requestID,
                  let runID = session.runID, let owner = session.activeRunOwnership
            else { return }
            _ = await controller.autoApproveAdmittedPermissionRequest(id: receipt) { appliedMode in
                guard self.sessionOwnsClaudeController(controller, for: session),
                      session.pendingApproval?.requestID == .claudeControl(receipt),
                      session.isCurrentRunAttemptForCurrentBinding(owner, expectedRunID: runID)
                else { return .stale }
                return self.claudeToolPermissionAdmission(for: session, appliedMode: appliedMode)
            }
        }
        permissionUpdatesByTabID[tabID] = (updateID, task)
    }

    func claudeToolPermissionAdmission(
        for session: AgentTabSession, appliedMode: String
    ) -> NativeAgentRuntimePermissionAdmission {
        guard session.permissionProfile != .mcpSafeDefaults,
              effectiveClaudePermissionResolution(for: session, selectedModelRaw: session.selectedModelRaw).effectiveMode == appliedMode
        else { return .manual }
        return .automatic
    }

    func ensureClaudeNativeSession(
        session: AgentTabSession,
        intent: NativeSessionIntent,
        providerLaunchInput: AgentProviderLaunchInput? = nil,
        routingLease: MCPBootstrapLease? = nil,
        controlCommand: AgentProviderControlCommand? = nil
    ) async -> EnsureSessionOutcome {
        if let message = session.operationAdmissionFailureMessage {
            return intent.allowsFreshStartRecovery ? .superseded : .failed(message: message)
        }
        guard session.selectedAgent.usesClaudeNativeRuntime,
              intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput)
        else {
            return .superseded
        }

        switch intent {
        case .runAttempt:
            await awaitPendingClaudeResumeTransferIfNeeded(for: session)
        case .reconnect:
            guard !hasPendingResumeTransfer(for: session) else { return .superseded }
        }
        while let update = permissionUpdatesByTabID[session.tabID] {
            await update.task.value
            guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput) else { return .superseded }
        }
        guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput) else { return .superseded }

        if let controlCommand, session.providerSessionID != controlCommand.expectedProviderConversation { return .superseded }
        let runID = intent.runID
        let launchModelRaw = session.selectedModelRaw
        let runtimeVariant = session.selectedAgent.claudeRuntimeVariant ?? .standard
        let runtimePermission = effectiveClaudeRuntimePermission(for: session)
        let effectivePermissionMode = effectiveClaudePermissionResolution(
            for: session,
            selectedModelRaw: launchModelRaw,
            runtimePermission: runtimePermission
        ).effectiveMode
        let effectiveAllowNativeBashTool = runtimePermission.allowNativeBashTool
        let effectiveMCPStrictMode = runtimePermission.mcpStrictMode

        // If the session's Claude runtime variant or effective permission mode no
        // longer matches the controller, recycle it so the next process launches
        // with the correct backend environment and permission behavior.
        // Skip if a turn is still in flight — the mismatch persists and we will
        // recycle on the next idle call.
        let currentLaunchSettings = controllerLaunchSettingsByTabID[session.tabID]
        let runtimeVariantChanged = currentLaunchSettings.map { $0.runtimeVariant != runtimeVariant } ?? false
        let permissionModeChanged = currentLaunchSettings?.permissionMode != effectivePermissionMode
        let bashToolChanged = currentLaunchSettings?.allowNativeBashTool != effectiveAllowNativeBashTool
        let mcpStrictModeChanged = currentLaunchSettings?.mcpStrictMode != effectiveMCPStrictMode
        let sessionToolScopeChanged = currentLaunchSettings?.allowsSessionToolGrants != (session.permissionProfile != .mcpSafeDefaults)
        if let existingController = session.claudeController,
           runtimeVariantChanged || permissionModeChanged || bashToolChanged || mcpStrictModeChanged || sessionToolScopeChanged
        {
            let hasTurnInFlight = await existingController.hasTurnInFlight
            guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput),
                  sessionOwnsClaudeController(existingController, for: session)
            else {
                return .superseded
            }
            guard !hasTurnInFlight else { return .ready }
            if case .reconnect = intent, runtimeVariantChanged {
                return .failed(message: "Claude reconnect requires a fresh session after the runtime provider changed.")
            }
            await recycleClaudeControllerForLaunchSettingsChange(
                session: session,
                existingController: existingController,
                runtimeVariantChanged: runtimeVariantChanged
            )
            guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput) else { return .superseded }
        }

        let runtimeWorkspacePath: String?
        do {
            if let providerLaunchInput {
                runtimeWorkspacePath = try providerLaunchInput.claudeWorkspacePath(for: session)
            } else {
                runtimeWorkspacePath = try workspacePathProvider(session)
            }
        } catch {
            guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput) else { return .superseded }
            return .failed(message: AgentRunExecutionContracts.providerStartupFailureMessage(for: error))
        }

        if let existingController = session.claudeController,
           controllerLaunchSettingsByTabID[session.tabID]?.workspacePath != runtimeWorkspacePath
        {
            guard let detached = detachClaudeController(
                existingController,
                from: session,
                removeToolTracking: true
            ) else {
                return .superseded
            }
            _ = await retireClaudeController(
                detached,
                for: session,
                captureProviderSessionID: intent.allowsFreshStartRecovery
            )
            guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput) else { return .superseded }
        }

        if session.claudeController == nil {
            guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput) else { return .superseded }
            let launchSettings = ControllerLaunchSettings(
                runtimeVariant: runtimeVariant,
                workspacePath: runtimeWorkspacePath,
                permissionMode: effectivePermissionMode,
                allowNativeBashTool: effectiveAllowNativeBashTool,
                mcpStrictMode: effectiveMCPStrictMode,
                allowsSessionToolGrants: session.permissionProfile != .mcpSafeDefaults
            )
            let createdController = claudeControllerFactory(
                runID,
                session.tabID,
                windowID,
                launchSettings
            )
            invalidateControllerRetirement(for: session)
            session.claudeController = createdController
            controllerLaunchSettingsByTabID[session.tabID] = launchSettings
            await reconcileEventListener(for: session, controller: createdController)
            guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput),
                  sessionOwnsClaudeController(createdController, for: session)
            else {
                if !sessionOwnsClaudeController(createdController, for: session) {
                    await createdController.shutdown()
                }
                return .superseded
            }
        }

        guard let controller = session.claudeController else { return .superseded }
        do {
            let model = effectiveClaudeModel(selectedModelRaw: launchModelRaw)
            let sessionRef = try await startOrResumeWithFallback(
                controller: controller,
                session: session,
                intent: intent,
                model: model,
                runtimeVariant: runtimeVariant,
                effectivePermissionMode: effectivePermissionMode,
                effectiveAllowNativeBashTool: effectiveAllowNativeBashTool,
                effectiveMCPStrictMode: effectiveMCPStrictMode,
                providerLaunchInput: providerLaunchInput,
                routingLease: routingLease,
                controlCommand: controlCommand
            )
            guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput) else { return .superseded }
            if let controlCommand, controlCommand.expectedProviderConversation != sessionRef.sessionID {
                if let detached = detachClaudeController(controller, from: session, removeToolTracking: true) {
                    await cancelClaudeRun(session, oldController: detached)
                }
                return .superseded
            }
            updateProviderSessionIDIfNeeded(sessionRef.sessionID, for: session)
            return .ready
        } catch ControllerLifecycleError.superseded {
            return .superseded
        } catch {
            guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput) else { return .superseded }
            return .failed(message: "Claude native start failed: \(error.localizedDescription)")
        }
    }

    private func hasEffectiveClaudeControllerLaunchSettingsMismatch(
        for session: AgentTabSession,
        providerLaunchInput: AgentProviderLaunchInput? = nil
    ) -> Bool {
        guard session.claudeController != nil else { return false }
        let runtimeVariant = session.selectedAgent.claudeRuntimeVariant ?? .standard
        let runtimeWorkspacePath: String?
        do {
            if let providerLaunchInput {
                runtimeWorkspacePath = try providerLaunchInput.claudeWorkspacePath(for: session)
            } else {
                runtimeWorkspacePath = try workspacePathProvider(session)
            }
        } catch {
            return true
        }
        let runtimePermission = effectiveClaudeRuntimePermission(for: session)
        let effectivePermissionMode = effectiveClaudePermissionResolution(
            for: session,
            selectedModelRaw: session.selectedModelRaw,
            runtimePermission: runtimePermission
        ).effectiveMode
        let expected = ControllerLaunchSettings(
            runtimeVariant: runtimeVariant,
            workspacePath: runtimeWorkspacePath,
            permissionMode: effectivePermissionMode,
            allowNativeBashTool: runtimePermission.allowNativeBashTool,
            mcpStrictMode: runtimePermission.mcpStrictMode,
            allowsSessionToolGrants: session.permissionProfile != .mcpSafeDefaults
        )
        return controllerLaunchSettingsByTabID[session.tabID] != expected
    }

    private func effectiveClaudeRuntimeVariantChanged(
        for session: AgentTabSession
    ) -> Bool {
        let runtimeVariant = session.selectedAgent.claudeRuntimeVariant ?? .standard
        return controllerLaunchSettingsByTabID[session.tabID].map { $0.runtimeVariant != runtimeVariant } ?? false
    }

    private func recycleClaudeControllerForLaunchSettingsChange(
        session: AgentTabSession,
        existingController: any NativeAgentRuntimeControlling,
        runtimeVariantChanged: Bool
    ) async {
        guard let detached = detachClaudeController(
            existingController,
            from: session,
            removeToolTracking: true
        ) else {
            return
        }
        if runtimeVariantChanged {
            // Provider session IDs are backend-specific. Reusing a standard Claude
            // session when switching to CC Moonshot/CC Zai/CC Custom can keep the
            // old process/session alive and bypass the compatible backend env.
            session.providerSessionID = nil
            session.providerCleanupHandle = nil
            session.isDirty = true
            hostCapabilities.scheduleSave(session)
        }
        _ = await retireClaudeController(
            detached,
            for: session,
            captureProviderSessionID: !runtimeVariantChanged
        )
    }

    private func detachClaudeController(
        _ controller: any NativeAgentRuntimeControlling,
        from session: AgentTabSession,
        removeToolTracking: Bool,
        preservingAttemptEvents: Bool = true
    ) -> DetachedClaudeController? {
        guard sessionOwnsClaudeController(controller, for: session) else { return nil }
        let toolHandler = removeToolTracking ? toolHandlerByTabID.removeValue(forKey: session.tabID) : nil
        let pendingPermissionIDs = controllerListeners[session.tabID]?.pendingApprovalIDs ?? []
        clearClaudeControllerLaunchMetadata(for: session, preservingAttemptEvents: preservingAttemptEvents)
        return DetachedClaudeController(controller: controller, toolHandler: toolHandler, contextEpoch: currentClaudeRuntimeEpoch(for: session), pendingPermissionIDs: pendingPermissionIDs)
    }

    private func clearClaudeControllerLaunchMetadata(
        for session: AgentTabSession,
        preservingAttemptEvents: Bool = false
    ) {
        if preservingAttemptEvents, let listener = controllerListeners[session.tabID], listener.subscription != nil {
            let retiredIDs = listener.providerTurnIDs
            session.claudeExpectedTurnIDs.subtract(retiredIDs)
            let protected = session.claudeSupersedingProtectedTurnIDs.intersection(retiredIDs)
            session.claudeSupersedingProtectedTurnIDs.subtract(retiredIDs)
            session.pendingSupersedingTurnCompletions = max(0, session.pendingSupersedingTurnCompletions - protected.count)
            listener.detachTransport()
        } else {
            controllerListeners.removeValue(forKey: session.tabID)?.retire()
        }
        session.claudeController = nil
        controllerLaunchSettingsByTabID.removeValue(forKey: session.tabID)
        permissionUpdatesByTabID.removeValue(forKey: session.tabID)
        appliedAutoEffortByTabID.removeValue(forKey: session.tabID)
    }

    private func stopToolTracking(
        _ detached: DetachedClaudeController,
        for session: AgentTabSession
    ) async {
        await detached.toolHandler?.stopTracking(for: session)
    }

    @discardableResult
    private func retireClaudeController(
        _ detached: DetachedClaudeController,
        for session: AgentTabSession,
        captureProviderSessionID: Bool
    ) async -> Bool {
        let generation = UUID()
        controllerRetirementGenerationByTabID[session.tabID] = generation
        if captureProviderSessionID {
            let sessionRef = await detached.controller.currentSessionRef()
            if controllerRetirementGenerationByTabID[session.tabID] == generation,
               session.claudeController == nil
            {
                updateProviderSessionIDIfNeeded(
                    sessionRef.sessionID,
                    for: session
                )
            }
        }
        await detached.controller.shutdown()
        await stopToolTracking(detached, for: session)
        guard controllerRetirementGenerationByTabID[session.tabID] == generation else {
            return false
        }
        controllerRetirementGenerationByTabID.removeValue(forKey: session.tabID)
        return true
    }

    private func invalidateControllerRetirement(for session: AgentTabSession) {
        controllerRetirementGenerationByTabID.removeValue(forKey: session.tabID)
    }

    #if DEBUG
        static func test_makeDefaultController(
            runID: UUID,
            tabID: UUID,
            windowID: Int,
            launchSettings: ControllerLaunchSettings
        ) -> any NativeAgentRuntimeControlling {
            makeDefaultController(runID: runID, tabID: tabID, windowID: windowID, launchSettings: launchSettings)
        }

        func test_discardRuntimeState(for session: AgentTabSession) {
            controllerListeners.removeValue(forKey: session.tabID)?.retire()
            session.claudeController = nil
            controllerLaunchSettingsByTabID.removeValue(forKey: session.tabID)
            appliedAutoEffortByTabID.removeValue(forKey: session.tabID)
            controllerRetirementGenerationByTabID.removeValue(forKey: session.tabID)
            pendingResumeTransferTasksByTabID.removeValue(forKey: session.tabID)?.cancel()
            pendingResumeTransferGenerationByTabID.removeValue(forKey: session.tabID)
            let retiredTasks = retiredResumeTransferTasksByTabID.removeValue(forKey: session.tabID) ?? []
            retiredTasks.forEach { $0.cancel() }
            if let toolHandler = toolHandlerByTabID.removeValue(forKey: session.tabID) {
                Task { await toolHandler.stopTracking(for: session) }
            }
        }

        func test_setControllerLaunchSettings(
            _ settings: ControllerLaunchSettings,
            for session: AgentTabSession
        ) {
            if session.claudeController != nil {
                invalidateControllerRetirement(for: session)
            }
            controllerLaunchSettingsByTabID[session.tabID] = settings
        }

        func test_controllerLaunchSettings(
            for session: AgentTabSession
        ) -> ControllerLaunchSettings? {
            controllerLaunchSettingsByTabID[session.tabID]
        }

        func test_hasPendingOrRetiredResumeTransfers(
            for session: AgentTabSession
        ) -> Bool {
            hasPendingResumeTransfer(for: session)
                || pendingResumeTransferGenerationByTabID[session.tabID] != nil
        }

        func test_setProviderInputRouteWaitBudget(perWaitSeconds: TimeInterval, totalSeconds: TimeInterval) {
            providerInputRouteWaitTimeoutSeconds = perWaitSeconds
            providerInputRouteTotalWaitBudgetSeconds = totalSeconds
        }
    #endif

    private func sessionOwnsClaudeController(
        _ controller: any NativeAgentRuntimeControlling,
        for session: AgentTabSession
    ) -> Bool {
        guard let currentController = session.claudeController else { return false }
        return ObjectIdentifier(currentController as AnyObject) == ObjectIdentifier(controller as AnyObject)
    }

    /// Transfer only originating resource ownership; callers repeat their full admission after
    /// this actor hop before any provider operation. An unsupported owned adapter fails closed.
    private func retainRoutingCleanup(
        from lease: MCPBootstrapLease?, on controller: any NativeAgentRuntimeControlling, for session: AgentTabSession
    ) async -> Bool {
        let listener = controllerListeners[session.tabID]
        guard let lease, let receipts = await lease.originatingRoutingCleanupReceipts() else { return true }
        guard !receipts.isEmpty, let owner = controller as? any MCPRunRoutingCleanupRetaining else { return false }
        for receipt in receipts {
            guard await owner.retainRoutingCleanup(receipt) else { return false }
        }
        guard let listener, controllerListeners[session.tabID] === listener, listener.isCurrent(),
              sessionOwnsClaudeController(controller, for: session), receipts.allSatisfy({ !$0.isConsumed })
        else { return false }
        listener.routingCleanup = .registered(receipts)
        return true
    }

    private func startOrResumeWithFallback(
        controller: any NativeAgentRuntimeControlling,
        session: AgentTabSession,
        intent: NativeSessionIntent,
        model: String?,
        runtimeVariant: ClaudeCodeRuntimeVariant,
        effectivePermissionMode: String,
        effectiveAllowNativeBashTool: Bool?,
        effectiveMCPStrictMode: Bool?,
        providerLaunchInput: AgentProviderLaunchInput?,
        routingLease: MCPBootstrapLease?,
        controlCommand: AgentProviderControlCommand?
    ) async throws -> NativeAgentRuntimeSessionRef {
        let isPeriodic = session.oversight.pendingAutoWake?.isPeriodic == true
        let existingSessionID = session.providerSessionID
        if let controlCommand, existingSessionID == nil || existingSessionID != controlCommand.expectedProviderConversation {
            throw ControllerLifecycleError.superseded
        }
        let systemPromptOverride = agentModeSystemPromptOverride(for: session)
        let effortLevel = currentClaudeEffortLevel(for: session)
        guard await retainRoutingCleanup(from: routingLease, on: controller, for: session),
              intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput),
              sessionOwnsClaudeController(controller, for: session)
        else { throw ControllerLifecycleError.superseded }
        do {
            let sessionRef = try await controller.startOrResume(
                existingSessionID: existingSessionID,
                model: model,
                effortLevel: effortLevel,
                systemPromptOverride: systemPromptOverride
            )
            guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                if !sessionOwnsClaudeController(controller, for: session) {
                    await controller.shutdown()
                }
                throw ControllerLifecycleError.superseded
            }
            return sessionRef
        } catch ControllerLifecycleError.superseded {
            throw ControllerLifecycleError.superseded
        } catch {
            guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                if !sessionOwnsClaudeController(controller, for: session) {
                    await controller.shutdown()
                }
                throw ControllerLifecycleError.superseded
            }
            // A periodic turn cannot recover into a fresh conversation without its handoff.
            guard !isPeriodic, controlCommand == nil, intent.allowsFreshStartRecovery,
                  shouldRetryFreshStartWithoutResume(after: error, existingSessionID: existingSessionID)
            else {
                throw error
            }

            if case let .runAttempt(owner, runID) = intent,
               session.isCurrentRunAttemptForCurrentBinding(owner, expectedRunID: runID)
            {
                session.recordRunProgress(ownership: owner, kind: .stageTransition, stage: .retrying, retryIntent: .applicationManaged)
            }
            guard await hostCapabilities.stageClaudeResumeRecoveryHandoff(session) else {
                throw ControllerLifecycleError.superseded
            }
            guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput),
                  let detached = detachClaudeController(
                      controller,
                      from: session,
                      removeToolTracking: true
                  )
            else {
                throw ControllerLifecycleError.superseded
            }
            let retirementGeneration = UUID()
            controllerRetirementGenerationByTabID[session.tabID] = retirementGeneration
            defer {
                if controllerRetirementGenerationByTabID[session.tabID] == retirementGeneration {
                    controllerRetirementGenerationByTabID.removeValue(forKey: session.tabID)
                }
            }
            await detached.controller.shutdown()
            await stopToolTracking(detached, for: session)
            guard controllerRetirementGenerationByTabID[session.tabID] == retirementGeneration,
                  intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput)
            else {
                throw ControllerLifecycleError.superseded
            }
            if let routingLease, await routingLease.originatingRoutingCleanupReceipts() != nil {
                guard controllerRetirementGenerationByTabID[session.tabID] == retirementGeneration,
                      intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput),
                      await routingLease.reinstallPolicyForReplacementProcess(),
                      controllerRetirementGenerationByTabID[session.tabID] == retirementGeneration,
                      intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput)
                else { throw ControllerLifecycleError.superseded }
            }

            guard controllerRetirementGenerationByTabID[session.tabID] == retirementGeneration,
                  intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput)
            else { throw ControllerLifecycleError.superseded }

            // A resume fallback is still the same canonical run attempt. Reuse
            // its process identity and retain the previous provider identity
            // until the fresh controller has actually started successfully.
            let retryWorkspacePath: String? = if let providerLaunchInput {
                try providerLaunchInput.claudeWorkspacePath(for: session)
            } else {
                try workspacePathProvider(session)
            }
            let launchSettings = ControllerLaunchSettings(
                runtimeVariant: runtimeVariant,
                workspacePath: retryWorkspacePath,
                permissionMode: effectivePermissionMode,
                allowNativeBashTool: effectiveAllowNativeBashTool,
                mcpStrictMode: effectiveMCPStrictMode,
                allowsSessionToolGrants: session.permissionProfile != .mcpSafeDefaults
            )
            let freshController = claudeControllerFactory(
                intent.runID,
                session.tabID,
                windowID,
                launchSettings
            )
            invalidateControllerRetirement(for: session)
            session.claudeController = freshController
            controllerLaunchSettingsByTabID[session.tabID] = launchSettings
            await reconcileEventListener(for: session, controller: freshController)
            guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput),
                  sessionOwnsClaudeController(freshController, for: session)
            else { throw ControllerLifecycleError.superseded }
            guard await retainRoutingCleanup(from: routingLease, on: freshController, for: session),
                  intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput),
                  sessionOwnsClaudeController(freshController, for: session)
            else { throw ControllerLifecycleError.superseded }
            let sessionRef = try await freshController.startOrResume(
                existingSessionID: nil,
                model: model,
                effortLevel: effortLevel,
                systemPromptOverride: systemPromptOverride
            )
            guard intentIsCurrent(intent, for: session, providerLaunchInput: providerLaunchInput),
                  sessionOwnsClaudeController(freshController, for: session)
            else {
                if !sessionOwnsClaudeController(freshController, for: session) {
                    await freshController.shutdown()
                }
                throw ControllerLifecycleError.superseded
            }
            return sessionRef
        }
    }

    private func shouldRetryFreshStartWithoutResume(
        after error: Error,
        existingSessionID: String?
    ) -> Bool {
        guard
            let existingSessionID,
            !existingSessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let controllerError = error as? NativeAgentRuntimeControllerError
        else {
            return false
        }
        switch controllerError {
        // Any controller startup/handshake failure while attempting to resume an
        // existing Claude session is safer to recover by starting fresh and
        // injecting a handoff than by hard-failing the run. Fresh starts do not
        // take this path because they have no existing session ID.
        case .processNotRunning,
             .inputWriteFailed,
             .initializationFailed,
             .invalidControlResponse,
             .controlRequestTimedOut:
            return true
        case .liveModelSwitchRequiresRestart, .configurationNotCurrent, .cancelledBeforeWrite:
            // Configuration/pre-write refusals are not evidence of a missing conversation.
            return false
        }
    }

    private func awaitSteeringInterruptSafePoint(
        session: AgentTabSession,
        runID: UUID,
        handler: ClaudeAgentToolTrackingHandler,
        timeoutSeconds: TimeInterval? = nil
    ) async -> SteeringInterruptSafePointResult {
        let effectiveTimeoutSeconds = timeoutSeconds ?? steeringInterruptSafePointTimeoutSeconds
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int64(effectiveTimeoutSeconds * 1000)))
        while true {
            guard session.runID == runID, session.runState.isActive else {
                return .cancelled
            }

            do {
                if let awaitNoActiveMCPTools {
                    let reachedLocalIdle = try await awaitOperationUntilDeadline(deadline: deadline) {
                        try await awaitNoActiveMCPTools(runID)
                    }
                    guard reachedLocalIdle else {
                        let snapshot = handler.explicitProviderToolResultAckSnapshot(for: runID)
                        let localCount = toolEndedCount(runID)
                        let stillActive = hasActiveMCPTools(runID) || hasActiveChildAgentRunWaits(runID)
                        logSteeringInterruptSafePointTimeout(
                            runID: runID,
                            snapshot: snapshot,
                            localCount: localCount,
                            stillActive: stillActive
                        )
                        return .timedOut(snapshot: snapshot, localCount: localCount, stillActive: stillActive)
                    }
                }

                let requiredAckCount = toolEndedCount(runID)
                let reachedAckParity = try await awaitOperationUntilDeadline(deadline: deadline) {
                    try await handler.awaitExplicitProviderToolResultAcks(
                        for: runID,
                        atLeast: requiredAckCount
                    )
                }
                let snapshot = handler.explicitProviderToolResultAckSnapshot(for: runID)
                let currentLocalCount = toolEndedCount(runID)
                let ordinaryMCPActive = hasActiveMCPTools(runID)
                let childWaitActive = hasActiveChildAgentRunWaits(runID)
                let stillActive = ordinaryMCPActive || childWaitActive

                guard reachedAckParity else {
                    logSteeringInterruptSafePointTimeout(
                        runID: runID,
                        snapshot: snapshot,
                        localCount: currentLocalCount,
                        stillActive: stillActive
                    )
                    return .timedOut(snapshot: snapshot, localCount: currentLocalCount, stillActive: stillActive)
                }

                if !stillActive,
                   currentLocalCount == requiredAckCount,
                   snapshot.ackCount >= requiredAckCount
                {
                    await Task.yield()
                    return .ready
                }

                guard ContinuousClock.now < deadline else {
                    logSteeringInterruptSafePointTimeout(
                        runID: runID,
                        snapshot: snapshot,
                        localCount: currentLocalCount,
                        stillActive: stillActive
                    )
                    return .timedOut(snapshot: snapshot, localCount: currentLocalCount, stillActive: stillActive)
                }
                try await Task.sleep(nanoseconds: 25_000_000)
            } catch is CancellationError {
                return .cancelled
            } catch {
                let snapshot = handler.explicitProviderToolResultAckSnapshot(for: runID)
                let localCount = toolEndedCount(runID)
                let stillActive = hasActiveMCPTools(runID) || hasActiveChildAgentRunWaits(runID)
                logSteeringInterruptSafePointTimeout(
                    runID: runID,
                    snapshot: snapshot,
                    localCount: localCount,
                    stillActive: stillActive,
                    error: error
                )
                return .timedOut(snapshot: snapshot, localCount: localCount, stillActive: stillActive)
            }
        }
    }

    private func awaitOperationUntilDeadline(
        deadline: ContinuousClock.Instant,
        operation: @escaping @MainActor () async throws -> Void
    ) async throws -> Bool {
        guard ContinuousClock.now < deadline else { return false }
        return try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { @MainActor in
                try await operation()
                return true
            }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                return false
            }
            let result = try await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    private func logSteeringInterruptSafePointTimeout(
        runID: UUID,
        snapshot: ClaudeAgentToolTrackingHandler.ExplicitProviderToolResultAckSnapshot,
        localCount: Int,
        stillActive: Bool,
        error: Error? = nil
    ) {
        let recent = snapshot.recentObservations.map { observation in
            "\(observation.toolName)#\(observation.invocationID?.uuidString ?? "nil"):\(observation.reason):\(observation.ackCountAfterEvent)"
        }.joined(separator: ", ")
        let errorDescription = error.map { String(describing: $0) } ?? "none"
        Self.logger.error(
            "Claude steering safe-point timed out runID=\(runID.uuidString, privacy: .public) localCount=\(localCount) ackCount=\(snapshot.ackCount) stillActive=\(stillActive) trackedRunID=\(snapshot.trackedRunID?.uuidString ?? "nil", privacy: .public) recent=\(recent, privacy: .public) error=\(errorDescription, privacy: .public)"
        )
    }

    /// Private evidence about the previous input, not a live usage reading. The runner retains
    /// at most one witness and may only use it for the native completion naming `inputID`.
    struct OverflowInputEvidence {
        let inputID: UUID
        let writer: AgentSessionRuntimeStore.WriterReceipt
        let intent: NativeSessionIntent
        let installation: UUID
        let controllerID: ObjectIdentifier
        let conversation: String
        let model: String
        let compactBoundary: UUID?
        let compactedAt: Date?
        let withdrawnVouchRevision: UInt64
    }

    func overflowInputEvidenceIsCurrent(_ evidence: OverflowInputEvidence, for session: AgentTabSession) -> Bool {
        !Task.isCancelled && evidence.writer.disposition(for: session) == .current
            && intentIsCurrent(evidence.intent, for: session)
            && session.selectedAgent == .claudeCode && session.selectedModelRaw == evidence.model
            && session.providerSessionID == evidence.conversation
            && session.claudeController.map { ObjectIdentifier($0) } == evidence.controllerID
            && controllerListeners[session.tabID]?.hasInstallation(evidence.installation) == true
            && session.claudeCompactBoundaryID == evidence.compactBoundary
            && session.contextCompactedAt == evidence.compactedAt
            && session.contextCountVouchRevision == evidence.withdrawnVouchRevision
            && session.claudeAcceptedHostTurnIDs == [evidence.inputID]
    }

    @discardableResult
    func sendClaudeNativeMessage(
        session: AgentTabSession,
        text: String,
        attachments _: [AgentFileAttachment],
        intent: NativeSessionIntent,
        allowsCatalogRouteControllerRecovery: Bool,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        providerControlCommand: AgentProviderControlCommand? = nil,
        selfCompactDispatchID: AgentSelfCompactionDispatchID? = nil,
        reinstallRunRoutingPolicy: (@MainActor () async -> Bool)? = nil,
        inputAttemptChanged: (@MainActor (Bool) -> Void)? = nil,
        providerLaunchInput: AgentProviderLaunchInput? = nil,
        routingLease: MCPBootstrapLease? = nil,
        inputResourcesAreCurrent callerResourcesAreCurrent: @escaping @MainActor () -> Bool = { true },
        validateInputResources: (@MainActor () async -> Bool)? = nil,
        overflowEvidence: (writer: AgentSessionRuntimeStore.WriterReceipt, accept: (OverflowInputEvidence) -> Void)? = nil
    ) async -> NativeSendOutcome {
        let inputResourcesAreCurrent = {
            callerResourcesAreCurrent() && providerLaunchInput?.isCurrent(for: session) != false
        }
        guard inputResourcesAreCurrent() else { return .failed(message: "The input resource generation changed before Claude dispatch.") }
        guard intentIsCurrent(intent, for: session) else { return .superseded }
        let isSelfNote = selfCompactDispatchID?.stage == .note
        let proactiveCompact = providerControlCommand?.claudeWakeCompaction
        let usesExistingControllerOnly = isSelfNote || proactiveCompact != nil
        let isMaintenance = providerControlCommand != nil || isSelfNote
        let auditTurnID = session.pendingTurnRuntimeAnchors.first?.userItemID
        var handler = toolHandler(for: session)
        handler.resetTurnState(for: session)

        // One logical dispatch spans the whole bounded controller-retry loop below: a recycled
        // controller is a transport retry of the *same* user turn, so every attempt must carry a
        // byte-equivalent oversight supplement rather than re-deciding per attempt.
        let promptDispatchID = AgentSessionLinkPromptDispatchID.claudeNativeSend(UUID())
        @discardableResult
        func invalidateWakeUsageAfterSend(_ controller: any NativeAgentRuntimeControlling, previousVouch: UInt64) -> UInt64? {
            // A new count can arrive while the stdin call is suspended. Only retire the vouch
            // that existed before the write, never a newer provider reading.
            if session.contextCountVouchRevision == previousVouch,
               intentIsCurrent(intent, for: session), sessionOwnsClaudeController(controller, for: session)
            {
                session.invalidateClaudeWakeUsage()
                return session.contextCountVouchRevision
            }
            return nil
        }
        /// A control command acts only on the conversation it was admitted for and never interrupts.
        /// A rebind, a fresh-start fallback after a failed resume (whose staged recovery handoff stays
        /// for the next ordinary turn), or a turn in flight all refuse it.
        func controlCommandRefusal(
            _ command: AgentProviderControlCommand,
            controller: any NativeAgentRuntimeControlling
        ) async -> NativeSendOutcome? {
            // The only suspension comes first; every identity fact is then checked synchronously, so
            // nothing can rebind between this answer and the caller's next step.
            let turnInFlight = await controller.hasTurnInFlight
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session),
                  command.claudeWakeCompaction?.isCurrent(for: session) != false
            else {
                return .superseded
            }
            // The admitted app-session incarnation: run preparation can suspend after the admitting
            // transaction's last fence, and a rebind may keep the provider conversation.
            guard session.persistentSessionBindingIdentity == command.expectedBinding,
                  !session.bindingTransitionInProgress
            else {
                return recordSendFailure(
                    "The session was rebound before the requested command could run, so it was not run.",
                    session: session,
                    intent: intent
                )
            }
            guard session.providerSessionID == command.expectedProviderConversation else {
                return recordSendFailure(
                    "Claude could not resume the conversation the requested command was for, so it was not run.",
                    session: session,
                    intent: intent
                )
            }
            guard !turnInFlight else {
                return recordSendFailure(
                    "Claude could not run the requested command because a provider turn is still in flight.",
                    session: session,
                    intent: intent
                )
            }
            return nil
        }
        /// The same refusal is reachable from three predicates that fail for different reasons and
        /// are indistinguishable in the UI, which cost a full diagnostic cycle. The bracketed code
        /// names the branch; it carries no identifiers or user content.
        func routeVerificationFailure(_ code: String) -> String {
            "\(session.selectedAgent.displayName) could not verify the exact RepoPrompt MCP route required for active oversight. No provider message was sent. Retry the run. \(Self.routeVerificationFailureMarkerPrefix)\(code)]"
        }

        @MainActor func prepareClearTurn(_ controller: any NativeAgentRuntimeControlling) async -> NativeSendOutcome? {
            if let providerControlCommand,
               let refusal = await controlCommandRefusal(providerControlCommand, controller: controller)
            {
                return refusal
            }
            // A control command never interrupts: it proceeds only when nothing is in flight.
            let turnIsClear = if isMaintenance {
                true
            } else {
                await interruptClaudeTurnIfNeeded(
                    session: session,
                    controller: controller,
                    handler: handler
                )
            }
            guard turnIsClear else {
                guard intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session)
                else {
                    return .superseded
                }
                return recordSendFailure(
                    "Claude native send failed because the active turn could not be interrupted safely.",
                    session: session,
                    intent: intent
                )
            }
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                return .superseded
            }
            return nil
        }

        @MainActor func recycleAndRefreshTracking(_ controller: any NativeAgentRuntimeControlling) async -> Bool {
            await recycleClaudeControllerForLaunchSettingsChange(
                session: session, existingController: controller,
                runtimeVariantChanged: effectiveClaudeRuntimeVariantChanged(for: session)
            )
            guard intentIsCurrent(intent, for: session) else { return false }
            await ensureClaudeToolTrackingIfNeeded(for: session, runID: intent.runID)
            handler = toolHandler(for: session)
            return true
        }

        @MainActor func refreshTrackingAfterRouteRetry() async -> Bool {
            guard intentIsCurrent(intent, for: session) else {
                hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                return false
            }
            await ensureClaudeToolTrackingIfNeeded(for: session, runID: intent.runID)
            handler = toolHandler(for: session)
            return true
        }

        @MainActor func acceptSentTurn(_ turnID: UUID, controller: any NativeAgentRuntimeControlling) async -> NativeSendOutcome {
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                if !sessionOwnsClaudeController(controller, for: session) {
                    await controller.shutdown()
                }
                return .superseded
            }
            session.acceptClaudeHostTurn(turnID)
            return .sent
        }

        // A controller this send launched (fresh start, or a replacement after a recycle) has a
        // RepoPrompt MCP child that may not have connected and committed its route yet, so its route
        // qualification may wait, boundedly, for the server-owned route token. A reused controller
        // never waits: a missing route there is a lost route and recycles at once, as before.
        var controllersLaunchedBySend: Set<ObjectIdentifier> = []
        var routeWaitSecondsSpent: TimeInterval = 0
        var hasRecycledAfterRouteWait = false

        for attempt in 0 ..< 3 {
            let controllerBeforeEnsure = session.claudeController.map { ObjectIdentifier($0 as AnyObject) }
            if isSelfNote {
                guard let selfCompactDispatchID,
                      session.selfCompactNoteDispatchIsCurrent(selfCompactDispatchID),
                      session.claudeController != nil,
                      !hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session, providerLaunchInput: providerLaunchInput),
                      session.providerSessionID == session.selfCompactState.active?.compactProviderConversation,
                      session.selfCompactState.active?.owner?.matchesLocalBinding(session) == true
                else { return .superseded }
            }
            if let proactiveCompact, !proactiveCompact.isCurrent(for: session) { return .superseded }
            switch usesExistingControllerOnly ? .ready : await ensureClaudeNativeSession(session: session, intent: intent, providerLaunchInput: providerLaunchInput, routingLease: routingLease, controlCommand: providerControlCommand?.isClaudeOverflowRecovery == true ? providerControlCommand : nil) {
            case .ready:
                break
            case let .failed(message):
                return recordSendFailure(message, session: session, intent: intent)
            case .superseded:
                return .superseded
            }
            guard intentIsCurrent(intent, for: session),
                  let controller = session.claudeController
            else {
                return .superseded
            }
            guard await retainRoutingCleanup(from: routingLease, on: controller, for: session),
                  inputResourcesAreCurrent(), intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else { return .superseded }
            let ensuredControllerID = ObjectIdentifier(controller as AnyObject)
            if ensuredControllerID != controllerBeforeEnsure {
                controllersLaunchedBySend.insert(ensuredControllerID)
            }

            // A provider control command was admitted against an idle target for one conversation. A
            // stale admission is refused here rather than interrupting work the overseer never had
            // authority to stop.
            if let providerControlCommand,
               let refusal = await controlCommandRefusal(providerControlCommand, controller: controller)
            {
                return refusal
            }

            if hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session, providerLaunchInput: providerLaunchInput) {
                if proactiveCompact != nil { return .superseded }
                if let refusal = await prepareClearTurn(controller) { return refusal }
                guard await recycleAndRefreshTracking(controller) else { return .superseded }
                continue
            }

            let hasActiveSession = await controller.hasActiveSession
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                return .superseded
            }
            guard hasActiveSession else {
                return recordSendFailure(
                    "Claude native send failed because the provider session is not active.",
                    session: session,
                    intent: intent
                )
            }

            if let refusal = await prepareClearTurn(controller) { return refusal }

            // Reconcile the lifetime reader before sending: an EOF/reset may have replaced
            // its stream even while the attempt's recoverable inbox remains reserved.
            await reconcileEventListener(for: session, controller: controller)
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                return .superseded
            }

            // A control command carries no oversight supplement, so its ordinary native route
            // and conversation fences suffice without the additional oversight route proof.
            // Steering (recovery disallowed) never waits: it must keep failing closed at once.
            let mayWaitForRoute = !isMaintenance
                && allowsCatalogRouteControllerRecovery
                && controllersLaunchedBySend.contains(ensuredControllerID)
            var routeWait: AgentSessionLinkExecutionRuntime.ProviderInputRouteWait?
            let routeWaitBudget = min(
                providerInputRouteWaitTimeoutSeconds,
                providerInputRouteTotalWaitBudgetSeconds - routeWaitSecondsSpent
            )
            if mayWaitForRoute, routeWaitBudget > 0 {
                routeWait = .init(timeout: routeWaitBudget) { [weak self] in
                    guard let self else { return false }
                    return intentIsCurrent(intent, for: session)
                        && sessionOwnsClaudeController(controller, for: session)
                }
            }
            let routeWaitStartedAt = Date()
            var routeReadiness = !isMaintenance
                ? await hostCapabilities.qualifyAgentSessionLinkProviderInputRoute(session, routeWait)
                : .notRequired
            if routeWait != nil {
                routeWaitSecondsSpent += Date().timeIntervalSince(routeWaitStartedAt)
            }
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                return .superseded
            }
            let requiresFinalRouteFence = !isMaintenance
            switch routeReadiness {
            case .notRequired, .ready:
                break
            case .cancelled, .superseded:
                hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                return .superseded
            case .unavailable:
                // A freshly launched controller whose route wait ran out (or whose send already
                // spent the total budget) recycles at most once per send; a reused controller's
                // missing route keeps the immediate recycle. Both stay inside the attempt bound.
                let routeWaitTimedOut = mayWaitForRoute
                if allowsCatalogRouteControllerRecovery,
                   attempt < 2,
                   !(routeWaitTimedOut && hasRecycledAfterRouteWait),
                   await recycleClaudeControllerForCatalogRouteRecovery(
                       session: session,
                       existingController: controller,
                       reinstallRunRoutingPolicy: reinstallRunRoutingPolicy
                   )
                {
                    if routeWaitTimedOut {
                        hasRecycledAfterRouteWait = true
                    }
                    guard await refreshTrackingAfterRouteRetry() else { return .superseded }
                    continue
                }
                hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                return recordSendFailure(
                    routeVerificationFailure("unavailable"),
                    session: session,
                    intent: intent
                )
            }

            // Validate launch settings before ordinary-turn configuration application below.
            // Application can suspend, so the complete snapshot is fenced again before dispatch.
            if hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session, providerLaunchInput: providerLaunchInput) {
                if proactiveCompact != nil { return .superseded }
                guard await recycleAndRefreshTracking(controller) else { return .superseded }
                continue
            }

            if requiresFinalRouteFence,
               !hostCapabilities.hasCurrentAgentSessionLinkProviderInputRoute(session, routeReadiness)
            {
                if allowsCatalogRouteControllerRecovery,
                   attempt < 2,
                   await recycleClaudeControllerForCatalogRouteRecovery(
                       session: session,
                       existingController: controller,
                       reinstallRunRoutingPolicy: reinstallRunRoutingPolicy
                   )
                {
                    guard await refreshTrackingAfterRouteRetry() else { return .superseded }
                    continue
                }
                hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                return recordSendFailure(
                    routeVerificationFailure("fence"),
                    session: session,
                    intent: intent
                )
            }

            let controllerID = ObjectIdentifier(controller)
            if appliedAutoEffortByTabID[session.tabID]?.controllerID != controllerID {
                appliedAutoEffortByTabID.removeValue(forKey: session.tabID)
            }
            let selectedProvider = session.selectedAgent
            let selectedModelRaw = session.selectedModelRaw
            let selectedModel = effectiveClaudeModel(for: session)
            let manualEffort = currentClaudeEffortLevel(for: session)
            func configurationIsCurrent() -> Bool {
                !Task.isCancelled
                    && intentIsCurrent(intent, for: session)
                    && sessionOwnsClaudeController(controller, for: session)
                    && session.selectedAgent == selectedProvider
                    && session.selectedModelRaw == selectedModelRaw
                    && effectiveClaudeModel(for: session) == selectedModel
                    && currentClaudeEffortLevel(for: session) == manualEffort
            }
            let autoEffort: ClaudeCodeEffortLevel? = {
                guard let autoEffortSelection,
                      autoEffortSelection.isCurrent(
                          provider: session.selectedAgent,
                          selectedModelRaw: session.selectedModelRaw,
                          manualEffortRaw: manualEffort.rawValue,
                          configuration: autoEffortConfigurationProvider()
                      ),
                      AutoEffortModelPolicy.claudeEfforts(
                          modelRaw: session.selectedModelRaw,
                          advertised: AgentModelCatalog.supportedClaudeEfforts(
                              forSelectedModelRaw: session.selectedModelRaw,
                              agentKind: session.selectedAgent
                          )
                      ).contains(autoEffortSelection.effortRaw)
                else { return nil }
                return ClaudeCodeEffortLevel.parse(autoEffortSelection.effortRaw)
            }()
            if !isMaintenance,
               autoEffortSelection != nil, autoEffort == nil, let auditTurnID
            {
                session.updateAutomationAudit(turnID: auditTurnID) {
                    if $0.autoEffort.decision == .selected {
                        $0.autoEffort.application = .fallbackToManual
                        $0.autoEffort.fallbackApplied = true
                    }
                }
                hostCapabilities.scheduleSave(session)
            }
            var configurationProof: NativeAgentRuntimeConfigurationProof?
            if !isMaintenance {
                var appliedAutoEffort = autoEffort
                let application: NativeAgentRuntimeConfigurationApplication
                do {
                    application = try await controller.applyModelAndEffortWithProof(
                        model: selectedModel,
                        effortLevel: autoEffort ?? manualEffort
                    )
                } catch {
                    // Only optional Auto may fall back, and only for the same still-current model.
                    // Application failure is not a missing conversation or fresh-start recovery.
                    guard configurationIsCurrent() else { return .superseded }
                    let applicationError = (error as? NativeAgentRuntimeConfigurationFailure)?.underlyingError ?? error
                    if case NativeAgentRuntimeControllerError.liveModelSwitchRequiresRestart = applicationError {
                        await recycleClaudeControllerForLaunchSettingsChange(
                            session: session, existingController: controller, runtimeVariantChanged: false
                        )
                        guard intentIsCurrent(intent, for: session) else { return .superseded }
                        await ensureClaudeToolTrackingIfNeeded(for: session, runID: intent.runID)
                        handler = toolHandler(for: session)
                        continue
                    }
                    guard autoEffort != nil, let failure = error as? NativeAgentRuntimeConfigurationFailure else {
                        return recordSendFailure(
                            "Claude could not apply model and effort before sending: \(error.localizedDescription)",
                            session: session,
                            intent: intent
                        )
                    }
                    do {
                        application = try await controller.applyModelAndEffortWithProof(
                            model: selectedModel,
                            effortLevel: manualEffort,
                            replacingFailure: failure
                        )
                        appliedAutoEffort = nil
                    } catch {
                        guard configurationIsCurrent() else { return .superseded }
                        return recordSendFailure(
                            "Claude could not restore manual effort before sending: \(error.localizedDescription)",
                            session: session,
                            intent: intent
                        )
                    }
                }
                // A landed Auto write still needs restoration, even when it cannot authorize a turn.
                if application == .appliedButSuperseded, let appliedAutoEffort,
                   sessionOwnsClaudeController(controller, for: session), appliedAutoEffortByTabID[session.tabID] == nil
                {
                    appliedAutoEffortByTabID[session.tabID] = (controllerID, appliedAutoEffort)
                }
                guard configurationIsCurrent() else { return .superseded }
                guard autoEffort == nil || autoEffortSelection?.isCurrent(
                    provider: session.selectedAgent,
                    selectedModelRaw: session.selectedModelRaw,
                    manualEffortRaw: manualEffort.rawValue,
                    configuration: autoEffortConfigurationProvider()
                ) == true
                else {
                    return recordSendFailure(
                        "Claude effort selection changed while applying configuration. No message was sent; retry the turn.",
                        session: session,
                        intent: intent
                    )
                }
                switch application {
                case let .applied(proof):
                    configurationProof = proof
                case .appliedButSuperseded, .superseded, .notReady:
                    return recordSendFailure(
                        "Claude model configuration is not current or ready. No message was sent; retry the turn.",
                        session: session,
                        intent: intent
                    )
                }
                if hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session, providerLaunchInput: providerLaunchInput) {
                    continue
                }
                if routeReadiness == .notRequired,
                   !hostCapabilities.hasCurrentAgentSessionLinkProviderInputRoute(session, routeReadiness)
                {
                    routeReadiness = await hostCapabilities.qualifyAgentSessionLinkProviderInputRoute(session, nil)
                    guard configurationIsCurrent() else { return .superseded }
                }
                if requiresFinalRouteFence,
                   !hostCapabilities.hasCurrentAgentSessionLinkProviderInputRoute(session, routeReadiness)
                {
                    return recordSendFailure(
                        routeVerificationFailure("configuration-fence"),
                        session: session,
                        intent: intent
                    )
                }
                if let appliedAutoEffort {
                    appliedAutoEffortByTabID[session.tabID] = (controllerID, appliedAutoEffort)
                } else {
                    appliedAutoEffortByTabID.removeValue(forKey: session.tabID)
                }
                if let auditTurnID, autoEffort != nil {
                    session.updateAutomationAudit(turnID: auditTurnID) {
                        $0.autoEffort.application = appliedAutoEffort == nil ? .fallbackToManual : .controlAccepted
                        $0.autoEffort.fallbackApplied = appliedAutoEffort == nil
                    }
                    hostCapabilities.scheduleSave(session)
                }
            }

            // A provider control command is exactly its fixed native text: no staged handoff, oversight
            // supplement, dispatch claim, instruction packaging, or audit — any of those would turn it
            // into ordinary prose. The supplement it skips stays owed to the next ordinary turn.
            if let providerControlCommand {
                if let dispatchID = providerControlCommand.selfCompactDispatchID {
                    let active = session.selfCompactState.active
                    guard dispatchID == selfCompactDispatchID,
                          dispatchID.stage == .compact,
                          active?.id == dispatchID.requestID,
                          active?.compactRunID == intent.runID,
                          active?.phase == .dispatchingCompact || active?.phase == .awaitingCompactTurn,
                          session.selfCompactDispatchIsCurrent?() != false
                    else { return .superseded }
                }
                // The last check before the write: the controller has no atomic idle-send, so this
                // narrows the window to the send call itself.
                if let refusal = await controlCommandRefusal(providerControlCommand, controller: controller) {
                    return refusal
                }
                if providerControlCommand.selfCompactDispatchID != nil,
                   session.selfCompactDispatchIsCurrent?() == false
                {
                    return .superseded
                }
                if proactiveCompact != nil {
                    guard inputResourcesAreCurrent(), session.claudeExpectedTurnIDs.isEmpty else { return .superseded }
                }
                do {
                    let previousVouch = session.contextCountVouchRevision
                    defer { invalidateWakeUsageAfterSend(controller, previousVouch: previousVouch) }
                    let turnID: UUID
                    if proactiveCompact != nil {
                        turnID = try await controller.sendIsolatedCompact(expectedConversation: providerControlCommand.expectedProviderConversation)
                    } else if providerControlCommand.isClaudeOverflowRecovery {
                        guard let active = session.selfCompactState.active, active.claudeOverflowHoldID != nil,
                              providerControlCommand.selfCompactDispatchID?.requestID == active.id,
                              active.compactProviderConversation == providerControlCommand.expectedProviderConversation
                        else { return .superseded }
                        turnID = try await controller.compactContext(expectedConversationID: providerControlCommand.expectedProviderConversation)
                    } else {
                        turnID = try await controller.sendUserMessage(providerControlCommand.providerText)
                    }
                    return await acceptSentTurn(turnID, controller: controller)
                } catch {
                    guard intentIsCurrent(intent, for: session),
                          sessionOwnsClaudeController(controller, for: session)
                    else {
                        if !sessionOwnsClaudeController(controller, for: session) {
                            await controller.shutdown()
                        }
                        return .superseded
                    }
                    return recordSendFailure(
                        "Claude native command failed: \(error.localizedDescription)",
                        session: session,
                        intent: intent
                    )
                }
            }

            if let dispatchID = selfCompactDispatchID, dispatchID.stage == .note {
                let active = session.selfCompactState.active
                guard active?.id == dispatchID.requestID,
                      active?.owner?.matchesLocalBinding(session) == true,
                      active?.phase == .dispatchingNote,
                      active?.compactProviderConversation == session.providerSessionID,
                      text == active.map({ AgentSelfCompactNoteEnvelope.frame($0.note) }),
                      await !(controller.hasTurnInFlight),
                      intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session),
                      session.selfCompactNoteDispatchIsCurrent(dispatchID)
                else { return .superseded }
                var state = session.selfCompactState
                guard state.noteWillAttempt(dispatchID) else { return .superseded }
                session.selfCompactState = state
                hostCapabilities.scheduleSave(session)
                do {
                    let previousVouch = session.contextCountVouchRevision
                    defer { invalidateWakeUsageAfterSend(controller, previousVouch: previousVouch) }
                    let turnID = try await controller.sendUserMessage(text)
                    state = session.selfCompactState
                    if state.noteAccepted(dispatchID) {
                        session.appendItem(AgentChatItem.selfCompactionNoteRestored(sequenceIndex: session.nextSequenceIndex))
                        hostCapabilities.requestUIRefresh(session, true)
                    }
                    session.selfCompactState = state
                    hostCapabilities.scheduleSave(session)
                    guard intentIsCurrent(intent, for: session),
                          sessionOwnsClaudeController(controller, for: session)
                    else { return .superseded }
                    session.acceptClaudeHostTurn(turnID)
                    return .sent
                } catch {
                    state = session.selfCompactState
                    _ = state.noteTransportFailed(dispatchID)
                    session.selfCompactState = state
                    hostCapabilities.scheduleSave(session)
                    return recordSendFailure(
                        "Claude continuation note delivery is uncertain: \(error.localizedDescription)",
                        session: session,
                        intent: intent
                    )
                }
            }

            var attemptedParkedNoteID: AgentSelfCompactionDispatchID?
            func recordOrdinaryDispatchAttempt() {
                guard let auditTurnID else { return }
                session.updateAutomationAudit(turnID: auditTurnID) {
                    $0.providerDispatchAttempted = true
                }
                hostCapabilities.scheduleSave(session)
            }
            do {
                let outboundText = hostCapabilities.prependPendingHandoff(text, session)
                var selfCompactState = session.selfCompactState
                if selfCompactState.cancelStaleParkedNote(for: session) {
                    session.selfCompactState = selfCompactState
                    hostCapabilities.scheduleSave(session)
                }
                let parked = session.selfCompactState.parkedNote.flatMap { candidate in
                    session.selfCompactNoteDispatchIsCurrent(candidate.dispatchID) ? candidate : nil
                }
                let textWithNote = parked.map { $0.frame + "\n\n" + outboundText } ?? outboundText
                // Applied after handoff composition and before delivery-mode packaging, so the
                // oversight supplement remains the final RepoPrompt envelope in the user-message
                // channel regardless of native-system or XML instruction delivery.
                let monitoring = hostCapabilities.decorateAgentSessionLinkPrompt(
                    textWithNote,
                    session,
                    promptDispatchID
                )
                // A lane-update dispatch has no base user instruction. If its required batch was
                // revoked, acknowledged, revision-fenced, or omitted by the shared budget, stop before
                // `sendUserMessage`; `.superseded` is the quiet no-provider-call outcome.
                defer { withExtendedLifetime(monitoring.quietMarkerProducerLifetime) {} }
                guard !monitoring.mustAbortDispatch else {
                    hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                    return .superseded
                }
                guard await providerLaunchInput?.validate(for: session) ?? true,
                      inputResourcesAreCurrent(), !Task.isCancelled, intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session), configurationIsCurrent(),
                      !requiresFinalRouteFence || hostCapabilities.hasCurrentAgentSessionLinkProviderInputRoute(session, routeReadiness),
                      await validateInputResources?() ?? true,
                      inputResourcesAreCurrent(), !Task.isCancelled, intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session), configurationIsCurrent(),
                      !requiresFinalRouteFence || hostCapabilities.hasCurrentAgentSessionLinkProviderInputRoute(session, routeReadiness)
                else {
                    hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                    return .superseded
                }
                let inputProof = await hostCapabilities.proveLocalInput(session, monitoring.claim)
                guard inputResourcesAreCurrent() else {
                    hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                    return .failed(message: "The input resource generation changed before Claude dispatch.")
                }
                guard !Task.isCancelled, intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session)
                else {
                    hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                    return .superseded
                }
                guard hostCapabilities.acquireAgentSessionLinkPhysicalDispatch(
                    session,
                    promptDispatchID
                ) else {
                    hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                    return .superseded
                }
                let instructions = agentModeInstructionInjection(for: session)
                guard let configurationProof,
                      configurationIsCurrent(),
                      !hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session, providerLaunchInput: providerLaunchInput),
                      !requiresFinalRouteFence || hostCapabilities.hasCurrentAgentSessionLinkProviderInputRoute(session, routeReadiness)
                else {
                    hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                    return .superseded
                }
                if let parked {
                    var state = session.selfCompactState
                    guard state.noteWillAttempt(parked.dispatchID) else { return .superseded }
                    attemptedParkedNoteID = parked.dispatchID
                    session.selfCompactState = state
                    hostCapabilities.scheduleSave(session)
                }
                let released = hostCapabilities.handoffLocalInput(session, promptDispatchID, monitoring.claim, inputProof)
                guard !released.mustAbortDispatch else { return .superseded }
                let oracle = session.oracleBackgroundAwareness.reserve(session: session, providerID: ObjectIdentifier(controller))
                defer { session.oracleBackgroundAwareness.release(oracle) }
                let ordinaryText = released.text(textWithNote)
                let providerBoundText = providerBoundUserMessage(oracle?.decorating(ordinaryText) ?? ordinaryText, instructions: instructions)
                let inputInbox = controllerListeners[session.tabID]?.subscription
                inputInbox?.beginInputHandoff()
                defer { inputInbox?.endInputHandoff() }
                inputAttemptChanged?(true)
                let previousVouch = session.contextCountVouchRevision
                let priorLoad = overflowEvidence == nil ? nil : AgentModeViewModel.observationContextLoad(for: session)
                let priorConversation = session.providerSessionID
                let priorModel = session.selectedModelRaw
                let priorBoundary = session.claudeCompactBoundaryID
                let priorCompactedAt = session.contextCompactedAt
                let installation = controllerListeners[session.tabID]?.installationWitness
                var withdrawnVouchRevision: UInt64?
                let turnID: UUID
                do {
                    defer { withdrawnVouchRevision = invalidateWakeUsageAfterSend(controller, previousVouch: previousVouch) }
                    turnID = try await controller.sendUserMessage(providerBoundText, configuration: configurationProof)
                }
                session.oracleBackgroundAwareness.accept(oracle)
                recordOrdinaryDispatchAttempt()
                if let parked {
                    var state = session.selfCompactState
                    if state.noteAccepted(parked.dispatchID) {
                        session.appendItem(AgentChatItem.selfCompactionNoteRestored(sequenceIndex: session.nextSequenceIndex))
                        hostCapabilities.requestUIRefresh(session, true)
                    }
                    session.selfCompactState = state
                    hostCapabilities.scheduleSave(session)
                }
                if let auditTurnID {
                    let acceptedAutoEffortRaw = appliedAutoEffortByTabID[session.tabID].flatMap { applied in
                        applied.controllerID == controllerID && applied.effort == autoEffort
                            ? applied.effort.rawValue : nil
                    }
                    session.updateAutomationAudit(turnID: auditTurnID) {
                        $0.recordClaudeTurnAccepted(
                            autoEffortRaw: acceptedAutoEffortRaw,
                            manualEffortRaw: manualEffort.rawValue
                        )
                    }
                    hostCapabilities.scheduleSave(session)
                }
                // The returned provider turn ID is the acceptance signal. Acknowledge before the
                // currency guard: even a locally superseded turn delivered this supplement.
                hostCapabilities.acceptAgentSessionLinkPromptClaim(session, monitoring.dispatchContext, released.claim)
                let outcome = await acceptSentTurn(turnID, controller: controller)
                if outcome == .sent, let overflowEvidence, let installation, let withdrawnVouchRevision,
                   let priorConversation, !priorConversation.isEmpty, priorLoad?.confidence == .exact,
                   ClaudeOverflowRecoveryPolicy.historyIsNearLimit(used: priorLoad?.usedTokens, window: priorLoad?.windowTokens)
                {
                    let evidence = OverflowInputEvidence(
                        inputID: turnID, writer: overflowEvidence.writer, intent: intent,
                        installation: installation, controllerID: ObjectIdentifier(controller),
                        conversation: priorConversation, model: priorModel, compactBoundary: priorBoundary,
                        compactedAt: priorCompactedAt, withdrawnVouchRevision: withdrawnVouchRevision
                    )
                    if overflowInputEvidenceIsCurrent(evidence, for: session) { overflowEvidence.accept(evidence) }
                }
                return outcome
            } catch NativeAgentRuntimeControllerError.configurationNotCurrent,
                NativeAgentRuntimeControllerError.cancelledBeforeWrite
            {
                inputAttemptChanged?(false)
                // The controller guarantees zero writes for these typed refusals. Undo only this
                // note's attempt marker, never a replacement's state or a transport failure.
                if let attemptedParkedNoteID {
                    var state = session.selfCompactState
                    if state.noteDefinitivelyNotAttempted(attemptedParkedNoteID) {
                        session.selfCompactState = state
                        hostCapabilities.scheduleSave(session)
                    }
                }
                hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                guard intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session)
                else { return .superseded }
                return recordSendFailure(
                    Self.inputNotSentMessage,
                    session: session,
                    intent: intent
                )
            } catch {
                recordOrdinaryDispatchAttempt()
                if let attemptedParkedNoteID {
                    var state = session.selfCompactState
                    _ = state.noteTransportFailed(attemptedParkedNoteID)
                    session.selfCompactState = state
                    hostCapabilities.scheduleSave(session)
                }
                hostCapabilities.recordAgentSessionLinkPhysicalDispatchFailure(session, promptDispatchID)
                guard intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session)
                else {
                    if !sessionOwnsClaudeController(controller, for: session) {
                        await controller.shutdown()
                    }
                    return .superseded
                }
                return recordSendFailure(
                    "Claude native send failed: \(error.localizedDescription)",
                    session: session,
                    intent: intent
                )
            }
        }

        return recordSendFailure(
            "Claude native send failed because launch settings changed repeatedly before dispatch.",
            session: session,
            intent: intent
        )
    }

    /// Replaces a retained Claude process whose MCP connection disappeared between turns.
    ///
    /// The provider message has not been attempted when this runs. Retiring the controller keeps the
    /// process run and captured provider session ID, so the next iteration resumes the same Claude
    /// conversation while establishing a fresh RepoPrompt MCP connection and exact catalog route.
    ///
    /// The retired process's MCP child consumed (or still holds) the run's one-shot admission
    /// policy, so the replacement's child would be refused without a fresh one.
    /// `reinstallRunRoutingPolicy` re-arms it after retirement and before the replacement launches;
    /// a refusal ends the recovery, since the replacement could not be admitted.
    private func recycleClaudeControllerForCatalogRouteRecovery(
        session: AgentTabSession,
        existingController: any NativeAgentRuntimeControlling,
        reinstallRunRoutingPolicy: (@MainActor () async -> Bool)?
    ) async -> Bool {
        guard let detached = detachClaudeController(
            existingController,
            from: session,
            removeToolTracking: true
        ) else {
            return false
        }
        if let owner = session.activeRunOwnership, session.isCurrentRunAttemptForCurrentBinding(owner) {
            session.recordRunProgress(ownership: owner, kind: .stageTransition, stage: .retrying, retryIntent: .applicationManaged)
        }
        _ = await retireClaudeController(
            detached,
            for: session,
            captureProviderSessionID: true
        )
        if let reinstallRunRoutingPolicy {
            return await reinstallRunRoutingPolicy()
        }
        return true
    }

    /// Prefix of the bracketed code every route-verification refusal ends with. Each such refusal
    /// happens before `sendUserMessage`, so nothing reached the provider.
    nonisolated static let routeVerificationFailureMarkerPrefix = "[route:"

    nonisolated static func isRouteVerificationFailure(_ message: String) -> Bool {
        message.contains(routeVerificationFailureMarkerPrefix)
    }

    private func recordSendFailure(
        _ message: String,
        session: AgentTabSession,
        intent: NativeSessionIntent
    ) -> NativeSendOutcome {
        guard intentIsCurrent(intent, for: session) else { return .superseded }
        if session.items.last?.kind != .error || session.items.last?.text != message {
            session.appendItem(
                AgentChatItem.error(
                    message,
                    sequenceIndex: session.nextSequenceIndex
                )
            )
        }
        session.isDirty = true
        hostCapabilities.requestUIRefresh(session, true)
        hostCapabilities.scheduleSave(session)
        return .failed(message: message)
    }

    private func interruptClaudeTurnIfNeeded(
        session: AgentTabSession,
        controller: any NativeAgentRuntimeControlling,
        handler: ClaudeAgentToolTrackingHandler
    ) async -> Bool {
        let hadTurnInFlight = await controller.hasTurnInFlight
        guard hadTurnInFlight else { return true }

        if let runID = session.runID {
            switch await awaitSteeringInterruptSafePoint(
                session: session,
                runID: runID,
                handler: handler
            ) {
            case .ready:
                break
            case let .timedOut(_, _, stillActive) where !stillActive:
                // Local MCP execution is already idle; a lagging provider ACK should not
                // bounce the queued steer if Claude accepts the native interrupt/resend.
                break
            case .cancelled, .timedOut:
                return false
            }
        }

        var permissionIDs = controllerListeners[session.tabID]?.pendingApprovalIDs ?? []
        if let approval = session.pendingApproval, case let .claudeControl(id) = approval.requestID {
            session.pendingApproval = nil
            if session.runState == .waitingForApproval {
                session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
                session.setRunningStatus("Thinking…", source: .transport)
                session.runState = .running
                hostCapabilities.requestUIRefresh(session, true)
            }
            if !permissionIDs.contains(id) { permissionIDs.append(id) }
        }
        for id in permissionIDs {
            controllerListeners[session.tabID]?.subscription?.cancelPendingApproval(id)
            await controller.respondToPermissionRequest(id: id, decision: .cancel)
            guard sessionOwnsClaudeController(controller, for: session) else { return false }
        }
        let interruptOutcome = await controller.interruptTurn(reason: "interrupt")
        switch interruptOutcome {
        case .acknowledged, .noTurnInFlight:
            return true
        case .timedOut, .failed:
            // Race tolerance: the active turn may have naturally completed after our
            // initial hasTurnInFlight check but before the interrupt was acknowledged.
            // Re-check and only proceed if the turn has already ended.
            let stillInFlight = await controller.hasTurnInFlight
            return !stillInFlight
        }
    }

    /// Detaches the current Claude controller and its tool tracker synchronously
    /// so a replacement run cannot be affected by the old controller's async cleanup.
    func prepareClaudeCancelSync(_ session: AgentTabSession) -> DetachedClaudeController? {
        guard session.selectedAgent.usesClaudeNativeRuntime else { return nil }
        invalidateControllerRetirement(for: session)
        let detached = session.claudeController.flatMap {
            detachClaudeController($0, from: session, removeToolTracking: true, preservingAttemptEvents: false)
        }
        if detached == nil {
            clearClaudeControllerLaunchMetadata(for: session)
        }
        // Force reset: user cancel / provider identity transition — no run
        // survives, and this synchronous path decides that authoritatively.
        AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        return detached
    }

    private func prepareClaudeProviderIdentityResetSync(
        _ session: AgentTabSession
    ) -> DetachedClaudeController? {
        let detached = prepareClaudeCancelSync(session)
        rotateClaudeRuntimeEpoch(for: session)
        invalidatePendingClaudeResumeTransfer(for: session)
        session.providerSessionID = nil
        session.providerCleanupHandle = nil
        return detached
    }

    func prepareFreshConversationAfterOverflow(_ session: AgentTabSession) {
        let detached = prepareClaudeProviderIdentityResetSync(session)
        beginClaudeResumeTransferIfNeeded(for: session, oldController: detached, captureProviderSessionID: false)
    }

    func handleProviderIdentityTransitionSync(
        session: AgentTabSession,
        from previousAgent: AgentProviderKind,
        to nextAgent: AgentProviderKind
    ) {
        guard previousAgent.usesClaudeNativeRuntime,
              !nextAgent.usesClaudeNativeRuntime || previousAgent != nextAgent
        else {
            return
        }
        let detached = prepareClaudeProviderIdentityResetSync(session)
        Task { await cancelClaudeRun(session, oldController: detached) }
    }

    func handleProviderIdentityTransition(
        session: AgentTabSession,
        from previousAgent: AgentProviderKind,
        to nextAgent: AgentProviderKind
    ) async {
        guard previousAgent.usesClaudeNativeRuntime,
              !nextAgent.usesClaudeNativeRuntime || previousAgent != nextAgent
        else {
            return
        }
        let detached = prepareClaudeProviderIdentityResetSync(session)
        await cancelClaudeRun(session, oldController: detached)
    }

    func prepareForConversationResetSync(_ session: AgentTabSession) {
        let detached = prepareClaudeCancelSync(session)
        invalidatePendingClaudeResumeTransfer(for: session)
        Task { await cancelClaudeRun(session, oldController: detached) }
    }

    @discardableResult
    func beginClaudeResumeTransferIfNeeded(
        for session: AgentTabSession,
        oldController: DetachedClaudeController?,
        captureProviderSessionID: Bool = true
    ) -> Task<NativeAgentRuntimeSessionRef, Never>? {
        guard let oldController else { return nil }
        guard pendingResumeTransferTasksByTabID[session.tabID] == nil else {
            let task = Task { @MainActor [self, session] in
                await cancelClaudeRunAndCaptureSessionRef(session, oldController: oldController)
            }
            retiredResumeTransferTasksByTabID[session.tabID, default: []].append(task)
            return task
        }
        let generation = UUID()
        pendingResumeTransferGenerationByTabID[session.tabID] = generation
        pendingResumeTransferEpochByTabID[session.tabID] = captureProviderSessionID ? oldController.contextEpoch : nil
        let task = Task { @MainActor [self, session] in
            await cancelClaudeRunAndCaptureSessionRef(session, oldController: oldController)
        }
        pendingResumeTransferTasksByTabID[session.tabID] = task
        return task
    }

    func awaitPendingClaudeResumeTransferIfNeeded(
        for session: AgentTabSession
    ) async {
        let retiredTasks = retiredResumeTransferTasksByTabID.removeValue(forKey: session.tabID) ?? []
        for task in retiredTasks {
            _ = await task.value
        }

        guard let task = pendingResumeTransferTasksByTabID[session.tabID],
              let generation = pendingResumeTransferGenerationByTabID[session.tabID]
        else {
            return
        }
        let sessionRef = await task.value
        guard pendingResumeTransferGenerationByTabID[session.tabID] == generation else {
            // Invalidated mid-await (moved to retired by a provider identity
            // reset or context clear); drain the retired latch so
            // hasPendingResumeTransfer cannot wedge.
            retiredResumeTransferTasksByTabID.removeValue(forKey: session.tabID)
            return
        }
        let contextEpoch = pendingResumeTransferEpochByTabID.removeValue(forKey: session.tabID)
        pendingResumeTransferTasksByTabID.removeValue(forKey: session.tabID)
        pendingResumeTransferGenerationByTabID.removeValue(forKey: session.tabID)
        // A transfer that outlives its provider context (forced switch whose
        // stop outlasted the managed-stop deadline, same-family switch such as
        // Claude → Claude-compatible, or a switch-back) must not write a Claude
        // session reference — or a destination-stamped cleanup handle — onto
        // the new provider context. The latch is already cleared above, so this
        // cannot wedge hasPendingResumeTransfer.
        guard session.selectedAgent.usesClaudeNativeRuntime,
              let contextEpoch,
              contextEpoch == claudeRuntimeEpochByTabID[session.tabID]
        else {
            retiredResumeTransferTasksByTabID.removeValue(forKey: session.tabID)
            return
        }
        updateProviderSessionIDIfNeeded(
            sessionRef.sessionID,
            for: session
        )
    }

    private func currentClaudeRuntimeEpoch(for session: AgentTabSession) -> UUID {
        if let epoch = claudeRuntimeEpochByTabID[session.tabID] {
            return epoch
        }
        let epoch = UUID()
        claudeRuntimeEpochByTabID[session.tabID] = epoch
        return epoch
    }

    /// Rotates the session's Claude runtime context epoch. Resume transfers
    /// stamped with the previous epoch can no longer pass the write guard, so a
    /// late detached-controller teardown cannot stamp its old session reference
    /// onto the new provider context. In-memory only; never persisted.
    func rotateClaudeRuntimeEpoch(for session: AgentTabSession) {
        claudeRuntimeEpochByTabID[session.tabID] = UUID()
    }

    #if DEBUG
        /// Registers a transfer the way a detached-controller teardown would, for tests that
        /// need the completion path without a live controller.
        func test_registerResumeTransfer(for session: AgentTabSession, controller: any NativeAgentRuntimeControlling) {
            test_registerResumeTransfer(
                for: session,
                oldController: test_makeDetachedClaudeController(for: session, controller: controller)
            )
        }

        /// Builds a detached controller the way `detachClaudeController` would: the current
        /// context epoch is captured into the owner at this point, not at registration.
        func test_makeDetachedClaudeController(
            for session: AgentTabSession,
            controller: any NativeAgentRuntimeControlling
        ) -> DetachedClaudeController {
            DetachedClaudeController(
                controller: controller,
                toolHandler: nil,
                contextEpoch: currentClaudeRuntimeEpoch(for: session)
            )
        }

        func test_registerResumeTransfer(for session: AgentTabSession, oldController: DetachedClaudeController) {
            beginClaudeResumeTransferIfNeeded(for: session, oldController: oldController)
        }
    #endif

    func hasPendingResumeTransfer(
        for session: AgentTabSession
    ) -> Bool {
        pendingResumeTransferTasksByTabID[session.tabID] != nil
            || retiredResumeTransferTasksByTabID[session.tabID]?.isEmpty == false
    }

    func invalidatePendingClaudeResumeTransfer(
        for session: AgentTabSession
    ) {
        if let task = pendingResumeTransferTasksByTabID[session.tabID] {
            retiredResumeTransferTasksByTabID[session.tabID, default: []].append(task)
        }
        pendingResumeTransferTasksByTabID.removeValue(forKey: session.tabID)
        pendingResumeTransferGenerationByTabID.removeValue(forKey: session.tabID)
        pendingResumeTransferEpochByTabID.removeValue(forKey: session.tabID)
    }

    /// Async cleanup for a synchronously detached controller after cancel.
    func cancelClaudeRun(
        _ session: AgentTabSession,
        oldController: DetachedClaudeController?
    ) async {
        guard let oldController else { return }
        _ = await cancelClaudeRunAndCaptureSessionRef(session, oldController: oldController)
    }

    private func cancelClaudeRunAndCaptureSessionRef(
        _ session: AgentTabSession,
        oldController: DetachedClaudeController
    ) async -> NativeAgentRuntimeSessionRef {
        let controller = oldController.controller
        for id in oldController.pendingPermissionIDs {
            await controller.respondToPermissionRequest(id: id, decision: .cancel)
        }
        let interruptOutcome = await controller.interruptTurn(reason: "interrupt")
        await stopToolTracking(oldController, for: session)
        if interruptOutcome == .acknowledged {
            // Give Claude ~200 ms to persist any in-flight state before we
            // tear down the process. The UI doesn't block on this — the
            // controller was already detached by prepareClaudeCancelSync.
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        let sessionRef = await controller.currentSessionRef()
        await controller.shutdown()
        return sessionRef
    }

    /// Final host drain has already captured this idle controller and its exact settlement
    /// receipt. Withdraw its listener before shutdown so expected EOF cannot masquerade as
    /// a provider failure, clear the original run identity, or enqueue a successor save.
    func finishControllerForHostDrain(_ controller: any NativeAgentRuntimeControlling, session: AgentTabSession) async {
        let handler: ClaudeAgentToolTrackingHandler?
        if sessionOwnsClaudeController(controller, for: session) {
            if let listener = controllerListeners.removeValue(forKey: session.tabID) {
                listener.isCurrent = { false }
                listener.retire()
            }
            handler = toolHandlerByTabID.removeValue(forKey: session.tabID)
        } else {
            handler = nil
        }
        await controller.shutdown()
        await handler?.stopTracking(for: session)
    }

    func shutdownClaudeSessionIfNeeded(_ session: AgentTabSession) async {
        guard session.claudeController != nil
            || hasPendingResumeTransfer(for: session)
            || session.selectedAgent.usesClaudeNativeRuntime
        else {
            return
        }
        await shutdownClaudeSession(session)
    }

    /// Tab/context-terminal shutdown with force semantics: every caller is
    /// tab-terminal (window/tab close, session delete, execution-location
    /// change), so any run present — including one that started during the
    /// awaits below — must not survive. Workspace-switch discard does not use
    /// this path; it transfers ownership synchronously via
    /// `detachForWorkspaceSwitchFinalizeSync` and retires the handle in the
    /// background.
    func shutdownClaudeSession(_ session: AgentTabSession) async {
        await awaitPendingClaudeResumeTransferIfNeeded(for: session)
        if let controller = session.claudeController {
            guard let detached = detachClaudeController(
                controller,
                from: session,
                removeToolTracking: true,
                preservingAttemptEvents: false
            ) else {
                return
            }
            guard await retireClaudeController(
                detached,
                for: session,
                captureProviderSessionID: true
            ) else {
                return
            }
        } else {
            invalidateControllerRetirement(for: session)
            clearClaudeControllerLaunchMetadata(for: session)
        }
        AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        await clearClaudeToolTracking(for: session)
    }

    /// Synchronous half of workspace-switch discard: transfers ownership of the
    /// session's Claude runtime (controller + tool tracker) into a detached
    /// handle and clears the coordinator's tab-scoped metadata for the tab.
    /// Runs on the main actor with no suspension, after all cancellation awaits
    /// and before the session map is cleared, so the captured handle is provably
    /// the discarded session's own. The caller retires the handle with
    /// `retireDetachedControllerForWorkspaceSwitch`.
    func detachForWorkspaceSwitchFinalizeSync(
        _ session: AgentTabSession
    ) -> DetachedClaudeController? {
        invalidateControllerRetirement(for: session)
        invalidatePendingClaudeResumeTransfer(for: session)
        let detached = session.claudeController.flatMap {
            detachClaudeController($0, from: session, removeToolTracking: true, preservingAttemptEvents: false)
        }
        if detached == nil {
            clearClaudeControllerLaunchMetadata(for: session)
        }
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        return detached
    }

    /// Background half of workspace-switch discard: retires a handle captured by
    /// `detachForWorkspaceSwitchFinalizeSync`. Instance-scoped only — reads no
    /// live session state and touches no tab-keyed coordinator registries, so a
    /// same-tab successor can never be affected. `discardedSession` is the
    /// discarded session object the tool tracker was correlated with; it is no
    /// longer reachable from the session map.
    func retireDetachedControllerForWorkspaceSwitch(
        _ detached: DetachedClaudeController,
        discardedSession session: AgentTabSession
    ) async {
        await detached.controller.shutdown()
        await stopToolTracking(detached, for: session)
    }

    private func clearClaudeToolTracking(
        for session: AgentTabSession
    ) async {
        guard let handler = toolHandlerByTabID.removeValue(forKey: session.tabID) else { return }
        await handler.stopTracking(for: session)
    }

    // MARK: - Tool Tracking Delegation

    /// Forwarding wrapper for callers that still reference the coordinator for provider tool calls.
    func handleClaudeProviderRepoPromptToolCall(
        invocationID: UUID?,
        toolName: String,
        argsJSON: String?,
        session: AgentTabSession
    ) {
        toolHandler(for: session).handleClaudeProviderRepoPromptToolCall(
            invocationID: invocationID,
            toolName: toolName,
            argsJSON: argsJSON,
            session: session
        )
    }

    /// Forwarding wrapper for callers that still reference the coordinator for suppression checks.
    func shouldSuppressClaudeProviderToolResult(
        toolName: String,
        argsJSON: String?,
        outputJSON: String,
        invocationID: UUID?,
        session: AgentTabSession
    ) -> Bool {
        toolHandler(for: session).shouldSuppressClaudeProviderToolResult(
            toolName: toolName,
            argsJSON: argsJSON,
            outputJSON: outputJSON,
            invocationID: invocationID,
            session: session
        )
    }

    // MARK: - Tool Tracking Public API

    /// Reset turn-scoped correlation state for the given session.
    func resetToolCorrelation(for session: AgentTabSession) {
        toolHandler(for: session).resetTurnState(for: session)
    }

    /// Forward a tracker tool call to the per-tab handler (used by tests and internal paths).
    func handleClaudeTrackerToolCall(
        invocationID: UUID,
        toolName: String,
        args: [String: Value]?,
        session: AgentTabSession
    ) {
        toolHandler(for: session).handleTrackerToolCall(
            invocationID: invocationID,
            toolName: toolName,
            args: args,
            session: session
        )
    }

    /// Forward a tracker tool result to the per-tab handler (used by tests and internal paths).
    func handleClaudeTrackerToolResult(
        invocationID: UUID,
        toolName: String,
        args: [String: Value]?,
        resultJSON: String,
        isError: Bool,
        session: AgentTabSession
    ) {
        toolHandler(for: session).handleTrackerToolResult(
            invocationID: invocationID,
            toolName: toolName,
            args: args,
            resultJSON: resultJSON,
            isError: isError,
            session: session
        )
    }

    // MARK: - Provider Stream Tool Event Handling

    /// Handle tool events from the Claude provider stream.
    /// Returns `true` when the event was consumed or suppressed.
    @discardableResult
    func handleToolStreamEvent(
        _ event: AgentToolStreamEvent,
        session: AgentTabSession
    ) -> Bool {
        toolHandler(for: session).handleProviderToolEvent(event, session: session)
    }

    private func effectiveClaudeRuntimePermission(
        for session: AgentTabSession
    ) -> ClaudeControllerLaunchPolicy {
        guard let providerBindingService else {
            return ClaudeControllerLaunchPolicy(
                permissionMode: session.permissionProfile.claudePermissionMode,
                allowNativeBashTool: session.permissionProfile == .mcpSafeDefaults ? false : nil,
                mcpStrictMode: session.permissionProfile == .mcpSafeDefaults ? true : nil
            )
        }
        let permissionMode = providerBindingService.runtimePermission(
            for: session.selectedAgent,
            profile: session.permissionProfile
        ).claudePermissionMode
        let preferences = providerBindingService.preferences
        return ClaudeControllerLaunchPolicy.resolve(
            permissionMode: permissionMode,
            profile: session.permissionProfile,
            defaults: preferences.defaults,
            securePermissions: preferences.securePermissions
        )
    }

    private func unsupportedAutoFallback(
        for session: AgentTabSession
    ) -> ClaudeAgentToolPreferences.UnsupportedAutoPermissionFallback {
        session.parentSessionID == nil ? .autoApproveEdits : .fullAccess
    }

    private func effectiveClaudePermissionResolution(
        for session: AgentTabSession,
        selectedModelRaw: String,
        runtimePermission: ClaudeControllerLaunchPolicy? = nil
    ) -> ClaudeAgentToolPreferences.PermissionModeResolution {
        ClaudeAgentToolPreferences.resolvePermissionMode(
            requestedMode: (runtimePermission ?? effectiveClaudeRuntimePermission(for: session)).permissionMode
                ?? session.permissionProfile.claudePermissionMode,
            agentKind: session.selectedAgent,
            selectedModelRaw: selectedModelRaw,
            unsupportedAutoFallback: unsupportedAutoFallback(for: session)
        )
    }

    private func effectiveClaudeModel(for session: AgentTabSession) -> String? {
        effectiveClaudeModel(selectedModelRaw: session.selectedModelRaw)
    }

    private func effectiveClaudeModel(selectedModelRaw: String) -> String? {
        let selectedRaw = selectedModelRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selectedRaw.isEmpty, selectedRaw != AgentModel.defaultModel.rawValue else {
            return nil
        }
        return selectedRaw
    }

    func currentClaudeEffortLevel(for session: AgentTabSession) -> ClaudeCodeEffortLevel {
        let supported = AgentModelCatalog.supportedClaudeEfforts(
            forSelectedModelRaw: session.selectedModelRaw,
            agentKind: session.selectedAgent
        )
        let pinned = Self.validatedMCPPinnedEffort(
            modelRaw: session.selectedModelRaw,
            agentKind: session.selectedAgent,
            pinnedEffortRaw: session.selectedReasoningEffortRaw,
            isMCPOriginated: session.isMCPOriginated
        )
        if let pinned {
            retainClaudeEffort(pinned, for: session)
            return pinned
        }
        if let selected = ClaudeCodeEffortLevel.parse(session.selectedClaudeEffortRaw),
           supported.contains(selected)
        {
            return selected
        }
        let stored = providerBindingService?.claudeEffortLevel(
            forModelRaw: session.selectedModelRaw,
            agentKind: session.selectedAgent
        ) ?? ClaudeAgentToolPreferences.effortLevel(
            forModelRaw: session.selectedModelRaw,
            agentKind: session.selectedAgent
        )
        let selected = Self.resolvedMCPPinnedEffort(
            modelRaw: session.selectedModelRaw,
            agentKind: session.selectedAgent,
            pinnedEffortRaw: session.selectedReasoningEffortRaw,
            isMCPOriginated: session.isMCPOriginated,
            stored: stored
        )
        retainClaudeEffort(selected, for: session)
        return selected
    }

    private func retainClaudeEffort(_ effort: ClaudeCodeEffortLevel, for session: AgentTabSession) {
        // A cold persisted session is only an index projection, not a saveable payload.
        guard session.operationAdmissionFailureMessage == nil else { return }
        guard session.selectedClaudeEffortRaw != effort.rawValue else { return }
        session.selectedClaudeEffortRaw = effort.rawValue
        session.isDirty = true
        hostCapabilities.scheduleSave(session)
    }

    static func resolvedMCPPinnedEffort(
        modelRaw: String,
        agentKind: AgentProviderKind,
        pinnedEffortRaw: String?,
        isMCPOriginated: Bool,
        stored: ClaudeCodeEffortLevel
    ) -> ClaudeCodeEffortLevel {
        validatedMCPPinnedEffort(
            modelRaw: modelRaw,
            agentKind: agentKind,
            pinnedEffortRaw: pinnedEffortRaw,
            isMCPOriginated: isMCPOriginated
        ) ?? validatedMCPPinnedEffort(
            modelRaw: modelRaw,
            agentKind: agentKind,
            pinnedEffortRaw: ClaudeModelSpecifier(raw: modelRaw).explicitEffortLevel?.rawValue,
            isMCPOriginated: true
        ) ?? stored
    }

    static func validatedMCPPinnedEffort(
        modelRaw: String,
        agentKind: AgentProviderKind,
        pinnedEffortRaw: String?,
        isMCPOriginated: Bool
    ) -> ClaudeCodeEffortLevel? {
        guard isMCPOriginated,
              let pinnedEffortRaw,
              let pinned = ClaudeCodeEffortLevel.parse(pinnedEffortRaw),
              AgentModelCatalog.supportedClaudeEfforts(
                  forSelectedModelRaw: modelRaw,
                  agentKind: agentKind
              ).contains(pinned)
        else { return nil }
        return pinned
    }

    private func agentModeInstructionInjection(for session: AgentTabSession) -> String {
        SystemPromptService.agentModePrompt(
            agentKind: session.selectedAgent,
            taskLabelKind: session.mcpControlContext?.taskLabelKind,
            codeMapsDisabled: GlobalSettingsStore.shared.globalCodeMapsDisabled()
        )
    }

    private func agentModeSystemPromptOverride(for session: AgentTabSession) -> String? {
        ClaudeAgentToolPreferences.agentModePromptDelivery().nativeSystemPromptOverride(
            instructions: agentModeInstructionInjection(for: session)
        )
    }

    private func providerBoundUserMessage(_ outboundText: String, instructions: String) -> String {
        ClaudeCompatiblePluginBridge.providerBoundUserMessage(
            outboundText,
            instructions: instructions,
            delivery: ClaudeAgentToolPreferences.agentModePromptDelivery()
        )
    }
}
