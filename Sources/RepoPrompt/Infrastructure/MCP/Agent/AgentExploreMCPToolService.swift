import Foundation
import MCP
import RepoPromptInstrumentation
import RepoPromptMCPToolOutput
import RepoPromptVCS

@MainActor
struct AgentExploreMCPToolService {
    typealias RequestMetadata = MCPRequestMetadata
    typealias HeartbeatOperation = AgentRunMCPToolService.HeartbeatOperation
    typealias StartRun = AgentRunMCPToolService.StartRun

    let toolName: String
    var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    let captureRequestMetadata: () async -> MCPRequestMetadata
    let requireTargetWindow: () throws -> WindowState
    let resolveSpawnSourceTabID: (_ metadata: MCPRequestMetadata) async -> UUID?
    let resolveSpawnParentSessionID: (_ metadata: MCPRequestMetadata, _ targetWindow: WindowState) async -> UUID?
    let withHeartbeat: (_ connectionID: UUID?, _ tool: String, _ stage: String, _ message: String, _ operation: @escaping HeartbeatOperation) async throws -> Value
    var beginAgentRunWait: (_ metadata: MCPRequestMetadata, _ sessionIDs: Set<UUID>, _ timeoutSeconds: TimeInterval) async -> AgentRunWaitScopeRegistration? = { _, _, _ in nil }
    var endAgentRunWait: (_ token: UUID, _ completion: AgentRunWaitScopeCompletion) async -> Void = { _, _ in }
    let startRun: StartRun
    #if DEBUG
        var testBeforeChildWorktreePreparation: ((_ index: Int, _ target: AgentModeViewModel.MCPSessionTarget) async -> Void)?
        var testBeforeWorktreeBindingCommit: (() async -> Void)?
    #endif
    var vcsService: VCSService = .shared
    var gitTargetResolver: GitRepoTargetResolver = .init()

    private var preBindingCommitObserver: AgentMCPStartWorktreeCoordinator.PreBindingCommitObserver? {
        #if DEBUG
            testBeforeWorktreeBindingCommit
        #else
            nil
        #endif
    }

    private var startWorktreeCoordinator: AgentMCPStartWorktreeCoordinator {
        AgentMCPStartWorktreeCoordinator(
            operationName: "agent_explore.start",
            vcsService: vcsService,
            gitTargetResolver: gitTargetResolver,
            preBindingCommitObserver: preBindingCommitObserver,
            startupPhaseEventSink: AppWorktreeStartupPhaseEventSink()
        )
    }

    static func resolvedStartTimeoutSeconds(
        _ value: Value?,
        capturedDefaultWaitSeconds: TimeInterval
    ) throws -> TimeInterval {
        try AgentRunMCPToolService.resolvedStartTimeoutSeconds(
            value,
            capturedDefaultWaitSeconds: capturedDefaultWaitSeconds
        )
    }

    func execute(args: [String: Value]) async throws -> Value {
        guard let op = AgentMCPToolHelpers.normalizedString(args["op"])?.lowercased() else {
            throw MCPError.invalidParams("agent_explore op is required. Use start, poll, wait, or cancel.")
        }
        switch op {
        case "start":
            return try await executeStart(args: args)
        case "poll":
            return try await executeControl(args: args, op: op)
        case "wait":
            return try await executeControl(args: args, op: op)
        case "cancel":
            return try await executeControl(args: args, op: op)
        default:
            throw MCPError.invalidParams("Unsupported agent_explore op '\(op)'. Use start, poll, wait, or cancel.")
        }
    }

    @MainActor private final class StartProgress {
        var sessionIDs: [UUID] = []
    }

    #if DEBUG
        var testStartExpiryOverride: AgentRunStartExpiry?
    #endif

