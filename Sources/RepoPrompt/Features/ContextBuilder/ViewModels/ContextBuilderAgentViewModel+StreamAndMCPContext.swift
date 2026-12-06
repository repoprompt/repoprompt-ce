import AppKit
import Combine
import MCP
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

// AgentLogEntry and AgentLogEntryType are defined in Models/Agent/AgentLogModels.swift

extension ContextBuilderAgentViewModel {
    static func terminalOutcome(
        forContextCommitResult result: MCPServerViewModel.ContextBuilderTabContextCommitResult
    ) -> ContextBuilderRunTerminalOutcome {
        switch result.outcome {
        case .committed:
            if result.committedTab != nil {
                .completed
            } else {
                .failed("Context Builder terminal commit did not capture an exact tab snapshot.")
            }
        case .staleOrNoLongerCurrent:
            .cancelled
        case let .missingFinalContext(runID, connectionID):
            .failed(
                "Context Builder final context is missing for run \(runID.uuidString) " +
                    "(connection \(connectionID?.uuidString ?? "none"))."
            )
        case let .failed(message):
            .failed(message)
        }
    }

    func consumeContextBuilderProviderStreamWhileAwaitingRoute(
        _ stream: AsyncThrowingStream<AIStreamResult, Error>,
        record: ContextBuilderRunRecord,
        lease: MCPBootstrapLease
    ) async -> ContextBuilderRunTerminalOutcome {
        let coordinator = ContextBuilderRouteSettlementCoordinator(
            maxBufferedTextCharacters: ContextBuilderDefaults.mcpPreRouteBufferedTextCharacterLimit,
            maxBufferedEventCount: ContextBuilderDefaults.mcpPreRouteBufferedEventLimit
        )

        let routeTask = Task { @MainActor [weak self, weak record] in
            guard let self, let record else {
                _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
                return
            }
            let outcome = await lease.releaseWhenRoutedIndefinitely(
                progressReporter: { [weak record] progress in
                    guard let record else { return }
                    let phase: ContextBuilderMCPProgressPhase = switch progress {
                    case .waitingForChildConnection:
                        .waitingForChildConnection
                    case .childConnectionObserved:
                        .childConnectionObserved
                    case .waitingForRouting:
                        .waitingForRouting
                    case .routingConfirmed:
                        .routingConfirmed
                    case .routingTimeoutBeforeConnection:
                        .routingTimeoutBeforeConnection
                    case .routingTimeoutAfterConnection:
                        .routingTimeoutAfterConnection
                    }
                    await record.reportRoutingProgress(phase)
                }
            )
            debugLog("Routing result for run \(record.runID): outcome=\(outcome)")

            switch outcome {
            case .routed:
                guard coordinator.settle(.routed) else { return }
                await record.beginProviderStreamProgress()
                await handleContextBuilderRouteCommitted(coordinator: coordinator, record: record)
            case .failed:
                _ = coordinator.settle(.routingOwnershipLost)
            case .cancelled:
                _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
            case .timedOutBeforeConnection, .timedOutAfterConnection:
                // The indefinite Context Builder path never schedules elapsed-time deadlines.
                _ = coordinator.settle(.routingOwnershipLost)
            }
        }

        let streamTask = Task { @MainActor [weak self, weak record] in
            guard let self, let record else {
                _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
                return ContextBuilderRunTerminalOutcome.cancelled
            }
            return await consumeContextBuilderProviderStream(
                stream,
                record: record,
                lease: lease,
                coordinator: coordinator
            )
        }

        let watchdogTask = Task { @MainActor [weak self, weak record] in
            do {
                try await Task.sleep(for: .seconds(ContextBuilderDefaults.mcpRoutingWatchdogSeconds))
            } catch {
                return
            }
            guard let self, let record,
                  coordinator.isPending,
                  acceptsEvents(from: record)
            else { return }
            let connectionWasObserved = await MCPRoutingWaiter.connectionWasObserved(runID: record.runID)
            guard !connectionWasObserved,
                  coordinator.isPending,
                  acceptsEvents(from: record)
            else { return }

            await record.reportProgress(.waitingForChildConnection)
            if record.session.appendLogEntry(
                AgentLogEntry(
                    timestamp: Date(),
                    type: .system,
                    message: "Still waiting for \(record.agentKind.displayName) to open its MCP connection."
                ),
                dedupeKey: "context-builder-routing-watchdog-\(record.runID.uuidString)"
            ) {
                updateAgentLogBinding(from: record.session)
            }
        }

        return await withTaskCancellationHandler {
            let settlement = await coordinator.waitForSettlement()
            watchdogTask.cancel()

            switch settlement {
            case .routed:
                let streamOutcome = await streamTask.value
                _ = await routeTask.value
                return streamOutcome
            case .completedWithoutRoute:
                routeTask.cancel()
                _ = await routeTask.value
                replayBufferedProviderEvents(
                    from: coordinator,
                    record: record,
                    reportDiscoveryActivity: false
                )
                let clientName = record.agentKind.mcpClientNameHint ?? record.agentKind.displayName
                return .failed(
                    ContextBuilderMCPRoutingError.completedWithoutRoute(
                        agentDisplayName: record.agentKind.displayName,
                        clientName: clientName
                    ).localizedDescription
                )
            case let .failedWithoutRoute(message):
                routeTask.cancel()
                _ = await routeTask.value
                replayBufferedProviderEvents(
                    from: coordinator,
                    record: record,
                    reportDiscoveryActivity: false
                )
                return .failed(message)
            case .routingOwnershipLost:
                streamTask.cancel()
                _ = await streamTask.value
                _ = await routeTask.value
                let clientName = record.agentKind.mcpClientNameHint ?? record.agentKind.displayName
                return .failed(
                    ContextBuilderMCPRoutingError.routingFailed(
                        agentDisplayName: record.agentKind.displayName,
                        clientName: clientName
                    ).localizedDescription
                )
            case .cancelled:
                streamTask.cancel()
                routeTask.cancel()
                _ = await streamTask.value
                _ = await routeTask.value
                return .cancelled
            }
        } onCancel: {
            watchdogTask.cancel()
            streamTask.cancel()
            routeTask.cancel()
            Task { @MainActor in
                _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
            }
        }
    }

