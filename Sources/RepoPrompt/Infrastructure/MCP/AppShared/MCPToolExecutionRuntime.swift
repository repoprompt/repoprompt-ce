import Foundation
import os
import RepoPromptInstrumentation
import RepoPromptShared

/// Execution bookkeeping shared by providers and MCP tool dispatch, independent of presentation.
/// Execution registration, cancellation, and idle waits are lock-backed and run off `@MainActor`;
/// only `agent_run` wait-scope publication bridges remain `@MainActor`-isolated.
/// Cancellation unregisters tracking immediately, as before; idle is not a durable side-effect drain.
final class MCPToolExecutionRuntime: @unchecked Sendable {
    private struct ExecutionBookkeepingState {
        var didChange: (@MainActor @Sendable () -> Void)?
        var activeToolExecutionsByID: [UUID: ActiveToolExecution] = [:]
        var activeToolExecutionIDsByRunID: [UUID: Set<UUID>] = [:]
        var activeToolExecutionIDsByConnectionID: [UUID: Set<UUID>] = [:]
        /// Cumulative count of tool executions that have ended (success/error/cancel) per run.
        /// Used by the Claude steering interrupt safety gate to verify that the provider stream
        /// has acknowledged all locally-completed tool results before sending an interrupt.
        var toolEndedCountByRunID: [UUID: Int] = [:]
        /// Continuations parked by `awaitNoActiveToolExecutions` waiting for a runID to have zero
        /// in-flight tool executions. Keyed by runID → waiterID → continuation.
        var toolIdleWaitersByRunID: [UUID: [UUID: CheckedContinuation<Void, Never>]] = [:]
    }

    private let executionLock = OSAllocatedUnfairLock(initialState: ExecutionBookkeepingState())

    var didChange: (@MainActor @Sendable () -> Void)? {
        get { executionLock.withLock(\.didChange) }
        set { executionLock.withLock { $0.didChange = newValue } }
    }

