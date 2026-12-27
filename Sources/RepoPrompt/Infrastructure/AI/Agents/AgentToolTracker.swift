import Foundation
import MCP
import os
import RepoPromptMCPServer

/// Observes MCP tool usage for a single agent session and emits uniform events.
/// Tool observers are registered by runID (not connectionID) to survive connection handovers.
actor AgentToolTracker {
    private var trackedRunID: UUID?
    private var observerToken: UUID?
    private var hasUnregistered = false

    #if DEBUG
        private var beforeConnectionLookupForTesting: (@Sendable () async -> Void)?

        func setBeforeConnectionLookupForTesting(_ operation: (@Sendable () async -> Void)?) {
            beforeConnectionLookupForTesting = operation
        }
    #endif

    /// Registers an enhanced tool event observer that receives args on call and result on completion.
    @discardableResult
    func registerEnhancedObserver(
        runID: UUID,
        onCalled: @escaping @Sendable (UUID, String, [String: Value]?) async -> Void,
        onCompleted: @escaping @Sendable (UUID, String, [String: Value]?, String, Bool) async -> Void,
        onOrdinaryActivity: (@Sendable () -> Void)? = nil
    ) async -> UUID {
        let manager = ServerNetworkManager.shared

        // Register enhanced observer with args and results before waiting for
        // any MCP connection. Callers can await this method when they need the
        // observer installed before a provider readiness boundary returns.
        let observer = ServerNetworkManager.ToolEventObserver(
            onCalled: onCalled,
            onCompleted: onCompleted,
            onOrdinaryActivity: onOrdinaryActivity
        )
        let token = await manager.registerToolEventObserver(for: runID, observer: observer)
        trackedRunID = runID
        observerToken = token
        hasUnregistered = false
        return token
    }

    /// Wait for a matching MCP connection after an observer has already been registered.
    func waitForConnectionAfterRegistration(
        runID: UUID,
        observerToken expectedToken: UUID,
        clientNameHint: String?,
        connectionTimeoutSeconds: TimeInterval = 10.0,
        fallbackTimeoutSeconds: TimeInterval = 5.0,
        keepObserversOnTimeout: Bool = true
    ) async {
        let manager = ServerNetworkManager.shared
        guard trackedRunID == runID, observerToken == expectedToken, !hasUnregistered else { return }
        #if DEBUG
            await beforeConnectionLookupForTesting?()
        #endif

        // Wait for connection (with cancellation checks)
        guard !Task.isCancelled else {
            await unregisterObserverOnce(for: runID, expectedToken: expectedToken, manager: manager)
            return
        }

        var resolvedID: UUID?
        if let hint = clientNameHint {
            resolvedID = await manager.waitForNewConnection(clientName: hint, timeout: connectionTimeoutSeconds)
        }
        if !Task.isCancelled, resolvedID == nil {
            resolvedID = await manager.waitForNewConnection(clientName: nil, timeout: fallbackTimeoutSeconds)
        }

        if Task.isCancelled {
            await unregisterObserverOnce(for: runID, expectedToken: expectedToken, manager: manager)
        } else if resolvedID == nil, !keepObserversOnTimeout {
            await unregisterObserverOnce(for: runID, expectedToken: expectedToken, manager: manager)
        }
    }

    /// Registers an enhanced tool event observer that receives args on call and result on completion.
    func startEnhanced(
        runID: UUID,
        clientNameHint: String?,
        connectionTimeoutSeconds: TimeInterval = 10.0,
        fallbackTimeoutSeconds: TimeInterval = 5.0,
        keepObserversOnTimeout: Bool = true,
        onCalled: @escaping @Sendable (UUID, String, [String: Value]?) async -> Void,
        onCompleted: @escaping @Sendable (UUID, String, [String: Value]?, String, Bool) async -> Void
    ) async {
        let token = await registerEnhancedObserver(
            runID: runID,
            onCalled: onCalled,
            onCompleted: onCompleted
        )
        await waitForConnectionAfterRegistration(
            runID: runID,
            observerToken: token,
            clientNameHint: clientNameHint,
            connectionTimeoutSeconds: connectionTimeoutSeconds,
            fallbackTimeoutSeconds: fallbackTimeoutSeconds,
            keepObserversOnTimeout: keepObserversOnTimeout
        )
    }

    /// Unregister exactly once to avoid double-cleanup races
    private func unregisterObserverOnce(for runID: UUID, expectedToken: UUID? = nil, manager: ServerNetworkManager) async {
        guard !hasUnregistered, trackedRunID == runID,
              expectedToken == nil || observerToken == expectedToken else { return }
        let token = observerToken
        hasUnregistered = true
        trackedRunID = nil
        observerToken = nil

        if let token {
            await manager.unregisterToolEventObserver(for: runID, token: token)
        }
        // Registration publishes trackedRunID and token together. No token means no owned
        // observer, never permission to unregister another tracker's run-scoped observers.
    }

    /// Detaches the observer if one was registered.
    func stop() async {
        guard !hasUnregistered, let runID = trackedRunID else { return }
        await unregisterObserverOnce(for: runID, manager: ServerNetworkManager.shared)
    }

    /// Detaches the observer only if the tracker still owns the expected run.
    func stop(ifTracking runID: UUID?) async {
        guard let runID else { return }
        await unregisterObserverOnce(for: runID, manager: ServerNetworkManager.shared)
    }
}