    private func executeStart(args: [String: Value]) async throws -> Value {
        try validateAllowedKeys(args, op: "start", allowed: Self.startKeys)
        let startMessages = try parseStartMessages(args)
        let messages = startMessages.messages
        let worktreeStartRequest = try startWorktreeCoordinator.parseRequest(args: args)
        try validateBatchWorktreeRequest(worktreeStartRequest, messageCount: messages.count)
        let detach = AgentMCPToolHelpers.parseBool(args["detach"]) ?? false
        let capturedDefaultWaitSeconds = AgentRunMCPToolService.capturedDefaultWaitTimeoutSeconds()
        let timeoutSeconds = try Self.resolvedStartTimeoutSeconds(
            args["timeout"],
            capturedDefaultWaitSeconds: capturedDefaultWaitSeconds
        )

        let agentModeVM = try requireTargetWindow().agentModeViewModel
        let defaultExpiry = AgentRunStartExpiry(toolName: toolName, budgetSeconds: AgentRunMCPToolService.startBudgetSeconds(
            detach: detach, timeoutSeconds: timeoutSeconds, capturedDefaultWaitSeconds: capturedDefaultWaitSeconds
        ))
        #if DEBUG
            let expiry = testStartExpiryOverride ?? defaultExpiry
        #else
            let expiry = defaultExpiry
        #endif
        let progress = StartProgress()
        let setup = try await AgentRunStartBudget.run(expiry: expiry) {
            let metadata = await captureRequestMetadata()
            let context = try await resolveStartContext(metadata: metadata)
            let started = try await startExploreRuns(
                messages: messages, context: context, worktreeRequest: worktreeStartRequest,
                expiry: expiry, progress: progress
            )
            return ExploreSetup(started: started, expiryValue: nil)
        } onExpiry: {
            var ids = progress.sessionIDs
            if let pending = expiry.activatedSessionID, !ids.contains(pending) {
                ids.append(pending)
            }
            guard !ids.isEmpty else { throw expiry.timeoutError }
            if messages.count == 1, let sessionID = ids.first {
                return ExploreSetup(started: [], expiryValue: AgentRunMCPToolService.startExpiryValue(sessionID: sessionID, agentModeVM: agentModeVM))
            }
            let snapshots = ids.map { id in
                id == expiry.activatedSessionID
                    ? AgentRunMCPToolService.startExpirySnapshot(sessionID: id, agentModeVM: agentModeVM)
                    : agentModeVM.mcpSnapshot(sessionID: id) ?? .expired(sessionID: id)
            }
            var object = batchStartValue(sessionIDs: ids, result: "poll", snapshots: snapshots).objectValue ?? [:]
            object["_meta"] = .object(["wait_result": .string(snapshots.contains(where: \.isStartupPendingForMCPWait) ? "startup_pending" : "timed_out")])
            if ids.count < messages.count {
                object["unstarted_message_indices"] = .array((ids.count ..< messages.count).map { .int($0) })
            }
            return ExploreSetup(started: [], expiryValue: .object(object))
        }
        if let value = setup.expiryValue {
            return value
        }
        let started = setup.started

        guard startMessages.isBatch, started.count > 1 else {
            let run = started[0]
            if detach || run.outcome.snapshot.status != .running || timeoutSeconds <= 0 {
                return decoratedStartValue(snapshot: run.outcome.snapshot, delivery: run.outcome.delivery)
            }
            return try await agentRunControlService.execute(args: [
                "op": .string("wait"),
                "session_id": .string(run.outcome.snapshot.sessionID.uuidString),
                "timeout": .double(timeoutSeconds)
            ])
        }

        let sessionIDs = started.map(\.outcome.snapshot.sessionID)
        if !detach, timeoutSeconds > 0 {
            return try await agentRunControlService.execute(args: [
                "op": .string("wait"),
                "session_ids": .array(sessionIDs.map { .string($0.uuidString) }),
                "timeout": .double(timeoutSeconds)
            ])
        }

        return await batchStartValue(
            sessionIDs: sessionIDs,
            result: detach ? "detached" : "poll",
            agentModeVM: agentModeVM
        )
    }