    func consumeContextBuilderProviderStream(
        _ stream: AsyncThrowingStream<AIStreamResult, Error>,
        record: ContextBuilderRunRecord,
        lease: MCPBootstrapLease,
        coordinator: ContextBuilderRouteSettlementCoordinator
    ) async -> ContextBuilderRunTerminalOutcome {
        let session = record.session

        do {
            for try await result in stream {
                #if DEBUG
                    await runTestHooks?.beforeProcessingProviderEvent?(result, record.runID)
                #endif
                guard !Task.isCancelled, acceptsEvents(from: record) else {
                    #if DEBUG
                        runTestHooks?.providerEventDisposition?(result, record.runID, false)
                    #endif
                    _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
                    return .cancelled
                }
                if case .rejected = session.recordRunProgress(
                    ownership: record.ownership,
                    kind: .providerEvent,
                    stage: .running
                ) {
                    #if DEBUG
                        runTestHooks?.providerEventDisposition?(result, record.runID, false)
                    #endif
                    _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
                    return .cancelled
                }

                // Retry and child-process lifecycle notifications are ordinary stream events.
                // Only termination of this outer stream is authoritative before routing commits.
                if coordinator.isPending {
                    coordinator.appendWhilePending(result)
                } else if coordinator.isRouted {
                    var activity = replayBufferedProviderEvents(
                        from: coordinator,
                        record: record,
                        reportDiscoveryActivity: true
                    )
                    activity.append(contentsOf: record.captureProviderActivity(result))
                    processContextBuilderProviderEvent(result, record: record)
                    await record.reportProviderActivity(activity)
                } else {
                    #if DEBUG
                        runTestHooks?.providerEventDisposition?(result, record.runID, false)
                    #endif
                    return .cancelled
                }
                #if DEBUG
                    runTestHooks?.providerEventDisposition?(result, record.runID, true)
                #endif
            }
        } catch is CancellationError {
            _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
            return .cancelled
        } catch {
            guard acceptsEvents(from: record) else {
                _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
                return .cancelled
            }
            let message = extractVerboseErrorMessage(from: error)
            _ = coordinator.settle(.failedWithoutRoute(message))
            return .failed(message)
        }

        guard coordinator.isPending else { return .completed }
        if let currentRoutingOutcome = await lease.currentRoutingTerminalOutcome() {
            switch currentRoutingOutcome {
            case .routed:
                if coordinator.settle(.routed) {
                    await record.beginProviderStreamProgress()
                    await handleContextBuilderRouteCommitted(coordinator: coordinator, record: record)
                }
                return .completed
            case .failed:
                _ = coordinator.settle(.routingOwnershipLost)
                return .completed
            case .cancelled:
                _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
                return .cancelled
            case .timedOutBeforeConnection, .timedOutAfterConnection:
                break
            }
        }

        guard coordinator.isPending else { return .completed }
        switch await lease.resolveRouteAuthorityAtProviderCompletion() {
        case .committed:
            if coordinator.settle(.routed) {
                await record.beginProviderStreamProgress()
                await handleContextBuilderRouteCommitted(coordinator: coordinator, record: record)
            }
        case .revocationFenced:
            _ = coordinator.settle(.completedWithoutRoute)
        }
        return .completed
    }

    func handleContextBuilderRouteCommitted(
        coordinator: ContextBuilderRouteSettlementCoordinator,
        record: ContextBuilderRunRecord
    ) async {
        let activity = replayBufferedProviderEvents(
            from: coordinator,
            record: record,
            reportDiscoveryActivity: true
        )
        record.finalContextConnectionIDForDiagnostics =
            mcpServer.contextBuilderFinalContextConnectionID(route: mcpServer.routeResources, runID: record.runID)
        record.session.appendLogEntry(
            AgentLogEntry(
                timestamp: Date(),
                type: .system,
                message: record.origin.isMCP
                    ? "\(record.agentKind.displayName) connected via MCP, analyzing workspace..."
                    : "\(record.agentKind.displayName) connected, analyzing workspace..."
            )
        )
        updateRuntimeBindings(from: record.session)
        await record.reportProviderActivity(activity)
    }

    @discardableResult
    func replayBufferedProviderEvents(
        from coordinator: ContextBuilderRouteSettlementCoordinator,
        record: ContextBuilderRunRecord,
        reportDiscoveryActivity: Bool
    ) -> [ContextBuilderRunRecord.ProviderActivity] {
        let buffered = coordinator.drainBufferedEvents()
        var activity: [ContextBuilderRunRecord.ProviderActivity] = []
        for event in buffered.events {
            if reportDiscoveryActivity {
                activity.append(contentsOf: record.captureProviderActivity(event))
            }
            processContextBuilderProviderEvent(event, record: record)
        }
        if buffered.droppedTextCharacterCount > 0 || buffered.droppedNonterminalEventCount > 0 {
            let details = [
                buffered.droppedTextCharacterCount > 0
                    ? "\(buffered.droppedTextCharacterCount) characters of early provider payload"
                    : nil,
                buffered.droppedNonterminalEventCount > 0
                    ? "\(buffered.droppedNonterminalEventCount) early provider events"
                    : nil
            ].compactMap(\.self).joined(separator: " and ")
            if record.session.appendLogEntry(
                AgentLogEntry(
                    timestamp: Date(),
                    type: .system,
                    message: "Dropped \(details) while waiting for MCP routing."
                )
            ) {
                updateAgentLogBinding(from: record.session)
            }
        }
        return activity
    }

    func processContextBuilderProviderEvent(
        _ result: AIStreamResult,
        record: ContextBuilderRunRecord
    ) {
        let session = record.session
        debugLog("Received stream result type: \(result.type)")

        if result.type == "content" {
            if record.output.append(result.text ?? "", messageID: result.contentMessageID) {
                noteAssistantPreviewChanged(for: record)
            }
            return
        }

        if result.type == "final_content" {
            if let finalContent = result.text,
               record.output.replace(with: finalContent)
            {
                noteAssistantPreviewChanged(for: record)
            }
            return
        }

        flushAssistantPreview(for: record)
        if let mapping = mapStreamResultToLogEntry(result),
           session.appendLogEntry(mapping.entry, dedupeKey: mapping.dedupeKey)
        {
            updateAgentLogBinding(from: session)
        }
    }

    func cancelAgentRun() async {
        guard let tabID = currentTabID,
              let record = runRegistry.activeRecord(tabID: tabID)
        else { return }
        cancelRun(record, waiterResolution: .snapshot, saveHistory: true)
    }

    /// Cancel all active discovery runs and background plan generation (used before workspace switches).
    @MainActor
    func cancelAllActiveRuns() async {
        let activeTabs = tabsWithActiveContextBuilderRun.union(tabsWithActivePlanGeneration)
        guard !activeTabs.isEmpty else { return }

        for tabID in activeTabs {
            guard let session = sessions[tabID] else { continue }

            if session.isBackgroundPlanGenerating {
                session.backgroundPlanTask?.cancel()
                session.backgroundPlanGenerationID = nil
                session.backgroundPlanTask = nil
                session.isBackgroundPlanGenerating = false
                if let followUpSessionID = session.followUpOracleSessionID {
                    await oracleViewModel?.cancelStreaming(in: followUpSessionID)
                }
                session.followUpOracleSessionID = nil
                updateRuntimeBindings(from: session)
            }

            if let record = runRegistry.activeRecord(tabID: tabID) {
                cancelRun(
                    record,
                    waiterResolution: record.origin.isMCP ? .cancellationError : .snapshot,
                    saveHistory: true
                )
            }
        }
    }

