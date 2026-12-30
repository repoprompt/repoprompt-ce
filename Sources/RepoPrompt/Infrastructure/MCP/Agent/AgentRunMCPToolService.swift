import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptMCPToolOutput
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext

struct AgentRunStartSelection {
    let resolved: AgentMCPSelectionResolver.ResolvedSelection
    let routedTarget: AgentRoutingExecutableTarget?
    /// True only when Model Router itself selected the target/effort; false when standalone
    /// Usage Balancing substituted a peer (so Auto Effort stays eligible).
    var routedByModelRouter: Bool

    init(
        resolved: AgentMCPSelectionResolver.ResolvedSelection,
        routedTarget: AgentRoutingExecutableTarget?,
        routedByModelRouter: Bool? = nil
    ) {
        self.resolved = resolved
        self.routedTarget = routedTarget
        self.routedByModelRouter = routedByModelRouter ?? (routedTarget != nil)
    }

    func resolveParameters(_ value: Value?, workspacePath: String?) async throws -> [ACPModelParameterSelection] {
        // Resolve advertised parameters only after worktree preparation. Stored role pins
        // are captured with model selection; explicit request parameters take precedence.
        let explicit = try await AgentMCPModelParameterSupport.resolve(
            value: routedTarget == nil ? value : nil,
            agent: resolved.agentRaw.flatMap(AgentProviderKind.init(rawValue:)),
            modelRaw: resolved.modelRaw,
            workspacePath: workspacePath,
            oneShot: OpenCodeACPModelPollingService.liveOneShotObservation,
            cursorParameterSet: ACPModelParameterResolver.cursorParameterSet
        )
        return AgentMCPModelParameterSupport.merged(inherited: resolved.modelParameterSelections, explicit: explicit)
    }
}

@MainActor
struct AgentRunMCPToolService {
    typealias RequestMetadata = MCPRequestMetadata
    typealias HeartbeatOperation = @Sendable () async throws -> Value

    static func requireWritableWorkspaceAuthority(_ issue: DomainWorkspaceAuthorityIssue?) throws {
        guard let issue else { return }
        throw MCPError.invalidParams(issue.agentAdmissionMessage)
    }

    typealias StartRun = @MainActor (
        _ target: AgentModeViewModel.MCPSessionTarget,
        _ message: String,
        _ metadata: RequestMetadata,
        _ agentModeVM: AgentModeViewModel,
        _ agentRaw: String?,
        _ modelRaw: String?,
        _ reasoningEffortRaw: String?,
        _ taskLabelKind: AgentModelCatalog.TaskLabelKind?,
        _ workflow: AgentWorkflowDefinition?,
        _ expectedParentSessionID: UUID?,
        _ oracleReviewSource: AgentRunOracleReviewSource?,
        _ preserveRoutedInitialEffort: Bool,
        _ startExpiry: AgentRunStartExpiry?
    ) async throws -> AgentExternalMCPRunStarter.StartOutcome
    typealias ResolveOracleReviewLaunchSource = @MainActor (
        _ metadata: RequestMetadata,
        _ targetWindow: WindowState
    ) async throws -> ResolvedAgentRunOracleReviewLaunchSource

    static let defaultWaitTimeoutSeconds = MCPTimeoutPolicy.agentLifecycleDefaultWaitSeconds
    static let defaultStartTaskLabelKind: AgentModelCatalog.TaskLabelKind = .pair

    static func capturedDefaultWaitTimeoutSeconds(from store: GlobalSettingsStore = .shared) -> TimeInterval {
        TimeInterval(store.subagentDefaultWaitSeconds())
    }

    static func resolvedStartTimeoutSeconds(
        _ value: Value?,
        capturedDefaultWaitSeconds: TimeInterval
    ) throws -> TimeInterval {
        try resolvedLifecycleWaitTimeoutSeconds(value, capturedDefaultWaitSeconds: capturedDefaultWaitSeconds)
    }

    static func resolvedWaitTimeoutSeconds(
        _ value: Value?,
        capturedDefaultWaitSeconds: TimeInterval
    ) throws -> TimeInterval {
        try resolvedLifecycleWaitTimeoutSeconds(value, capturedDefaultWaitSeconds: capturedDefaultWaitSeconds)
    }

    static func resolvedSteerTimeoutSeconds(
        _ value: Value?,
        capturedDefaultWaitSeconds: TimeInterval
    ) throws -> TimeInterval {
        try resolvedLifecycleWaitTimeoutSeconds(value, capturedDefaultWaitSeconds: capturedDefaultWaitSeconds)
    }

    static func resolvedLifecycleWaitTimeoutSeconds(
        _ value: Value?,
        capturedDefaultWaitSeconds: TimeInterval
    ) throws -> TimeInterval {
        try AgentMCPToolHelpers.parseTimeoutSeconds(value) ?? capturedDefaultWaitSeconds
    }

    nonisolated static func agentRunExpiredSnapshot(sessionID: UUID) -> AgentRunMCPSnapshot {
        AgentRunMCPSnapshot.expired(
            sessionID: sessionID,
            statusText: agentRunExpiredHandleRecoveryNote
        )
    }

    static func defaultTaskLabelForStart(
        resolvedTabID: UUID?,
        workflow _: AgentWorkflowDefinition? = nil
    ) -> AgentModelCatalog.TaskLabelKind? {
        // `agent_run.start` creates a new session by default; when callers omit
        // `model_id`, resolve through the global Pair role default. Workflows do
        // not override that default. If a caller explicitly targets an existing
        // tab, leave that tab's current selection alone.
        resolvedTabID == nil ? defaultStartTaskLabelKind : nil
    }