/// Accepts transcript-facing tool events synchronously and delivers them in FIFO order.
///
/// MCP observer callbacks enqueue here before their first suspension, so tool dispatch and
/// completion response paths never wait for main-actor transcript/UI work. Each controller
/// owns one mailbox, which preserves call-before-completion ordering for that tab while
/// retaining at most one drain task.
final class AgentToolEventDeliveryMailbox: @unchecked Sendable {
    typealias Operation = @Sendable () async -> Void

    private let lock = NSLock()
    private var queuedOperations: [Operation] = []
    private var queuedOperationHead = 0
    private var nextDrainToken: UInt64 = 0
    private var activeDrainToken: UInt64?
    private var idleContinuations: [CheckedContinuation<Void, Never>] = []

    func enqueue(_ operation: @escaping Operation) {
        lock.lock()
        queuedOperations.append(operation)
        scheduleDrainIfNeeded()
        lock.unlock()
    }

    var isIdle: Bool {
        lock.withLock { activeDrainToken == nil && queuedOperationHead == queuedOperations.count }
    }

    func waitUntilIdle() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            guard activeDrainToken != nil || queuedOperationHead < queuedOperations.count else {
                lock.unlock()
                continuation.resume()
                return
            }
            idleContinuations.append(continuation)
            lock.unlock()
        }
    }

    #if DEBUG
        func idleWaiterCountForTesting() -> Int {
            lock.withLock { idleContinuations.count }
        }
    #endif

    private func scheduleDrainIfNeeded() {
        guard activeDrainToken == nil, queuedOperationHead < queuedOperations.count else { return }
        nextDrainToken &+= 1
        let token = nextDrainToken
        activeDrainToken = token
        Task { [weak self] in
            await self?.drain(token: token)
        }
    }

    private func takeNextOperation(token: UInt64) -> Operation? {
        lock.lock()
        defer { lock.unlock() }
        guard activeDrainToken == token, queuedOperationHead < queuedOperations.count else {
            return nil
        }
        let operation = queuedOperations[queuedOperationHead]
        queuedOperationHead += 1
        if queuedOperationHead == queuedOperations.count {
            queuedOperations.removeAll(keepingCapacity: true)
            queuedOperationHead = 0
        } else if queuedOperationHead >= 64, queuedOperationHead * 2 >= queuedOperations.count {
            queuedOperations.removeFirst(queuedOperationHead)
            queuedOperationHead = 0
        }
        return operation
    }

    private func drain(token: UInt64) async {
        while let operation = takeNextOperation(token: token) {
            await operation()
        }
        drainDidFinish(token: token)
    }

    private func drainDidFinish(token: UInt64) {
        lock.lock()
        guard activeDrainToken == token else {
            lock.unlock()
            return
        }
        activeDrainToken = nil
        scheduleDrainIfNeeded()
        guard activeDrainToken == nil, queuedOperationHead == queuedOperations.count else {
            lock.unlock()
            return
        }
        let continuations = idleContinuations
        idleContinuations.removeAll(keepingCapacity: true)
        lock.unlock()
        for continuation in continuations {
            continuation.resume()
        }
    }
}