    private func executeControl(args: [String: Value], op: String) async throws -> Value {
        let allowed: Set<String> = switch op {
        case "poll": Self.pollKeys
        case "wait": Self.waitKeys
        case "cancel": Self.cancelKeys
        default: ["op"]
        }
        try validateAllowedKeys(args, op: op, allowed: allowed)

        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        let agentModeVM = targetWindow.agentModeViewModel
        let caller = try await resolveExploreCaller(metadata: metadata, agentModeVM: agentModeVM)
        let sessionIDs = try await resolveReferencedSessionIDs(args: args, op: op, targetWindow: targetWindow, agentModeVM: agentModeVM)
        try validateExploreChildSessions(sessionIDs: sessionIDs, callerSessionID: caller.sourceSessionID, agentModeVM: agentModeVM)

        return try await agentRunControlService.execute(args: args)
    }

    private var agentRunControlService: AgentRunMCPToolService {
        AgentRunMCPToolService(
            toolName: toolName,
            captureRequestMetadata: captureRequestMetadata,
            requireTargetWindow: requireTargetWindow,
            resolveRequestedTabID: { _ in nil },
            resolveSpawnParentSourceTabID: resolveSpawnSourceTabID,
            resolveSpawnParentSessionID: resolveSpawnParentSessionID,
            withHeartbeat: withHeartbeat,
            beginAgentRunWait: beginAgentRunWait,
            endAgentRunWait: endAgentRunWait,
            startRun: startRun
        )
    }

    private enum StartMessages {
        case single(String)
        case batch([String])

        var messages: [String] {
            switch self {
            case let .single(message):
                [message]
            case let .batch(messages):
                messages
            }
        }

        var isBatch: Bool {
            if case .batch = self {
                return true
            }
            return false
        }
    }

    private struct ExploreStartContext {
        let metadata: MCPRequestMetadata
        let targetWindow: WindowState
        let agentModeVM: AgentModeViewModel
        let expectedWorkspaceID: UUID
        let callerSourceTabID: UUID
        let callerSessionID: UUID
        let parentSessionID: UUID
        let selection: AgentMCPSelectionResolver.ResolvedSelection
    }

    private struct StartedExploreRun {
        let index: Int
        let target: AgentModeViewModel.MCPSessionTarget
        let requestedMessage: String
        let outcome: AgentExternalMCPRunStarter.StartOutcome
    }

    private func parseStartMessages(_ args: [String: Value]) throws -> StartMessages {
        let rawMessage = AgentMCPToolHelpers.normalizedString(args["message"])
        let rawMessages = args["messages"]
        if rawMessage != nil, rawMessages != nil {
            throw MCPError.invalidParams("agent_explore start requires either message or messages, not both.")
        }
        if let rawMessage {
            return .single(rawMessage)
        }
        guard let rawMessages else {
            throw MCPError.invalidParams("message or messages is required for agent_explore start.")
        }
        guard let values = rawMessages.arrayValue, !values.isEmpty else {
            throw MCPError.invalidParams("messages must be a non-empty array of strings.")
        }
        var messages: [String] = []
        messages.reserveCapacity(values.count)
        for (index, value) in values.enumerated() {
            guard let message = AgentMCPToolHelpers.normalizedString(value) else {
                throw MCPError.invalidParams("messages[\(index)] must be a non-empty string.")
            }
            messages.append(message)
        }
        return .batch(messages)
    }

    private func resolveStartContext(metadata: MCPRequestMetadata) async throws -> ExploreStartContext {
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_explore.start.")
        }
        guard workspace.isSystemWorkspace == false else {
            throw MCPError.invalidParams("Cannot start an agent run from the default system workspace. Open or select a project workspace and try again.")
        }
        try await AgentRunMCPToolService.requireWritableWorkspaceAuthority(
            targetWindow.workspaceManager.domainAuthorityAdmissionIssue(for: workspace.id)
        )

        let agentModeVM = targetWindow.agentModeViewModel
        let caller = try await resolveExploreCaller(metadata: metadata, agentModeVM: agentModeVM)
        try agentModeVM.mcpValidateAgentRunSpawnAllowed(sourceTabID: caller.sourceTabID, isExploreOnly: true)

