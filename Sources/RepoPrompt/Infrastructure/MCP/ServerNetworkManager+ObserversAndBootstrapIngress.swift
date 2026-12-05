import RepoPromptMCPServer
import RepoPromptSettingsCore

// MARK: - Connection Management Components

import Combine
import CryptoKit
import Darwin
import Dispatch
import Foundation
import Logging
import MCP
import Ontology
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptShared
import RepoPromptWorkspaceContext
import SwiftUI

private let log = mcpConnectionManagerLog

extension ServerNetworkManager {
    // MARK: - Enhanced Tool Event Observers (with args and results)

    /// Register an enhanced tool event observer that receives args on call and result on completion
    @discardableResult
    func registerToolEventObserver(for runID: UUID, observer: ToolEventObserver) -> UUID {
        let token = UUID()
        toolEventObservers[runID, default: [:]][token] = observer
        connectionLog("Registered tool event observer for runID: \(runID) token: \(token)")
        return token
    }

    /// Unregister one tool event observer for a specific run.
    ///
    /// Owner-scoped teardown should use this token-specific path so another
    /// observer registered for the same run remains active. If the observer was
    /// already captured by a run-wide unregister, wait for that cleanup barrier
    /// instead of returning before its in-flight delivery drains.
    func unregisterToolEventObserver(for runID: UUID, token: UUID) async {
        let removedObserver: ToolEventObserver?
        if var observers = toolEventObservers[runID] {
            removedObserver = observers.removeValue(forKey: token)
            if observers.isEmpty {
                toolEventObservers.removeValue(forKey: runID)
            } else {
                toolEventObservers[runID] = observers
            }
        } else {
            removedObserver = nil
        }

        if let removedObserver {
            await removedObserver.deliveryBarrier.waitUntilIdle()
            connectionLog("Unregistered tool event observer for runID: \(runID) token: \(token)")
            return
        }

        if let unregistration = toolObserverUnregistrationsByRunID[runID] {
            await unregistration.task.value
        }
    }

    /// Unregister all tool event observers for a specific run
    func unregisterToolEventObservers(for runID: UUID) async {
        await unregisterToolObservers(for: runID)
    }

    func toolEventObserverCount(for runID: UUID? = nil) -> Int {
        if let runID {
            return toolEventObservers[runID]?.count ?? 0
        }
        return toolEventObservers.values.reduce(into: 0) { partialResult, observers in
            partialResult += observers.count
        }
    }

