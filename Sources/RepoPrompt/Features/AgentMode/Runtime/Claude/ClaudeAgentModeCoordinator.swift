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

    typealias EnsureSessionOutcome = ClaudeEnsureSessionOutcome
    typealias NativeSendOutcome = ClaudeNativeSendOutcome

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

    enum SteeringInterruptSafePointResult {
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
        let controller: any NativeAgentRuntimeControlling
        let toolHandler: ClaudeAgentToolTrackingHandler?
        /// The Claude runtime context epoch captured when this controller was
        /// detached; travels with the owner so a late transfer registration
        /// cannot inherit a successor cancellation's epoch.
        let contextEpoch: UUID?
        let pendingPermissionIDs: [String]

        fileprivate init(
            controller: any NativeAgentRuntimeControlling,
            toolHandler: ClaudeAgentToolTrackingHandler?,
            contextEpoch: UUID?,
            pendingPermissionIDs: [String] = []
        ) {
            self.controller = controller
            self.toolHandler = toolHandler
            self.contextEpoch = contextEpoch
            self.pendingPermissionIDs = pendingPermissionIDs
        }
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

    var controllerListeners: [UUID: ClaudeControllerEventListener] = [:]
    private(set) weak var providerBindingService: AgentModeProviderBindingService?
    private(set) var hostCapabilities: HostCapabilities = .noOp
    private let windowID: Int
    private let workspacePathProvider: (AgentTabSession) throws -> String?
    private let claudeControllerFactory: ClaudeControllerFactory
    private let awaitNoActiveMCPTools: MCPToolIdleWaiter?
    private let toolEndedCount: MCPToolEndedCountProvider
    private let hasActiveMCPTools: MCPActiveToolQuery
    private let hasActiveChildAgentRunWaits: ActiveAgentRunWaitQuery
    private let steeringInterruptSafePointTimeoutSeconds: TimeInterval
    let autoEffortConfigurationProvider: @MainActor () -> AutoEffortConfiguration
    /// Longest single wait for the exact oversight route of a controller this send launched.
    private(set) var providerInputRouteWaitTimeoutSeconds: TimeInterval
    /// Cap on the total route waiting one send may do across its controller attempts.
    private(set) var providerInputRouteTotalWaitBudgetSeconds: TimeInterval

    /// Per-tab tool tracking handler for Claude sessions.
    /// Each tab gets its own handler instance to isolate correlation state across concurrent sessions.
    var toolHandlerByTabID: [UUID: ClaudeAgentToolTrackingHandler] = [:]
    /// Tracks only a temporary Auto effort applied to this exact live controller.
    /// The next ordinary turn restores the user's manual effort before dispatch.
    var appliedAutoEffortByTabID: [UUID: (controllerID: ObjectIdentifier, effort: ClaudeCodeEffortLevel)] = [:]
    private var controllerLaunchSettingsByTabID: [UUID: ControllerLaunchSettings] = [:]
    private var permissionUpdatesByTabID: [UUID: (id: UUID, task: Task<Void, Never>)] = [:]
    private var controllerRetirementGenerationByTabID: [UUID: UUID] = [:]
    var pendingResumeTransferTasksByTabID: [UUID: Task<NativeAgentRuntimeSessionRef, Never>] = [:]
    var pendingResumeTransferGenerationByTabID: [UUID: UUID] = [:]
    var pendingResumeTransferEpochByTabID: [UUID: UUID] = [:]
    var claudeRuntimeEpochByTabID: [UUID: UUID] = [:]
    var retiredResumeTransferTasksByTabID: [UUID: [Task<NativeAgentRuntimeSessionRef, Never>]] = [:]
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
    func updateProviderSessionIDIfNeeded(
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

    func reconcileEventListener(for session: AgentTabSession, controller: any NativeAgentRuntimeControlling) async {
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

    func toolHandler(for session: AgentTabSession) -> ClaudeAgentToolTrackingHandler {
        if let existing = toolHandlerByTabID[session.tabID] {
            existing.hooks = toolTrackingHooks
            return existing
        }
        let handler = ClaudeAgentToolTrackingHandler(hooks: toolTrackingHooks)
        toolHandlerByTabID[session.tabID] = handler
        return handler
    }

    func intentIsCurrent(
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

    func hasEffectiveClaudeControllerLaunchSettingsMismatch(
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

    func effectiveClaudeRuntimeVariantChanged(
        for session: AgentTabSession
    ) -> Bool {
        let runtimeVariant = session.selectedAgent.claudeRuntimeVariant ?? .standard
        return controllerLaunchSettingsByTabID[session.tabID].map { $0.runtimeVariant != runtimeVariant } ?? false
    }

    func recycleClaudeControllerForLaunchSettingsChange(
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

    func detachClaudeController(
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

    func clearClaudeControllerLaunchMetadata(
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

    func stopToolTracking(
        _ detached: DetachedClaudeController,
        for session: AgentTabSession
    ) async {
        await detached.toolHandler?.stopTracking(for: session)
    }

    @discardableResult
    func retireClaudeController(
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

    func invalidateControllerRetirement(for session: AgentTabSession) {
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

    func sessionOwnsClaudeController(
        _ controller: any NativeAgentRuntimeControlling,
        for session: AgentTabSession
    ) -> Bool {
        guard let currentController = session.claudeController else { return false }
        return ObjectIdentifier(currentController as AnyObject) == ObjectIdentifier(controller as AnyObject)
    }

    /// Transfer only originating resource ownership; callers repeat their full admission after
    /// this actor hop before any provider operation. An unsupported owned adapter fails closed.
    func retainRoutingCleanup(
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

    func awaitSteeringInterruptSafePoint(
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
}