    static func taskLabelKindForRouterOwnedStart(
        requestedModelID: String?,
        defaultTaskLabel: AgentModelCatalog.TaskLabelKind?
    ) -> AgentModelCatalog.TaskLabelKind? {
        guard let requestedModelID else { return defaultTaskLabel }
        let normalized = requestedModelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return defaultTaskLabel }
        return AgentModelCatalog.taskLabels.first(where: { $0.label == normalized })?.kind
    }

    static func shouldRouteModelForStart(
        requestedModelID: String?,
        hasExplicitModelParameters: Bool
    ) -> Bool {
        guard !hasExplicitModelParameters else { return false }
        guard let requestedModelID,
              !requestedModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return true }
        let normalized = requestedModelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return AgentModelCatalog.taskLabels.contains { $0.label == normalized }
    }

    static func resolveStartSelection(
        requestedModelID: String?,
        hasExplicitModelParameters: Bool,
        resolvedTabID: UUID?,
        message: String,
        workspaceID: UUID,
        availability: () -> AgentModelCatalog.AvailabilityContext,
        usageBalancingEnabled: () -> Bool,
        route: (_ task: String, _ baseline: AgentRoutingExecutableTarget?, _ allowUsageBalance: Bool) async throws -> (target: AgentRoutingExecutableTarget, routedByModelRouter: Bool)?
    ) async throws -> AgentRunStartSelection {
        let defaultTaskLabel = defaultTaskLabelForStart(resolvedTabID: resolvedTabID)
        let shouldRouteStart = shouldRouteModelForStart(
            requestedModelID: requestedModelID,
            hasExplicitModelParameters: hasExplicitModelParameters
        )
        func resolveBaseline() throws -> AgentMCPSelectionResolver.ResolvedSelection {
            try AgentMCPSelectionResolver.resolve(
                modelID: requestedModelID, defaultTaskLabel: defaultTaskLabel,
                availability: availability(), workspaceID: workspaceID
            )
        }
        let canBalanceStart = shouldRouteStart && resolvedTabID == nil && usageBalancingEnabled()
        let usageBaseline = canBalanceStart ? try? resolveBaseline() : nil
        let baselineTarget = usageBaseline.flatMap { value -> AgentRoutingExecutableTarget? in
            guard let agent = value.agentRaw, let model = value.modelRaw else { return nil }
            return .init(agentRaw: agent, modelRaw: model, reasoningEffortRaw: nil, modelParameters: value.modelParameterSelections)
        }
        if shouldRouteStart, let decision = try await route(
            message, baselineTarget, resolvedTabID == nil && usageBaseline?.usageBalancingEligible == true
        ) {
            let routed = decision.target
            return AgentRunStartSelection(
                resolved: .init(
                    agentRaw: routed.agentRaw,
                    modelRaw: routed.modelRaw,
                    taskLabelKind: taskLabelKindForRouterOwnedStart(
                        requestedModelID: requestedModelID, defaultTaskLabel: defaultTaskLabel
                    ),
                    modelParameterSelections: routed.modelParameters
                ),
                routedTarget: routed,
                routedByModelRouter: decision.routedByModelRouter
            )
        }
        return try AgentRunStartSelection(resolved: usageBaseline ?? resolveBaseline(), routedTarget: nil, routedByModelRouter: false)
    }

    let toolName: String
    var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    let captureRequestMetadata: () async -> RequestMetadata
    let requireTargetWindow: () throws -> WindowState
    let resolveRequestedTabID: (_ args: [String: Value]) throws -> UUID?
    let resolveSpawnParentSourceTabID: (_ metadata: RequestMetadata) async -> UUID?
    var resolveOracleReviewLaunchSource: ResolveOracleReviewLaunchSource = { _, _ in
        throw MCPError.internalError("agent_run.start Oracle launch-source resolution is not configured.")
    }

    var validateSpawnRouting: (_ metadata: RequestMetadata, _ sourceTabID: UUID?) async throws -> Void = { _, _ in }
    let resolveSpawnParentSessionID: (_ metadata: RequestMetadata, _ targetWindow: WindowState) async -> UUID?
    var resolveSpawnParentSessionIDFromSourceTabID: ((_ sourceTabID: UUID, _ targetWindow: WindowState) async -> UUID?)?
    let withHeartbeat: (_ connectionID: UUID?, _ tool: String, _ stage: String, _ message: String, _ operation: @escaping HeartbeatOperation) async throws -> Value
    var beginAgentRunWait: (_ metadata: RequestMetadata, _ sessionIDs: Set<UUID>, _ timeoutSeconds: TimeInterval) async -> AgentRunWaitScopeRegistration? = { _, _, _ in nil }
    var endAgentRunWait: (_ token: UUID, _ completion: AgentRunWaitScopeCompletion) async -> Void = { _, _ in }
    let startRun: StartRun

    var currentSnapshotProvider: (@Sendable (_ sessionID: UUID, _ agentModeVM: AgentModeViewModel) async -> AgentRunMCPSnapshot?)?
    #if DEBUG
        var testAgentModeViewModel: AgentModeViewModel?
        var testAfterTargetResolution: ((AgentModeViewModel.MCPSessionTarget) async -> Void)?
        var testBeforeExplicitTabWorktreeValidation: (() -> Void)?
        var testBeforeWorktreeBindingCommit: (() async -> Void)?
        var testBeforeProviderDispatch: (() async -> Void)?
        var testBeforeSteerDispatch: (() async -> Void)?
        var testAfterSteerDispatchBeforeBookkeeping: ((AgentModeViewModel.MCPSessionTarget?) async throws -> Void)?
        var testAfterProviderStartBeforeBookkeeping: (() async -> Void)?
        var testDispatchSteerInstruction: ((
            _ sessionID: UUID,
            _ text: String,
            _ workflow: AgentWorkflowDefinition?,
            _ agentModeVM: AgentModeViewModel
        ) async throws -> AgentModeViewModel.MCPInstructionDispatch)?
    #endif
    var vcsService: VCSService = .shared
    var gitTargetResolver: GitRepoTargetResolver = .init()

    var preBindingCommitObserver: AgentMCPStartWorktreeCoordinator.PreBindingCommitObserver? {
        #if DEBUG
            testBeforeWorktreeBindingCommit
        #else
            nil
        #endif
    }

    var startWorktreeCoordinator: AgentMCPStartWorktreeCoordinator {
        AgentMCPStartWorktreeCoordinator(
            operationName: "agent_run.start",
            vcsService: vcsService,
            gitTargetResolver: gitTargetResolver,
            preBindingCommitObserver: preBindingCommitObserver,
            startupPhaseEventSink: AppWorktreeStartupPhaseEventSink()
        )
    }

    /// An unrelated managed target uses the exact-link transaction, not child-session authority.
    /// Production wiring keeps its lease, idempotency ledger, redaction and final dispatch fences.
    var forwardOversightSteer: (([String: Value], RequestMetadata) async throws -> Value)?
    enum OversightSteerRouting: Error { case required(RequestMetadata) }

    enum Operation: String {
        case start, poll, wait, cancel, steer, respond
    }

    func resolveOperation(_ args: [String: Value]) throws -> Operation {
        let raw = normalizedString(args["op"])?.lowercased() ?? "wait"
        #if DEBUG
            if raw != "start", args["_worktree_startup_benchmark_token"] != nil {
                throw MCPError.invalidParams("The worktree startup benchmark token is only supported with agent_run op=start.")
            }
        #endif
        if raw != "start", startWorktreeCoordinator.containsArguments(args) {
            throw MCPError.invalidParams("agent_run worktree arguments are only supported with op=start.")
        }
        guard let operation = Operation(rawValue: raw) else {
            throw MCPError.invalidParams("Unsupported agent_run op '\(raw)'. Use start, poll, wait, cancel, steer, or respond.")
        }
        if args["expected_workspace_id"] != nil, (operation != .poll && operation != .steer) || args["session_ids"] != nil {
            throw MCPError.invalidParams("expected_workspace_id requires a single agent_run poll or steer.")
        }
        return operation
    }

    func execute(args: [String: Value]) async throws -> Value {
        let operation = try resolveOperation(args)
        if [.start, .steer, .respond].contains(operation), AgentWorkflowReference.isPresent(in: args) {
            let window = try requireTargetWindow()
            let workspaceID = window.workspaceManager.activeWorkspaceID
            let tabID = window.promptManager.activeComposeTabID
            try await AgentWorkflowReference.prepareCatalog()
            guard try requireTargetWindow() === window, !window.isClosing,
                  window.workspaceManager.activeWorkspaceID == workspaceID, window.promptManager.activeComposeTabID == tabID
            else { throw MCPError.invalidRequest("The destination changed while loading workflows.") }
        }
        switch operation {
        case .start:
            return try await executeStart(args: args)
        case .poll:
            return try await executeWait(args: args, forcePoll: true)
        case .wait:
            return try await executeWait(args: args)
        case .cancel:
            return try await executeCancel(args: args)
        case .steer:
            do {
                return try await executeSteer(args: args)
            } catch let OversightSteerRouting.required(metadata) {
                try Task.checkCancellation()
                guard let forwardOversightSteer else { throw AgentSessionTargetOperationGuard.denialError(reference: "target") }
                try Self.requireOversightSteerArguments(args)
                return try await forwardOversightSteer(args, metadata)
            }
        case .respond:
            return try await executeRespond(args: args)
        }
    }

    static func requireOversightSteerArguments(_ args: [String: Value]) throws {
        let allowedKeys: Set = ["op", "session_id", "message", "idempotency_key", "wait"]
        if let rejected = args.keys.sorted().first(where: {
            !allowedKeys.contains($0) || ($0 == "wait" && args[$0] != .bool(false))
        }) {
            throw MCPError.invalidParams("Managed lane steering uses agent_session_link steer. Rejected argument '\(rejected)': only op, session_id, message, idempotency_key, and literal wait=false are supported. Nothing was delivered.")
        }
    }

    #if DEBUG
        var testStartExpiryOverride: AgentRunStartExpiry?
    #endif

    nonisolated static func startBudgetSeconds(detach: Bool, timeoutSeconds: TimeInterval, capturedDefaultWaitSeconds: TimeInterval) -> TimeInterval {
        detach || timeoutSeconds <= 0 ? capturedDefaultWaitSeconds : timeoutSeconds
    }

    struct StartResult {
        let value: Value
        let sessionID: UUID
        let metadata: MCPRequestMetadata
        let delivery: AgentMCPInstructionDispatch
        let running: Bool
    }

    struct StartRequest {
        let message: String
        let workflow: AgentWorkflowDefinition?
        let worktree: AgentMCPStartWorktreeCoordinator.Request
        let detached: Bool
        let defaultWaitSeconds: TimeInterval
        let timeoutSeconds: TimeInterval
    }

    func parseStartRequest(_ args: [String: Value]) throws -> StartRequest {
        let message = try resolveMessage(args["message"], name: "message")
        let workflow = try AgentWorkflowReference.resolve(args: args)
        let worktreeStartRequest = try startWorktreeCoordinator.parseRequest(args: args)
        // start always creates a new session — reject explicit session_id
        if normalizedString(args["session_id"]) != nil {
            throw MCPError.invalidParams("agent_run.start always creates a new session. Use agent_run op=steer with session_id to continue an existing session.")
        }
        let detach = parseBool(args["detach"]) ?? false
        let capturedDefaultWaitSeconds = Self.capturedDefaultWaitTimeoutSeconds()
        let timeoutSeconds = try Self.resolvedStartTimeoutSeconds(
            args["timeout"],
            capturedDefaultWaitSeconds: capturedDefaultWaitSeconds
        )
        return .init(
            message: message, workflow: workflow, worktree: worktreeStartRequest, detached: detach,
            defaultWaitSeconds: capturedDefaultWaitSeconds, timeoutSeconds: timeoutSeconds
        )
    }

    func executeStart(args: [String: Value]) async throws -> Value {
        let request = try parseStartRequest(args)
        let targetWindow = try requireTargetWindow()
        let agentModeVM = targetWindow.agentModeViewModel
        return try await executeResolvedStart(request, operation: { expiry in
            try await performStart(
                args: args, message: request.message, workflow: request.workflow,
                worktreeStartRequest: request.worktree, targetWindow: targetWindow, expiry: expiry
            )
        }, expiredResult: { sessionID in
            StartResult(
                value: Self.startExpiryValue(sessionID: sessionID, agentModeVM: agentModeVM),
                sessionID: sessionID, metadata: .init(connectionID: nil, clientName: nil, windowID: nil),
                delivery: .startedRun, running: false
            )
        }, awaitStartedRun: { result in
            try await waitForStartedRun(request, result: result, read: windowReadAccess(agentModeVM, sessionIDs: [result.sessionID]))
        })
    }

    func executeResolvedStart(
        _ request: StartRequest,
        operation: @escaping @MainActor (AgentRunStartExpiry) async throws -> StartResult,
        expiredResult: (UUID) throws -> StartResult,
        awaitStartedRun: (StartResult) async throws -> Value
    ) async throws -> Value {
        var resolvedStartBudgetSeconds = Self.startBudgetSeconds(
            detach: request.detached, timeoutSeconds: request.timeoutSeconds, capturedDefaultWaitSeconds: request.defaultWaitSeconds
        )
        if let remainingSafe = MCPInvocationContextBridge.current?.budget?.remainingSafeSeconds() {
            resolvedStartBudgetSeconds = min(resolvedStartBudgetSeconds, remainingSafe)
        }
        let defaultExpiry = AgentRunStartExpiry(toolName: toolName, budgetSeconds: resolvedStartBudgetSeconds)
        #if DEBUG
            let expiry = testStartExpiryOverride ?? defaultExpiry
        #else
            let expiry = defaultExpiry
        #endif

        try expiry.throwIfExpired()
        let result = try await AgentRunStartBudget.run(expiry: expiry) {
            try await operation(expiry)
        } onExpiry: {
            guard let sessionID = expiry.activatedSessionID else { throw expiry.timeoutError }
            return try expiredResult(sessionID)
        }
        if request.detached || !result.running || request.timeoutSeconds <= 0 {
            return result.value
        }
        return try await MCPToolCallTiming.measure(.agentRunStartedWait) { try await awaitStartedRun(result) }
    }

    func waitForStartedRun(_ request: StartRequest, result: StartResult, read: RunReadAccess) async throws -> Value {
        try await waitForInterestingState(
            sessionID: result.sessionID, read: read, metadata: result.metadata,
            timeoutSeconds: request.timeoutSeconds, stage: "starting",
            message: "Waiting for the started run to finish or request input...",
            workflow: request.workflow, initialDelivery: result.delivery,
            anchorToIngress: false
        )
    }

    static func startExpiryValue(sessionID: UUID, agentModeVM: AgentModeViewModel) -> Value {
        startExpiryValue(startExpirySnapshot(sessionID: sessionID, agentModeVM: agentModeVM))
    }

    static func startExpiryValue(_ snapshot: AgentRunMCPSnapshot) -> Value {
        var object = snapshot.asObject()
        object["_meta"] = .object(["wait_result": .string(snapshot.isStartupPendingForMCPWait ? "startup_pending" : "timed_out")])
        return .object(object)
    }

    static func startExpirySnapshot(sessionID: UUID, agentModeVM: AgentModeViewModel) -> AgentRunMCPSnapshot {
        let runtime = AgentMCPCanonicalSessionResolver.readMCPRuntime(sessionID: sessionID, agentModeVM: agentModeVM)
        return startExpirySnapshot(
            sessionID: sessionID,
            live: runtime.mcpSnapshot(sessionID: sessionID),
            ownerSession: runtime.controlledWriter(sessionID: sessionID)?.session
        )
    }

    static func startExpirySnapshot(
        sessionID: UUID, live: AgentRunMCPSnapshot?, ownerSession: AgentTabSession?
    ) -> AgentRunMCPSnapshot {
        guard let live else { return .expired(sessionID: sessionID) }
        if let session = ownerSession, let epoch = session.mcpControlContext?.currentEpoch {
            let ownership = session.runState.isActive
                ? session.activeRunOwnership
                : session.lastTerminalCommitRevision?.ownership
            // Preparation alone leaves prior-run IDs/text visible; only this turn's attempt owns them.
            if ownership?.turnEpoch == epoch, live.runID != nil || !live.isStartupPendingForMCPWait {
                return live
            }
        }
        return AgentRunMCPSnapshot(
            sessionID: live.sessionID, runID: nil, tabID: live.tabID, sessionName: live.sessionName,
            agentRaw: live.agentRaw, agentDisplayName: live.agentDisplayName, modelRaw: live.modelRaw,
            reasoningEffortRaw: live.reasoningEffortRaw, modelParameterSelections: live.modelParameterSelections,
            status: .running, statusText: AgentRunMCPSnapshot.startupPendingStatusText,
            latestAssistantPreview: live.latestAssistantPreview,
            latestAssistantPreviewTotalCharacters: live.latestAssistantPreviewTotalCharacters,
            interaction: live.interaction, hookGate: live.hookGate,
            transcriptItemCount: live.transcriptItemCount, updatedAt: live.updatedAt,
            parentSessionID: live.parentSessionID, failureReason: live.failureReason,
            worktreeBindings: live.worktreeBindings, activeWorktreeMerges: live.activeWorktreeMerges,
            worktreeBindingState: live.worktreeBindingState, parentIsWorktreeBound: live.parentIsWorktreeBound
        )
    }

    func performStart(
        args: [String: Value], message: String, workflow: AgentWorkflowDefinition?,
        worktreeStartRequest: AgentMCPStartWorktreeCoordinator.Request,
        targetWindow: WindowState, expiry: AgentRunStartExpiry
    ) async throws -> StartResult {
        var worktreeStartupCorrelationID = UUID()
        var worktreeStartupFlags = WorktreeStartupFeatureFlags.current()
        var worktreeStartupServingControl = WorktreeStartupServingControl.automatic
        #if DEBUG
            var worktreeStartupBenchmarkToken: UUID?
        #endif
        try expiry.throwIfExpired()
        let metadata = await captureRequestMetadata()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_run.start.")
        }
        guard workspace.isSystemWorkspace == false else {
            throw MCPError.invalidParams("Cannot start an agent run from the default system workspace. Open or select a project workspace and try again.")
        }
        try await Self.requireWritableWorkspaceAuthority(
            targetWindow.workspaceManager.domainAuthorityAdmissionIssue(for: workspace.id)
        )

        let agentModeVM = targetWindow.agentModeViewModel
        let parentSourceTabID = await resolveSpawnParentSourceTabID(metadata)
        #if DEBUG
            perfRecorder.event("mcp.routing.agentRunStartResolvedSource", tabID: parentSourceTabID, fields: [
                "connectionID": metadata.connectionID?.uuidString ?? "nil",
                "clientName": metadata.clientName ?? "nil",
                "windowID": metadata.windowID.map(String.init) ?? "nil",
                "parentSourceTabID": parentSourceTabID?.uuidString ?? "nil",
                "inheritWorktreeBindings": String(worktreeStartRequest.inheritsParentWorktreeBindings(for: .newSession)),
                "workflowID": workflow?.id ?? "nil",
                "workflowName": workflow?.displayName ?? "nil"
            ])
        #endif
        try await validateSpawnRouting(metadata, parentSourceTabID)
        try agentModeVM.mcpValidateAgentRunSpawnAllowed(sourceTabID: parentSourceTabID)
        let spawnParentSessionID: UUID? = if let parentSourceTabID,
                                             let resolveSpawnParentSessionIDFromSourceTabID
        {
            await resolveSpawnParentSessionIDFromSourceTabID(parentSourceTabID, targetWindow)
        } else {
            await resolveSpawnParentSessionID(metadata, targetWindow)
        }
        let resolvedTabID = try resolveRequestedTabID(args)
        let residentActivationTarget: MCPResidentTarget? = if let resolvedTabID,
                                                              let existingID = agentModeVM.session(for: resolvedTabID, createIfNeeded: false)?.activeAgentSessionID
        {
            // Spawn routing and workspace authority were validated above; retain that policy.
            try await agentModeVM.mcpPreflightResidentActivation(sessionID: existingID)
        } else {
            nil
        }
        #if DEBUG
            perfRecorder.event("mcp.routing.agentRunStartParentResolved", tabID: parentSourceTabID, fields: [
                "connectionID": metadata.connectionID?.uuidString ?? "nil",
                "windowID": metadata.windowID.map(String.init) ?? "nil",
                "parentSourceTabID": parentSourceTabID?.uuidString ?? "nil",
                "parentSessionID": spawnParentSessionID?.uuidString ?? "nil",
                "inheritWorktreeBindings": String(worktreeStartRequest.inheritsParentWorktreeBindings(for: .newSession)),
                "requestedTabID": resolvedTabID?.uuidString ?? "nil"
            ])
        #endif
        // A non-nil spawn source is only returned for a routed Agent Mode invocation.
        // Never degrade such a nested start into an orphan when its validated
        // parent Agent session has disappeared or cannot be recovered.
        if parentSourceTabID != nil, spawnParentSessionID == nil {
            throw MCPError.invalidParams("agent_run.start was routed from an Agent Mode run, but RepoPrompt could not resolve its parent Agent session. Refusing to create an unparented run; reconnect the agent MCP client or retry after the source session is active.")
        }

        func requireWorkflow(_ role: AgentModelCatalog.TaskLabelKind?) throws {
            let existingParent = resolvedTabID.flatMap { agentModeVM.session(for: $0, createIfNeeded: false)?.parentSessionID }
            if case let .unavailable(reason) = AgentWorkflowAvailability.current(
                workflow, sessionPolicy: .init(taskLabelKind: role, isParented: spawnParentSessionID != nil || existingParent != nil, isMCPControlled: true)
            ) { throw MCPError.invalidRequest(reason.message) }
        }
        try requireWorkflow(Self.taskLabelKindForRouterOwnedStart(
            requestedModelID: normalizedString(args["model_id"]), defaultTaskLabel: Self.defaultTaskLabelForStart(resolvedTabID: resolvedTabID)
        ))
        // Freeze the source before model validation or target creation. Later selection/worktree
        // mutations must not alter the child run's delegated review packaging.
        let oracleLaunchSource = try await resolveOracleReviewLaunchSource(metadata, targetWindow)
        if let parentSourceTabID {
            guard oracleLaunchSource.snapshot.tabID == parentSourceTabID,
                  oracleLaunchSource.source.sourceAgentSessionID == spawnParentSessionID
            else {
                throw MCPError.invalidParams(
                    "agent_run.start conversation-parent routing does not match its immutable Oracle packaging source. Refusing to create the child run."
                )
            }
        }

        let startSelection: AgentRunStartSelection
        do {
            startSelection = try await MCPToolCallTiming.measure(.agentRunStartSelection) {
                try await Self.resolveStartSelection(
                    requestedModelID: normalizedString(args["model_id"]), hasExplicitModelParameters: args["model_parameters"] != nil,
                    resolvedTabID: resolvedTabID, message: message, workspaceID: workspace.id,
                    availability: { targetWindow.apiSettingsViewModel.agentModeAvailabilityContext },
                    usageBalancingEnabled: { agentModeVM.modelRouterSettingsStore.usageBalancingConfiguration().enabled }
                ) { task, baseline, allowUsageBalance in
                    try await agentModeVM.routeSubagentDecisionIfEnabled(
                        task: task, surface: .general, baseline: baseline, allowUsageBalance: allowUsageBalance
                    ).map { ($0.target, $0.routedByModelRouter) }
                }
            }
        } catch {
            throw MCPError.invalidParams(error.localizedDescription)
        }
        let selection = startSelection.resolved
        let routedReasoningEffortRaw = startSelection.routedTarget?.reasoningEffortRaw
        let routerSelectedTarget = startSelection.routedByModelRouter
        #if DEBUG
            if let routed = startSelection.routedTarget {
                perfRecorder.event("modelRouter.subagent.selected", fields: [
                    "entryPoint": "agent_run.start",
                    "provider": routed.agentRaw,
                    "model": routed.modelRaw,
                    "effort": routed.reasoningEffortRaw ?? "provider-default",
                    "overrodeRequestedModel": "false"
                ])
            }
        #endif

        #if DEBUG
            if let rawToken = normalizedString(args["_worktree_startup_benchmark_token"]) {
                guard let token = UUID(uuidString: rawToken) else {
                    throw MCPError.invalidParams("Invalid worktree startup benchmark token.")
                }
                do {
                    guard case .create = worktreeStartRequest.mode,
                          worktreeStartRequest.path == nil,
                          !worktreeStartRequest.allowExternalPath
                    else {
                        throw DebugWorktreeStartupBenchmarkError.startIdentityMismatch
                    }
                    let preflight = try WorktreeStartupBenchmarkDiagnostics.shared.preflight(token: token)
                    let scope = preflight.expectedStart.rootIdentity.scope
                    let actualContextID = metadata.tabContextHint?.tabID
                        ?? targetWindow.promptManager.activeComposeTabID
                    guard scope.windowID == targetWindow.windowID,
                          scope.workspaceID == workspace.id,
                          scope.contextID == actualContextID
                    else { throw DebugWorktreeStartupBenchmarkError.invalidScope }
                    worktreeStartupBenchmarkToken = token
                    worktreeStartupCorrelationID = preflight.correlationID
                    worktreeStartupFlags = preflight.flags
                    worktreeStartupServingControl = preflight.servingControl
                } catch let error as DebugWorktreeStartupBenchmarkError {
                    throw MCPError.invalidParams("Worktree startup benchmark token rejected (\(error.code)).")
                }
            }
        #endif

        let sessionName = normalizedString(args["session_name"])
        let usesRoutedParentSource = parentSourceTabID != nil
        // Main's resident activation fence is decided before any delegated spawn admission.
        if let residentActivationTarget {
            try agentModeVM.mcpRequireResidentActivationFence(residentActivationTarget)
        }
        // Scope-only: when this start adds a member to a delegation scope (a new tab, an empty tab, or
        // a `tab_id` whose session has no tree placement and will take this spawn parent), the scope's
        // guardrails apply and the session auto-joins. An already-placed session (adopted, spawned, a
        // lane) is never stamped, another overseer's lane is not moved between scopes, and a scope
        // anchor is never grafted. `nil` for every other caller, whose start is unchanged.
        let spawnAdmission = spawnParentSessionID == nil
            ? nil
            : try DelegationSpawnAdmission.admitOrThrow(
                creatorSessionID: spawnParentSessionID,
                target: agentModeVM.delegationSpawnTarget(tabID: resolvedTabID, creatorSessionID: spawnParentSessionID)
            )
        defer { DelegationSpawnAdmission.finish(spawnAdmission) }
        try requireWorkflow(selection.taskLabelKind)
        let target = try await MCPToolCallTiming.measure(.agentRunStartTarget) {
            try await agentModeVM.mcpResolveOrCreateSessionTarget(
                tabID: resolvedTabID, sessionID: nil, createIfNeeded: true,
                sessionName: sessionName,
                parentSessionID: spawnParentSessionID,
                inheritWorktreeBindings: usesRoutedParentSource
                    ? false
                    : worktreeStartRequest.inheritsParentWorktreeBindings(for: resolvedTabID == nil ? .newSession : .existingSession),
                expectedWorkspaceID: workspace.id
            )
        }
        guard let targetSessionID = target.sessionID else {
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw MCPError.internalError("agent_run.start target did not resolve a session ID.")
        }
        await DelegationSpawnAdmission.stamp(
            spawnAdmission, newSessionID: targetSessionID, viewModel: agentModeVM,
            creationHandle: target.creationHandle
        )
        // The new member is visible to the projector now; the reservation is not held through the run.
        DelegationSpawnAdmission.finish(spawnAdmission)
        #if DEBUG
            if worktreeStartupBenchmarkToken != nil {
                do {
                    let diagnostics = WorktreeStartupBenchmarkDiagnostics.shared
                    try diagnostics.registerRecoverableStartTarget(
                        correlationID: worktreeStartupCorrelationID,
                        target: target
                    )
                    try diagnostics.requireRecoverableStartNotAborted(
                        correlationID: worktreeStartupCorrelationID
                    )
                } catch {
                    try? WorktreeStartupBenchmarkDiagnostics.shared.recordRecoverableStartPhase(
                        correlationID: worktreeStartupCorrelationID,
                        phase: .discardRequested,
                        errorCategory: "target_registration"
                    )
                    let discardResult = await agentModeVM.mcpDiscardSessionTarget(target)
                    if discardResult == .complete {
                        try? WorktreeStartupBenchmarkDiagnostics.shared.recordRecoverableStartPhase(
                            correlationID: worktreeStartupCorrelationID,
                            phase: .discardCompleted,
                            providerRunActive: false
                        )
                    }
                    throw error
                }
            }
        #endif
        let worktreeStartupContext = WorktreeStartupContext(
            agentSessionID: targetSessionID,
            correlationID: worktreeStartupCorrelationID,
            flags: worktreeStartupFlags,
            servingControl: worktreeStartupServingControl
        )
        WorktreeStartupInstrumentation.record(.agentRunStarted, context: worktreeStartupContext)
        var expectedRoutedWorktreeBindings: [AgentSessionWorktreeBinding]?
        var expectedExplicitTabWorktreeSource: (
            tabID: UUID,
            sessionID: UUID,
            bindings: [AgentSessionWorktreeBinding]
        )?
        let effectiveParentWorktreeInheritance = worktreeStartRequest.inheritsParentWorktreeBindings(
            for: target.creationHandle == nil ? .existingSession : .newSession
        )
        do {
            try expiry.throwIfExpired()
            #if DEBUG
                await testAfterTargetResolution?(target)
            #endif
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id
            )
            if effectiveParentWorktreeInheritance,
               let parentSourceTabID,
               let spawnParentSessionID
            {
                expectedRoutedWorktreeBindings = try agentModeVM.mcpReconcileRoutedSpawnWorktreeBindings(
                    sourceTabID: parentSourceTabID,
                    expectedParentSessionID: spawnParentSessionID,
                    target: target
                )
            } else if effectiveParentWorktreeInheritance,
                      parentSourceTabID == nil,
                      spawnParentSessionID == nil,
                      oracleLaunchSource.snapshot.route == .explicitTabContext,
                      let sourceAgentSessionID = oracleLaunchSource.snapshot.sourceAgentSessionID
            {
                guard case let .captured(capturedSource) = oracleLaunchSource.source else {
                    throw MCPError.invalidParams(
                        "agent_run.start cannot inherit the explicit-tab worktree because its frozen launch source is unavailable."
                    )
                }
                guard capturedSource.sourceTabID == oracleLaunchSource.snapshot.tabID,
                      capturedSource.sourceAgentSessionID == sourceAgentSessionID
                else {
                    throw MCPError.invalidParams(
                        "agent_run.start cannot inherit the explicit-tab worktree because its frozen launch source identity does not match the launch snapshot."
                    )
                }
                let capturedBindings = capturedSource.sourceWorktreeBindings
                try agentModeVM.mcpReconcileExplicitTabSpawnWorktreeBindings(
                    sourceTabID: oracleLaunchSource.snapshot.tabID,
                    expectedSourceSessionID: sourceAgentSessionID,
                    expectedBindings: capturedBindings,
                    target: target
                )
                expectedExplicitTabWorktreeSource = (
                    oracleLaunchSource.snapshot.tabID,
                    sourceAgentSessionID,
                    capturedBindings
                )
            }
            #if DEBUG
                if let worktreeStartupBenchmarkToken {
                    try await WorktreeStartupBenchmarkDiagnostics.currentPendingStartTaskLocal.withValue(
                        DebugWorktreeStartupBenchmarkPendingStart(
                            token: worktreeStartupBenchmarkToken,
                            startAttemptID: UUID()
                        )
                    ) {
                        try await startWorktreeCoordinator.prepare(
                            request: worktreeStartRequest,
                            target: target,
                            targetWindow: targetWindow,
                            expectedWorkspaceID: workspace.id,
                            startupContext: worktreeStartupContext
                        )
                    }
                } else {
                    try await startWorktreeCoordinator.prepare(
                        request: worktreeStartRequest,
                        target: target,
                        targetWindow: targetWindow,
                        expectedWorkspaceID: workspace.id,
                        startupContext: worktreeStartupContext
                    )
                }
            #else
                try await startWorktreeCoordinator.prepare(
                    request: worktreeStartRequest,
                    target: target,
                    targetWindow: targetWindow,
                    expectedWorkspaceID: workspace.id,
                    startupContext: worktreeStartupContext
                )
            #endif
            if let expectedRoutedWorktreeBindings,
               let spawnParentSessionID
            {
                try agentModeVM.mcpRequireRoutedSpawnWorktreeBindings(
                    expectedRoutedWorktreeBindings,
                    expectedParentSessionID: spawnParentSessionID,
                    target: target
                )
            }
            #if DEBUG
                if expectedExplicitTabWorktreeSource != nil {
                    testBeforeExplicitTabWorktreeValidation?()
                }
            #endif
            if let expectedExplicitTabWorktreeSource {
                try agentModeVM.mcpRequireExplicitTabSpawnWorktreeBindings(
                    sourceTabID: expectedExplicitTabWorktreeSource.tabID,
                    expectedSourceSessionID: expectedExplicitTabWorktreeSource.sessionID,
                    expectedBindings: expectedExplicitTabWorktreeSource.bindings,
                    target: target
                )
            }
        } catch {
            WorktreeStartupInstrumentation.record(
                .failed,
                context: worktreeStartupContext,
                fallback: error is CancellationError ? .cancellation : nil
            )
            #if DEBUG
                if worktreeStartupBenchmarkToken != nil {
                    let category = error is CancellationError
                        ? "cancellation"
                        : (error as? DebugWorktreeStartupBenchmarkError) == .startAborted
                        ? "abort_requested"
                        : "worktree_preparation"
                    try? WorktreeStartupBenchmarkDiagnostics.shared.recordRecoverableStartPhase(
                        correlationID: worktreeStartupCorrelationID,
                        phase: .failed,
                        providerRunActive: false,
                        errorCategory: category
                    )
                    try? WorktreeStartupBenchmarkDiagnostics.shared.recordRecoverableStartPhase(
                        correlationID: worktreeStartupCorrelationID,
                        phase: .discardRequested
                    )
                }
            #endif
            let discardResult = await agentModeVM.mcpDiscardSessionTarget(target)
            #if DEBUG
                if worktreeStartupBenchmarkToken != nil, discardResult == .complete {
                    try? WorktreeStartupBenchmarkDiagnostics.shared.recordRecoverableStartPhase(
                        correlationID: worktreeStartupCorrelationID,
                        phase: .discardCompleted,
                        providerRunActive: false
                    )
                }
            #endif
            throw error
        }
        #if DEBUG
            perfRecorder.event("mcp.routing.agentRunStartTargetResolved", tabID: target.tabID, fields: [
                "connectionID": metadata.connectionID?.uuidString ?? "nil",
                "targetSessionID": target.sessionID?.uuidString ?? "nil",
                "parentSessionID": spawnParentSessionID?.uuidString ?? "nil",
                "inheritWorktreeBindings": String(effectiveParentWorktreeInheritance),
                "taskLabel": selection.taskLabelKind?.rawValue ?? "nil",
                "agent": selection.agentRaw ?? "nil",
                "model": selection.modelRaw ?? "nil",
                "targetOrigin": String(describing: target.origin)
            ])
        #endif
        // Resolve the parameter-validation workspace and acquire/validate parameters AFTER the
        // worktree binding is reconciled and prepared, and inside a discard-on-failure scope.
        //
        // Ordering matters: OpenCode's advertised values are per-installation, so a run that
        // creates or inherits a worktree must be validated against that worktree's config. When
        // this ran before worktree preparation it validated against the repo root, and an
        // explicit value that the worktree's `opencode.json` enables was rejected outright —
        // runtime validation never got the chance to accept it. A throw here must not leak the
        // allocated target, and the parameters are still rejected before any configuration is
        // applied; the authority/target recheck after this suspension is the guard that follows.
        let runParameterWorkspacePath: String?
        let modelParameterSelections: [ACPModelParameterSelection]
        do {
            runParameterWorkspacePath = try agentModeVM.session(for: target.tabID, createIfNeeded: false)
                .flatMap { try agentModeVM.effectiveWorkspacePath(for: $0) }
                ?? workspace.repoPaths.first
            modelParameterSelections = try await MCPToolCallTiming.measure(.agentRunStartParameters) {
                try await startSelection.resolveParameters(args["model_parameters"], workspacePath: runParameterWorkspacePath)
            }
        } catch {
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw error
        }
        let outcome: AgentExternalMCPRunStarter.StartOutcome
        var lifecycleAdmissionAttempted = false
        var providerDispatchAttempted = false
        var modelParameterStagingRollback: AgentModeViewModel.MCPModelParameterSelectionStagingRollback?
        do {
            try expiry.throwIfExpired()
            try await Self.requireWritableWorkspaceAuthority(
                targetWindow.workspaceManager.domainAuthorityAdmissionIssue(for: workspace.id)
            )
            lifecycleAdmissionAttempted = true
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id
            )
            agentModeVM.recordAgentSessionProviderLifecycle(
                target: target,
                phase: .beforeProviderStart,
                decision: .admitted,
                reason: "binding_identity_validated"
            )
            #if DEBUG
                await testBeforeProviderDispatch?()
                try agentModeVM.requireCurrentMCPWorkspaceTarget(
                    target,
                    expectedWorkspaceID: workspace.id
                )
                if worktreeStartupBenchmarkToken != nil {
                    try WorktreeStartupBenchmarkDiagnostics.shared.beginRecoverableProviderDispatch(
                        correlationID: worktreeStartupCorrelationID
                    )
                }
            #endif
            WorktreeStartupInstrumentation.record(.providerStart, context: worktreeStartupContext)
            if let residentActivationTarget,
               spawnParentSessionID == nil || spawnParentSessionID == residentActivationTarget.endpoint.sessionID
            {
                try agentModeVM.mcpRequireResidentActivationFence(residentActivationTarget)
            }
            providerDispatchAttempted = true
            modelParameterStagingRollback = try agentModeVM.mcpStageModelParameterSelections(
                tabID: target.tabID,
                agentRaw: selection.agentRaw,
                modelRaw: selection.modelRaw,
                selections: modelParameterSelections
            )
            outcome = try await startRun(
                target,
                message,
                metadata,
                agentModeVM,
                selection.agentRaw,
                selection.modelRaw,
                routedReasoningEffortRaw,
                selection.taskLabelKind,
                workflow,
                spawnParentSessionID,
                oracleLaunchSource.source,
                routerSelectedTarget,
                expiry
            )
            agentModeVM.mcpAcceptSessionTarget(target)
            agentModeVM.recordAgentSessionProviderLifecycle(
                target: target,
                phase: .afterProviderStart,
                decision: .admitted,
                reason: "provider_start_accepted"
            )
            #if DEBUG
                if worktreeStartupBenchmarkToken != nil {
                    await testAfterProviderStartBeforeBookkeeping?()
                    if WorktreeStartupBenchmarkDiagnostics.shared.recoverableStartAbortRequested(
                        correlationID: worktreeStartupCorrelationID
                    ) == true {
                        await agentModeVM.cancelAgentRun(
                            tabID: target.tabID,
                            completion: .terminalPublished
                        )
                        throw DebugWorktreeStartupBenchmarkError.startAborted
                    }
                }
            #endif
        } catch {
            let providerFailureReason = if error is AgentRunStartSetupTimeoutError {
                "start_budget_expired"
            } else if !providerDispatchAttempted {
                lifecycleAdmissionAttempted
                    ? "lifecycle_identity_rejected"
                    : "workspace_authority_rejected"
            } else if error is CancellationError {
                "provider_start_cancelled"
            } else {
                "provider_start_failed"
            }
            agentModeVM.recordAgentSessionProviderLifecycle(
                target: target,
                phase: providerDispatchAttempted ? .afterProviderStart : .beforeProviderStart,
                decision: .rejected,
                reason: providerFailureReason
            )
            if let modelParameterStagingRollback {
                switch target.origin {
                case .existingSession, .existingTab:
                    agentModeVM.mcpRollbackStagedModelParameterSelections(modelParameterStagingRollback)
                case .createdForSessionResume, .createdNewTab:
                    break
                }
            }
            let decoratedError = error is AgentRunStartSetupTimeoutError ? error : startWorktreeCoordinator.providerStartError(
                error,
                targetSessionID: target.sessionID,
                agentModeVM: agentModeVM
            )
            #if DEBUG
                if worktreeStartupBenchmarkToken != nil {
                    try? WorktreeStartupBenchmarkDiagnostics.shared.recordRecoverableStartPhase(
                        correlationID: worktreeStartupCorrelationID,
                        phase: .failed,
                        providerRunActive: false,
                        errorCategory: error is CancellationError ? "cancellation" : "provider_start"
                    )
                    try? WorktreeStartupBenchmarkDiagnostics.shared.recordRecoverableStartPhase(
                        correlationID: worktreeStartupCorrelationID,
                        phase: .discardRequested
                    )
                }
            #endif
            let discardResult = await agentModeVM.mcpDiscardSessionTarget(target)
            #if DEBUG
                if worktreeStartupBenchmarkToken != nil, discardResult == .complete {
                    try? WorktreeStartupBenchmarkDiagnostics.shared.recordRecoverableStartPhase(
                        correlationID: worktreeStartupCorrelationID,
                        phase: .discardCompleted,
                        providerRunActive: false
                    )
                }
            #endif
            throw decoratedError
        }
        #if DEBUG
            if worktreeStartupBenchmarkToken != nil {
                try? WorktreeStartupBenchmarkDiagnostics.shared.recordRecoverableStartPhase(
                    correlationID: worktreeStartupCorrelationID,
                    phase: .responsePrepared,
                    providerRunActive: outcome.snapshot.status == .running
                )
            }
        #endif
        return StartResult(
            value: decoratedRunValue(snapshot: outcome.snapshot, workflow: workflow, delivery: outcome.delivery),
            sessionID: outcome.snapshot.sessionID, metadata: metadata, delivery: outcome.delivery,
            running: outcome.snapshot.status == .running
        )
    }
}