    /// Cancel a MCP-triggered discovery run by runID.
    @MainActor
    func cancelMCPContextBuilderRun(runID: UUID) async {
        guard let record = runRegistry.record(runID: runID), record.origin.isMCP else {
            debugLog("cancelMCPContextBuilderRun: no active MCP record for runID \(runID)")
            return
        }
        cancelRun(
            record,
            waiterResolution: .cancellationError,
            deferredWaiterResolution: .snapshot,
            saveHistory: true
        )
    }

    /// Cancel a MCP-triggered discovery run by tab ID.
    @MainActor
    func cancelMCPContextBuilderRun(forTabID tabID: UUID) async {
        guard let record = runRegistry.activeRecord(tabID: tabID), record.origin.isMCP else {
            debugLog("cancelMCPContextBuilderRun: no active MCP record for tabID \(tabID)")
            return
        }
        cancelRun(
            record,
            waiterResolution: .cancellationError,
            deferredWaiterResolution: .snapshot,
            saveHistory: true
        )
    }

    func cancelRun(
        _ record: ContextBuilderRunRecord,
        waiterResolution: ContextBuilderRunWaiterResolution,
        deferredWaiterResolution: ContextBuilderRunWaiterResolution? = nil,
        saveHistory: Bool
    ) {
        let deferredSettlementPolicy = ContextBuilderRunCancellationSettlementPolicy(
            waiterResolution: deferredWaiterResolution ?? waiterResolution,
            saveHistory: saveHistory
        )
        switch record.requestCancellation(deferredSettlementPolicy: deferredSettlementPolicy) {
        case .settleImmediately:
            guard acceptsEvents(from: record) else {
                retireContextBuilderRunRecordWithoutPublishing(
                    record,
                    waiterResolution: waiterResolution,
                    cancelExecution: true,
                    source: "contextBuilder.cancel.staleRetirement"
                )
                return
            }
            _ = beginCancellation(forTabID: record.tabID)
            debugLog("Cancel requested for run \(record.runID) tab \(record.tabID)")
            finalizeContextBuilderRun(
                record,
                outcome: .cancelled,
                waiterResolution: waiterResolution,
                cancelExecution: true,
                saveHistory: saveHistory,
                source: "contextBuilder.cancel"
            )
        case .deferredUntilFinalContextCommitCompletes:
            _ = beginCancellation(forTabID: record.tabID)
            debugLog("Cancel deferred until final context commit completes for run \(record.runID)")
        case .alreadyRequested:
            debugLog("Cancel already requested for run \(record.runID)")
        case .terminal:
            debugLog("Cancel ignored for terminal run \(record.runID)")
        }
    }

    @discardableResult
    func beginCancellation(forTabID tabID: UUID? = nil) -> Bool {
        let session: TabSession? = if let tabID {
            sessions[tabID]
        } else {
            activeSession
        }
        guard let session else { return false }
        if session.isCancelling { return false }
        session.isCancelling = true
        session.didUserCancelActiveContextBuilderRun = true
        updateRuntimeBindings(from: session)
        return true
    }

    // MARK: - MCP tool restrictions

    func restoreToolRestrictions(agent: AgentProviderKind, runID: UUID) async {
        debugLog("Clearing leftover client restriction policy (if any) for runID=\(runID)")
        guard let clientName = agent.mcpClientNameHint else {
            debugLog("No client hint available; nothing to clear")
            return
        }
        let windowID = await MainActor.run { self.mcpServer.windowID }
        await ServerNetworkManager.shared.clearClientConnectionPolicy(
            for: clientName,
            windowID: windowID,
            runID: runID
        )
        debugLog("Cleared client restriction policy for \(clientName) runID=\(runID)")
    }

    // MARK: - Tab-scoped MCP integration

    func snapshotAndWorkspace(for tabID: UUID) -> (ComposeTabState, UUID?)? {
        guard let manager = workspaceManager else { return nil }
        let base = manager.composeTab(with: tabID)
        let name = base?.name ?? "Tab"
        let snapshot = manager.collectComposeTabSnapshot(name: name, base: base)
        let workspaceID = manager.workspaces.first(where: { workspace in
            workspace.composeTabs.contains(where: { $0.id == tabID })
        })?.id
        return (snapshot, workspaceID)
    }

    // REMOVED: installTabContextForAgent functions
    // Tab context is now installed automatically by the routing layer via connection policy

    // REMOVED: waitForConnectionID - use MCPBootstrapLease.releaseWhenRouted instead

    // REMOVED: resolveConnectionID - routing layer handles this now

    /// Finds connection IDs for a runID that belong to the specified agent type.
    /// This filters out host MCP connections (e.g., Claude Desktop) that may share
    /// the same runID, ensuring we only terminate the spawned agent connection.
    @MainActor
    func agentConnectionIDs(for runID: UUID, agent: AgentProviderKind) async -> [UUID] {
        guard let agentClientName = agent.mcpClientNameHint else { return [] }

        // Get all connection candidates for a run
        let candidateIDs = mcpServer.runRouteBindings.connectionIDs(forRunID: runID)
        guard !candidateIDs.isEmpty else { return [] }

        // Filter by client name via ServerNetworkManager
        var matches: [UUID] = []
        for cid in candidateIDs {
            let clientName = await ServerNetworkManager.shared.clientIdentifier(forConnection: cid)
            if clientName == agentClientName {
                matches.append(cid)
            }
        }
        debugLog("agentConnectionIDs: runID=\(runID) agent=\(agentClientName) candidates=\(candidateIDs.count) matches=\(matches.count)")
        return matches
    }