// SEARCH-HELPER: AgentToolTrackingController, TrackerLifecycle, TrackerBinding, ToolTracking
/// Shared lifecycle shim for MCP tool tracking across all provider runtimes.
///
/// Owns a single `AgentToolTracker` + `Task` + `runID` triple so provider owners
/// (Claude, Codex, ACP) don't need to duplicate this state. Each provider owner
/// keeps one instance per tab (via `[UUID: AgentToolTrackingController]` dictionary).
///
/// Starting tracking for the same `runID` and optional attempt scope is a no-op. Starting for a different `runID`
/// serializes teardown of the prior registration before re-registering. Callbacks are suppressed if the `trackedRunID`
/// has changed by delivery time (stale-delivery protection).
///
/// Related:
/// - AgentToolTracker (actor): /RepoPrompt/Services/AI/Agents/AgentToolTracker.swift
/// - ClaudeAgentModeCoordinator: /RepoPrompt/Services/AgentMode/Claude/ClaudeAgentModeCoordinator.swift
/// - CodexAgentModeCoordinator: /RepoPrompt/Services/AgentMode/Codex/CodexAgentModeCoordinator.swift
/// - ACPIntegratedAgentModeRunner: /RepoPrompt/Services/AgentMode/Runners/ACPIntegratedAgentModeRunner.swift
final class AgentToolTrackingController {
    private struct PreencodedArgsPayload {
        let invocationID: UUID
        let json: String?
    }

    private struct CachedInvocationArgs {
        let args: [String: Value]?
        let json: String?
    }

    @TaskLocal private static var preencodedArgsForCurrentDelivery: PreencodedArgsPayload?
    private static let maxCachedInvocationArgsCount = 256

    private let tracker = AgentToolTracker()
    private let eventDeliveryMailbox = AgentToolEventDeliveryMailbox()
    private var trackingTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
    private var registrationRunID: UUID?
    private var trackingGeneration: UInt64 = 0
    private var trackingAttemptID: UUID?
    private(set) var trackedRunID: UUID?

    // MARK: - Callback-Based API (used by Claude, Codex, ACP)

