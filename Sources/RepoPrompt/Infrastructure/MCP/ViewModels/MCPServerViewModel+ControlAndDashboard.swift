import RepoPromptAgentRuntime
import RepoPromptFileSystem
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

//
//  MCPServerViewModel.swift
//  RepoPrompt
//
//  Created by Repo Prompt – MCP integration
//

import AppKit
import Combine
import Foundation
import JSONSchema
import Logging
import MCP
import Ontology
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptRegexCore
import RepoPromptShared
import RepoPromptWorkspaceCore

@MainActor
extension MCPServerViewModel {
    // MARK: - - Cancellation support

    /// Providers retain this concrete owner, never the window view model.
    var toolExecutionRuntime: MCPToolExecutionRuntime {
        routeResources.toolExecutionRuntime
    }

    @MainActor
    func cancelActiveTool() {
        if let token = activeToolToken,
           toolExecutionRuntime.containsExecution(token)
        {
            cancelToolExecution(executionID: token, reason: "cancelActiveTool")
        } else {
            cancelCurrentTool?()
        }

        // Immediately update user-facing state so the active-tool indicator and Cancel button don't stay stuck
        clearActiveToolSlot()
    }

    @MainActor
    private func clearActiveToolSlot() {
        setActiveToolName(nil)
        cancelCurrentTool = nil
        activeToolToken = nil
        activeToolConnectionID = nil
    }

    /// Cancel all active tool executions for a given runID.
    /// Returns the number of executions cancelled.
    @MainActor
    @discardableResult
    func cancelActiveToolsForRun(runID: UUID, reason: String? = nil) -> Int {
        toolExecutionRuntime.cancelActiveToolsForRun(runID: runID, reason: reason)
    }

    /// Cancel active tool executions owned by a specific connection.
    /// Disconnect cleanup must use this identity-bound API instead of comparing tool names,
    /// because a newer connection can legitimately start the same tool name before stale cleanup runs.
    @MainActor
    @discardableResult
    func cancelActiveToolsForConnection(connectionID: UUID, reason: String? = nil) -> Int {
        let matchingExecutionIDs = toolExecutionRuntime.executionIDs(connectionID: connectionID)
        let activeTokenBeforeCancellation = activeToolToken

        var cancelledCount = 0
        for executionID in matchingExecutionIDs {
            if cancelToolExecution(executionID: executionID, reason: reason) {
                cancelledCount += 1
            }
        }

        if let activeTokenBeforeCancellation,
           matchingExecutionIDs.contains(activeTokenBeforeCancellation)
        {
            clearActiveToolSlot()
            return cancelledCount
        }

        guard activeToolConnectionID == connectionID else {
            return cancelledCount
        }

        // Legacy single-slot fallback for work that predates or bypasses the token registry.
        if activeToolName != nil || cancelCurrentTool != nil || activeToolToken != nil {
            let legacyCancel = cancelCurrentTool
            legacyCancel?()
            clearActiveToolSlot()
            if legacyCancel != nil {
                cancelledCount += 1
            }
        }

        return cancelledCount
    }

    @MainActor
    private func registerToolExecution(
        executionID: UUID,
        runID: UUID?,
        connectionID: UUID?,
        toolName: String,
        lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
        cancel: @escaping () -> Void
    ) {
        toolExecutionRuntime.registerToolExecution(executionID: executionID, runID: runID, connectionID: connectionID, toolName: toolName, lifecycleCorrelation: lifecycleCorrelation, cancel: cancel)
    }

    @MainActor
    private func unregisterToolExecution(
        executionID: UUID,
        countAsEnded: Bool = true
    ) {
        toolExecutionRuntime.unregisterToolExecution(executionID: executionID, countAsEnded: countAsEnded)
    }

    /// Returns the cumulative number of tool executions that have completed for the given runID.
    /// Used by the Claude steering interrupt safety gate.
    @MainActor
    func toolEndedCount(runID: UUID) -> Int {
        toolExecutionRuntime.toolEndedCount(runID: runID)
    }

    /// Returns whether the given run currently has any active RepoPrompt MCP tool executions.
    @MainActor
    func hasActiveToolExecutions(runID: UUID) -> Bool {
        toolExecutionRuntime.hasActiveToolExecutions(runID: runID)
    }

    /// Returns whether the given parent run is currently blocked in an `agent_run` wait.
    /// Agent control-plane tools stay out of active tool tracking to avoid steering deadlocks,
    /// so watchdog/liveness checks must consult this wait-scope state separately.
    @MainActor
    func hasActiveChildAgentRunWaits(runID: UUID) -> Bool {
        toolExecutionRuntime.hasActiveChildAgentRunWaits(runID: runID)
    }