        let selection = try AgentMCPSelectionResolver.resolve(
            modelID: nil,
            defaultTaskLabel: .explore,
            availability: targetWindow.apiSettingsViewModel.agentModeAvailabilityContext,
            workspaceID: workspace.id,
            surface: .headless
        )
        return ExploreStartContext(
            metadata: metadata,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM,
            expectedWorkspaceID: workspace.id,
            callerSourceTabID: caller.sourceTabID,
            callerSessionID: caller.sourceSessionID,
            parentSessionID: caller.sourceSessionID,
            selection: selection
        )
    }

    private func createFreshExploreTargets(
        count: Int,
        context: ExploreStartContext,
        inheritWorktreeBindings: Bool
    ) async throws -> [AgentModeViewModel.MCPSessionTarget] {
        var targets: [AgentModeViewModel.MCPSessionTarget] = []
        targets.reserveCapacity(count)
        do {
            for _ in 0 ..< count {
                let target = try await context.agentModeVM.mcpResolveOrCreateSessionTarget(
                    tabID: nil,
                    sessionID: nil,
                    createIfNeeded: true,
                    sessionName: nil,
                    parentSessionID: context.parentSessionID,
                    inheritWorktreeBindings: inheritWorktreeBindings,
                    expectedWorkspaceID: context.expectedWorkspaceID
                )
                targets.append(target)
            }
            return targets
        } catch {
            await discardTargets(targets, agentModeVM: context.agentModeVM)
            throw error
        }
    }

    @MainActor private struct ExploreSetup {
        let started: [StartedExploreRun]
        let expiryValue: Value?
    }

    private func startExploreRuns(
        messages: [String],
        context: ExploreStartContext,
        worktreeRequest: AgentMCPStartWorktreeCoordinator.Request,
        expiry: AgentRunStartExpiry, progress: StartProgress
    ) async throws -> [StartedExploreRun] {
        let targets = try await createFreshExploreTargets(
            count: messages.count,
            context: context,
            inheritWorktreeBindings: worktreeRequest.inheritsParentWorktreeBindings(for: .newSession)
        )
        var started: [StartedExploreRun] = []
        started.reserveCapacity(messages.count)
        for (index, target) in targets.enumerated() {
            let message = messages[index]
            do {
                try expiry.beginNextChild()
                #if DEBUG
                    await testBeforeChildWorktreePreparation?(index, target)
                #endif
                try context.agentModeVM.requireCurrentMCPWorkspaceTarget(
                    target,
                    expectedWorkspaceID: context.expectedWorkspaceID
                )
                try await startWorktreeCoordinator.prepare(
                    request: worktreeRequest,
                    target: target,
                    targetWindow: context.targetWindow,
                    expectedWorkspaceID: context.expectedWorkspaceID
                )
                let outcome: AgentExternalMCPRunStarter.StartOutcome
                do {
                    outcome = try await startExploreRun(target: target, message: message, context: context, expiry: expiry)
                } catch {
                    throw error is AgentRunStartSetupTimeoutError ? error : startWorktreeCoordinator.providerStartError(
                        error,
                        targetSessionID: target.sessionID,
                        agentModeVM: context.agentModeVM
                    )
                }
                progress.sessionIDs.append(outcome.snapshot.sessionID)
                started.append(StartedExploreRun(index: index, target: target, requestedMessage: message, outcome: outcome))
            } catch {
                await context.agentModeVM.mcpDiscardSessionTarget(target)
                let remainingTargets = Array(targets.dropFirst(index + 1))
                await discardTargets(remainingTargets, agentModeVM: context.agentModeVM)
                if error is CancellationError || error is AgentRunStartSetupTimeoutError {
                    throw error
                }
                guard !started.isEmpty else { throw error }
                let startedIDs = started.map(\.outcome.snapshot.sessionID.uuidString).joined(separator: ", ")
                throw MCPError.internalError(
                    "agent_explore.start failed after starting \(started.count) of \(messages.count) explore sessions. Already-started session_ids: \(startedIDs). Failed index: \(index). Error: \(error)"
                )
            }
        }
        return started
    }

    private func startExploreRun(
        target: AgentModeViewModel.MCPSessionTarget,
        message: String,
        context: ExploreStartContext,
        expiry: AgentRunStartExpiry
    ) async throws -> AgentExternalMCPRunStarter.StartOutcome {
        try await AgentRunMCPToolService.requireWritableWorkspaceAuthority(
            context.targetWindow.workspaceManager.domainAuthorityAdmissionIssue(
                for: context.expectedWorkspaceID
            )
        )
        try context.agentModeVM.requireCurrentMCPWorkspaceTarget(
            target,
            expectedWorkspaceID: context.expectedWorkspaceID
        )
        var selection = context.selection
        var routedReasoningEffortRaw: String?
        var routerSelectedTarget = false
        do {
            if let decision = try await context.agentModeVM.routeSubagentDecisionIfEnabled(
                task: message,
                surface: .headless,
                baseline: context.selection.agentRaw.flatMap { agent in
                    context.selection.modelRaw.map { .init(agentRaw: agent, modelRaw: $0, reasoningEffortRaw: nil, modelParameters: context.selection.modelParameterSelections) }
                },
                allowUsageBalance: context.selection.usageBalancingEligible
            ) {
                let routed = decision.target
                selection = AgentMCPSelectionResolver.ResolvedSelection(
                    agentRaw: routed.agentRaw,
                    modelRaw: routed.modelRaw,
                    taskLabelKind: .explore,
                    modelParameterSelections: routed.modelParameters
                )
                routedReasoningEffortRaw = routed.reasoningEffortRaw
                routerSelectedTarget = decision.routedByModelRouter
                #if DEBUG
                    perfRecorder.event("modelRouter.subagent.selected", fields: [
                        "entryPoint": "agent_explore.start",
                        "provider": routed.agentRaw,
                        "model": routed.modelRaw,
                        "effort": routed.reasoningEffortRaw ?? "provider-default"
                    ])
                #endif
            }
        } catch {
            throw MCPError.invalidParams(error.localizedDescription)
        }
        // An `explore` role default may carry a stored model-parameter pin (e.g. an OpenCode
        // thinking level). Stage it onto the freshly created session so the run builder picks it
        // up from stored selections, exactly as `agent_run` start does. No rollback bookkeeping:
        // a failed explore start discards its target rather than restoring it. A role without a
        // pin resolves to an empty array, which stages nothing.
        try expiry.throwIfExpired()
        _ = try context.agentModeVM.mcpStageModelParameterSelections(
            tabID: target.tabID,
            agentRaw: selection.agentRaw,
            modelRaw: selection.modelRaw,
            selections: selection.modelParameterSelections
        )
        let outcome = try await startRun(
            target,
            message,
            context.metadata,
            context.agentModeVM,
            selection.agentRaw,
            selection.modelRaw,
            routedReasoningEffortRaw,
            .explore,
            nil,
            nil,
            nil,
            routerSelectedTarget,
            expiry
        )
        context.agentModeVM.mcpAcceptSessionTarget(target)
        return outcome
    }

    private func validateBatchWorktreeRequest(
        _ request: AgentMCPStartWorktreeCoordinator.Request,
        messageCount: Int
    ) throws {
        guard messageCount > 1, request.mode == .create else { return }
        if request.path != nil {
            throw MCPError.invalidParams(
                "agent_explore.start with multiple messages cannot use an explicit worktree_path. Omit worktree_path so each child receives a distinct app-managed worktree."
            )
        }
        if request.branch != nil {
            throw MCPError.invalidParams(
                "agent_explore.start with multiple messages cannot use an explicit worktree_branch. Omit worktree_branch so each child receives a distinct branch."
            )
        }
    }

    private func discardTargets(
        _ targets: [AgentModeViewModel.MCPSessionTarget],
        agentModeVM: AgentModeViewModel
    ) async {
        for target in targets {
            await agentModeVM.mcpDiscardSessionTarget(target)
        }
    }

    private func resolveExploreCaller(
        metadata: MCPRequestMetadata,
        agentModeVM: AgentModeViewModel
    ) async throws -> (sourceTabID: UUID, sourceSessionID: UUID) {
        guard let sourceTabID = await resolveSpawnSourceTabID(metadata),
              let sourceSession = agentModeVM.session(for: sourceTabID, createIfNeeded: false),
              let controlContext = sourceSession.mcpControlContext
        else {
            throw MCPError.invalidParams("agent_explore is only available from MCP-started Agent Mode sessions with a non-explore role.")
        }
        guard let taskLabelKind = controlContext.taskLabelKind else {
            throw MCPError.invalidParams("agent_explore is only available from MCP-started Agent Mode sessions with a non-explore role.")
        }
        guard taskLabelKind != .explore else {
            throw MCPError.invalidParams("Explore agents cannot start additional explore agents.")
        }
        return (sourceTabID, controlContext.sessionID)
    }

    private func resolveReferencedSessionIDs(
        args: [String: Value],
        op: String,
        targetWindow: WindowState,
        agentModeVM: AgentModeViewModel
    ) async throws -> [UUID] {
        if op == "cancel" {
            guard let raw = AgentMCPToolHelpers.normalizedString(args["session_id"]) else {
                throw MCPError.invalidParams("session_id is required for agent_explore cancel.")
            }
            return try await [resolveControlSessionID(reference: raw, targetWindow: targetWindow, agentModeVM: agentModeVM)]
        }

        if AgentMCPToolHelpers.normalizedString(args["session_id"]) != nil, args["session_ids"] != nil {
            throw MCPError.invalidParams("Specify either session_id or session_ids, not both.")
        }
        if let raw = AgentMCPToolHelpers.normalizedString(args["session_id"]) {
            return try await [resolveControlSessionID(reference: raw, targetWindow: targetWindow, agentModeVM: agentModeVM)]
        }
        guard let sessionIDsValue = args["session_ids"] else {
            throw MCPError.invalidParams("session_id or session_ids is required for agent_explore \(op).")
        }
        guard let values = sessionIDsValue.arrayValue, !values.isEmpty else {
            throw MCPError.invalidParams("session_ids must be a non-empty array of session IDs.")
        }
        var resolved: [UUID] = []
        var seen: Set<UUID> = []
        for value in values {
            guard let reference = AgentMCPToolHelpers.normalizedString(value) else {
                throw MCPError.invalidParams("session_ids must contain only non-empty strings.")
            }
            let sessionID = try await resolveControlSessionID(reference: reference, targetWindow: targetWindow, agentModeVM: agentModeVM)
            if seen.insert(sessionID).inserted {
                resolved.append(sessionID)
            }
        }
        guard !resolved.isEmpty else {
            throw MCPError.invalidParams("session_ids did not resolve to any sessions.")
        }
        return resolved
    }

    private func resolveControlSessionID(
        reference raw: String,
        targetWindow: WindowState,
        agentModeVM: AgentModeViewModel
    ) async throws -> UUID {
        if let uuid = UUID(uuidString: raw) {
            return uuid
        }
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available to resolve session_id '\(raw)'.")
        }
        guard let resolved = try await agentModeVM.mcpResolveSessionID(reference: raw, workspace: workspace) else {
            throw MCPError.invalidParams("Session '\(raw)' was not found. Provide a full UUID or a valid short ID.")
        }
        return resolved
    }

    private func validateExploreChildSessions(
        sessionIDs: [UUID],
        callerSessionID: UUID,
        agentModeVM: AgentModeViewModel
    ) throws {
        for sessionID in sessionIDs {
            let liveSession: AgentModeViewModel.TabSession? =
                if let local = try agentModeVM.authoritativeLiveSession(for: sessionID) {
                    local
                } else {
                    AgentMCPCanonicalSessionResolver.detachedCanonicalWriter(
                        sessionID: sessionID, agentModeVM: agentModeVM
                    )?.writer.session
                }
            guard let liveSession else {
                throw MCPError.invalidParams("Session '\(sessionID.uuidString)' is not a live explore child of the current agent session.")
            }
            guard liveSession.parentSessionID == callerSessionID,
                  liveSession.mcpControlContext?.taskLabelKind == .explore
            else {
                throw MCPError.invalidParams("Session '\(sessionID.uuidString)' is not an explore child of the current agent session.")
            }
        }
    }

    private func decoratedStartValue(
        snapshot: AgentRunMCPSnapshot,
        delivery: AgentModeViewModel.MCPInstructionDispatch
    ) -> Value {
        var object = snapshot.asObject()
        if !snapshot.status.isTerminal, delivery != .startedRun {
            object["_meta"] = .object(["delivery": .string(delivery.rawValue)])
        }
        return .object(object)
    }

    private func batchStartValue(
        sessionIDs: [UUID],
        result: String,
        agentModeVM: AgentModeViewModel
    ) async -> Value {
        let snapshots = await refreshedSnapshots(sessionIDs: sessionIDs, agentModeVM: agentModeVM)
        return batchStartValue(sessionIDs: sessionIDs, result: result, snapshots: snapshots)
    }

    private func batchStartValue(sessionIDs: [UUID], result: String, snapshots: [AgentRunMCPSnapshot]) -> Value {
        let runningIDs = snapshots.filter { $0.status == .running }.map(\.sessionID)
        let terminalIDs = snapshots.filter(\.status.isTerminal).map(\.sessionID)
        let interestingIDs = snapshots.filter { $0.interaction != nil || $0.status.isTerminal }.map(\.sessionID)
        return .object([
            "start": .object([
                "mode": .string("many"),
                "result": .string(result),
                "started_count": .int(sessionIDs.count),
                "session_ids": .array(sessionIDs.map { .string($0.uuidString) }),
                "running_session_ids": .array(runningIDs.map { .string($0.uuidString) }),
                "terminal_session_ids": .array(terminalIDs.map { .string($0.uuidString) }),
                "interesting_session_ids": .array(interestingIDs.map { .string($0.uuidString) })
            ]),
            "session_ids": .array(sessionIDs.map { .string($0.uuidString) }),
            "snapshots": .array(snapshots.map { .object($0.asObject()) })
        ])
    }

    private func refreshedSnapshots(
        sessionIDs: [UUID],
        agentModeVM: AgentModeViewModel
    ) async -> [AgentRunMCPSnapshot] {
        var snapshots: [AgentRunMCPSnapshot] = []
        snapshots.reserveCapacity(sessionIDs.count)
        for sessionID in sessionIDs {
            let runtime = AgentMCPCanonicalSessionResolver.readMCPRuntime(sessionID: sessionID, agentModeVM: agentModeVM)
            if let registration = runtime.registration(sessionID: sessionID),
               let liveSnapshot = runtime.mcpSnapshot(registration: registration)
            {
                snapshots.append(liveSnapshot)
            } else if let registration = runtime.registration(sessionID: sessionID),
                      let storedSnapshot = await AgentRunSessionStore.snapshot(for: registration)
            {
                snapshots.append(storedSnapshot)
            } else {
                snapshots.append(.expired(sessionID: sessionID))
            }
        }
        return snapshots
    }

    private func validateAllowedKeys(_ args: [String: Value], op: String, allowed: Set<String>) throws {
        for key in args.keys.sorted() where !allowed.contains(key) {
            throw MCPError.invalidParams(
                "agent_explore \(op) does not support '\(key)'. Supported fields: \(allowed.sorted().joined(separator: ", "))."
            )
        }
    }

    private static let startKeys = Set(["op", "message", "messages", "detach", "timeout"])
        .union(AgentMCPStartWorktreeCoordinator.Request.argumentKeys)
    private static let pollKeys: Set<String> = ["op", "session_id", "session_ids"]
    private static let waitKeys: Set<String> = ["op", "session_id", "session_ids", "timeout"]
    private static let cancelKeys: Set<String> = ["op", "session_id"]
}