    /// Start tracking MCP tool events for a run, delivering callbacks on the main actor.
    ///
    /// - The default is unchanged run-scoped reuse. Exact owners may refresh an attempt scope.
    /// - If run and optional attempt scope match, this is a no-op.
    /// - If a different run is tracked, prior teardown is serialized before registration.
    /// - Stale callbacks (where `trackedRunID` has changed) are silently dropped.
    @MainActor func startTracking(
        runID: UUID,
        attemptID: UUID? = nil,
        clientNameHint: String?,
        onCalled: @escaping @MainActor (_ invocationID: UUID, _ toolName: String, _ args: [String: Value]?) -> Void,
        onCompleted: @escaping @MainActor (_ invocationID: UUID, _ toolName: String, _ args: [String: Value]?, _ resultJSON: String, _ isError: Bool) -> Void,
        onOrdinaryActivity: (@MainActor @Sendable () -> Void)? = nil
    ) async {
        if trackedRunID == runID, trackingAttemptID == attemptID {
            if registrationRunID == runID, let registrationTask {
                await registrationTask.value
            }
            return
        }

        trackingAttemptID = attemptID
        trackingGeneration &+= 1
        let generation = trackingGeneration
        let previousRegistrationTask = registrationTask
        let previousRunID = registrationRunID ?? trackedRunID
        trackingTask?.cancel()
        trackingTask = nil
        registrationRunID = runID
        trackedRunID = runID

        let registrationTask = Task { [weak self, tracker, eventDeliveryMailbox, previousRegistrationTask, previousRunID] in
            if let previousRegistrationTask {
                await previousRegistrationTask.value
            }
            await tracker.stop(ifTracking: previousRunID)
            await eventDeliveryMailbox.waitUntilIdle()
            let shouldRegister = await MainActor.run { [weak self] in
                guard let self else { return false }
                return trackedRunID == runID && trackingGeneration == generation
            }
            guard shouldRegister else { return }
            let preencodedArgsByInvocationID = OSAllocatedUnfairLock<[UUID: CachedInvocationArgs]>(initialState: [:])
            let token = await tracker.registerEnhancedObserver(
                runID: runID,
                onCalled: { [weak self, eventDeliveryMailbox] invocationID, toolName, args in
                    let invocationContext = MCPInvocationContextBridge.current
                    #if DEBUG
                        let scheduledAt = DispatchTime.now().uptimeNanoseconds
                        EditFlowPerf.lifecycleEvent(
                            EditFlowPerf.Lifecycle.MCPToolCall.mainActorScheduled,
                            EditFlowPerf.Dimensions(toolName: toolName, observerType: "event_call", runID: runID.uuidString)
                        )
                    #endif
                    MCPToolObserverAttributionContext.record(
                        correlationPath: "deferred_transcript_fifo",
                        scannedItemCount: 0
                    )
                    eventDeliveryMailbox.enqueue { [weak self] in
                        let preencodedJSON = Self.encodeArgsToJSONUncached(args)
                        preencodedArgsByInvocationID.withLock { cache in
                            if cache.count >= Self.maxCachedInvocationArgsCount {
                                cache.removeAll(keepingCapacity: true)
                            }
                            cache[invocationID] = CachedInvocationArgs(args: args, json: preencodedJSON)
                        }
                        let preencodedPayload = PreencodedArgsPayload(invocationID: invocationID, json: preencodedJSON)
                        #if DEBUG
                            let bodyDurationMicroseconds = await MainActor.run { [weak self] in
                                let enteredAt = DispatchTime.now().uptimeNanoseconds
                                EditFlowPerf.lifecycleEvent(
                                    EditFlowPerf.Lifecycle.MCPToolCall.mainActorEntered,
                                    EditFlowPerf.Dimensions(
                                        toolName: toolName,
                                        observerType: "event_call",
                                        queueDelayMicroseconds: Int((enteredAt - scheduledAt) / 1000),
                                        runID: runID.uuidString
                                    )
                                )
                                guard let self, shouldDeliverCallback(for: runID) else { return 0 }
                                Self.$preencodedArgsForCurrentDelivery.withValue(preencodedPayload) {
                                    MCPInvocationContextBridge.currentTaskLocal.withValue(invocationContext) {
                                        onCalled(invocationID, toolName, args)
                                    }
                                }
                                return Int((DispatchTime.now().uptimeNanoseconds - enteredAt) / 1000)
                            }
                            EditFlowPerf.lifecycleEvent(
                                EditFlowPerf.Lifecycle.MCPToolCall.mainActorExited,
                                EditFlowPerf.Dimensions(
                                    toolName: toolName,
                                    observerType: "event_call",
                                    durationMicroseconds: bodyDurationMicroseconds,
                                    runID: runID.uuidString
                                )
                            )
                        #else
                            await MainActor.run { [weak self] in
                                guard let self, shouldDeliverCallback(for: runID) else { return }
                                Self.$preencodedArgsForCurrentDelivery.withValue(preencodedPayload) {
                                    MCPInvocationContextBridge.currentTaskLocal.withValue(invocationContext) {
                                        onCalled(invocationID, toolName, args)
                                    }
                                }
                            }
                        #endif
                    }
                },
                onCompleted: { [weak self, eventDeliveryMailbox] invocationID, toolName, args, resultJSON, isError in
                    let invocationContext = MCPInvocationContextBridge.current
                    #if DEBUG
                        let scheduledAt = DispatchTime.now().uptimeNanoseconds
                        EditFlowPerf.lifecycleEvent(
                            EditFlowPerf.Lifecycle.MCPToolCall.mainActorScheduled,
                            EditFlowPerf.Dimensions(toolName: toolName, observerType: "event_completion", runID: runID.uuidString)
                        )
                    #endif
                    MCPToolObserverAttributionContext.record(
                        correlationPath: "deferred_transcript_fifo",
                        scannedItemCount: 0
                    )
                    eventDeliveryMailbox.enqueue { [weak self] in
                        let cached = preencodedArgsByInvocationID.withLock { $0.removeValue(forKey: invocationID) }
                        let preencodedJSON: String? = if let cached, cached.args == args {
                            cached.json
                        } else {
                            Self.encodeArgsToJSONUncached(args)
                        }
                        let preencodedPayload = PreencodedArgsPayload(invocationID: invocationID, json: preencodedJSON)
                        #if DEBUG
                            let bodyDurationMicroseconds = await MainActor.run { [weak self] in
                                let enteredAt = DispatchTime.now().uptimeNanoseconds
                                EditFlowPerf.lifecycleEvent(
                                    EditFlowPerf.Lifecycle.MCPToolCall.mainActorEntered,
                                    EditFlowPerf.Dimensions(
                                        toolName: toolName,
                                        observerType: "event_completion",
                                        queueDelayMicroseconds: Int((enteredAt - scheduledAt) / 1000),
                                        runID: runID.uuidString
                                    )
                                )
                                guard let self, shouldDeliverCallback(for: runID) else { return 0 }
                                Self.$preencodedArgsForCurrentDelivery.withValue(preencodedPayload) {
                                    MCPInvocationContextBridge.currentTaskLocal.withValue(invocationContext) {
                                        onCompleted(invocationID, toolName, args, resultJSON, isError)
                                    }
                                }
                                return Int((DispatchTime.now().uptimeNanoseconds - enteredAt) / 1000)
                            }
                            EditFlowPerf.lifecycleEvent(
                                EditFlowPerf.Lifecycle.MCPToolCall.mainActorExited,
                                EditFlowPerf.Dimensions(
                                    toolName: toolName,
                                    observerType: "event_completion",
                                    durationMicroseconds: bodyDurationMicroseconds,
                                    resultBytes: resultJSON.utf8.count,
                                    runID: runID.uuidString
                                )
                            )
                        #else
                            await MainActor.run { [weak self] in
                                guard let self, shouldDeliverCallback(for: runID) else { return }
                                Self.$preencodedArgsForCurrentDelivery.withValue(preencodedPayload) {
                                    MCPInvocationContextBridge.currentTaskLocal.withValue(invocationContext) {
                                        onCompleted(invocationID, toolName, args, resultJSON, isError)
                                    }
                                }
                            }
                        #endif
                    }
                },
                onOrdinaryActivity: onOrdinaryActivity.map { callback in
                    let deliver: @MainActor @Sendable () -> Void = { [weak self] in
                        guard let self, trackedRunID == runID, trackingGeneration == generation else { return }
                        callback()
                    }
                    return { @Sendable [eventDeliveryMailbox] in
                        eventDeliveryMailbox.enqueue { await deliver() }
                    }
                }
            )
            guard let self, trackedRunID == runID, trackingGeneration == generation else { return }
            // Carry the exact registration across the Task hop. A cancelled predecessor may
            // finish its connection lookup after a new attempt has reused the same run ID.
            trackingTask = Task { [tracker] in
                await tracker.waitForConnectionAfterRegistration(
                    runID: runID, observerToken: token, clientNameHint: clientNameHint
                )
            }
        }
        self.registrationTask = registrationTask
        registrationRunID = runID

        await registrationTask.value
        guard trackedRunID == runID, trackingGeneration == generation else { return }
        if registrationRunID == runID {
            self.registrationTask = nil
            registrationRunID = nil
        }
    }