    /// Notify observers when a tool is called (with args).
    /// Deliver synchronously to preserve ordering with completion callbacks in the same turn.
    @discardableResult
    func fireToolCalledObservers(runID: UUID, invocationID: UUID, toolName: String, args: [String: Value]?) async -> Int {
        guard let observers = toolEventObservers[runID], !observers.isEmpty else {
            if MCPIntegrationHelper.isRepoPromptToolNameAfterNormalization(toolName) {
                mcpToolTrackingDiagnostic(
                    "MCP observer call skipped no event observers runID=\(runID.uuidString) " +
                        "tool=\(toolName) invocation=\(invocationID.uuidString)"
                )
            }
            return 0
        }
        let observerEntries = Array(observers)
        observerEntries.forEach { $0.value.deliveryBarrier.beginDeliveries() }
        defer { observerEntries.forEach { $0.value.deliveryBarrier.endDelivery() } }
        #if DEBUG
            let batchStart = DispatchTime.now().uptimeNanoseconds
            await debugBeforeToolEventObserverDeliveryForTesting?()
        #endif
        for (position, entry) in observerEntries.enumerated() {
            let (token, observer) = entry
            #if DEBUG
                let scheduledAt = DispatchTime.now().uptimeNanoseconds
                let dimensions = EditFlowPerf.Dimensions(
                    toolName: toolName,
                    observerToken: token.uuidString,
                    observerType: "event_call",
                    serialPosition: position,
                    queueDelayMicroseconds: Self.debugElapsedMicroseconds(from: batchStart, to: scheduledAt),
                    correlationPath: "invocation_id",
                    scannedItemCount: 0,
                    runID: runID.uuidString
                )
                EditFlowPerf.lifecycleEvent(EditFlowPerf.Lifecycle.MCPToolCall.observerScheduled, dimensions)
                EditFlowPerf.lifecycleEvent(EditFlowPerf.Lifecycle.MCPToolCall.observerEntered, dimensions)
            #endif
            #if DEBUG
                let recorder = MCPToolObserverAttributionRecorder()
                await MCPToolObserverAttributionContext.$recorder.withValue(recorder) {
                    await observer.onCalled(invocationID, toolName, args)
                }
                let attribution = recorder.snapshot()
                let finishedAt = DispatchTime.now().uptimeNanoseconds
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.MCPToolCall.observerExited,
                    EditFlowPerf.Dimensions(
                        toolName: toolName,
                        observerToken: token.uuidString,
                        observerType: "event_call",
                        serialPosition: position,
                        queueDelayMicroseconds: Self.debugElapsedMicroseconds(from: batchStart, to: scheduledAt),
                        durationMicroseconds: Self.debugElapsedMicroseconds(from: scheduledAt, to: finishedAt),
                        correlationPath: attribution?.correlationPath ?? "unreported",
                        scannedItemCount: attribution?.scannedItemCount ?? 0,
                        runID: runID.uuidString
                    )
                )
            #else
                await observer.onCalled(invocationID, toolName, args)
            #endif
        }
        connectionLog("Tool called observers fired for runID \(runID) tool \(toolName) count \(observers.count)")
        return observers.count
    }

    /// Notify observers when a tool completes (with result).
    /// Deliver synchronously so tool cards can finalize before run-end fallback logic executes.
    @discardableResult
    func fireToolCompletedObservers(
        runID: UUID,
        invocationID: UUID,
        toolName: String,
        args: [String: Value]?,
        resultJSON: String,
        isError: Bool,
        shouldDeliver: (@Sendable () async -> Bool)? = nil
    ) async -> Int {
        guard let observers = toolEventObservers[runID], !observers.isEmpty else {
            if MCPIntegrationHelper.isRepoPromptToolNameAfterNormalization(toolName) {
                mcpToolTrackingDiagnostic(
                    "MCP observer completion skipped no event observers runID=\(runID.uuidString) " +
                        "tool=\(toolName) invocation=\(invocationID.uuidString) isError=\(isError) resultChars=\(resultJSON.count)"
                )
            }
            return 0
        }
        let observerEntries = Array(observers)
        observerEntries.forEach { $0.value.deliveryBarrier.beginDeliveries() }
        defer { observerEntries.forEach { $0.value.deliveryBarrier.endDelivery() } }
        #if DEBUG
            let batchStart = DispatchTime.now().uptimeNanoseconds
            await debugBeforeToolEventObserverDeliveryForTesting?()
        #endif
        var firedCount = 0
        for (position, entry) in observerEntries.enumerated() {
            let (token, observer) = entry
            guard let onCompleted = observer.onCompleted else { continue }
            if let shouldDeliver, await !shouldDeliver() {
                break
            }
            firedCount += 1
            #if DEBUG
                let scheduledAt = DispatchTime.now().uptimeNanoseconds
                let recorder = MCPToolObserverAttributionRecorder()
                let dimensions = EditFlowPerf.Dimensions(
                    toolName: toolName,
                    observerToken: token.uuidString,
                    observerType: "event_completion",
                    serialPosition: position,
                    queueDelayMicroseconds: Self.debugElapsedMicroseconds(from: batchStart, to: scheduledAt),
                    resultBytes: resultJSON.utf8.count,
                    runID: runID.uuidString
                )
                EditFlowPerf.lifecycleEvent(EditFlowPerf.Lifecycle.MCPToolCall.observerScheduled, dimensions)
                EditFlowPerf.lifecycleEvent(EditFlowPerf.Lifecycle.MCPToolCall.observerEntered, dimensions)
                await MCPToolObserverAttributionContext.$recorder.withValue(recorder) {
                    await onCompleted(invocationID, toolName, args, resultJSON, isError)
                }
                let attribution = recorder.snapshot()
                let finishedAt = DispatchTime.now().uptimeNanoseconds
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.MCPToolCall.observerExited,
                    EditFlowPerf.Dimensions(
                        toolName: toolName,
                        observerToken: token.uuidString,
                        observerType: "event_completion",
                        serialPosition: position,
                        queueDelayMicroseconds: Self.debugElapsedMicroseconds(from: batchStart, to: scheduledAt),
                        durationMicroseconds: Self.debugElapsedMicroseconds(from: scheduledAt, to: finishedAt),
                        correlationPath: attribution?.correlationPath ?? "unreported",
                        scannedItemCount: attribution?.scannedItemCount ?? 0,
                        resultBytes: resultJSON.utf8.count,
                        runID: runID.uuidString
                    )
                )
            #else
                await onCompleted(invocationID, toolName, args, resultJSON, isError)
            #endif
        }
        connectionLog("Tool completed observers fired for runID \(runID) tool \(toolName) count \(firedCount)")
        return firedCount
    }

    #if DEBUG
        private nonisolated static func debugElapsedMicroseconds(from start: UInt64, to end: UInt64) -> Int {
            guard end >= start else { return 0 }
            return Int(min((end - start) / 1000, UInt64(Int.max)))
        }
    #endif

    // MARK: - Connection Waiter Helpers (event-driven, replaces 100ms polling)

    /// Find a matching connection among current connections, excluding those in the exclude set.
    /// Checks both admitted (clientIDByConnection) and pending (pendingConnections) names.
    private func findMatchingConnection(
        excluding: Set<UUID>,
        clientName: String?,
        lifecycleGeneration expectedLifecycleGeneration: UInt64
    ) -> UUID? {
        guard isCurrentLifecycle(expectedLifecycleGeneration) else { return nil }
        for (id, _) in connections {
            guard !connectionsBeingRemoved.contains(id),
                  connectionLifecycleGenerationByID[id] == expectedLifecycleGeneration
            else { continue }
            guard !excluding.contains(id) else { continue }

            if let nameFilter = clientName {
                // Prefer authoritative admission mapping
                if MCPClientIdentity.matches(clientIDByConnection[id], nameFilter) {
                    return id
                }
                // Also accept pre-admission handshake name
                if MCPClientIdentity.matches(pendingConnections[id], nameFilter) {
                    return id
                }
                // No name yet or mismatched
                continue
            } else {
                // No filter - return first new connection
                return id
            }
        }
        return nil
    }

    /// Resume a waiter with a result (connection ID or nil for timeout/cancel).
    /// Ensures single-shot resumption by removing waiter before resuming.
    func resumeWaiter(_ waiterID: UUID, lifecycleGeneration expectedLifecycleGeneration: UInt64? = nil, with connectionID: UUID?) {
        guard let waiter = connectionWaiters[waiterID] else { return }
        if let expectedLifecycleGeneration {
            guard waiter.lifecycleGeneration == expectedLifecycleGeneration else { return }
        }
        connectionWaiters.removeValue(forKey: waiterID)
        waiter.timeoutTask?.cancel()
        waiter.continuation.resume(returning: connectionID)
    }

    /// Cancel a waiter (called from task cancellation handler).
    /// Note: Intentionally no logging here to avoid actor hop complexity during cancellation
    /// which can cause resource starvation/deadlock.
    private func cancelWaiter(_ waiterID: UUID, lifecycleGeneration expectedLifecycleGeneration: UInt64) {
        resumeWaiter(waiterID, lifecycleGeneration: expectedLifecycleGeneration, with: nil)
    }

    /// Notify waiters when a new connection arrives. Resumes the first matching waiter (FIFO).
    /// Called from handleBootstrapConnection after adding to connections.
    func notifyConnectionWaiters(connectionID: UUID, clientName: String?, lifecycleGeneration expectedLifecycleGeneration: UInt64) {
        guard isCurrentConnection(connectionID, lifecycleGeneration: expectedLifecycleGeneration) else { return }
        let actualName = clientName ?? "unknown"
        var matchedWaiterID: UUID?

        for (waiterID, waiter) in connectionWaiters {
            guard waiter.lifecycleGeneration == expectedLifecycleGeneration else { continue }
            guard !waiter.excludeExisting.contains(connectionID) else {
                mcpACPLog("[MCP-ACP] waiter=\(waiterID) connection=\(connectionID) skipped existing expected=\(waiter.clientName ?? "<any>") actual=\(actualName)")
                continue
            }
            let isMatch = waiter.clientName == nil || MCPClientIdentity.matches(waiter.clientName, clientName)
            mcpACPLog("[MCP-ACP] waiter=\(waiterID) connection=\(connectionID) expected=\(waiter.clientName ?? "<any>") actual=\(actualName) match=\(isMatch)")
            if isMatch {
                matchedWaiterID = waiterID
                break
            }
        }

        guard let matchID = matchedWaiterID else {
            mcpACPLog("[MCP-ACP] no waiter matched connection=\(connectionID) actual=\(actualName)")
            return
        }

        let waiter = connectionWaiters[matchID]
        connectionLog("Found new connection \(connectionID) for waiting client: \(waiter?.clientName ?? "any") (actual: \(actualName))")
        resumeWaiter(matchID, lifecycleGeneration: expectedLifecycleGeneration, with: connectionID)
    }

    /// Wait for a new connection from a specific client (for Context Builder).
    /// Uses event-driven continuations instead of polling for efficiency.
    /// Returns the connection ID once established, or nil if timeout/cancelled.
    ///
    /// For name-filtered waits, we only exclude connections that already have the target
    /// client name. This allows bootstrap connections (which exist before MCP initialize)
    /// to satisfy waiters once their MCP client name is established.
    func waitForNewConnection(clientName: String?, timeout: TimeInterval = 10.0) async -> UUID? {
        let waiterLifecycleGeneration = lifecycleGeneration
        guard isCurrentLifecycle(waiterLifecycleGeneration) else { return nil }

        // Compute exclusion set based on whether we're filtering by name
        let existing: Set<UUID>
        if let targetName = clientName {
            // Only exclude connections that already match this client name.
            // This allows bootstrap connections to satisfy waiters once MCP initialize arrives.
            let alreadyMatching = connections.keys.filter { id in
                guard connectionLifecycleGenerationByID[id] == waiterLifecycleGeneration else { return false }
                let admitted = clientIDByConnection[id]
                let pending = pendingConnections[id]
                return admitted == targetName || pending == targetName
            }
            existing = Set(alreadyMatching)
        } else {
            // Unfiltered waiter: exclude all existing connections from this lifecycle.
            existing = Set(connections.keys.filter { connectionLifecycleGenerationByID[$0] == waiterLifecycleGeneration })
        }

        // Fast path: check if a matching connection already exists
        if let match = findMatchingConnection(
            excluding: existing,
            clientName: clientName,
            lifecycleGeneration: waiterLifecycleGeneration
        ) {
            let label = clientIDByConnection[match] ?? pendingConnections[match] ?? "unknown"
            connectionLog("Found existing connection \(match) for client: \(label)")
            return match
        }

        // Generate waiter ID before entering continuation so cancellation handler can capture it
        let waiterID = UUID()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<UUID?, Never>) in
                guard isCurrentLifecycle(waiterLifecycleGeneration) else {
                    continuation.resume(returning: nil)
                    return
                }

                // Schedule timeout task
                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(timeout))
                    await self?.handleWaiterTimeout(
                        waiterID,
                        lifecycleGeneration: waiterLifecycleGeneration,
                        clientName: clientName
                    )
                }

                // Register the waiter
                let waiter = ConnectionWaiter(
                    lifecycleGeneration: waiterLifecycleGeneration,
                    clientName: clientName,
                    excludeExisting: existing,
                    continuation: continuation,
                    timeoutTask: timeoutTask
                )
                connectionWaiters[waiterID] = waiter

                // Recheck after registration to close race window:
                // A connection may have arrived between fast-path check and registration
                if let match = findMatchingConnection(
                    excluding: existing,
                    clientName: clientName,
                    lifecycleGeneration: waiterLifecycleGeneration
                ) {
                    let label = clientIDByConnection[match] ?? pendingConnections[match] ?? "unknown"
                    connectionLog("Found connection \(match) for client: \(label) (post-registration recheck)")
                    resumeWaiter(
                        waiterID,
                        lifecycleGeneration: waiterLifecycleGeneration,
                        with: match
                    )
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelWaiter(
                    waiterID,
                    lifecycleGeneration: waiterLifecycleGeneration
                )
            }
        }
    }

    /// Handle waiter timeout - resume with nil if waiter still exists.
    private func handleWaiterTimeout(_ waiterID: UUID, lifecycleGeneration expectedLifecycleGeneration: UInt64, clientName: String?) {
        guard connectionWaiters[waiterID]?.lifecycleGeneration == expectedLifecycleGeneration else { return }
        if let clientName {
            connectionLog("Timed out waiting for connection from client: \(clientName)")
        } else {
            connectionLog("Timed out waiting for connection without client hint")
        }
        resumeWaiter(waiterID, lifecycleGeneration: expectedLifecycleGeneration, with: nil)
    }

    /// Backwards-compatible overload that preserves previous call sites.
    func waitForNewConnection(clientName: String, timeout: TimeInterval = 10.0) async -> UUID? {
        await waitForNewConnection(clientName: Optional(clientName), timeout: timeout)
    }

    @discardableResult
    func start() async -> StartOutcome {
        #if DEBUG
            print("[MCPStartup] ServerNetworkManager.start entered")
        #endif
        connectionLog("Starting network manager")
        if !isRunningState {
            lifecycleGeneration &+= 1
        }
        isRunningState = true
        let startLifecycleGeneration = lifecycleGeneration
        transferredBootstrapSockets.activate(lifecycleGeneration: startLifecycleGeneration)

        // Start bootstrap socket server for UNIX socket connections before maintenance
        // health checks can observe and restart a not-yet-created socket.
        bootstrapSocketTask?.cancel()
        await startBootstrapSocketServer(lifecycleGeneration: startLifecycleGeneration)

        // Full stop synchronously invalidates the lifecycle before its first await. Never
        // install maintenance or report degradation for a generation that is no longer running.
        guard isCurrentLifecycle(startLifecycleGeneration) else { return .superseded }

        // Maintenance ownership belongs to every running lifecycle, including one whose caller
        // cancels or whose initial readiness join expires. It is cancelled only by full stop or
        // replaced by a same-generation start, so degraded startup can self-heal later.
        startMaintenanceLoop(lifecycleGeneration: startLifecycleGeneration)

        let readinessOutcome = await waitForBootstrapListenerReady(
            lifecycleGeneration: startLifecycleGeneration,
            timeout: bootstrapLifecycleTiming.readinessTimeout
        )
        guard isCurrentLifecycle(startLifecycleGeneration) else { return .superseded }

        switch readinessOutcome {
        case .ready:
            return .ready
        case .timedOut:
            log.error("Bootstrap listener did not become ready within \(bootstrapLifecycleTiming.readinessTimeout)s for lifecycle \(startLifecycleGeneration); maintenance recovery remains active")
            return .degraded(.readinessTimedOut)
        case .cancelled:
            log.warning("Bootstrap listener readiness wait cancelled for lifecycle \(startLifecycleGeneration); maintenance recovery remains active")
            return .degraded(.readinessWaitCancelled)
        case .superseded:
            return .superseded
        }
    }

    /// Bounded join on the ready slot. This is the sole startup-completion probe: the slot
    /// identity must still be current after cross-actor diagnostics, and all listener
    /// acceptability invariants must hold. Every failed retry sleeps with exponential backoff;
    /// injected monotonic timing keeps lifecycle tests independent of production deadlines.
    private func waitForBootstrapListenerReady(
        lifecycleGeneration expectedLifecycleGeneration: UInt64,
        timeout: TimeInterval
    ) async -> BootstrapReadinessWaitOutcome {
        let deadline = bootstrapLifecycleTiming.monotonicNow() + timeout
        var retryDelay: TimeInterval = 0.005

        while true {
            guard isCurrentLifecycle(expectedLifecycleGeneration) else { return .superseded }
            guard !Task.isCancelled else { return .cancelled }

            if let server = bootstrapSocketServer,
               bootstrapSocketServerLifecycleGeneration == expectedLifecycleGeneration
            {
                let diagnostics = await server.diagnostics()
                guard isCurrentLifecycle(expectedLifecycleGeneration) else { return .superseded }
                guard !Task.isCancelled else { return .cancelled }
                if isCurrentBootstrapListener(server, lifecycleGeneration: expectedLifecycleGeneration),
                   diagnostics.isRunning,
                   diagnostics.listenFDValid,
                   diagnostics.ownsSocketPath,
                   diagnostics.acceptSourceExists
                {
                    return .ready
                }
            }

            let now = bootstrapLifecycleTiming.monotonicNow()
            guard now < deadline else { return .timedOut }
            let shouldAttemptStart = bootstrapSocketServer == nil
                && bootstrapStartingSocketServer == nil
                && !bootstrapStartInProgress
                && !bootstrapRestartInProgress
            let sleepDuration = min(retryDelay, deadline - now)
            guard sleepDuration > 0 else { return .timedOut }
            do {
                try await bootstrapLifecycleTiming.readinessSleep(sleepDuration)
            } catch {
                return isCurrentLifecycle(expectedLifecycleGeneration) ? .cancelled : .superseded
            }

            guard isCurrentLifecycle(expectedLifecycleGeneration) else { return .superseded }
            guard !Task.isCancelled else { return .cancelled }
            if shouldAttemptStart {
                await startBootstrapSocketServer(lifecycleGeneration: expectedLifecycleGeneration)
            }
            retryDelay = min(retryDelay * 2, 0.1)
        }
    }

    /// Starts the periodic maintenance loop for cleanup tasks.
    private func startMaintenanceLoop(lifecycleGeneration: UInt64) {
        guard isCurrentLifecycle(lifecycleGeneration) else { return }
        maintenanceTask?.cancel()
        maintenanceTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                guard await isCurrentLifecycle(lifecycleGeneration) else { return }
                await maintenanceTick(lifecycleGeneration: lifecycleGeneration)
                guard await isCurrentLifecycle(lifecycleGeneration) else { return }
                do { try await Task.sleep(for: .seconds(5)) }
                catch { break }
            }
        }
    }

    /// Performs periodic maintenance: cleans up expired reservations, cooldowns, policies, and stale kill signals.
    func maintenanceTick(lifecycleGeneration expectedLifecycleGeneration: UInt64) async {
        guard isCurrentLifecycle(expectedLifecycleGeneration) else { return }
        // Safety-net cleanup for edge cases / crashy mid-flight states.
        cleanupExpiredBootstrapReservations()
        cleanupExpiredKilledSessions()
        cleanupExpiredUserKilledClients()
        cleanupExpiredClientConnectionPolicies()
        await pruneNonViableConnections(lifecycleGeneration: expectedLifecycleGeneration)
        guard isCurrentLifecycle(expectedLifecycleGeneration) else { return }
        await pressureEvictIdleConnectionsIfNeeded(lifecycleGeneration: expectedLifecycleGeneration)
        guard isCurrentLifecycle(expectedLifecycleGeneration) else { return }
        await ensureBootstrapHealthy(lifecycleGeneration: expectedLifecycleGeneration)
        guard isCurrentLifecycle(expectedLifecycleGeneration) else { return }

        // Throttle kill signal cleanup (involves filesystem operations)
        let now = Date()
        if now.timeIntervalSince(lastKillSignalCleanupAt) >= killSignalCleanupInterval {
            lastKillSignalCleanupAt = now
            MCPKillSignal.cleanupStaleSignals(in: MCPFilesystemConstants.identity.killSignalsDirectoryURL())
        }
    }

    /// Removes expired queued ClientConnectionPolicy entries so they don't accumulate.
    /// Policies have TTL but were never pruned, causing unbounded growth over long runs.
    private func cleanupExpiredClientConnectionPolicies() {
        let now = Date()
        var removedCount = 0
        for (clientID, policies) in pendingPoliciesByClient {
            let filtered = policies.filter {
                $0.prunesOnlyAfterSettlement || now.timeIntervalSince($0.createdAt) < $0.ttl
            }
            if filtered.isEmpty {
                pendingPoliciesByClient.removeValue(forKey: clientID)
                removedCount += policies.count
            } else if filtered.count != policies.count {
                removedCount += policies.count - filtered.count
                pendingPoliciesByClient[clientID] = filtered
            }
        }
        if removedCount > 0 {
            connectionLog("Cleaned up \(removedCount) expired client connection policies")
        }
    }

    /// Prune connections that are no longer viable or have been stuck connecting too long.
    func pruneNonViableConnections(lifecycleGeneration expectedLifecycleGeneration: UInt64? = nil) async {
        if let expectedLifecycleGeneration {
            guard isCurrentLifecycle(expectedLifecycleGeneration) else { return }
        }
        guard !connections.isEmpty else { return }
        let now = Date()
        let connectingTimeout = TimeInterval(connectingTimeoutSeconds)
        var toRemove: [(UUID, MCPConnectionCloseContext)] = []

        for (id, mgr) in connections {
            if let expectedLifecycleGeneration {
                guard isCurrentLifecycle(expectedLifecycleGeneration) else { return }
            }
            let state = await mgr.connectionState()
            if let expectedLifecycleGeneration {
                guard isCurrentLifecycle(expectedLifecycleGeneration) else { return }
            }
            if case .failed = state {
                toRemove.append((
                    id,
                    MCPConnectionCloseContext(reason: "maintenance_prune_failed", initiator: .app)
                ))
                continue
            }
            if case .cancelled = state {
                toRemove.append((
                    id,
                    MCPConnectionCloseContext(reason: "maintenance_prune_cancelled", initiator: .app)
                ))
                continue
            }
            let viable = await mgr.isViableForRetention()
            if let expectedLifecycleGeneration {
                guard isCurrentLifecycle(expectedLifecycleGeneration) else { return }
            }
            if !viable {
                toRemove.append((
                    id,
                    MCPConnectionCloseContext(reason: "maintenance_prune_nonviable", initiator: .app)
                ))
                continue
            }
            if connectingTimeout > 0, state == .connecting {
                if let createdAt = connectionStats[id]?.createdAt,
                   now.timeIntervalSince(createdAt) > connectingTimeout
                {
                    log.warning("Pruning connection \(id) stuck in connecting for \(Int(now.timeIntervalSince(createdAt)))s")
                    toRemove.append((
                        id,
                        MCPConnectionCloseContext(reason: "maintenance_prune_connect_timeout", initiator: .app)
                    ))
                }
            }
        }

        for (id, context) in toRemove {
            if let expectedLifecycleGeneration {
                guard isCurrentLifecycle(expectedLifecycleGeneration) else { return }
            }
            await removeConnection(id, context: context)
        }
    }

    /// Under pressure, evict idle connections that exceed pressureEvictIdleSeconds.
    func pressureEvictIdleConnectionsIfNeeded(lifecycleGeneration expectedLifecycleGeneration: UInt64? = nil) async {
        if let expectedLifecycleGeneration {
            guard isCurrentLifecycle(expectedLifecycleGeneration) else { return }
        }
        guard pressureEvictIdleSeconds > 0 else { return }
        guard effectiveGlobalAdmissionLoad() >= maxGlobalConnections else { return }
        guard let victim = await oldestPressureEvictionCandidate() else { return }
        if let expectedLifecycleGeneration {
            guard isCurrentLifecycle(expectedLifecycleGeneration) else { return }
        }
        guard isCurrentEvictionCandidate(victim),
              !isCreditedBootstrapPredecessor(victim),
              let closedLimiters = callLimiters[victim.id]
        else { return }
        guard await closeConnectionCallLanesIfIdleForEviction(
            victim.id,
            expectedConnectionIdentity: victim.connectionIdentity,
            expectedLimiters: closedLimiters
        ) else { return }
        guard isCurrentEvictionCandidate(victim),
              callLimiters[victim.id] === closedLimiters
        else {
            await closedLimiters.markTentativeCloseCommitted()
            return
        }

        if isCreditedBootstrapPredecessor(victim)
            || effectiveGlobalAdmissionLoad() < maxGlobalConnections
        {
            _ = await restoreConnectionCallLanesAfterAbortedIdleEviction(
                victim.id,
                clientID: victim.clientID,
                connectionIdentity: victim.connectionIdentity,
                replacing: closedLimiters,
                requiresClientMembership: false
            )
            return
        }

        guard !isCreditedBootstrapPredecessor(victim),
              let committedRemoval = commitConnectionRemoval(
                  connectionID: victim.id,
                  expectedIdentity: victim.connectionIdentity,
                  expectedLifecycleGeneration: victim.lifecycleGeneration
              )
        else {
            await closedLimiters.markTentativeCloseCommitted()
            return
        }
        await closedLimiters.markTentativeCloseCommitted()
        log.warning("Pressure eviction: evicting idle connection \(victim.id)")
        _ = await removeConnection(
            victim.id,
            committedRemoval: committedRemoval,
            connectionAlreadyStopped: false,
            context: MCPConnectionCloseContext(
                reason: "pressure_eviction",
                initiator: .app
            )
        )
    }

    // MARK: - Bootstrap Socket Server

    /// Ensures the bootstrap socket listener is present and healthy.
    /// Intended as a periodic self-heal for stale sockets or failed startups.
    func ensureBootstrapHealthy(force: Bool = false) async {
        await ensureBootstrapHealthy(force: force, lifecycleGeneration: lifecycleGeneration)
    }

    func ensureBootstrapHealthy(force: Bool = false, lifecycleGeneration healthCheckLifecycleGeneration: UInt64) async {
        guard isCurrentLifecycle(healthCheckLifecycleGeneration) else { return }
        // Listener retention and recovery are lifecycle concerns, not tool-exposure concerns.
        // Ordinary setEnabled(false) keeps sockets alive and must still self-heal the listener.
        guard !bootstrapStartInProgress else { return }
        guard !bootstrapRestartInProgress else { return }

        let now = bootstrapLifecycleTiming.monotonicNow()
        if !force, now - lastBootstrapHealthCheckAt < bootstrapHealthCheckInterval {
            return
        }
        lastBootstrapHealthCheckAt = now

        let socketPath = resolvedBootstrapSocketURL().path
        guard let server = bootstrapSocketServer,
              bootstrapSocketServerLifecycleGeneration == healthCheckLifecycleGeneration
        else {
            connectionLog("BootstrapSocketServer nil or stale while running. Restarting.")
            restartBootstrapSocketServer(reason: "server_nil_or_stale", lifecycleGeneration: healthCheckLifecycleGeneration)
            return
        }

        await server.ensureAccepting()
        guard isCurrentBootstrapListener(server, lifecycleGeneration: healthCheckLifecycleGeneration) else { return }

        let diagnostics = await server.diagnostics()
        guard isCurrentBootstrapListener(server, lifecycleGeneration: healthCheckLifecycleGeneration) else { return }
        if !diagnostics.ownsSocketPath {
            log.warning("Bootstrap listener no longer owns socket path \(socketPath) (status=\(String(describing: diagnostics.socketPathStatus))); stopping orphan and restarting with backoff.")
            restartBootstrapSocketServer(reason: "socket_path_ownership_lost", lifecycleGeneration: healthCheckLifecycleGeneration)
            return
        }

        if !diagnostics.listenFDValid {
            log.warning("Bootstrap listen FD invalid; restarting.")
            restartBootstrapSocketServer(reason: "listen_fd_invalid", lifecycleGeneration: healthCheckLifecycleGeneration)
            return
        }

        if !diagnostics.acceptSourceExists {
            log.warning("Bootstrap accept source missing; restarting.")
            restartBootstrapSocketServer(reason: "accept_source_missing", lifecycleGeneration: healthCheckLifecycleGeneration)
            return
        }

        let listening = await server.isListening()
        guard isCurrentBootstrapListener(server, lifecycleGeneration: healthCheckLifecycleGeneration) else { return }
        if !listening {
            log.warning("BootstrapSocketServer not listening (but should be). Restarting.")
            restartBootstrapSocketServer(reason: "not_listening", lifecycleGeneration: healthCheckLifecycleGeneration)
        }
    }

    private func bootstrapBackoffDelay(for failures: Int) -> TimeInterval {
        let capped = min(failures, 4)
        return min(10.0, pow(2.0, Double(capped)))
    }

    func restartBootstrapSocketServer(
        reason: String,
        delay: TimeInterval = 0,
        lifecycleGeneration expectedLifecycleGeneration: UInt64
    ) {
        guard isCurrentLifecycle(expectedLifecycleGeneration) else { return }
        guard !bootstrapRestartInProgress else { return }

        let now = bootstrapLifecycleTiming.monotonicNow()
        guard now - lastBootstrapRestartAt >= bootstrapRestartMinInterval else { return }

        bootstrapRestartInProgress = true
        lastBootstrapRestartAt = now
        let token = UUID()
        bootstrapRestartToken = token
        bootstrapRestartLifecycleGeneration = expectedLifecycleGeneration

        let restartSleep = bootstrapLifecycleTiming.restartSleep
        Task { [weak self] in
            if delay > 0 {
                try? await restartSleep(delay)
            }
            #if DEBUG
                await self?.debugSuspendLifecycleFenceCheckpointIfNeeded(.restartTaskBeforePerform)
            #endif
            await self?.performBootstrapRestart(
                reason: reason,
                token: token,
                lifecycleGeneration: expectedLifecycleGeneration
            )
            #if DEBUG
                await self?.debugRecordBootstrapRestartTaskCompletion()
            #endif
        }
    }

    private func performBootstrapRestart(reason: String, token: UUID, lifecycleGeneration expectedLifecycleGeneration: UInt64) async {
        defer { clearBootstrapRestartIfMatching(token: token, lifecycleGeneration: expectedLifecycleGeneration) }

        guard bootstrapRestartToken == token,
              bootstrapRestartLifecycleGeneration == expectedLifecycleGeneration
        else {
            connectionLog("Skipping bootstrap restart (reason=\(reason)) - superseded")
            return
        }
        guard isCurrentLifecycle(expectedLifecycleGeneration) else {
            connectionLog("Skipping bootstrap restart (reason=\(reason)) - stale lifecycle")
            return
        }

        let socketPath = resolvedBootstrapSocketURL().path
        connectionLog("Restarting bootstrap socket server (reason=\(reason), socket=\(socketPath), failures=\(bootstrapStartFailures))")
        let server = bootstrapSocketServer
        let serverLifecycleGeneration = bootstrapSocketServerLifecycleGeneration
        if let serverLifecycleGeneration {
            await stopBootstrapSocketServer(server: server, lifecycleGeneration: serverLifecycleGeneration)
        }
        guard bootstrapRestartToken == token,
              bootstrapRestartLifecycleGeneration == expectedLifecycleGeneration,
              isCurrentLifecycle(expectedLifecycleGeneration)
        else {
            connectionLog("Skipping bootstrap listener replacement (reason=\(reason)) - stale lifecycle")
            return
        }
        await startBootstrapSocketServer(lifecycleGeneration: expectedLifecycleGeneration)
    }

    private func clearBootstrapRestartIfMatching(token: UUID, lifecycleGeneration expectedLifecycleGeneration: UInt64) {
        guard bootstrapRestartToken == token,
              bootstrapRestartLifecycleGeneration == expectedLifecycleGeneration
        else { return }
        bootstrapRestartToken = nil
        bootstrapRestartLifecycleGeneration = nil
        bootstrapRestartInProgress = false
    }

    func invalidateBootstrapRestartState() {
        bootstrapRestartToken = nil
        bootstrapRestartLifecycleGeneration = nil
        bootstrapRestartInProgress = false
    }

    private func clearBootstrapStartIfMatching(lifecycleGeneration expectedLifecycleGeneration: UInt64) {
        guard bootstrapStartLifecycleGeneration == expectedLifecycleGeneration else { return }
        bootstrapStartLifecycleGeneration = nil
        bootstrapStartInProgress = false
    }

    func isCurrentBootstrapListener(_ server: BootstrapSocketServer, lifecycleGeneration expectedLifecycleGeneration: UInt64) -> Bool {
        isCurrentLifecycle(expectedLifecycleGeneration)
            && bootstrapSocketServer === server
            && bootstrapSocketServerLifecycleGeneration == expectedLifecycleGeneration
    }

    private func isCurrentBootstrapStartingListener(
        _ server: BootstrapSocketServer,
        lifecycleGeneration expectedLifecycleGeneration: UInt64
    ) -> Bool {
        isCurrentLifecycle(expectedLifecycleGeneration)
            && bootstrapStartingSocketServer === server
            && bootstrapStartingSocketServerLifecycleGeneration == expectedLifecycleGeneration
    }

    func isCurrentBootstrapAdmissionListener(
        _ server: BootstrapSocketServer,
        lifecycleGeneration expectedLifecycleGeneration: UInt64
    ) -> Bool {
        isCurrentBootstrapListener(server, lifecycleGeneration: expectedLifecycleGeneration)
            || isCurrentBootstrapStartingListener(server, lifecycleGeneration: expectedLifecycleGeneration)
    }

    /// Starts the bootstrap socket server for UNIX socket connections. The candidate slot
    /// gives full stop identity-fenced ownership before the first cross-actor await, while the
    /// ready slot is published only after bind/listen and accept-source creation succeed.
    func startBootstrapSocketServer(lifecycleGeneration expectedLifecycleGeneration: UInt64) async {
        #if DEBUG
            print("[MCPStartup] startBootstrapSocketServer entered running=\(isRunningState) enabled=\(isEnabledState) inProgress=\(bootstrapStartInProgress) generation=\(expectedLifecycleGeneration)")
        #endif
        guard isCurrentLifecycle(expectedLifecycleGeneration) else { return }
        guard !bootstrapStartInProgress else { return }
        // Never overwrite a ready listener or startup candidate that another lifecycle is
        // still tearing down. Identity-fenced teardown schedules the current replacement.
        guard bootstrapSocketServer == nil, bootstrapStartingSocketServer == nil else { return }
        bootstrapStartInProgress = true
        bootstrapStartLifecycleGeneration = expectedLifecycleGeneration
        defer { clearBootstrapStartIfMatching(lifecycleGeneration: expectedLifecycleGeneration) }

        connectionLog("Starting bootstrap socket server for lifecycle \(expectedLifecycleGeneration)...")

        let socketURL = resolvedBootstrapSocketURL()
        let server = if let bootstrapPeerPIDResolver {
            BootstrapSocketServer(
                socketURL: socketURL,
                logger: log,
                peerPIDResolver: bootstrapPeerPIDResolver
            )
        } else {
            BootstrapSocketServer(socketURL: socketURL, logger: log)
        }
        bootstrapStartingSocketServer = server
        bootstrapStartingSocketServerLifecycleGeneration = expectedLifecycleGeneration
        #if DEBUG
            await debugSuspendLifecycleFenceCheckpointIfNeeded(.listenerCandidateRegisteredBeforeStartInvocation)
        #endif

        do {
            #if DEBUG
                print("[MCPStartup] calling BootstrapSocketServer.start socket=\(socketURL.path) generation=\(expectedLifecycleGeneration)")
            #endif
            try await server.start { [weak self, weak server] clientFD, sessionToken, processIdentity, clientName async -> BootstrapSocketServer.Admission in
                guard let self, let server else {
                    return .reject(.rejected(reason: "Server unavailable", errorCode: "server_unavailable"))
                }
                return await handleBootstrapConnection(
                    sourceListener: server,
                    lifecycleGeneration: expectedLifecycleGeneration,
                    clientFD: clientFD,
                    sessionToken: sessionToken,
                    processIdentity: processIdentity,
                    clientName: clientName
                )
            }
            guard isCurrentBootstrapStartingListener(server, lifecycleGeneration: expectedLifecycleGeneration),
                  bootstrapSocketServer == nil
            else {
                await stopBootstrapStartingSocketServer(
                    server: server,
                    lifecycleGeneration: expectedLifecycleGeneration
                )
                return
            }
            #if DEBUG
                await debugSuspendLifecycleFenceCheckpointIfNeeded(.listenerStartedBeforeReadyPublication)
            #endif
            guard isCurrentBootstrapStartingListener(server, lifecycleGeneration: expectedLifecycleGeneration),
                  bootstrapSocketServer == nil
            else {
                await stopBootstrapStartingSocketServer(
                    server: server,
                    lifecycleGeneration: expectedLifecycleGeneration
                )
                return
            }

            // Publish readiness atomically only after BootstrapSocketServer.start has created
            // an accepting listener. Admission recognizes this same candidate identity across
            // the move so queued kernel connections are never rejected during publication.
            bootstrapStartingSocketServer = nil
            bootstrapStartingSocketServerLifecycleGeneration = nil
            bootstrapSocketServer = server
            bootstrapSocketServerLifecycleGeneration = expectedLifecycleGeneration
            #if DEBUG
                print("[MCPStartup] BootstrapSocketServer.start succeeded socket=\(socketURL.path) generation=\(expectedLifecycleGeneration)")
            #endif
            bootstrapStartFailures = 0
            invalidateBootstrapRestartState()
        } catch {
            #if DEBUG
                print("[MCPStartup] BootstrapSocketServer.start failed: \(error)")
            #endif
            await stopBootstrapStartingSocketServer(
                server: server,
                lifecycleGeneration: expectedLifecycleGeneration
            )
            guard isCurrentLifecycle(expectedLifecycleGeneration) else { return }
            bootstrapStartFailures += 1
            log.error("Failed to start bootstrap socket server: \(error) (failures=\(bootstrapStartFailures))")
            let delay = bootstrapBackoffDelay(for: bootstrapStartFailures)
            restartBootstrapSocketServer(
                reason: "start_failed",
                delay: delay,
                lifecycleGeneration: expectedLifecycleGeneration
            )
        }
    }

    /// Handles a new connection from the bootstrap socket.
    /// Returns an Admission with postAccept closure for MCP server startup.
    ///
    /// IMPORTANT: Connection registration is deferred to postAccept to avoid "ghost" connections
    /// if the "accepted" response fails to send. Capacity is reserved here and released on
    /// commit (postAccept) or rollback (onAcceptAborted).
    private func handleBootstrapConnection(
        sourceListener: BootstrapSocketServer,
        lifecycleGeneration admissionLifecycleGeneration: UInt64,
        clientFD: Int32,
        sessionToken: String,
        processIdentity: BootstrapClientProcessIdentity,
        clientName: String?
    ) async -> BootstrapSocketServer.Admission {
        let connectionID = UUID()
        let clientPid = processIdentity.admissionPID
        connectionLog("Bootstrap socket connection: \(connectionID) from '\(clientName ?? "unknown")' (claimedPid=\(processIdentity.claimedPID), observedPeerPid=\(processIdentity.observedKernelPID.map(String.init) ?? "unavailable"), session=\(sessionToken.prefix(8))...)")
        mcpACPLog("[MCP-ACP] bootstrap connection connection=\(connectionID) bootstrapClientName=\(clientName ?? "unknown") claimedPid=\(processIdentity.claimedPID) observedPeerPid=\(processIdentity.observedKernelPID.map(String.init) ?? "unavailable")")

        guard isCurrentBootstrapAdmissionListener(sourceListener, lifecycleGeneration: admissionLifecycleGeneration) else {
            return rejectBootstrapAdmissionBecauseStopped(connectionID: connectionID)
        }

        // Clean up any expired reservations (safety net)
        cleanupExpiredBootstrapReservations()

        // Early rejection if session is blocked (avoids pointless reservation)
        if isSessionBlocked(sessionToken) {
            let reason = "Session blocked"
            log.warning("Rejecting bootstrap connection \(connectionID) - session in cooldown")
            return .reject(.rejected(reason: reason, errorCode: MCPBootstrapErrorCode.sessionBlocked.rawValue))
        }

        // Brief cooldown for user-killed clientIDs (prevents auto-reconnect race)
        if let clientName, isClientInUserKillCooldown(clientName) {
            let remaining = remainingUserKillCooldown(clientName).map { Int($0) } ?? 0
            let reason = "Client temporarily blocked (retry in ~\(remaining)s)"
            log.warning("Rejecting bootstrap connection \(connectionID) - client '\(clientName)' in cooldown")
            return .reject(.rejected(reason: reason, errorCode: MCPBootstrapErrorCode.clientCooldown.rawValue))
        }

        // This pre-await snapshot is only a policy-readiness hint. Capacity must resolve the
        // current replacement from the durable session token after every suspension.
        let replacementBeforePolicyReadiness = currentBootstrapReplacementConnectionID(
            forSessionToken: sessionToken
        )

        let policyReadiness = await awaitAgentBootstrapPolicyBeforeAcceptIfNeeded(
            bootstrapClientName: clientName,
            connectionID: connectionID,
            sessionKey: sessionToken,
            clientPid: clientPid,
            isReplacementForSession: replacementBeforePolicyReadiness != nil
        )
        if policyReadiness == .timedOut {
            return .reject(.rejected(
                reason: "Agent policy admission timed out.",
                errorCode: MCPBootstrapErrorCode.serverNotReady.rawValue
            ))
        }
        guard isCurrentBootstrapAdmissionListener(sourceListener, lifecycleGeneration: admissionLifecycleGeneration) else {
            return rejectBootstrapAdmissionBecauseStopped(connectionID: connectionID)
        }
        #if DEBUG
            await debugAfterBootstrapPolicyReadinessForTesting?(sessionToken)
            guard isCurrentBootstrapAdmissionListener(sourceListener, lifecycleGeneration: admissionLifecycleGeneration) else {
                return rejectBootstrapAdmissionBecauseStopped(connectionID: connectionID)
            }
        #endif

        guard claimBootstrapAdmission(
            sessionToken: sessionToken,
            connectionID: connectionID,
            lifecycleGeneration: admissionLifecycleGeneration
        ) else {
            log.notice("Rejecting concurrent bootstrap admission \(connectionID) for an already-pending durable session token")
            return .reject(.rejected(
                reason: "Session connection already pending",
                errorCode: MCPBootstrapErrorCode.capacityExceeded.rawValue
            ))
        }

        let replacementCredit = bootstrapAdmissionClaimsBySessionToken[sessionToken]?.replacementCredit
        let capacityResult = await ensureGlobalCapacityForBootstrapAdmission(
            sourceListener: sourceListener,
            lifecycleGeneration: admissionLifecycleGeneration,
            prospectiveReplacementCredit: replacementCredit
        )
        switch capacityResult {
        case .available:
            break
        case .capacityExceeded:
            releaseBootstrapAdmissionClaim(
                sessionToken: sessionToken,
                connectionID: connectionID,
                lifecycleGeneration: admissionLifecycleGeneration
            )
            log.warning("At global capacity and no evictable candidate; rejecting bootstrap connection \(connectionID)")
            return .reject(.rejected(reason: "Server at capacity", errorCode: MCPBootstrapErrorCode.capacityExceeded.rawValue))
        case .admissionContextInvalidated:
            releaseBootstrapAdmissionClaim(
                sessionToken: sessionToken,
                connectionID: connectionID,
                lifecycleGeneration: admissionLifecycleGeneration
            )
            return rejectBootstrapAdmissionBecauseStopped(connectionID: connectionID)
        }

        guard isCurrentBootstrapAdmissionListener(sourceListener, lifecycleGeneration: admissionLifecycleGeneration) else {
            releaseBootstrapAdmissionClaim(
                sessionToken: sessionToken,
                connectionID: connectionID,
                lifecycleGeneration: admissionLifecycleGeneration
            )
            return rejectBootstrapAdmissionBecauseStopped(connectionID: connectionID)
        }
        return makeAcceptedBootstrapAdmission(
            connectionID: connectionID,
            lifecycleGeneration: admissionLifecycleGeneration,
            sessionToken: sessionToken,
            processIdentity: processIdentity,
            clientName: clientName
        )
    }

    enum BootstrapAdmissionCapacityResult: Equatable {
        case available
        case capacityExceeded
        case admissionContextInvalidated
    }

    func ensureGlobalCapacityForBootstrapAdmission(
        sourceListener: BootstrapSocketServer?,
        lifecycleGeneration admissionLifecycleGeneration: UInt64?,
        prospectiveReplacementCredit: BootstrapReplacementCredit?
    ) async -> BootstrapAdmissionCapacityResult {
        guard isCurrentBootstrapAdmissionContext(
            sourceListener: sourceListener,
            lifecycleGeneration: admissionLifecycleGeneration
        ) else { return .admissionContextInvalidated }

        while true {
            if effectiveGlobalAdmissionLoad(
                prospectiveReplacementCredit: prospectiveReplacementCredit
            ) < maxGlobalConnections {
                return .available
            }

            let evictionResult = await evictLeastValuableGlobalForAdmission(
                preserveOnePerClient: preserveOnePerClient,
                sourceListener: sourceListener,
                lifecycleGeneration: admissionLifecycleGeneration,
                capacityPredicate: .bootstrap(
                    prospectiveReplacementCredit: prospectiveReplacementCredit
                )
            )
            guard isCurrentBootstrapAdmissionContext(
                sourceListener: sourceListener,
                lifecycleGeneration: admissionLifecycleGeneration
            ) else { return .admissionContextInvalidated }

            if effectiveGlobalAdmissionLoad(
                prospectiveReplacementCredit: prospectiveReplacementCredit
            ) < maxGlobalConnections {
                return .available
            }

            switch evictionResult {
            case .evicted, .capacityChanged:
                continue
            case .noProgress:
                return .capacityExceeded
            case .admissionContextInvalidated:
                return .admissionContextInvalidated
            }
        }
    }

    func isCurrentLifecycle(_ generation: UInt64) -> Bool {
        isRunningState && lifecycleGeneration == generation
    }

    private func rejectBootstrapAdmissionBecauseStopped(connectionID: UUID) -> BootstrapSocketServer.Admission {
        connectionLog("Rejecting bootstrap connection \(connectionID) - manager stopped")
        return .reject(.rejected(reason: "Server unavailable", errorCode: "server_unavailable"))
    }

    func makeAcceptedBootstrapAdmission(
        connectionID: UUID,
        lifecycleGeneration admissionLifecycleGeneration: UInt64,
        sessionToken: String,
        processIdentity: BootstrapClientProcessIdentity,
        clientName: String?
    ) -> BootstrapSocketServer.Admission {
        guard reserveBootstrapSlot(
            connectionID: connectionID,
            lifecycleGeneration: admissionLifecycleGeneration,
            sessionToken: sessionToken
        ) else {
            releaseBootstrapAdmissionClaim(
                sessionToken: sessionToken,
                connectionID: connectionID,
                lifecycleGeneration: admissionLifecycleGeneration
            )
            log.error("Bootstrap admission \(connectionID) lost its durable-token claim before reservation")
            return .reject(.rejected(reason: "Server unavailable", errorCode: MCPBootstrapErrorCode.serverUnavailable.rawValue))
        }
        connectionLog("handleBootstrapConnection: returning Admission.accept for \(connectionID)")

        // NOTE: Using strong capture [self] to ensure reservation cleanup always reaches
        // the owning manager. These closures are short-lived and not stored long-term.
        return .accept(
            publishTransferredFD: { [transferredBootstrapSockets] clientFD in
                transferredBootstrapSockets.publish(
                    connectionID: connectionID,
                    lifecycleGeneration: admissionLifecycleGeneration,
                    fd: clientFD
                )
            },
            postAccept: { [self] in
                await commitAcceptedBootstrapConnection(
                    connectionID: connectionID,
                    lifecycleGeneration: admissionLifecycleGeneration,
                    sessionToken: sessionToken,
                    processIdentity: processIdentity,
                    clientName: clientName
                )
            },
            onAcceptAborted: { [self] in
                await rollbackBootstrapReservation(
                    connectionID: connectionID,
                    lifecycleGeneration: admissionLifecycleGeneration,
                    reason: "accept aborted"
                )
            }
        )
    }
}