    /// Retains the exact committed tab snapshot on the owning run record and, in DEBUG, notifies
    /// the test capture hook at the precise commit seam. Both the synthetic-routing and real
    /// final-context commits route through here so the observable commit provenance is identical
    /// across paths. Returns false without notifying when retention fails.
    func retainCommittedTabSnapshot(
        _ snapshot: MCPServerViewModel.ContextBuilderCommittedTabSnapshot,
        on record: ContextBuilderRunRecord
    ) async -> Bool {
        guard record.installCommittedTabSnapshot(snapshot) else {
            #if DEBUG
                let recordWorkspaceName = workspaceManager?.workspaces.first(where: {
                    $0.composeTabs.contains(where: { $0.id == record.tabID })
                })?.name ?? "unknown"
                let snapshotWorkspaceName = workspaceManager?.workspaces.first(where: {
                    $0.composeTabs.contains(where: { $0.id == snapshot.identity.tabID })
                })?.name ?? "unknown"
                await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                    runID: record.runID,
                    event: "context_builder.commit_retain_rejected",
                    fields: [
                        "snapshot_nested_run_id": snapshot.nestedRunID.uuidString,
                        "snapshot_identity_tab_id": snapshot.identity.tabID.uuidString,
                        "snapshot_identity_workspace_id": snapshot.identity.workspaceID.uuidString,
                        "snapshot_workspace_name": snapshotWorkspaceName,
                        "record_tab_id": record.tabID.uuidString,
                        "record_workspace_name": recordWorkspaceName,
                        "already_installed": String(record.committedTabSnapshot != nil)
                    ]
                )
            #endif
            return false
        }
        #if DEBUG
            runTestHooks?.committedTabSnapshotCaptured?(record.runID, snapshot)
            await runTestHooks?.afterCommittedTabSnapshotCaptured?(record.runID, snapshot)
        #endif
        return true
    }

    func commitTabContextForAgent(
        record: ContextBuilderRunRecord
    ) async -> MCPServerViewModel.ContextBuilderTabContextCommitResult {
        let runID = record.runID
        let agent = record.agentKind
        guard activeAgentRuns.contains(runID), acceptsEvents(from: record) else {
            debugLog("commitTabContextForAgent: runID=\(runID) not active, skipping")
            return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                outcome: .staleOrNoLongerCurrent,
                committedTab: nil
            )
        }
        debugLog("commitTabContextForAgent: runID=\(runID)")

        let windowID = mcpServer.windowID
        let agentClientName = agent.mcpClientNameHint
        guard let finalContextConnectionID = mcpServer.contextBuilderFinalContextConnectionID(route: mcpServer.routeResources, runID: runID) else {
            #if DEBUG
                if runTestHooks?.allowSyntheticRoutingWithoutFinalContext == true {
                    guard let manager = workspaceManager else {
                        return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                            outcome: .failed("Context Builder workspace manager is unavailable."),
                            committedTab: nil
                        )
                    }
                    let matches = manager.workspaces.compactMap { workspace -> WorkspaceSelectionIdentity? in
                        workspace.composeTabs.contains(where: { $0.id == record.tabID })
                            ? WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: record.tabID)
                            : nil
                    }
                    guard matches.count == 1,
                          let identity = matches.first,
                          var tab = manager.composeTab(for: identity),
                          activeAgentRuns.contains(runID),
                          acceptsEvents(from: record),
                          record.claimFinalContextCommit(),
                          activeAgentRuns.remove(runID) != nil
                    else {
                        return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                            outcome: .staleOrNoLongerCurrent,
                            committedTab: nil
                        )
                    }
                    var usedAgentOutputAsPrompt = false
                    if tab.promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let promptFallback = record.session.lastAgentOutput,
                       !promptFallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        tab.promptText = promptFallback
                        tab.contextOverrides.useOverridePrompt = false
                        tab.contextOverrides.overridePromptText = ""
                        guard manager.updateComposeTabStoredOnly(
                            tab,
                            inWorkspaceID: identity.workspaceID
                        ) else {
                            return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                                outcome: .failed("Context Builder could not store its prompt fallback."),
                                committedTab: nil
                            )
                        }
                        usedAgentOutputAsPrompt = true
                    }
                    record.session.usedAgentOutputAsPrompt = usedAgentOutputAsPrompt
                    let snapshot = MCPServerViewModel.ContextBuilderCommittedTabSnapshot(
                        identity: identity,
                        nestedRunID: runID,
                        tab: tab,
                        selectionRevision: manager.selectionRevisionForMCP(
                            workspaceID: identity.workspaceID,
                            tabID: identity.tabID
                        ),
                        usedAgentOutputAsPrompt: usedAgentOutputAsPrompt
                    )
                    guard await retainCommittedTabSnapshot(snapshot, on: record) else {
                        return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                            outcome: .failed("Context Builder could not retain its committed tab snapshot."),
                            committedTab: nil
                        )
                    }
                    return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                        outcome: .committed,
                        committedTab: snapshot
                    )
                }
            #endif
            return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                outcome: .missingFinalContext(
                    runID: runID,
                    connectionID: record.finalContextConnectionIDForDiagnostics
                ),
                committedTab: nil
            )
        }
        record.finalContextConnectionIDForDiagnostics = finalContextConnectionID
        let initiallyDetached = mcpServer.isDetachedContextBuilderConnection(
            route: mcpServer.routeResources,
            connectionID: finalContextConnectionID,
            runID: runID
        )
        guard activeAgentRuns.contains(runID), acceptsEvents(from: record) else {
            mcpServer.discardDetachedContextBuilderTabContext(route: mcpServer.routeResources, runID: runID)
            return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                outcome: .staleOrNoLongerCurrent,
                committedTab: nil
            )
        }

        var contextCommitResult: MCPServerViewModel.ContextBuilderTabContextCommitResult?
        var drainOutcome: ContextBuilderResponseDeliveryDrainOutcome = .failed
        let finalizedConnections = await ContextBuilderChildConnectionFinalizer.finalize(
            connectionIDs: [finalContextConnectionID],
            awaitResponseDeliveryDrain: { cid in
                #if DEBUG
                    let drainStartedAt = ProcessInfo.processInfo.systemUptime
                    await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                        runID: runID,
                        event: "context_builder.response_drain_start",
                        connectionID: cid,
                        fields: ["initially_detached": String(initiallyDetached)]
                    )
                #endif
                var rawDrainResult: Bool?
                drainOutcome = await ContextBuilderResponseDeliveryDrainResolver.resolve(
                    initiallyDetached: initiallyDetached,
                    awaitDrain: {
                        let result = await ServerNetworkManager.shared.waitUntilResponseDeliveryDrained(
                            for: cid
                        )
                        rawDrainResult = result
                        #if DEBUG
                            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                                runID: runID,
                                event: "context_builder.response_drain_raw_result",
                                connectionID: cid,
                                fields: [
                                    "duration_ms": String(format: "%.3f", (
                                        ProcessInfo.processInfo.systemUptime - drainStartedAt
                                    ) * 1000),
                                    "result": String(result)
                                ]
                            )
                        #endif
                        return result
                    },
                    isAuthoritativeDetached: {
                        mcpServer.isDetachedContextBuilderConnection(
                            route: mcpServer.routeResources,
                            connectionID: cid,
                            runID: runID
                        )
                    },
                    awaitTeardownPublication: {
                        #if DEBUG
                            let handoffStartedAt = ProcessInfo.processInfo.systemUptime
                            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                                runID: runID,
                                event: "context_builder.handoff_wait_start",
                                connectionID: cid,
                                fields: [
                                    "timeout_seconds": String(
                                        ContextBuilderDefaults.peerEOFDetachmentHandoffTimeoutSeconds
                                    )
                                ]
                            )
                        #endif
                        let publication = await mcpServer.contextBuilderTeardownPublicationCoordinator.wait(
                            runID: runID,
                            connectionID: cid,
                            timeoutSeconds: ContextBuilderDefaults.peerEOFDetachmentHandoffTimeoutSeconds
                        )
                        #if DEBUG
                            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                                runID: runID,
                                event: "context_builder.handoff_wait_resolved",
                                connectionID: cid,
                                fields: [
                                    "duration_ms": String(format: "%.3f", (
                                        ProcessInfo.processInfo.systemUptime - handoffStartedAt
                                    ) * 1000),
                                    "source": publication.diagnosticSource
                                ]
                            )
                        #endif
                        return publication
                    }
                )
                #if DEBUG
                    await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                        runID: runID,
                        event: "context_builder.response_drain_result",
                        connectionID: cid,
                        fields: [
                            "duration_ms": String(format: "%.3f", (
                                ProcessInfo.processInfo.systemUptime - drainStartedAt
                            ) * 1000),
                            "final_outcome": String(describing: drainOutcome),
                            "raw_result": rawDrainResult.map(String.init) ?? "not_attempted"
                        ]
                    )
                #endif
                return drainOutcome.succeeded
            },
            commitContext: { [weak self, weak record] cid in
                guard let self, let record,
                      activeAgentRuns.contains(runID),
                      acceptsEvents(from: record)
                else {
                    contextCommitResult = MCPServerViewModel.ContextBuilderTabContextCommitResult(
                        outcome: .staleOrNoLongerCurrent,
                        committedTab: nil
                    )
                    return false
                }
                // The launch snapshot is not a lifetime lease. Revalidate after the child has
                // finished its routed work and responses have drained, before claiming commit.
                do {
                    try await validateStartupContext(record.workspaceContext)
                    try Task.checkCancellation()
                } catch is CancellationError {
                    contextCommitResult = .init(outcome: .staleOrNoLongerCurrent, committedTab: nil)
                    return false
                } catch {
                    contextCommitResult = .init(outcome: .failed(error.localizedDescription), committedTab: nil)
                    return false
                }
                guard activeAgentRuns.contains(runID), acceptsEvents(from: record) else {
                    contextCommitResult = .init(outcome: .staleOrNoLongerCurrent, committedTab: nil)
                    return false
                }
                let didClaimCommit = record.claimFinalContextCommit()
                #if DEBUG
                    await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                        runID: runID,
                        event: "context_builder.commit_claim",
                        connectionID: cid,
                        fields: ["claimed": String(didClaimCommit)]
                    )
                #endif
                guard didClaimCommit else {
                    contextCommitResult = MCPServerViewModel.ContextBuilderTabContextCommitResult(
                        outcome: .staleOrNoLongerCurrent,
                        committedTab: nil
                    )
                    return false
                }
                let result = await mcpServer.commitContextBuilderTabContext(
                    route: mcpServer.routeResources,
                    connectionID: cid,
                    expectedRunID: runID,
                    isStillCurrent: { [weak self, weak record] in
                        guard let self, let record else { return false }
                        return acceptsEvents(from: record)
                    },
                    progressReporter: record.progressReporter,
                    deferRunMappingCleanupUntilCaller: true,
                    promptFallback: record.session.lastAgentOutput
                )
                contextCommitResult = result
                #if DEBUG
                    await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                        runID: runID,
                        event: "context_builder.commit_outcome",
                        connectionID: cid,
                        fields: ["outcome": String(describing: result.outcome)]
                    )
                #endif
                guard result.outcome == .committed,
                      let committedTab = result.committedTab,
                      await retainCommittedTabSnapshot(committedTab, on: record)
                else { return false }
                record.session.usedAgentOutputAsPrompt = committedTab.usedAgentOutputAsPrompt
                return !record.hasDeferredCancellationPending
                    && activeAgentRuns.contains(runID)
                    && acceptsEvents(from: record)
            },
            beforeTerminationRequest: {
                await record.reportProgress(.childConnectionTermination)
            },
            requestTermination: { [weak self] cid in
                guard let self, !drainOutcome.transportAlreadyClosed else { return Task {} }
                debugLog("commitTabContextForAgent: requesting termination for agent connection \(cid) runID=\(runID)")
                return Task {
                    await ServerNetworkManager.shared.terminateConnection(
                        cid,
                        reason: .runCompleted,
                        message: "context builder run completed successfully"
                    )
                }
            },
            beforeTerminationJoin: {
                await record.reportProgress(.childConnectionTerminationJoin)
            },
            cleanupMapping: { [weak self] cid in
                guard let self else { return }
                mcpServer.removeTabContext(
                    route: mcpServer.routeResources,
                    forConnectionID: cid,
                    clientName: agentClientName,
                    windowID: nil,
                    runID: runID
                )
            }
        )
        guard finalizedConnections else {
            if let contextCommitResult { return contextCommitResult }
            if !acceptsEvents(from: record) {
                return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                    outcome: .staleOrNoLongerCurrent,
                    committedTab: nil
                )
            }
            return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                outcome: .failed("Context Builder response delivery did not finish for run \(runID.uuidString)."),
                committedTab: nil
            )
        }

        guard activeAgentRuns.remove(runID) != nil, acceptsEvents(from: record) else {
            return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                outcome: .staleOrNoLongerCurrent,
                committedTab: nil
            )
        }
        if let clientName = agentClientName {
            mcpServer.removeTabContext(
                route: mcpServer.routeResources,
                forConnectionID: nil,
                clientName: clientName,
                windowID: windowID,
                runID: runID
            )
        }
        return contextCommitResult ?? MCPServerViewModel.ContextBuilderTabContextCommitResult(
            outcome: .failed("Context Builder final context commit result is missing."),
            committedTab: nil
        )
    }

    func clearTabContextForAgent(agent: AgentProviderKind, runID: UUID) async {
        mcpServer.discardDetachedContextBuilderTabContext(route: mcpServer.routeResources, runID: runID)
        guard activeAgentRuns.remove(runID) != nil else {
            debugLog("clearTabContextForAgent: runID=\(runID) not tracked, skipping")
            return
        }
        debugLog("clearTabContextForAgent: runID=\(runID)")

        let windowID = mcpServer.windowID
        let agentClientName = agent.mcpClientNameHint

        // Find only agent-owned connections for this run (excludes host MCP connections)
        let agentConnections = await agentConnectionIDs(for: runID, agent: agent)

        for cid in agentConnections {
            debugLog("clearTabContextForAgent: terminating agent connection \(cid) runID=\(runID)")
            await ServerNetworkManager.shared.terminateConnection(
                cid,
                reason: .runCancelled,
                message: "context builder run cancelled/errored"
            )

            mcpServer.removeTabContext(
                route: mcpServer.routeResources,
                forConnectionID: cid,
                clientName: agentClientName,
                windowID: nil,
                runID: runID
            )
        }

        // Run-level cleanup: ensure runID mappings & pending contexts are dropped
        if let clientName = agentClientName {
            mcpServer.removeTabContext(
                route: mcpServer.routeResources,
                forConnectionID: nil,
                clientName: clientName,
                windowID: windowID,
                runID: runID
            )
        }
    }

    // MARK: - History

    func saveRunToHistory(for session: TabSession) {
        let run = AgentRun(timestamp: Date(), log: session.agentLog, state: session.agentRunState)
        session.runHistory.insert(run, at: 0)
        if session.runHistory.count > maxHistoryCount {
            session.runHistory.removeLast(session.runHistory.count - maxHistoryCount)
        }
    }

    // MARK: - Agent message assembly

    func buildAgentMessage(
        for session: TabSession,
        runID: UUID,
        workspaceContext: ContextBuilderWorkspaceContext?,
        mcpConfiguration: ContextBuilderMCPRunConfiguration? = nil,
        agentKind: AgentProviderKind? = nil
    ) async throws -> AgentMessage {
        guard let runBehavior = session.runStartBehavior else {
            throw ContextBuilderRunError.missingRunBehavior
        }
        let adjustedBudget = max(0, runBehavior.tokenBudget - 1500)
        let responseType = mcpConfiguration?.responseType
            ?? runBehavior.automaticFollowUp?.responseTypeString

        debugLog(
            "buildAgentMessage: isMCPControlledRun=\(session.isMCPControlledRun), "
                + "responseType=\(responseType ?? "nil"), tokenBudget=\(runBehavior.tokenBudget)"
        )

        let systemPrompt = SystemPromptService.discoverPrompt(
            tokenBudget: adjustedBudget,
            agentKind: agentKind ?? selectedAgent,
            enhancementMode: runBehavior.enhancementMode,
            allowClarifyingQuestions: runBehavior.allowClarifyingQuestions,
            responseType: responseType,
            instructions: session.contextBuilderInstructions,
            questionTimeoutSeconds: runBehavior.questionTimeoutSeconds,
            restrictsReviewGitToExplicitReadOnly: Self.restrictsReviewGitToExplicitReadOnly(
                workspaceContext: workspaceContext,
                mcpConfiguration: mcpConfiguration
            ),
            reviewRootNames: workspaceContext?.reviewGitContext.displayContext.roots.map(\.logicalRootName) ?? []
        )
        debugLog("System prompt includes ask_user: \(systemPrompt.contains("ask_user"))")
        let userMessage = await buildAgentUserMessage(
            for: session,
            adjustedBudget: adjustedBudget,
            lookupContext: workspaceContext?.lookupContext
                ?? mcpConfiguration?.nestedTabContext.frozenLookupContext
        )
        return AgentMessage(systemPrompt: systemPrompt, userMessage: userMessage)
    }

    /// Mirrors the precedence used when installing the nested discovery tab context, so the prompt
    /// describes the same review-target state that `MCPContextBuilderGitReviewPolicy` enforces.
    static func restrictsReviewGitToExplicitReadOnly(
        workspaceContext: ContextBuilderWorkspaceContext?,
        mcpConfiguration: ContextBuilderMCPRunConfiguration?
    ) -> Bool {
        let resolution = workspaceContext?.reviewTargetResolution
            ?? mcpConfiguration?.nestedTabContext.contextBuilderReviewTargetResolution
        return resolution?.restrictsGitToExplicitReadOnly ?? false
    }

    func buildAgentUserMessage(
        for session: TabSession,
        adjustedBudget: Int,
        lookupContext: WorkspaceLookupContext?
    ) async -> String {
        // Context builder prompt IDs captured at run start from viewmodel (always set by captureRunStartState)
        let contextBuilderPromptIDs = session.runStartContextBuilderPromptIDs ?? []

        // PRIORITY 1: Use run-start captured state (prevents tab bleed)
        if let promptText = session.runStartPromptText,
           let selection = session.runStartSelection
        {
            let fileTree = await buildFileTree(from: selection, lookupContext: lookupContext)
            debugLog("Using run-start captured state for tab=\(session.tabID)")
            return ContextBuilderExecutionService.makeUserMessage(
                fileTree: fileTree,
                userPrompt: promptText,
                discoverInstructions: session.contextBuilderInstructions,
                adjustedBudget: adjustedBudget,
                contextBuilderPromptIDs: contextBuilderPromptIDs
            )
        }

        // PRIORITY 2: Workspace snapshot (fallback, may be slightly stale)
        if let snapshot = snapshotForTab(session.tabID) {
            let fileTree = await buildFileTree(from: snapshot.selection, lookupContext: lookupContext)
            debugLog("Using workspace snapshot for tab=\(session.tabID)")
            return ContextBuilderExecutionService.makeUserMessage(
                fileTree: fileTree,
                userPrompt: snapshot.promptText,
                discoverInstructions: session.contextBuilderInstructions,
                adjustedBudget: adjustedBudget,
                contextBuilderPromptIDs: contextBuilderPromptIDs
            )
        }

        // PRIORITY 3: Live UI state ONLY if still on correct tab
        // If the tab is no longer active and we have no captured state, something went wrong.
        guard session.tabID == currentTabID else {
            debugLog("ERROR: Tab context unavailable - tab switched before state was captured")
            return ContextBuilderExecutionService.makeUserMessage(
                fileTree: "",
                userPrompt: "[Error: Tab context was not available. Please try running Context Builder again.]",
                discoverInstructions: session.contextBuilderInstructions,
                adjustedBudget: adjustedBudget,
                contextBuilderPromptIDs: contextBuilderPromptIDs
            )
        }

        debugLog("Using live UI state (tab still active) for tab=\(session.tabID)")
        workspaceManager?.publishActiveComposeTabSnapshot(commitToMemory: true)
        let liveSelection = snapshotForTab(session.tabID)?.selection ?? StoredSelection()
        let fileTree = await buildFileTree(from: liveSelection, lookupContext: lookupContext)
        return ContextBuilderExecutionService.makeUserMessage(
            fileTree: fileTree,
            userPrompt: promptManager.promptText,
            discoverInstructions: session.contextBuilderInstructions,
            adjustedBudget: adjustedBudget,
            contextBuilderPromptIDs: contextBuilderPromptIDs
        )
    }

    func buildFileTree(
        from selection: StoredSelection,
        lookupContext: WorkspaceLookupContext? = nil
    ) async -> String {
        if let lookupContext {
            return await AgentProviderContextBuilder.initialFileTree(
                selection: selection,
                store: promptManager.workspaceFileContextStore,
                lookupContext: lookupContext
            )
        }

        let snapshot = await promptManager.workspaceFileContextStore.makeFileTreeSelectionSnapshot(
            selection: selection,
            request: WorkspaceFileTreeSnapshotRequest(
                mode: .auto,
                filePathDisplay: .relative,
                onlyIncludeRootsWithSelectedFiles: false,
                includeLegend: true,
                showCodeMapMarkers: true,
                rootScope: .allLoaded
            ),
            profile: .uiAssisted
        )
        debugLog("Generating file tree for \(snapshot.roots.count) roots")
        debugLog("Selected files count: \(snapshot.selectedFileIDs.count)")
        let tree = CodeMapExtractor.generateFileTree(using: snapshot)
        debugLog("File tree length: \(tree.count) characters")
        return tree
    }

    func snapshotForTab(_ tabID: UUID) -> ComposeTabState? {
        workspaceManager?.composeTab(with: tabID)
    }

    /// Captures the tab's prompt and selection state at discovery run start.
    /// This prevents tab bleed when user switches tabs during a run.
    func captureRunStartState(
        for session: TabSession,
        workspaceContext: ContextBuilderWorkspaceContext? = nil,
        mcpConfiguration: ContextBuilderMCPRunConfiguration? = nil
    ) {
        if let mcpConfiguration {
            session.runStartBehavior = mcpConfiguration.runBehavior
        } else {
            session.runStartBehavior = ContextBuilderRunBehavior.ui(
                settings: settingsManager.contextBuilderBehaviorSettings(),
                selectedFollowUp: session.selectedFollowUpType
            )
        }

        if let workspaceContext {
            session.runStartContextBuilderPromptIDs = Set(workspaceContext.frozenTabContext.selectedContextBuilderPromptIDs)
            session.runStartPromptText = workspaceContext.frozenTabContext.promptText
            session.runStartSelection = workspaceContext.frozenTabContext.selection
            debugLog("Captured run-start state from frozen Agent Mode context for tab=\(session.tabID)")
            return
        }

        if let mcpConfiguration {
            let snapshot = mcpConfiguration.nestedTabContext
            session.runStartContextBuilderPromptIDs = Set(snapshot.selectedContextBuilderPromptIDs)
            session.runStartPromptText = snapshot.promptText
            session.runStartSelection = snapshot.selection
            debugLog("Captured run-start state from frozen MCP context for tab=\(session.tabID)")
            return
        }

        // Ordinary UI runs retain the current view-model prompt selection behavior.
        session.runStartContextBuilderPromptIDs = selectedContextBuilderPromptIDs

        // First try: workspace snapshot (most reliable source)
        if session.tabID == currentTabID {
            workspaceManager?.publishActiveComposeTabSnapshot(commitToMemory: true)
        }
        if let snapshot = workspaceManager?.composeTab(with: session.tabID) {
            session.runStartPromptText = snapshot.promptText
            session.runStartSelection = snapshot.selection
            debugLog("Captured run-start state from workspace snapshot for tab=\(session.tabID)")
            return
        }

        // Fallback: Only use live UI if this is still the active tab
        // (safe because we haven't yielded yet, so no tab switch could have occurred)
        guard session.tabID == currentTabID else {
            debugLog("WARNING: No snapshot and tab not active; run may have stale context")
            session.runStartPromptText = ""
            session.runStartSelection = StoredSelection()
            return
        }

        // Capture from live UI prompt text with an empty selection if no compose snapshot exists.
        session.runStartPromptText = promptManager.promptText
        session.runStartSelection = StoredSelection()
        debugLog("Captured run-start prompt from live UI for tab=\(session.tabID); compose selection snapshot unavailable")
    }

    /// Clears the captured run-start state after a run completes or is cancelled.
    func clearRunStartState(for session: TabSession) {
        session.runStartPromptText = nil
        session.runStartSelection = nil
        session.runStartContextBuilderPromptIDs = nil
        session.runStartBehavior = nil
    }

    // MARK: - Error handling

    func extractVerboseErrorMessage(from error: Error) -> String {
        if error is ContextBuilderMCPRoutingError {
            return error.localizedDescription
        }

        let errorMessage: String = if let providerError = error as? AIProviderError {
            switch providerError {
            case let .invalidConfiguration(detail):
                detail
            case let .apiError(source):
                if let nsError = source as NSError? {
                    nsError.localizedDescription
                } else {
                    "Agent CLI encountered an error"
                }
            case let .invalidResponse(detail):
                detail
            default:
                "Unexpected error: \(error)"
            }
        } else {
            error.localizedDescription
        }

        let lowerMessage = errorMessage.lowercased()
        // Don't add generic guidance if the error already contains specific guidance
        // (e.g., 404 errors already explain about settings/account access)
        let hasSpecificGuidance = lowerMessage.contains("login") ||
            lowerMessage.contains("authenticate") ||
            lowerMessage.contains("404") ||
            lowerMessage.contains("not found") ||
            lowerMessage.contains("settings")
        if !hasSpecificGuidance {
            let guidance = "\n\nEnsure you are logged into the agent CLI and have not hit rate limits."
            return errorMessage + guidance
        }

        return errorMessage
    }

    /// Formats tool arguments JSON into a compact, readable summary for display.
    /// Shows key parameters like paths, patterns, queries in a concise format.
    func formatToolArgsSummary(_ argsJSON: String?) -> String? {
        guard let json = argsJSON,
              let data = json.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

        var parts: [String] = []

        // Handle line ranges for read_file (show as "file.swift:10-50")
        if let path = args["path"] as? String {
            var pathPart = (path as NSString).lastPathComponent
            if let startLine = args["start_line"] as? Int {
                if let limit = args["limit"] as? Int, limit > 0 {
                    let (endLine, overflow) = startLine.addingReportingOverflow(limit - 1)
                    pathPart += overflow ? ":\(startLine)" : ":\(startLine)-\(endLine)"
                } else {
                    pathPart += ":\(startLine)"
                }
            }
            parts.append(pathPart)
        }

        // Handle new_path for file moves
        if let newPath = args["new_path"] as? String {
            parts.append("→ " + (newPath as NSString).lastPathComponent)
        }

        // Primary operation/action keys
        let opKeys = ["op", "action", "mode", "response_type", "type", "scope"]
        for key in opKeys {
            if let value = args[key] as? String, !value.isEmpty {
                parts.append(value)
                break // Only show one operation type
            }
        }

        // Content/target keys (if no path already added)
        if !args.keys.contains("path") {
            let contentKeys = ["pattern", "paths", "query", "compare", "command", "workspace", "chat_name", "chat_id"]
            for key in contentKeys {
                if let value = args[key] {
                    let formatted = formatArgValue(value)
                    if !formatted.isEmpty {
                        parts.append(formatted)
                        break // Only show one content value
                    }
                }
            }
        }

        // Special case: show "rewrite" indicator for full file rewrites
        if args["rewrite"] != nil {
            parts.append("rewrite")
        }

        // Special case: show search preview for apply_edits
        if let search = args["search"] as? String, !search.isEmpty {
            let preview = search.count > 25 ? String(search.prefix(22)) + "..." : search
            let singleLine = preview.replacingOccurrences(of: "\n", with: "↵")
            parts.append("\"\(singleLine)\"")
        }

        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Formats a single argument value for display.
    func formatArgValue(_ value: Any) -> String {
        switch value {
        case let str as String:
            // Truncate long strings and show just the filename for paths
            if str.contains("/") {
                return (str as NSString).lastPathComponent
            }
            return str.count > 40 ? String(str.prefix(37)) + "..." : str
        case let arr as [Any]:
            if let first = arr.first {
                let formatted = formatArgValue(first)
                return arr.count > 1 ? "\(formatted) +\(arr.count - 1)" : formatted
            }
            return ""
        case let num as NSNumber:
            return num.stringValue
        default:
            return ""
        }
    }

    struct AgentLogMapping {
        let entry: AgentLogEntry
        let dedupeKey: String?
    }

    func mapStreamResultToLogEntry(_ result: AIStreamResult) -> AgentLogMapping? {
        let entryType: AgentLogEntryType
        let message: String
        let dedupeKey: String?

        switch result.type {
        case "content", "final_content":
            return nil // Assistant output is aggregated by TabSession.
        case "event":
            let eventMessage = result.text ?? ""
            guard shouldDisplayCompactStatusMessage(eventMessage) else { return nil }
            entryType = .tool
            message = eventMessage
            dedupeKey = nil
        case "tool_call":
            entryType = .tool
            let toolName = result.toolName ?? "tool"
            if let argsSummary = formatToolArgsSummary(result.toolArgsJSON) {
                message = "\(toolName): \(argsSummary)"
            } else {
                message = toolName
            }
            dedupeKey = toolDedupeKey(for: result)
        case "tool_result":
            return nil // Skip tool results to avoid duplicate entries
        case "error":
            entryType = .error
            message = result.text ?? "Agent reported an error."
            dedupeKey = nil
        case "system":
            entryType = .system
            message = result.text ?? ""
            dedupeKey = nil
        case "status":
            let statusMessage = result.text ?? result.reasoning ?? ""
            guard shouldDisplayCompactStatusMessage(statusMessage) else { return nil }
            entryType = .system
            message = statusMessage
            dedupeKey = "status:\(normalizedLogKeyComponent(statusMessage))"
        case "message_stop":
            entryType = .system
            if let prompt = result.promptTokens, let completion = result.completionTokens {
                message = "Tokens used: \(prompt) input, \(completion) output"
            } else {
                message = "Agent completed"
            }
            dedupeKey = "message-stop"
        default:
            let fallbackMessage = result.text ?? result.reasoning ?? "Unknown event"
            guard shouldDisplayCompactStatusMessage(fallbackMessage) else { return nil }
            entryType = .system
            message = fallbackMessage
            dedupeKey = "status:\(result.type):\(normalizedLogKeyComponent(fallbackMessage))"
        }

        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMessage.isEmpty else { return nil }
        return AgentLogMapping(
            entry: AgentLogEntry(timestamp: Date(), type: entryType, message: trimmedMessage),
            dedupeKey: dedupeKey
        )
    }

    func toolDedupeKey(for result: AIStreamResult) -> String? {
        guard let invocationID = result.toolInvocationID else {
            return nil
        }
        return "tool:\(invocationID.uuidString)"
    }

    func normalizedLogKeyComponent(_ value: String, limit: Int = 240) -> String {
        let normalized = value
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        if normalized.count <= limit {
            return normalized
        }
        return String(normalized.prefix(limit))
    }

    func shouldDisplayCompactStatusMessage(_ rawMessage: String) -> Bool {
        let message = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, message.count <= 120 else { return false }
        return !looksLikePathOrCodeStatus(message)
    }

    func looksLikePathOrCodeStatus(_ message: String) -> Bool {
        let lower = message.lowercased()
        let genericNoise = ["tool", "tools", "other", "resource", "resources", "content", "chunk"]
        if genericNoise.contains(lower) {
            return true
        }

        if lower.hasPrefix("@@") || lower.hasPrefix("diff --") || lower.hasPrefix("{") || lower.hasPrefix("[") {
            return true
        }

        if lower.hasPrefix("+") || lower.hasPrefix("-") {
            return true
        }

        let codeMarkers = ["{", "}", ";", "=>", "function ", "class ", "import ", "const ", "let ", "var "]
        if codeMarkers.contains(where: { lower.contains($0) }) {
            return true
        }

        let sourceExtensions = [
            ".swift", ".ts", ".tsx", ".js", ".jsx", ".json", ".md", ".py", ".rb", ".go",
            ".rs", ".java", ".kt", ".c", ".h", ".cpp", ".hpp", ".m", ".mm", ".sh",
            ".yaml", ".yml", ".toml", ".xml", ".html", ".css"
        ]
        let tokens = message
            .split(whereSeparator: { $0.isWhitespace || ",;()[]{}<>\"'".contains($0) })
            .map { String($0).trimmingCharacters(in: .punctuationCharacters) }
        if tokens.contains(where: { token in
            let lowerToken = token.lowercased()
            return token.contains("/") ||
                token.contains("\\") ||
                sourceExtensions.contains(where: { lowerToken.hasSuffix($0) })
        }) {
            return true
        }

        return false
    }

    // MARK: - Plan Generation from Discovery

    // Returns the effective prompt text for a tab (considering overrides).
    // Used by the view to send the prompt through normal chat flow.
}