    @MainActor private func shouldDeliverCallback(for runID: UUID) -> Bool {
        // `ServerNetworkManager` fires observer callbacks synchronously, but the
        // controller hops them to the main actor for UI mutation. A fast tool can
        // complete and the run can stop tracking before that hop executes. Deliver
        // already-fired callbacks when no newer run has taken ownership; still drop
        // callbacks after this controller starts tracking a different run.
        trackedRunID == runID || trackedRunID == nil
    }

    // MARK: - Continuation-Based API (used by headless providers)

    /// Start tracking and yield tool events into an `AsyncThrowingStream` continuation.
    /// This is the original API retained for headless provider compatibility.
    func startTracking(
        runID: UUID,
        clientNameHint: String,
        continuation: AsyncThrowingStream<AIStreamResult, any Swift.Error>.Continuation
    ) {
        trackingTask?.cancel()
        trackingTask = Task {
            await tracker.startEnhanced(
                runID: runID,
                clientNameHint: clientNameHint,
                onCalled: { invocationID, toolName, args in
                    let argsJSON = Self.encodeArgsToJSON(args)
                    let event = AIStreamResult(
                        type: "tool_call",
                        text: nil,
                        toolName: toolName,
                        toolArgs: argsJSON,
                        toolInvocationID: invocationID,
                        toolArgsJSON: argsJSON
                    )
                    continuation.yield(event)
                },
                onCompleted: { invocationID, toolName, args, resultJSON, isError in
                    let argsJSON = Self.encodeArgsToJSON(args)
                    let event = AIStreamResult(
                        type: "tool_result",
                        text: nil,
                        toolName: toolName,
                        toolArgs: argsJSON,
                        toolOutput: resultJSON,
                        toolInvocationID: invocationID,
                        toolResultJSON: resultJSON,
                        toolArgsJSON: argsJSON,
                        toolIsError: isError
                    )
                    continuation.yield(event)
                }
            )
        }
    }