    // MARK: - Tool Idle Waiting (Steering Safety)

    /// Waits until the given runID has zero active MCP tool executions.
    /// Returns immediately if already idle. Supports cooperative cancellation
    /// via structured concurrency — if the calling Task is cancelled the
    /// continuation is cleaned up and a `CancellationError` is thrown.
    @MainActor
    func awaitNoActiveToolExecutions(runID: UUID) async throws {
        try await toolExecutionRuntime.awaitNoActiveToolExecutions(runID: runID)
    }

    // Resumes all parked idle-waiters for a runID (called when tools drain to zero).

    @MainActor
    @discardableResult
    private func cancelToolExecution(executionID: UUID, reason: String?) -> Bool {
        toolExecutionRuntime.cancelToolExecution(executionID: executionID, reason: reason)
    }

    @MainActor
    private func managerRunIDFallbackIsCompatibleWithThisWindow(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        metadata: RequestMetadata,
        managerWindowID: Int?
    ) -> Bool {
        let candidateWindowIDs = [
            managerWindowID,
            metadata.windowID,
            routeResources.runRouteBindings.presentationWindowByConnection[connectionID]
        ].compactMap(\.self)

        for candidateWindowID in candidateWindowIDs where candidateWindowID != windowID {
            mcpServerViewModelDebugLog("manager runID fallback rejected for connection=\(connectionID): candidateWindow=\(candidateWindowID) currentWindow=\(windowID)")
            return false
        }

        return true
    }

