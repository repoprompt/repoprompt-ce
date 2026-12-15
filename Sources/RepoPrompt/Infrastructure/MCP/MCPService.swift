import RepoPromptMCPServer

//
//  MCPService.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-06-26.
//

import Foundation
import Logging
import os
import RepoPromptShared
import SwiftUI

#if DEBUG
    private var mcpServiceDebugLoggingEnabled = false
    private func mcpServiceLog(_ message: @autoclosure () -> String) {
        guard mcpServiceDebugLoggingEnabled else { return }
        print("[MCPService] \(message())")
    }
#else
    private func mcpServiceLog(_ message: @autoclosure () -> String) {}
#endif

/// Background actor that manages the single MCP server instance and handles all networking/file I/O operations.
/// This actor ensures that no long-running network or file-system work ever executes on @MainActor.
actor MCPService: Sendable {
    // ──────────────────────────────────────────────
    // MARK: - Public state that the UI may query

    /// ──────────────────────────────────────────────
    struct Snapshot: Equatable {
        var isRunning: Bool
        var pendingClientID: String?
        var pendingApprovalGeneration: UInt64?
        var pendingApprovalExecutablePath: String?
        var diagnostics: MCPDiagnostics
    }

    private struct PendingApproval {
        let clientID: String?
        let generation: UInt64?
        let executablePath: String?
    }

    private var isRunning = false
    private var diagnostics = MCPDiagnostics()
    private let pendingApproval = OSAllocatedUnfairLock(initialState: PendingApproval?.none)
    private let onPendingApproval: @Sendable () -> Void

    private func snapshot() -> Snapshot {
        let pending = pendingApproval.withLock { $0 }
        return Snapshot(
            isRunning: isRunning,
            pendingClientID: pending?.clientID,
            pendingApprovalGeneration: pending?.generation,
            pendingApprovalExecutablePath: pending?.executablePath,
            diagnostics: diagnostics
        )
    }

    /// Subscribers for state updates (one stream per subscriber).
    /// Each subscriber receives every snapshot; a single shared `AsyncStream`
    /// would distribute each yield to exactly one iterator, so consumers
    /// (including view models of already-closed windows) could steal updates
    /// meant for live windows.
    private var stateSubscribers: [UUID: AsyncStream<Snapshot>.Continuation] = [:]

    /// Creates a new state stream for a subscriber. The current snapshot is
    /// yielded immediately so a late subscriber does not miss state that
    /// changed before it subscribed.
    func subscribeToStateUpdates() -> (id: UUID, stream: AsyncStream<Snapshot>) {
        let id = UUID()
        var continuation: AsyncStream<Snapshot>.Continuation!
        let stream = AsyncStream<Snapshot> { cont in
            continuation = cont
        }
        stateSubscribers[id] = continuation
        continuation.yield(snapshot())
        return (id, stream)
    }

    /// Unsubscribes from state updates and finishes that subscriber's stream.
    func unsubscribeFromStateUpdates(id: UUID) {
        if let cont = stateSubscribers.removeValue(forKey: id) {
            cont.finish()
        }
    }

    /// Broadcasts the current snapshot to every state subscriber.
    private func yieldState() {
        let snapshot = snapshot()
        for (_, continuation) in stateSubscribers {
            continuation.yield(snapshot)
        }
    }

    /// Subscribers for dashboard updates (multicast to all windows)
    private var dashboardSubscribers: [UUID: AsyncStream<Void>.Continuation] = [:]

    /// Creates a new dashboard update stream for a subscriber.
    /// Each subscriber gets their own stream to avoid event stealing between windows.
    func subscribeToDashboardUpdates() -> (id: UUID, stream: AsyncStream<Void>) {
        let id = UUID()
        var continuation: AsyncStream<Void>.Continuation!
        let stream = AsyncStream<Void> { cont in
            continuation = cont
        }
        dashboardSubscribers[id] = continuation
        return (id, stream)
    }

    /// Unsubscribes from dashboard updates
    func unsubscribeFromDashboardUpdates(id: UUID) {
        if let cont = dashboardSubscribers.removeValue(forKey: id) {
            cont.finish()
        }
    }

    // ──────────────────────────────────────────────
    // MARK: - Private implementation objects

    /// ──────────────────────────────────────────────
    private let controller: ServerController
    private let hostBootstrapOperation: @Sendable () async -> Void
    private let controllerStartOperation: @Sendable () async throws -> Void
    private let controllerFullShutdownOperation: @Sendable () async -> Void

    private struct StartAttempt {
        let id: UUID
        let generation: UInt64
        let task: Task<Void, Error>
    }

    private struct TeardownAttempt {
        let id: UUID
        let task: Task<Void, Never>
    }

    private enum LifecycleError: Error {
        case startSuperseded
    }

    private var lifecycleGeneration: UInt64 = 0
    private var activeStartAttempt: StartAttempt?
    private var activeTeardownAttempt: TeardownAttempt?
    private var joinedWindowIDs = Set<Int>()
    #if DEBUG
        private var teardownRequestCount = 0
    #endif

    // ──────────────────────────────────────────────
    // MARK: - Initialization

    /// ──────────────────────────────────────────────
    init(
        controller: ServerController = .shared,
        onPendingApproval: @escaping @Sendable () -> Void = {},
        hostBootstrapOperation: @escaping @Sendable () async -> Void = {
            // One-time Codex migration: no-op when the RepoPrompt entry or config file is missing.
            _ = MCPIntegrationHelper.ensureCodexToolTimeout()
        },
        controllerStartOperation: @escaping @Sendable () async throws -> Void = {
            try await ServerController.shared.startServer()
        },
        controllerFullShutdownOperation: @escaping @Sendable () async -> Void = {
            await ServerController.shared.fullShutdown()
        }
    ) {
        self.controller = controller
        self.onPendingApproval = onPendingApproval
        self.hostBootstrapOperation = hostBootstrapOperation
        self.controllerStartOperation = controllerStartOperation
        self.controllerFullShutdownOperation = controllerFullShutdownOperation
        // Set up the approval request callback
        Task {
            await controller.setMCPService(self)
            await controller.setApprovalCallback { [weak self] clientID, generation, executablePath in
                await self?.setPendingApproval(clientID, generation: generation, executablePath: executablePath)
            }
            await ServerNetworkManager.shared.setDashboardDidChangeHook { [weak self] in
                Task { await self?.notifyDashboardUpdate() }
            }
        }
    }

    // ──────────────────────────────────────────────
    // MARK: - Commands called from the UI layer

    /// ──────────────────────────────────────────────
    func start() async throws {
        try await start(requiring: nil)
    }

    /// An independent route supplies its catalog demand; explicit app startup needs no route.
    /// A retired route cannot resurrect the listener while waiting for an earlier teardown.
    func start(requiring demand: (@Sendable () async -> Bool)?) async throws {
        while true {
            while let teardown = activeTeardownAttempt {
                await teardown.task.value
                if activeTeardownAttempt?.id == teardown.id {
                    activeTeardownAttempt = nil
                }
            }
            try Task.checkCancellation()
            let generation = lifecycleGeneration
            if let demand, await !demand() { throw LifecycleError.startSuperseded }
            try Task.checkCancellation()
            // A teardown/start can enter during the demand check. Do not admit a new start
            // until that generation has settled and the live requester has been checked again.
            if activeTeardownAttempt == nil, generation == lifecycleGeneration { break }
        }
        guard !isRunning else { return }

        let attempt: StartAttempt
        if let activeStartAttempt, activeStartAttempt.generation == lifecycleGeneration {
            attempt = activeStartAttempt
        } else {
            lifecycleGeneration &+= 1
            let generation = lifecycleGeneration
            let bootstrap = hostBootstrapOperation
            let operation = controllerStartOperation
            let task = Task {
                await bootstrap()
                mcpServiceLog("Starting MCP listener")
                try await operation()
            }
            attempt = StartAttempt(id: UUID(), generation: generation, task: task)
            activeStartAttempt = attempt
        }

        do {
            try await attempt.task.value
        } catch {
            if activeStartAttempt?.id == attempt.id,
               activeStartAttempt?.generation == attempt.generation,
               lifecycleGeneration == attempt.generation
            {
                activeStartAttempt = nil
                isRunning = false
                yieldState()
            }
            throw error
        }

        guard activeStartAttempt?.id == attempt.id,
              activeStartAttempt?.generation == attempt.generation,
              lifecycleGeneration == attempt.generation
        else {
            if isRunning { return }
            throw LifecycleError.startSuperseded
        }

        activeStartAttempt = nil
        isRunning = true
        yieldState()
    }

    private func performTeardown(
        operation: @escaping @Sendable () async -> Void
    ) async {
        #if DEBUG
            teardownRequestCount += 1
        #endif
        lifecycleGeneration &+= 1
        let supersededStartAttempt = activeStartAttempt
        activeStartAttempt = nil
        supersededStartAttempt?.task.cancel()
        isRunning = false
        yieldState()

        let predecessor = activeTeardownAttempt?.task
        let task = Task {
            await predecessor?.value
            await operation()
        }
        let teardown = TeardownAttempt(id: UUID(), task: task)
        activeTeardownAttempt = teardown
        await task.value
        if activeTeardownAttempt?.id == teardown.id {
            activeTeardownAttempt = nil
        }
    }

    /// Attach presentation state only. Process transport ownership belongs to app startup
    /// and explicit lifecycle actions; opening a window must never resurrect a stopped server.
    func join(windowID: Int) async {
        joinedWindowIDs.insert(windowID)
        mcpServiceLog("Window \(windowID) attached to process-owned MCP presentation")
        yieldState()
    }

    func leave(windowID: Int) async {
        joinedWindowIDs.remove(windowID)
        mcpServiceLog("Window \(windowID) detached from process-owned MCP presentation")
        yieldState()
    }

    /// Force a state refresh (useful when UI needs immediate update)
    func refreshState() async {
        yieldState()
    }

    func updateDiagnostics(_ diag: MCPDiagnostics) {
        diagnostics = diag
        yieldState()
    }

    /// Called when a client successfully connects/approves.
    /// Clears any previous error events for this client from the UI.
    func clientConnectedSuccessfully(name: String) async {
        mcpServiceLog("Client connected successfully: \(name)")
        await MainActor.run {
            MCPExternalEventsMonitor.shared.clearEventForClient(name)
        }
        // Trigger state update so the UI refreshes the dashboard
        yieldState()
    }

    /// Expose enable/disable for Settings
    func setEnabled(_ flag: Bool) async throws {
        mcpServiceLog("Setting MCP server enabled: \(flag)")
        try await controller.setEnabled(flag)
        // No state change for UI, so no yield necessary
    }

    func fullShutdown() async {
        mcpServiceLog("Performing full MCP server shutdown")
        await performTeardown(operation: controllerFullShutdownOperation)
    }

    #if DEBUG
        func teardownRequestCountForTesting() -> Int {
            teardownRequestCount
        }

        func joinedWindowIDsForTesting() -> Set<Int> {
            joinedWindowIDs
        }

        func stateSubscriberCountForTesting() -> Int {
            stateSubscribers.count
        }

        /// Sets the pending-approval client and broadcasts the snapshot without
        /// going through the controller callback, so tests can exercise the
        /// per-subscriber state fan-out directly.
        func setPendingApprovalForTesting(_ clientID: String?, generation: UInt64? = nil, executablePath: String? = nil) {
            publishPendingApproval(clientID, generation: generation, executablePath: executablePath)
        }
    #endif

    nonisolated func captureInvocationContext(
        toolName: String,
        expectedWindowID: Int? = nil
    ) throws -> ToolInvocationContext {
        try MCPInvocationContextBridge.require(toolName: toolName, expectedWindowID: expectedWindowID)
    }

    func currentRequestConnectionID() async -> UUID? {
        MCPInvocationContextBridge.current?.connectionID
    }

    func currentRequestClientName() async -> String? {
        MCPInvocationContextBridge.current?.metadata.clientName
    }

    func currentRequestClientID() async -> String? {
        await currentRequestClientName()
    }

    func currentRequestWindowID() async -> Int? {
        MCPInvocationContextBridge.current?.metadata.windowID
    }

    func currentRequestExplicitWindowRoutingHint() -> MCPExplicitWindowRoutingHint? {
        MCPInvocationContextBridge.current?.metadata.explicitWindowRoutingHint
    }

    // ──────────────────────────────────────────────
    // MARK: - Connection approval bridge

    /// ──────────────────────────────────────────────
    /// Called by the MainActor after the alert sheet closes
    /// Runs on the actor executor – no extra Task hop required.
    func continuePendingApproval(allow: Bool, generation: UInt64, alwaysAllow: Bool = false) async {
        // Clear before the controller activates the next queued request; clearing
        // afterward would erase that next prompt, including a same-name peer.
        guard removePendingApproval(generation: generation) else { return }
        await controller.resolvePendingApproval(allow: allow, generation: generation, alwaysAllow: alwaysAllow)
    }

    /// Serialize the synchronous Dock request with clearing the pending approval. A
    /// generation read followed by a main-actor hop could alert after resolution.
    nonisolated func withPendingApprovalForAttention(_ announce: (UInt64) -> Void) {
        pendingApproval.withLock { pending in
            guard let pending, pending.clientID != nil, let generation = pending.generation else { return }
            announce(generation)
        }
    }

    func clearPendingApproval(generation: UInt64) {
        _ = removePendingApproval(generation: generation)
    }

    private func removePendingApproval(generation: UInt64) -> Bool {
        let removed = pendingApproval.withLock { pending in
            guard pending?.generation == generation else { return false }
            pending = nil
            return true
        }
        if removed { yieldState() }
        return removed
    }

    /// Controller → Service callback - called when a new client requests approval
    private func setPendingApproval(_ clientID: String?, generation: UInt64, executablePath: String?) {
        mcpServiceLog("Setting pending approval for client: \(clientID ?? "nil")")
        publishPendingApproval(clientID, generation: generation, executablePath: executablePath)
        if clientID != nil { onPendingApproval() }
    }

    private func publishPendingApproval(_ clientID: String?, generation: UInt64?, executablePath: String?) {
        pendingApproval.withLock {
            $0 = PendingApproval(clientID: clientID, generation: generation, executablePath: executablePath)
        }
        yieldState()
    }

    // ──────────────────────────────────────────────
    // MARK: - Dashboard API

    // ──────────────────────────────────────────────

    /// Dashboard connection entry mirroring ServerNetworkManager's model
    struct DashboardConnection: Identifiable {
        let id: UUID
        let clientName: String
        let windowID: Int?
        let transport: ConnectionTransport
        let state: ConnectionStateSummary
        let createdAt: Date
        let lastToolCallAt: Date?
        let totalToolCalls: Int
        let idleSeconds: TimeInterval?
        let hasInFlightCalls: Bool
        let activeToolScope: ConnectionDashboardActiveToolScope?
        let activeToolScopes: [ConnectionDashboardActiveToolScope]
        var activeToolScopeCount: Int {
            activeToolScopes.count
        }

        var activeToolName: String? {
            activeToolScope?.toolName
        }

        var activeToolWindowID: Int? {
            activeToolScope?.windowID
        }

        /// Session key (capabilityToken) for disambiguating multiple client instances
        let sessionKey: String?
    }

    /// Tool call history entry for dashboard display
    struct ToolCallHistoryEntry: Identifiable {
        let id = UUID()
        let timestamp: Date
        let toolName: String
        let clientName: String
    }

    /// Complete dashboard snapshot exposed to UI
    struct DashboardSnapshot {
        let isRunning: Bool
        let diagnostics: MCPDiagnostics
        let connections: [DashboardConnection]
        let recentToolCalls: [ToolCallHistoryEntry]
        let alwaysAllowedClients: [String]
        let autoApproveAllClients: Bool
    }

    /// Returns a complete dashboard snapshot for the UI
    func dashboardSnapshot() async -> DashboardSnapshot {
        let raw = await controller.dashboardSnapshot(currentDiagnostics: diagnostics)

        let connections = raw.connections.connections.map {
            DashboardConnection(
                id: $0.id,
                clientName: $0.clientName,
                windowID: $0.windowID,
                transport: $0.transport,
                state: $0.state,
                createdAt: $0.createdAt,
                lastToolCallAt: $0.lastToolCallAt,
                totalToolCalls: $0.totalToolCalls,
                idleSeconds: $0.idleSeconds,
                hasInFlightCalls: $0.hasInFlightCalls,
                activeToolScope: $0.activeToolScope,
                activeToolScopes: $0.activeToolScopes,
                sessionKey: $0.sessionKey
            )
        }

        let recentToolCalls = raw.connections.recentToolCalls.map {
            ToolCallHistoryEntry(
                timestamp: $0.timestamp,
                toolName: $0.toolName,
                clientName: $0.clientName
            )
        }

        return DashboardSnapshot(
            isRunning: isRunning,
            diagnostics: diagnostics,
            connections: connections,
            recentToolCalls: recentToolCalls,
            alwaysAllowedClients: raw.alwaysAllowedClients,
            autoApproveAllClients: raw.autoApproveAllClients
        )
    }

    /// Forcefully disconnect a specific connection (legacy - use terminateConnection)
    func bootConnection(id: UUID) async {
        await controller.bootConnection(id: id)
    }

    /// Terminates a connection with explicit kill semantics.
    /// CLI will exit without retrying.
    func terminateConnection(id: UUID, reason: TerminationReason, message: String? = nil) async {
        await controller.terminateConnection(id: id, reason: reason, message: message)
    }

    /// Add or remove a client from the persistent allow-list
    func setAlwaysAllowed(clientID: String, allowed: Bool) async {
        await controller.setAlwaysAllowed(clientID: clientID, allowed: allowed)
    }

    /// Set the global auto-approve flag
    func setAutoApproveAllClients(_ enabled: Bool) async {
        await controller.setAutoApproveAllClients(enabled)
    }

    // ──────────────────────────────────────────────
    // MARK: - Dashboard Update Notifications

    // ──────────────────────────────────────────────

    /// Notify that dashboard data has changed (connection added/removed, tool call, etc.)
    /// Called by ServerNetworkManager when connection state changes.
    /// Broadcasts to all subscribed windows.
    func notifyDashboardUpdate() {
        mcpServiceLog("Broadcasting dashboard update to \(dashboardSubscribers.count) subscriber(s)")
        for (_, continuation) in dashboardSubscribers {
            continuation.yield(())
        }
    }
}

/// Existing app adapter owns redacted diagnostics, not the neutral carrier.
/// A fresh fallback is injected at ingress so a missing TaskLocal cannot suppress DEBUG evidence.
struct MCPInvocationDiagnosticAdapter {
    private let logger = Logger(label: "com.repoprompt.mcp.invocation")

    func report(_ failure: MCPInvocationContextFailure) {
        #if DEBUG
            logger.error("MCP invocation adapter rejected context: \(String(describing: failure))")
        #endif
    }
}