    private func notifyDidChange() {
        guard let handler = executionLock.withLock(\.didChange) else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                handler()
            }
        } else {
            Task { @MainActor in
                handler()
            }
        }
    }

    #if DEBUG
        @MainActor
        var beforeAgentRunWaiterWakeForTesting: (@MainActor @Sendable (UUID, UUID) async -> Void)?
    #endif

    private static let enableSteeringDebugLogging = false

    private func steeringDebugLog(_ message: @autoclosure () -> String) {
        #if DEBUG
            guard Self.enableSteeringDebugLogging else { return }
            print(message())
        #endif
    }

    var activeExecutionCount: Int {
        executionLock.withLock { $0.activeToolExecutionsByID.count }
    }

    func containsExecution(_ id: UUID) -> Bool {
        executionLock.withLock { $0.activeToolExecutionsByID[id] != nil }
    }

    func executionIDs(connectionID: UUID) -> Set<UUID> {
        executionLock.withLock { $0.activeToolExecutionIDsByConnectionID[connectionID] ?? [] }
    }

    #if DEBUG
        @MainActor
        func waitScopeCount(parentRunID: UUID) -> Int {
            purgeStaleAgentRunWaitScopes(source: "test-count")
            return agentRunWaitScopesByToken.values.count { $0.parentRunID == parentRunID }
        }
    #endif

    /// Token-primary active tool execution tracking. Run ID is a secondary index;
    /// executions remain connection-owned and cancellable even when no run resolves.
    private struct ActiveToolExecution: @unchecked Sendable {
        let executionID: UUID
        let runID: UUID?
        let owningRunID: UUID?
        let connectionID: UUID?
        let runRoutingRegistrationID: UUID?
        let toolName: String
        let lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation?
        let startedAt: Date
        let cancel: () -> Void
    }

    typealias WaitPublication = (snapshot: AgentRunMCPSnapshot, cursor: AgentRunSessionStore.WaitCursor)
    typealias WaitPublicationSource = @MainActor (UUID) -> WaitPublication?

    @MainActor
    private struct AgentRunWaitScope {
        let token: UUID
        let parentRunID: UUID
        let childSessionIDs: Set<UUID>
        let startedAt: Date
        let timeoutSeconds: TimeInterval
        let metadata: MCPRequestMetadata
        let exactPublication: WaitPublicationSource?
    }

    @MainActor
    private var agentRunWaitScopesByToken: [UUID: AgentRunWaitScope] = [:]
    @MainActor
    private var childAgentRunWaitCountsByParentRunID: [UUID: [UUID: Int]] = [:]
    private let agentRunWaitScopeStaleGraceSeconds: TimeInterval = 60

    private static func debugActiveTools(for runID: UUID, in state: ExecutionBookkeepingState) -> String {
        let executionIDs = state.activeToolExecutionIDsByRunID[runID] ?? []
        guard !executionIDs.isEmpty else { return "none" }
        return executionIDs.compactMap { state.activeToolExecutionsByID[$0] }
            .map { "\($0.toolName)#\(String($0.executionID.uuidString.prefix(8)))" }
            .sorted()
            .joined(separator: ",")
    }

    private func debugActiveTools(for runID: UUID) -> String {
        executionLock.withLock { Self.debugActiveTools(for: runID, in: $0) }
    }

    @discardableResult
    func cancelActiveToolsForRun(runID: UUID, reason: String? = nil) -> Int {
        let (executionIDs, drainedWaiters) = executionLock.withLock { state -> ([UUID], [UUID: CheckedContinuation<Void, Never>]?) in
            let ids = Array(state.activeToolExecutionIDsByRunID[runID] ?? [])
            if ids.isEmpty {
                let waiters = state.toolIdleWaitersByRunID.removeValue(forKey: runID)
                state.toolEndedCountByRunID.removeValue(forKey: runID)
                return ([], waiters)
            }
            return (ids, nil)
        }
        guard !executionIDs.isEmpty else {
            resumeToolIdleWaiters(drainedWaiters, forRunID: runID)
            return 0
        }

        var cancelledCount = 0
        for executionID in executionIDs {
            if cancelToolExecution(executionID: executionID, reason: reason) {
                cancelledCount += 1
            }
        }
        executionLock.withLock { state in
            _ = state.toolEndedCountByRunID.removeValue(forKey: runID)
        }
        return cancelledCount
    }

    /// Retiring a policy may cancel only executions dispatched by that original registration.
    /// Preserve successor executions and do not reset the shared run-wide completion counters.
    /// Matches against `owningRunID` rather than the optional steering idle-index `runID`, so
    /// external control-plane tools excluded from `activeToolExecutionIDsByRunID` still cancel
    /// when their originating registration is retired.
    @discardableResult
    func cancelActiveTools(ownedBy receipt: MCPRunRoutingCleanupReceipt, reason: String?) -> Int {
        guard receipt.routeOwner?.toolExecutionRuntime === self else { return 0 }
        let executionIDs = executionLock.withLock { state in
            state.activeToolExecutionsByID.values.compactMap { execution in
                execution.owningRunID == receipt.runID && execution.runRoutingRegistrationID == receipt.policyID
                    ? execution.executionID : nil
            }
        }
        return executionIDs.reduce(into: 0) { count, executionID in
            if cancelToolExecution(executionID: executionID, reason: reason) { count += 1 }
        }
    }

    func registerToolExecution(
        executionID: UUID,
        runID: UUID?,
        owningRunID: UUID? = nil,
        connectionID: UUID?,
        toolName: String,
        lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
        runRoutingRegistrationID: UUID? = nil,
        cancel: @escaping () -> Void
    ) {
        let execution = ActiveToolExecution(
            executionID: executionID,
            runID: runID,
            owningRunID: owningRunID ?? runID,
            connectionID: connectionID,
            runRoutingRegistrationID: runRoutingRegistrationID,
            toolName: toolName,
            lifecycleCorrelation: lifecycleCorrelation,
            startedAt: Date(),
            cancel: cancel
        )
        let activeSummary: String? = executionLock.withLock { state in
            state.activeToolExecutionsByID[executionID] = execution
            if let runID {
                state.activeToolExecutionIDsByRunID[runID, default: []].insert(executionID)
            }
            if let connectionID {
                state.activeToolExecutionIDsByConnectionID[connectionID, default: []].insert(executionID)
            }
            if Self.enableSteeringDebugLogging, let runID {
                return Self.debugActiveTools(for: runID, in: state)
            }
            return nil
        }
        if let runID, let activeSummary {
            steeringDebugLog("[AgentRunSteeringWake] MCP tool register runID=\(runID) executionID=\(executionID) tool=\(toolName) active=\(activeSummary)")
        }
        notifyDidChange()
    }

    func unregisterToolExecution(
        executionID: UUID,
        countAsEnded: Bool = true
    ) {
        struct UnregisterOutcome {
            let execution: ActiveToolExecution
            let drainedRunID: UUID?
            let drainedWaiters: [UUID: CheckedContinuation<Void, Never>]?
            let endedCount: Int
            let remainingSummary: String?
        }

        let outcome: UnregisterOutcome? = executionLock.withLock { state in
            guard let execution = state.activeToolExecutionsByID.removeValue(forKey: executionID) else {
                return nil
            }

            if let connectionID = execution.connectionID {
                state.activeToolExecutionIDsByConnectionID[connectionID]?.remove(executionID)
                if state.activeToolExecutionIDsByConnectionID[connectionID]?.isEmpty == true {
                    state.activeToolExecutionIDsByConnectionID.removeValue(forKey: connectionID)
                }
            }

            var drainedRunID: UUID?
            var drainedWaiters: [UUID: CheckedContinuation<Void, Never>]?
            var endedCount = 0
            var remainingSummary: String?
            if let runID = execution.runID {
                state.activeToolExecutionIDsByRunID[runID]?.remove(executionID)
                if countAsEnded {
                    state.toolEndedCountByRunID[runID, default: 0] += 1
                }
                endedCount = state.toolEndedCountByRunID[runID] ?? 0
                if state.activeToolExecutionIDsByRunID[runID]?.isEmpty == true {
                    state.activeToolExecutionIDsByRunID.removeValue(forKey: runID)
                    drainedRunID = runID
                    drainedWaiters = state.toolIdleWaitersByRunID.removeValue(forKey: runID)
                } else if Self.enableSteeringDebugLogging {
                    remainingSummary = Self.debugActiveTools(for: runID, in: state)
                }
            }

            return UnregisterOutcome(
                execution: execution,
                drainedRunID: drainedRunID,
                drainedWaiters: drainedWaiters,
                endedCount: endedCount,
                remainingSummary: remainingSummary
            )
        }

        guard let outcome else {
            steeringDebugLog("[AgentRunSteeringWake] MCP tool unregister ignored missing executionID=\(executionID)")
            return
        }

        let execution = outcome.execution
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.MCPRunTool.unregister,
            correlation: execution.lifecycleCorrelation,
            EditFlowPerf.Dimensions(toolName: execution.toolName)
        )

        if let drainedRunID = outcome.drainedRunID {
            steeringDebugLog("[AgentRunSteeringWake] MCP tool unregister drained runID=\(drainedRunID) executionID=\(executionID) tool=\(execution.toolName) endedCount=\(outcome.endedCount)")
            resumeToolIdleWaiters(
                outcome.drainedWaiters,
                forRunID: drainedRunID,
                lifecycleCorrelation: execution.lifecycleCorrelation
            )
        } else if let runID = execution.runID, let remainingSummary = outcome.remainingSummary {
            steeringDebugLog("[AgentRunSteeringWake] MCP tool unregister runID=\(runID) executionID=\(executionID) tool=\(execution.toolName) remaining=\(remainingSummary) endedCount=\(outcome.endedCount)")
        }

        notifyDidChange()
    }

    func toolEndedCount(runID: UUID) -> Int {
        executionLock.withLock { $0.toolEndedCountByRunID[runID] ?? 0 }
    }

    func hasActiveToolExecutions(runID: UUID) -> Bool {
        executionLock.withLock { !($0.activeToolExecutionIDsByRunID[runID]?.isEmpty ?? true) }
    }

    @MainActor
    func hasActiveChildAgentRunWaits(runID: UUID) -> Bool {
        purgeStaleAgentRunWaitScopes(source: "liveness-query")
        let active = !(childAgentRunWaitCountsByParentRunID[runID]?.isEmpty ?? true)
        if active {
            let scopes = agentRunWaitScopesByToken.values.filter { $0.parentRunID == runID }
            let oldestAge = scopes.map { Date().timeIntervalSince($0.startedAt) }.max() ?? 0
            steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope liveness parentRunID=\(runID) scopes=\(scopes.count) oldestAge=\(oldestAge) counts=\(debugChildAgentRunWaits(for: runID))")
        }
        return active
    }

    func awaitNoActiveToolExecutions(runID: UUID) async throws {
        try Task.checkCancellation()
        // Fast path: already idle
        if !hasActiveToolExecutions(runID: runID) {
            steeringDebugLog("[AgentRunSteeringWake] MCP idle wait fast-idle runID=\(runID)")
            return
        }
        steeringDebugLog("[AgentRunSteeringWake] MCP idle wait blocking runID=\(runID) active=\(debugActiveTools(for: runID))")

        let waiterID = UUID()

        // Use withTaskCancellationHandler so that Task.cancel() from the
        // outside (e.g., user cancels the run) will promptly resume us without hopping to MainActor.
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let (resumeImmediately, waiterCount) = executionLock.withLock { state -> (Bool, Int) in
                    let stillActive = state.activeToolExecutionIDsByRunID[runID]
                    if Task.isCancelled || stillActive == nil || stillActive!.isEmpty {
                        return (true, state.toolIdleWaitersByRunID[runID]?.count ?? 0)
                    }
                    state.toolIdleWaitersByRunID[runID, default: [:]][waiterID] = continuation
                    return (false, state.toolIdleWaitersByRunID[runID]?.count ?? 0)
                }
                if resumeImmediately {
                    steeringDebugLog("[AgentRunSteeringWake] MCP idle wait drained before parking runID=\(runID) waiterID=\(waiterID)")
                    continuation.resume()
                    return
                }
                steeringDebugLog("[AgentRunSteeringWake] MCP idle wait parked runID=\(runID) waiterID=\(waiterID) active=\(debugActiveTools(for: runID)) waiters=\(waiterCount)")
            }
        } onCancel: {
            let continuation = self.executionLock.withLock { state -> CheckedContinuation<Void, Never>? in
                let waiter = state.toolIdleWaitersByRunID[runID]?.removeValue(forKey: waiterID)
                if state.toolIdleWaitersByRunID[runID]?.isEmpty == true {
                    state.toolIdleWaitersByRunID.removeValue(forKey: runID)
                }
                return waiter
            }
            continuation?.resume() // unblock so CancellationError propagates
        }

        // After resuming, respect cooperative cancellation
        try Task.checkCancellation()
        steeringDebugLog("[AgentRunSteeringWake] MCP idle wait completed runID=\(runID) waiterID=\(waiterID)")
    }

    private func resumeToolIdleWaiters(
        _ waiters: [UUID: CheckedContinuation<Void, Never>]?,
        forRunID runID: UUID,
        lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil
    ) {
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.MCPRunTool.idleWaitersResumed,
            correlation: lifecycleCorrelation,
            EditFlowPerf.Dimensions(waiterCount: waiters?.count ?? 0)
        )
        guard let waiters else {
            steeringDebugLog("[AgentRunSteeringWake] MCP idle wait resume skipped no waiters runID=\(runID)")
            return
        }
        steeringDebugLog("[AgentRunSteeringWake] MCP idle wait resuming runID=\(runID) waiters=\(waiters.count)")
        for (_, continuation) in waiters {
            continuation.resume()
        }
    }

    @discardableResult
    func cancelToolExecution(executionID: UUID, reason: String?) -> Bool {
        guard let execution = executionLock.withLock({ $0.activeToolExecutionsByID[executionID] }) else {
            return false
        }
        execution.cancel()
        unregisterToolExecution(executionID: executionID)
        return true
    }

    @MainActor
    func endAgentRunWaitScope(_ token: UUID, completion: AgentRunWaitScopeCompletion) {
        guard let scope = agentRunWaitScopesByToken.removeValue(forKey: token) else {
            steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope end ignored missing token=\(token) reason=\(completion.reason.rawValue)")
            return
        }
        decrementAgentRunWaitScope(scope)
        let elapsed = Date().timeIntervalSince(scope.startedAt)
        steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope end parentRunID=\(scope.parentRunID) token=\(token) elapsed=\(elapsed) reason=\(completion.reason.rawValue) result=\(completion.result ?? "none") winner=\(completion.winnerSessionID?.uuidString ?? "none") pending=\(completion.pendingSessionIDs.map(\.uuidString).sorted().joined(separator: ",")) childSessions=\(scope.childSessionIDs.map(\.uuidString).sorted().joined(separator: ",")) remaining=\(debugChildAgentRunWaits(for: scope.parentRunID))")
    }

    @MainActor
    private func decrementAgentRunWaitScope(_ scope: AgentRunWaitScope) {
        for sessionID in scope.childSessionIDs {
            let existing = childAgentRunWaitCountsByParentRunID[scope.parentRunID]?[sessionID] ?? 0
            if existing <= 1 {
                childAgentRunWaitCountsByParentRunID[scope.parentRunID]?.removeValue(forKey: sessionID)
            } else {
                childAgentRunWaitCountsByParentRunID[scope.parentRunID]?[sessionID] = existing - 1
            }
        }
        if childAgentRunWaitCountsByParentRunID[scope.parentRunID]?.isEmpty == true {
            childAgentRunWaitCountsByParentRunID.removeValue(forKey: scope.parentRunID)
        }
    }

    @MainActor
    func purgeStaleAgentRunWaitScopes(now: Date = Date(), source: String) {
        let staleTokens = agentRunWaitScopesByToken.compactMap { token, scope -> UUID? in
            let maxAge = scope.timeoutSeconds + agentRunWaitScopeStaleGraceSeconds
            return now.timeIntervalSince(scope.startedAt) > maxAge ? token : nil
        }
        for token in staleTokens {
            guard let scope = agentRunWaitScopesByToken.removeValue(forKey: token) else { continue }
            decrementAgentRunWaitScope(scope)
            let elapsed = now.timeIntervalSince(scope.startedAt)
            steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope stale purge source=\(source) parentRunID=\(scope.parentRunID) token=\(token) elapsed=\(elapsed) timeout=\(scope.timeoutSeconds) childSessions=\(scope.childSessionIDs.map(\.uuidString).sorted().joined(separator: ","))")
        }
    }

    @MainActor
    private func debugChildAgentRunWaits(for parentRunID: UUID) -> String {
        let counts = childAgentRunWaitCountsByParentRunID[parentRunID] ?? [:]
        guard !counts.isEmpty else { return "none" }
        return counts
            .map { "\($0.key.uuidString.prefix(8)):\($0.value)" }
            .sorted()
            .joined(separator: ",")
    }

    @MainActor
    func wakeAgentRunWaitersOwnedByActiveRun(
        runID: UUID,
        source: String,
        steeringMessage: String? = nil,
        steeringOriginRunID: () -> UUID? = { nil },
        publicationForSessionID: (UUID) -> (snapshot: AgentRunMCPSnapshot, cursor: AgentRunSessionStore.WaitCursor)?
    ) async {
        let sessionIDs = Set(childAgentRunWaitCountsByParentRunID[runID]?.keys.map(\.self) ?? [])
        guard !sessionIDs.isEmpty else {
            steeringDebugLog("[AgentRunSteeringWake] parent wake found no child agent_run waiters source=\(source) parentRunID=\(runID) active=\(debugActiveTools(for: runID))")
            return
        }
        steeringDebugLog("[AgentRunSteeringWake] parent wake child agent_run waiters source=\(source) parentRunID=\(runID) childSessions=\(sessionIDs.map(\.uuidString).sorted().joined(separator: ",")) active=\(debugActiveTools(for: runID))")
        for sessionID in sessionIDs {
            let matchingScopes = agentRunWaitScopesByToken.values.filter {
                $0.parentRunID == runID && $0.childSessionIDs.contains(sessionID)
            }
            // Independent children may live on different routes. Use only their admitted
            // publication sources. A displaced exact source cannot fall back to a tab lookup.
            var publications = matchingScopes.compactMap { $0.exactPublication?(sessionID) }
            if matchingScopes.contains(where: { $0.exactPublication == nil }), let legacy = publicationForSessionID(sessionID) {
                publications.append(legacy)
            }
            guard !publications.isEmpty else {
                steeringDebugLog("[AgentRunSteeringWake] parent wake skipped missing child snapshot source=\(source) parentRunID=\(runID) childSessionID=\(sessionID)")
                continue
            }
            #if DEBUG
                if let beforeAgentRunWaiterWakeForTesting {
                    await beforeAgentRunWaiterWakeForTesting(runID, sessionID)
                }
            #endif
            var woken: Set<AgentRunSessionStore.WaitCursor> = []
            for publication in publications where woken.insert(publication.cursor).inserted {
                await AgentRunSessionStore.wakeCurrentWaiters(
                    publication.snapshot,
                    cursor: publication.cursor,
                    reason: .steeringRequested,
                    steeringMessage: steeringMessage,
                    steeringOriginRunID: steeringOriginRunID()
                )
            }
        }
        await Task.yield()
        steeringDebugLog("[AgentRunSteeringWake] parent wake yielded source=\(source) parentRunID=\(runID)")
    }

    @MainActor
    func wakeAndDrainAgentRunWaitersOwnedByActiveRun(
        runID: UUID,
        source: String,
        steeringMessage: String? = nil,
        timeoutSeconds: TimeInterval,
        steeringOriginRunID: () -> UUID? = { nil },
        publicationForSessionID: (UUID) -> (snapshot: AgentRunMCPSnapshot, cursor: AgentRunSessionStore.WaitCursor)?
    ) async -> Bool {
        guard hasActiveChildAgentRunWaits(runID: runID) else {
            steeringDebugLog("[AgentRunSteeringWake] parent drain fast-idle source=\(source) parentRunID=\(runID)")
            return true
        }

        let deadline = Date().addingTimeInterval(max(0, timeoutSeconds))
        while true {
            await wakeAgentRunWaitersOwnedByActiveRun(
                runID: runID,
                source: source,
                steeringMessage: steeringMessage,
                steeringOriginRunID: steeringOriginRunID,
                publicationForSessionID: publicationForSessionID
            )

            guard hasActiveChildAgentRunWaits(runID: runID) else {
                steeringDebugLog("[AgentRunSteeringWake] parent drain completed source=\(source) parentRunID=\(runID)")
                return true
            }
            guard timeoutSeconds > 0, Date() < deadline else {
                steeringDebugLog("[AgentRunSteeringWake] parent drain timed out source=\(source) parentRunID=\(runID) timeout=\(timeoutSeconds) remaining=\(debugChildAgentRunWaits(for: runID))")
                return false
            }

            do {
                try await Task.sleep(nanoseconds: 25_000_000)
            } catch {
                steeringDebugLog("[AgentRunSteeringWake] parent drain cancelled source=\(source) parentRunID=\(runID)")
                return false
            }
        }
    }

    @MainActor
    func beginAgentRunWaitScope(
        parentRunID: UUID,
        metadata: MCPRequestMetadata,
        sessionIDs: Set<UUID>,
        timeoutSeconds: TimeInterval,
        exactPublication: WaitPublicationSource? = nil
    ) -> AgentRunWaitScopeRegistration {
        let token = UUID()
        // The caller already froze its resolved wait; stale-scope purging must age against that
        // same value rather than a preference that can change mid-wait.
        let scope = AgentRunWaitScope(
            token: token,
            parentRunID: parentRunID,
            childSessionIDs: sessionIDs,
            startedAt: Date(),
            timeoutSeconds: timeoutSeconds,
            metadata: metadata,
            exactPublication: exactPublication
        )
        agentRunWaitScopesByToken[token] = scope
        for sessionID in sessionIDs {
            childAgentRunWaitCountsByParentRunID[parentRunID, default: [:]][sessionID, default: 0] += 1
        }
        steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope begin parentRunID=\(parentRunID) token=\(token) timeout=\(timeoutSeconds) childSessions=\(sessionIDs.map(\.uuidString).sorted().joined(separator: ",")) counts=\(debugChildAgentRunWaits(for: parentRunID))")
        return AgentRunWaitScopeRegistration(token: token, parentRunID: parentRunID)
    }

    /// The existing exactly-once cleanup claim and execution owner survive presentation loss.
    /// Completion still removes steering bookkeeping off-main, hopping to MainActor only when
    /// an interactive presentation callback is attached.
    func makeCompletionHandler(
        executionID: UUID,
        toolName: String,
        lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
        didFinish: (@MainActor @Sendable () -> Void)? = nil
    ) -> @Sendable (String) async -> Void {
        let cleanupClaim = MCPRunToolCleanupClaim()
        return { [self] outcome in
            guard cleanupClaim.claim() else { return }
            let cleanupState = EditFlowPerf.begin(
                EditFlowPerf.Stage.MCPToolCall.runToolCompletionCleanup,
                EditFlowPerf.Dimensions(toolName: toolName)
            )
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.MCPRunTool.cleanupScheduled,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(toolName: toolName, outcome: outcome)
            )
            unregisterToolExecution(executionID: executionID)
            if let didFinish {
                await MainActor.run {
                    EditFlowPerf.lifecycleEvent(
                        EditFlowPerf.Lifecycle.MCPRunTool.cleanupMainActorEntered,
                        correlation: lifecycleCorrelation,
                        EditFlowPerf.Dimensions(toolName: toolName, outcome: outcome)
                    )
                    didFinish()
                }
            }
            EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.runToolCompletionCleanup, cleanupState)
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.MCPRunTool.cleanupEnded,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(toolName: toolName, outcome: outcome)
            )
        }
    }
}

private final class MCPRunToolCleanupClaim: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}