    // MARK: - Lifecycle

    @MainActor func stopTracking() async {
        trackingGeneration &+= 1
        let stopGeneration = trackingGeneration
        let stoppedRunID = registrationRunID ?? trackedRunID
        let previousRegistrationTask = registrationTask
        let trackingToCancel = trackingTask
        trackedRunID = nil
        registrationRunID = nil
        trackingToCancel?.cancel()
        trackingTask = nil

        let stopTask = Task { [tracker, eventDeliveryMailbox, previousRegistrationTask, trackingToCancel, stoppedRunID] in
            if let previousRegistrationTask {
                await previousRegistrationTask.value
            }
            if let trackingToCancel {
                await trackingToCancel.value
            }
            await tracker.stop(ifTracking: stoppedRunID)
            await eventDeliveryMailbox.waitUntilIdle()
        }
        registrationTask = stopTask
        await stopTask.value

        guard trackingGeneration == stopGeneration, trackedRunID == nil else { return }
        registrationTask = nil
    }

    func waitForPendingEventDeliveries() async {
        await eventDeliveryMailbox.waitUntilIdle()
    }

    #if DEBUG
        var pendingEventDeliveryWaiterCountForTesting: Int {
            eventDeliveryMailbox.idleWaiterCountForTesting()
        }

        /// A deterministic suspension of this existing FIFO, not an observer-completion fence.
        func enqueueEventDeliveryBarrierForTesting(_ operation: @escaping @Sendable () async -> Void) {
            eventDeliveryMailbox.enqueue(operation)
        }
    #endif

    // MARK: - Helpers

    /// Encode tool arguments to JSON string for display, reusing off-MainActor pre-encoded
    /// output when invoked within a tracker delivery for the same `invocationID`.
    static func encodeArgsToJSON(_ args: [String: Value]?, invocationID: UUID? = nil) -> String? {
        if let invocationID,
           let preencoded = preencodedArgsForCurrentDelivery,
           preencoded.invocationID == invocationID
        {
            return preencoded.json
        }
        return encodeArgsToJSONUncached(args)
    }

    private static func encodeArgsToJSONUncached(_ args: [String: Value]?) -> String? {
        guard let args, !args.isEmpty else { return nil }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(args)
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}