    @MainActor
    func beginAgentRunWaitScope(
        route routeResources: MCPHostRouteResources,
        metadata: RequestMetadata,
        sessionIDs: Set<UUID>,
        timeoutSeconds: TimeInterval
    ) async -> AgentRunWaitScopeRegistration? {
        guard !sessionIDs.isEmpty else { return nil }
        toolExecutionRuntime.purgeStaleAgentRunWaitScopes(source: "begin")
        let resolvedContext = try? resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: "agent_run_wait_scope"
        )
        guard let parentRunID = await resolveRunIDForExecution(route: routeResources, metadata: metadata, resolvedContext: resolvedContext) else {
            steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope skipped: no parent runID childSessions=\(sessionIDs.map(\.uuidString).sorted().joined(separator: ","))")
            return nil
        }
        return toolExecutionRuntime.beginAgentRunWaitScope(
            parentRunID: parentRunID, metadata: metadata,
            sessionIDs: sessionIDs, timeoutSeconds: timeoutSeconds
        )
    }

    @MainActor
    func endAgentRunWaitScope(_ token: UUID, completion: AgentRunWaitScopeCompletion) {
        toolExecutionRuntime.endAgentRunWaitScope(token, completion: completion)
    }

    @MainActor
    func wakeAgentRunWaitersOwnedByActiveRun(
        runID: UUID,
        source: String,
        steeringMessage: String? = nil,
        steeringOriginRunID: () -> UUID? = { nil },
        publicationForSessionID: (UUID) -> (snapshot: AgentRunMCPSnapshot, cursor: AgentRunSessionStore.WaitCursor)?
    ) async {
        await toolExecutionRuntime.wakeAgentRunWaitersOwnedByActiveRun(runID: runID, source: source, steeringMessage: steeringMessage, steeringOriginRunID: steeringOriginRunID, publicationForSessionID: publicationForSessionID)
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
        await toolExecutionRuntime.wakeAndDrainAgentRunWaitersOwnedByActiveRun(runID: runID, source: source, steeringMessage: steeringMessage, timeoutSeconds: timeoutSeconds, steeringOriginRunID: steeringOriginRunID, publicationForSessionID: publicationForSessionID)
    }

    @MainActor
    private func resolveRunIDForExecution(
        route routeResources: MCPHostRouteResources,
        metadata: RequestMetadata,
        resolvedContext: ResolvedTabContextSnapshot?
    ) async -> UUID? {
        if let connectionID = metadata.connectionID,
           let runID = routeResources.runRouteBindings.connectionIDToRunID[connectionID]
        {
            return runID
        }

        if let resolvedContext,
           let runID = resolvedContext.snapshot.runID
        {
            let context = resolvedContext.snapshot
            if let connectionID = metadata.connectionID {
                _ = registerRunIDMapping(
                    route: routeResources,
                    connectionID: connectionID,
                    runID: runID,
                    windowID: context.windowID
                )
            }
            return runID
        }

        guard let connectionID = metadata.connectionID else {
            return nil
        }

        let manager = ServerNetworkManager.shared
        let managerWindowID = await manager.selectedWindow(for: connectionID)
        guard managerRunIDFallbackIsCompatibleWithThisWindow(
            route: routeResources,
            connectionID: connectionID,
            metadata: metadata,
            managerWindowID: managerWindowID
        ) else {
            return nil
        }

        guard let managerRunID = await manager.runIDForConnection(connectionID) else {
            return nil
        }

        let resolvedManagerWindowID = await manager.selectedWindow(for: connectionID)
        guard managerRunIDFallbackIsCompatibleWithThisWindow(
            route: routeResources,
            connectionID: connectionID,
            metadata: metadata,
            managerWindowID: resolvedManagerWindowID
        ) else {
            return nil
        }

        return managerRunID
    }

    #if DEBUG
        @MainActor
        func test_beginResolvedToolExecution(
            metadata: RequestMetadata,
            resolvedContext: ResolvedTabContextSnapshot?,
            toolName: String = "test_tool",
            cancel: @escaping () -> Void = {}
        ) async -> (executionID: UUID, runID: UUID?)? {
            guard let connectionID = metadata.connectionID else {
                return nil
            }

            let resolvedRunID = await resolveRunIDForExecution(
                route: routeResources,
                metadata: metadata,
                resolvedContext: resolvedContext
            )
            let indexedRunID = shouldRegisterRunToolExecution(toolName: toolName)
                ? resolvedRunID
                : nil
            let executionID = UUID()
            registerToolExecution(
                executionID: executionID,
                runID: indexedRunID,
                connectionID: connectionID,
                toolName: toolName,
                cancel: cancel
            )
            return (executionID, indexedRunID)
        }

        @MainActor
        func test_endToolExecution(executionID: UUID) {
            unregisterToolExecution(executionID: executionID)
        }

        @MainActor
        func test_activeToolExecutionCount(connectionID: UUID? = nil) -> Int {
            if let connectionID {
                return toolExecutionRuntime.executionIDs(connectionID: connectionID).count
            }
            return toolExecutionRuntime.activeExecutionCount
        }

        @MainActor
        func test_beginAgentRunWaitScope(
            metadata: RequestMetadata,
            sessionIDs: Set<UUID>,
            timeoutSeconds: TimeInterval
        ) async -> AgentRunWaitScopeRegistration? {
            await beginAgentRunWaitScope(
                route: routeResources,
                metadata: metadata,
                sessionIDs: sessionIDs,
                timeoutSeconds: timeoutSeconds
            )
        }

        @MainActor
        func test_endAgentRunWaitScope(
            _ token: UUID,
            completion: AgentRunWaitScopeCompletion
        ) {
            endAgentRunWaitScope(token, completion: completion)
        }

        @MainActor
        func test_agentRunWaitScopeCount(parentRunID: UUID) -> Int {
            toolExecutionRuntime.waitScopeCount(parentRunID: parentRunID)
        }

        @MainActor
        @discardableResult
        func test_setActiveToolSlot(
            toolName: String,
            connectionID: UUID?,
            cancel: @escaping () -> Void = {}
        ) -> UUID {
            let token = UUID()
            activeToolToken = token
            activeToolConnectionID = connectionID
            setActiveToolName(toolName)
            cancelCurrentTool = cancel
            return token
        }

        @MainActor
        func test_activeToolConnectionID() -> UUID? {
            activeToolConnectionID
        }

        @MainActor
        @discardableResult
        func test_clearActiveToolSlot(ifToken token: UUID) -> Bool {
            guard activeToolToken == token else { return false }
            clearActiveToolSlot()
            return true
        }

        @MainActor
        func test_clearActiveToolSlot() {
            clearActiveToolSlot()
        }

        @MainActor
        func setAfterWindowToolRegistrationBeforeRetentionForTesting(
            _ handler: (@MainActor @Sendable () async -> Void)?
        ) {
            afterWindowToolRegistrationBeforeRetentionForTesting = handler
        }

        /// Makes every following window-catalog registration fail with `error` (nil restores it).
        @MainActor
        func setWindowToolRegistrationFailureForTesting(_ error: (any Error)?) {
            windowToolRegistrationFailureForTesting = error
        }

        @MainActor
        func windowToolRegistrationIntentGenerationForTesting() -> UInt64 {
            toolRegistrationIntentGeneration
        }
    #endif

    // -----------------------------------------------------------------

    // MARK: Public control API

    /// -----------------------------------------------------------------
    /// Enables tools for this window and awaits MCP readiness for agent bootstrap.
    @discardableResult
    func startServer() async -> Bool {
        await ensureServerReadyForAgentBootstrap()
    }

    /// Ensures tools are registered before this window becomes eligible for routing.
    @discardableResult
    func ensureServerReadyForAgentBootstrap() async -> Bool {
        let catalogIsRegistered = await routeResources.hasActiveCatalog()
        let invalidateCatalogBeforeUpdate = !windowToolsEnabled || !catalogIsRegistered
        #if DEBUG || EDIT_FLOW_PERF
            let registrationUpdateAgentBootstrapState = EditFlowPerf.begin(
                EditFlowPerf.Stage.MCPWindowToolCatalog.registrationUpdateAgentBootstrap
            )
        #endif
        let ready = await setWindowToolsEnabled(
            true,
            invalidateCatalogBeforeUpdate: invalidateCatalogBeforeUpdate
        )
        #if DEBUG || EDIT_FLOW_PERF
            EditFlowPerf.end(
                EditFlowPerf.Stage.MCPWindowToolCatalog.registrationUpdateAgentBootstrap,
                registrationUpdateAgentBootstrapState
            )
        #endif
        return ready
    }

    /// Disables tools for this window.
    func stopServer() async {
        _ = await setWindowToolsEnabled(false)
    }

    /// Convenience UI toggle.
    func toggle() async {
        _ = await setWindowToolsEnabled(!windowToolsRequested)
    }

    /// Force a state refresh from the service
    func refreshState() async {
        // This will trigger a new state emission which will update isRunning
        await service.refreshState()
    }

    @MainActor
    @discardableResult
    func setWindowToolsEnabled(
        _ enabled: Bool,
        invalidateCatalogBeforeUpdate: Bool = true,
        publishesRequestChange: Bool = true
    ) async -> Bool {
        toolRegistrationIntentGeneration &+= 1
        let intentGeneration = toolRegistrationIntentGeneration
        let requestChanged = windowToolsRequested != enabled
        windowToolsRequested = enabled
        setWindowToolRegistrationFailureDescription(nil)
        if !enabled {
            updateWindowToolsEnabled(false)
        }
        // Before the first await, so observers see the intent even if registration stays pending
        // or fails; an unchanged intent still re-runs the transition below.
        if requestChanged, publishesRequestChange {
            windowToolsRequestSubject.send(enabled)
        }

        // MainActor methods are reentrant at every await. Chain transitions so an
        // older enable/disable/refresh cannot mutate registration or membership
        // after a newer request has started.
        let predecessor = windowToolTransitionTail
        let transition = Task { @MainActor [weak self] in
            _ = await predecessor?.value
            guard let self else { return false }
            return await performWindowToolsTransition(
                enabled: enabled,
                intentGeneration: intentGeneration,
                invalidateCatalogBeforeUpdate: invalidateCatalogBeforeUpdate
            )
        }
        windowToolTransitionTail = transition
        return await transition.value
    }

    @MainActor
    private func performWindowToolsTransition(
        enabled: Bool,
        intentGeneration: UInt64,
        invalidateCatalogBeforeUpdate: Bool
    ) async -> Bool {
        guard intentGeneration == toolRegistrationIntentGeneration else {
            return windowToolsEnabled
        }

        guard enabled else {
            // Registration teardown is generation-fenced. Without a retained handle this view model
            // has no authority to remove a registration owned outside its transition lifecycle.
            if let handle = routeResources.catalogHandle {
                await unregisterWindowToolRegistration(handle)
            }
            await service.leave(windowID: windowID)
            await service.refreshState()
            return intentGeneration == toolRegistrationIntentGeneration && !windowToolsRequested
        }

        do {
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
        } catch {
            recordWindowToolRegistrationFailure(
                phase: "application_catalog",
                error: error,
                intentGeneration: intentGeneration
            )
            return false
        }

        guard intentGeneration == toolRegistrationIntentGeneration, windowToolsRequested else {
            return false
        }

        if invalidateCatalogBeforeUpdate {
            #if DEBUG || EDIT_FLOW_PERF
                let invalidationToolRegistrationUpdateState = EditFlowPerf.begin(
                    EditFlowPerf.Stage.MCPWindowToolCatalog.invalidationToolRegistrationUpdate
                )
            #endif
            invalidateToolsCache()
            #if DEBUG || EDIT_FLOW_PERF
                EditFlowPerf.end(
                    EditFlowPerf.Stage.MCPWindowToolCatalog.invalidationToolRegistrationUpdate,
                    invalidationToolRegistrationUpdateState
                )
            #endif
        }

        do {
            #if DEBUG
                if let windowToolRegistrationFailureForTesting {
                    throw windowToolRegistrationFailureForTesting
                }
            #endif
            let handle = try await routeResources.registerCatalog(windowToolCatalogService)
            #if DEBUG
                await afterWindowToolRegistrationBeforeRetentionForTesting?()
            #endif
            // Retain every successful generation before checking for supersession. A queued disable
            // can then reclaim it by exact handle, while stale handles remain registry-fenced.
            guard intentGeneration == toolRegistrationIntentGeneration else {
                if !windowToolsRequested {
                    await unregisterWindowToolRegistration(handle)
                }
                return false
            }
            await service.join(windowID: windowID)
            guard intentGeneration == toolRegistrationIntentGeneration else {
                if !windowToolsRequested {
                    updateWindowToolsEnabled(false)
                    await unregisterWindowToolRegistration(handle)
                    await service.leave(windowID: windowID)
                }
                return false
            }

            updateWindowToolsEnabled(true)
            setWindowToolRegistrationFailureDescription(nil)
            await service.refreshState()
            guard intentGeneration == toolRegistrationIntentGeneration else {
                if !windowToolsRequested {
                    updateWindowToolsEnabled(false)
                    await unregisterWindowToolRegistration(handle)
                    await service.leave(windowID: windowID)
                }
                return false
            }
            return true
        } catch {
            recordWindowToolRegistrationFailure(
                phase: "window_catalog",
                error: error,
                intentGeneration: intentGeneration
            )
            return false
        }
    }

    @MainActor
    private func recordWindowToolRegistrationFailure(
        phase: String,
        error: Error,
        intentGeneration: UInt64
    ) {
        guard intentGeneration == toolRegistrationIntentGeneration, windowToolsRequested else { return }
        updateWindowToolsEnabled(false)
        let description = "\(phase): \(String(reflecting: error))"
        setWindowToolRegistrationFailureDescription(description)
        logger.error("MCP window registration failed window=\(windowID) phase=\(phase) error=\(String(reflecting: error))")
    }

    @MainActor
    private func unregisterWindowToolRegistration(
        _ handle: MCPDomainToolRegistrationHandle
    ) async {
        await routeResources.unregisterCatalog(handle)
    }

    @MainActor
    private func handleLicenseStatusChanged() {
        // RepoPrompt CE has no license gating; MCP tools remain available.
    }

    @MainActor
    private func promptForLicenseActivation() {}
    /// Hard kill (Settings > Force Stop)
    func shutdownListener() async {
        await service.fullShutdown()
    }

    /// Called by UI after the alert sheet closes
    func resolveApproval(allow: Bool, generation: UInt64, alwaysAllow: Bool = false) async {
        await service.continuePendingApproval(allow: allow, generation: generation, alwaysAllow: alwaysAllow)
    }

    // MARK: - Dashboard Methods

    var shouldObserveDashboardUpdates: Bool {
        if windowToolsEnabled {
            return true
        }
        return !dashboardConsumers.isEmpty
    }

    @MainActor
    func setDashboardUpdatesVisible(_ visible: Bool, consumer: DashboardConsumer) {
        if visible {
            dashboardConsumers.insert(consumer)
        } else {
            dashboardConsumers.remove(consumer)
        }
        updateDashboardSubscriptionIfNeeded()
    }

    /// Start listening for dashboard updates for the status view.
    @MainActor
    func startDashboardUpdates() {
        setDashboardUpdatesVisible(true, consumer: .statusView)
    }

    /// Stop listening for dashboard updates for the status view.
    @MainActor
    func stopDashboardUpdates() {
        setDashboardUpdatesVisible(false, consumer: .statusView)
    }

    @MainActor
    func updateDashboardSubscriptionIfNeeded() {
        if shouldObserveDashboardUpdates {
            startDashboardUpdatesIfNeeded()
        } else {
            stopDashboardUpdatesSubscription(clearSnapshot: true)
        }
    }

    @MainActor
    private func startDashboardUpdatesIfNeeded() {
        guard !serviceObservationStopped, shouldObserveDashboardUpdates, dashboardTask == nil else { return }

        let taskID = UUID()
        dashboardTaskID = taskID
        dashboardTask = Task { [weak self] in
            guard let self else { return }

            let (subscriptionID, stream) = await service.subscribeToDashboardUpdates()
            defer {
                Task { [service = self.service, subscriptionID] in
                    await service.unsubscribeFromDashboardUpdates(id: subscriptionID)
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.dashboardSubscriptionID == subscriptionID {
                        self.dashboardSubscriptionID = nil
                    }
                    guard self.dashboardTaskID == taskID else { return }
                    self.dashboardTask = nil
                    self.dashboardTaskID = nil
                    if self.shouldObserveDashboardUpdates {
                        self.startDashboardUpdatesIfNeeded()
                    }
                }
            }

            await MainActor.run {
                guard !Task.isCancelled, self.dashboardTaskID == taskID else { return }
                self.dashboardSubscriptionID = subscriptionID
            }
            guard !Task.isCancelled else { return }
            guard await MainActor.run(body: { self.dashboardTaskID == taskID && self.shouldObserveDashboardUpdates }) else { return }

            let initialSnap = await service.dashboardSnapshot()
            await MainActor.run {
                guard !Task.isCancelled, self.dashboardTaskID == taskID,
                      self.shouldObserveDashboardUpdates else { return }
                self.setDashboard(initialSnap)
            }

            for await _ in stream {
                guard !Task.isCancelled else { break }
                mcpServerViewModelDebugLog("Dashboard update notification received, fetching snapshot...")
                let snap = await service.dashboardSnapshot()
                mcpServerViewModelDebugLog("Dashboard snapshot fetched with \(snap.connections.count) connection(s)")
                await MainActor.run {
                    guard !Task.isCancelled, self.dashboardTaskID == taskID,
                          self.shouldObserveDashboardUpdates else { return }
                    self.setDashboard(snap)
                }
            }
        }
    }

    @MainActor
    func stopDashboardUpdatesSubscription(clearSnapshot: Bool) {
        dashboardTask?.cancel()
        dashboardTask = nil
        dashboardTaskID = nil

        if let id = dashboardSubscriptionID {
            Task { [service, id] in
                await service.unsubscribeFromDashboardUpdates(id: id)
            }
            dashboardSubscriptionID = nil
        }

        if clearSnapshot {
            setDashboard(nil)
        }
    }

    /// Forcefully disconnect a specific connection (legacy - calls terminateConnection)
    @MainActor
    func bootConnection(_ id: UUID) {
        terminateConnection(id, reason: .userBootFromDashboard)
    }

    /// Terminates a connection with explicit kill semantics.
    /// CLI will exit without retrying.
    @MainActor
    func terminateConnection(_ id: UUID, reason: TerminationReason, message: String? = nil) {
        mcpServerViewModelDebugLog("Terminating connection \(id) from dashboard (reason: \(reason.rawValue))")
        Task { [service] in
            await service.terminateConnection(id: id, reason: reason, message: message)
        }
    }

    /// Add or remove a client from the persistent allow-list
    @MainActor
    func setAlwaysAllowed(clientID: String, allowed: Bool) {
        Task { [service] in
            await service.setAlwaysAllowed(clientID: clientID, allowed: allowed)
        }
    }

    /// Whether the client is one of the built-in always-trusted defaults,
    /// which cannot be removed from the allow-list.
    nonisolated func isBuiltInAlwaysAllowedClient(_ clientID: String) -> Bool {
        ServerController.isBuiltInAlwaysAllowedClient(clientID)
    }

    /// Set the global auto-approve flag
    @MainActor
    func setAutoApproveAllClients(_ enabled: Bool) {
        Task { [service] in
            await service.setAutoApproveAllClients(enabled)
        }
    }

    @MainActor
    private func invalidateToolsCache() {
        windowToolCatalogService.invalidateToolsCache()
    }

    // =====================================================================

    // MARK: TOOL capability

    // =====================================================================

    enum ContextBuilderTabPlan: Equatable {
        case explicitTab(UUID)
        case invokingTabContextOrFallback
    }

    static func planContextBuilderTab(
        explicitTabID: UUID?
    ) -> ContextBuilderTabPlan {
        if let explicitTabID {
            return .explicitTab(explicitTabID)
        }
        return .invokingTabContextOrFallback
    }

    static func resolveExplicitTabIDForAgentMode(
        rawTabID: String?,
        availableTabIDs: Set<UUID>
    ) throws -> UUID? {
        let trimmed = rawTabID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            return nil
        }
        guard let tabID = UUID(uuidString: trimmed) else {
            throw MCPError.invalidParams("Invalid _tabID '\(trimmed)'. Expected a UUID.")
        }
        guard availableTabIDs.contains(tabID) else {
            throw MCPError.invalidParams("Tab not found for _tabID '\(tabID.uuidString)'.")
        }
        return tabID
    }

    // ────────────────────────────────────────────────────────────────

    //  MARK: - Shared wrappers for every MCP tool        🆕 NEW

    // ────────────────────────────────────────────────────────────────

    @MainActor
    private func shouldTrackActiveTool(for metadata: RequestMetadata) async -> Bool {
        guard let connectionID = metadata.connectionID else { return true }
        let purpose = await ServerNetworkManager.shared.runPurpose(for: connectionID)
        return purpose != .agentModeRun
    }

    private func shouldRegisterRunToolExecution(toolName: String) -> Bool {
        // Shared with independent Agent session routes; see the predicate's documentation.
        MCPToolCapabilities.registersRunOwnedToolExecution(toolName: toolName)
    }

    /// Executes `body` with a standardised life‑cycle around every tool call:
    ///   1. Apply the explicitly selected file-system freshness policy
    ///   2. Set `activeToolName` on the MainActor
    ///   3. Run the tool implementation
    ///   4. Clear `activeToolName`
    ///
    /// - Parameters:
    ///   - name:             Identifier of the tool (used for UI state)
    ///   - freshnessPolicy:  Explicit pre-provider workspace freshness policy.
    ///   - body:      The actual implementation provided by the caller.
    /// - Returns:     Whatever `body` returns.
    /// - Throws:      Rethrows any error from `body`.
    @inline(__always)
    func runTool<T>(
        route routeResources: MCPHostRouteResources,
        _ name: String,
        freshnessPolicy: MCPToolFreshnessPolicy,
        invocationContext: ToolInvocationContext,
        modelOnly: Bool = false,
        body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        #if DEBUG || EDIT_FLOW_PERF
            let lifecycleCorrelation = EditFlowPerf.currentLifecycleCorrelation
        #else
            let lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil
        #endif
        let performsRuntimeFreshnessBarrier = switch freshnessPolicy {
        case .none, .providerManaged:
            false
        case .rootScope, .allLoadedAggressive:
            true
        }
        if performsRuntimeFreshnessBarrier {
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.MCPRunTool.preflushBegan,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(toolName: name)
            )
            let flushState = EditFlowPerf.begin(EditFlowPerf.Stage.MCPToolCall.preToolFilesystemFlush)
            let flushSamples: [WorkspaceIngressBarrierSample] = switch freshnessPolicy {
            case .none, .providerManaged:
                []
            case let .rootScope(rootScope):
                await promptVM.workspaceFileContextStore.awaitAppliedIngress(rootScope: rootScope)
            case .allLoadedAggressive:
                await promptVM.workspaceFileContextStore.awaitAppliedIngressForAllRoots()
            }
            EditFlowPerf.end(
                EditFlowPerf.Stage.MCPToolCall.preToolFilesystemFlush,
                flushState,
                EditFlowPerf.Dimensions(
                    rootCount: flushSamples.count,
                    pendingRootCount: flushSamples.count(where: { $0.pendingRawEventCountBeforeFlush > 0 }),
                    pendingRawEventCount: flushSamples.reduce(0) { $0 + $1.pendingRawEventCountBeforeFlush }
                )
            )
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.MCPRunTool.preflushEnded,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    toolName: name,
                    rootCount: flushSamples.count,
                    pendingRootCount: flushSamples.count(where: { $0.pendingRawEventCountBeforeFlush > 0 }),
                    pendingRawEventCount: flushSamples.reduce(0) { $0 + $1.pendingRawEventCountBeforeFlush }
                )
            )
        }

        let runToolSetupState = EditFlowPerf.begin(
            EditFlowPerf.Stage.MCPToolCall.runToolSetup,
            EditFlowPerf.Dimensions(toolName: name)
        )

        // Eagerly attempt to bind any queued tab context for this connection
        // This ensures non-tab-scoped tools (like get_file_tree, file_search) can
        // trigger context binding, preventing "live mode" drift in parallel runs
        let metadata = invocationContext.metadata
        let modelRoute: ServerNetworkManager.CachedModelRunRoute?
        if modelOnly {
            guard let connectionID = metadata.connectionID,
                  let route = await ServerNetworkManager.shared.cachedModelRunRoute(connectionID: connectionID),
                  metadata.windowID == route.windowID,
                  cachedModelObserverEndpoint(
                      resources: routeResources,
                      connectionID: connectionID,
                      route: route,
                      hint: metadata.tabContextHint,
                      modelRouteToken: invocationContext.dispatchAuthorization?.windowIdentity?.modelRouteToken
                  ) != nil
            else { throw MCPError.invalidParams(ServerNetworkManager.modelRouteUnavailableMessage) }
            modelRoute = route
        } else {
            modelRoute = nil
        }
        let resolvedContext = modelOnly ? nil : try? resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: name
        )
        if let resolvedContext {
            let context = resolvedContext.snapshot
            mcpServerViewModelDebugLog("runTool '\(name)' bound context for tab=\(context.tabID) runID=\(context.runID?.uuidString ?? "nil")")
        }

        // Freeze the observer's input generation at the first synchronous route snapshot.
        // Later routing awaits must not borrow a rebound endpoint's generation.
        let waitCallOrigin: DomainAgentSessionLinkWaitInput? = if name == MCPWindowToolName.agentSessionLink,
                                                                  let context = resolvedContext?.snapshot,
                                                                  let window = try? requireTargetWindow(),
                                                                  let endpoint = window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: context.tabID)
        {
            AgentSessionLinkRuntimeBridge.shared.captureWaitInput(for: endpoint)
        } else {
            nil
        }
        // Freeze the attempt before the first post-snapshot suspension; warm provider
        // connections can reuse a run ID for a later turn.
        let wakeOrigin: AgentSelfMCPCallOrigin? = if name == MCPWindowToolName.selfConfigureWake,
                                                     let context = resolvedContext?.snapshot, let runID = context.runID,
                                                     let sessionID = context.activeAgentSessionID,
                                                     let window = WindowStatesManager.shared.modelRoutingWindow(withID: windowID),
                                                     window.mcpServer.routeResources === routeResources,
                                                     let session = window.agentModeViewModel.sessions[context.tabID], session.runID == runID,
                                                     let ownership = session.activeRunOwnership,
                                                     let endpoint = window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: context.tabID),
                                                     endpoint.sessionID == sessionID, endpoint.workspaceID == context.workspaceID
        {
            .init(endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID)
        } else { nil }
        let shouldTrackActiveTool = await shouldTrackActiveTool(for: metadata)
        let executionRunID = modelOnly ? modelRoute?.runID
            : await resolveRunIDForExecution(route: routeResources, metadata: metadata, resolvedContext: resolvedContext)
        let indexedRunID = shouldRegisterRunToolExecution(toolName: name)
            ? executionRunID
            : nil
        // Capture the exact self caller at registration, before the tool body can suspend. Neither
        // request metadata nor a later live tab lookup may substitute a successor run attempt.
        // `manage_worktree` uses the same proof to defer a session's own worktree switch to the
        // terminal boundary of exactly this turn.
        let selfCallOrigin: AgentSelfMCPCallOrigin? = if name == MCPWindowToolName.selfConfigureWake {
            wakeOrigin?.runID == indexedRunID ? wakeOrigin : nil
        } else if name == MCPWindowToolName.agentSelf
            || name == MCPWindowToolName.selfNoop
            || name == MCPWindowToolName.manageWorktree,
            let context = resolvedContext?.snapshot,
            let runID = context.runID,
            indexedRunID == runID,
            let window = try? requireTargetWindow(),
            let endpoint = window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: context.tabID),
            let session = window.agentModeViewModel.sessions[context.tabID],
            session.runID == runID,
            let ownership = session.activeRunOwnership
        {
            .init(endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID)
        } else {
            nil
        }

        EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.runToolSetup, runToolSetupState)
        return try await routeResources.toolExecutionRuntime.execute(
            .init(toolName: name, windowID: routeResources.identity.routeID, context: invocationContext),
            ownerIdentity: routeResources.identity.kind == .independent ? ObjectIdentifier(routeResources) : ObjectIdentifier(self),
            indexedRunID: indexedRunID, owningRunID: executionRunID,
            waitCallOrigin: waitCallOrigin, selfCallOrigin: selfCallOrigin,
            lifecycleCorrelation: lifecycleCorrelation, validateInvocation: validateInvocation,
            presentation: .init(
                began: { [weak self] token in
                    guard let self, shouldTrackActiveTool else { return }
                    activeToolToken = token
                    activeToolConnectionID = metadata.connectionID
                    setActiveToolName(name)
                    cancelCurrentTool = nil
                },
                registered: { [weak self] token, cancel in
                    guard let self, shouldTrackActiveTool, activeToolToken == token else { return }
                    cancelCurrentTool = cancel
                },
                finished: { [weak self] token in
                    guard let self, shouldTrackActiveTool, activeToolToken == token else { return }
                    clearActiveToolSlot()
                }
            ),
            body: body
        )
    }
}
