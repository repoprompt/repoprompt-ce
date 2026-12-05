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
    // MARK: - Routing Persistence Helpers

    private func routingWindowSnapshot() async -> [MCPRoutingWindowSnapshot] {
        #if DEBUG
            if let debugRoutingWindowSnapshotOverride {
                return debugRoutingWindowSnapshotOverride
            }
        #endif
        return await MainActor.run {
            WindowStatesManager.shared.allWindows.map { window in
                let workspaceID = window.workspaceManager.activeWorkspace?.id
                return MCPRoutingWindowSnapshot(
                    workspaceID: workspaceID,
                    instanceNumber: workspaceID.flatMap { window.workspaceInstanceNumber(for: $0) },
                    windowID: window.windowID
                )
            }
        }
    }

    private func stableRoutingIdentityMatches(
        _ record: MCPRoutingState.ClientRecord,
        _ window: MCPRoutingWindowSnapshot
    ) -> Bool {
        guard let workspaceID = record.lastWorkspaceID,
              let instanceNumber = record.lastWorkspaceInstanceNumber,
              let liveWorkspaceID = window.workspaceID,
              let liveInstanceNumber = window.instanceNumber
        else {
            return false
        }
        return workspaceID == liveWorkspaceID && instanceNumber == liveInstanceNumber
    }

    private func stableRoutingWindowID(
        for record: MCPRoutingState.ClientRecord,
        in snapshot: [MCPRoutingWindowSnapshot]
    ) -> Int? {
        let candidates = snapshot.filter { stableRoutingIdentityMatches(record, $0) }
        guard candidates.count == 1 else { return nil }
        return candidates[0].windowID
    }

    private func freshPersistedRoutingRecords(
        for clientName: String,
        sessionKey: String?,
        now: Date = Date()
    ) -> [MCPRoutingState.ClientRecord] {
        guard let sessionKey else { return [] }
        let keys = matchingClientKeys(for: clientName, in: Array(routingState.records.keys))
        return keys
            .flatMap { routingState.records[$0] ?? [] }
            .filter {
                $0.sessionKey == sessionKey &&
                    now.timeIntervalSince($0.lastSeenAt) < routingRecordTTL
            }
    }

    /// Removes routing records older than routingRecordTTL, purges token-less records,
    /// and clears only stale numeric hints from otherwise useful stable affinity.
    private func pruneRoutingRecords() async {
        let now = Date()
        let windowSnapshot = await routingWindowSnapshot()
        let keys = Array(routingState.records.keys)
        var routingStateChanged = false

        for clientID in keys {
            guard let records = routingState.records[clientID] else { continue }
            var changed = false
            var filtered: [MCPRoutingState.ClientRecord] = []
            for var record in records {
                guard record.sessionKey != nil,
                      now.timeIntervalSince(record.lastSeenAt) < routingRecordTTL
                else {
                    changed = true
                    continue
                }

                if let lastWindowID = record.lastWindowID,
                   !windowSnapshot.contains(where: {
                       $0.windowID == lastWindowID && stableRoutingIdentityMatches(record, $0)
                   })
                {
                    record.lastWindowID = nil
                    changed = true
                }
                filtered.append(record)
            }

            if filtered.isEmpty {
                routingState.records.removeValue(forKey: clientID)
                lastWindowByClientSession.removeValue(forKey: clientID)
                routingStateChanged = true
                continue
            }

            if changed {
                routingState.records[clientID] = filtered
                routingStateChanged = true
            }

            // A numeric cache entry is usable only while its persisted record still
            // carries a validated numeric hint. Stable affinity with no live target
            // remains in routingState.records and is intentionally not pruned.
            let validSessionKeys = Set<String>(filtered.compactMap { record in
                guard record.lastWindowID != nil else { return nil }
                return record.sessionKey
            })
            if var sessionMap = lastWindowByClientSession[clientID] {
                let retained = sessionMap.filter { validSessionKeys.contains($0.key) }
                if retained.isEmpty {
                    lastWindowByClientSession.removeValue(forKey: clientID)
                } else if retained != sessionMap {
                    sessionMap = retained
                    lastWindowByClientSession[clientID] = sessionMap
                }
            }
        }

        if routingStateChanged {
            saveRoutingState()
        }
    }

    #if DEBUG
        func debugInstallPersistedRoutingFixtureForTesting(
            records: [MCPRoutingState.ClientRecord],
            cachedWindowIDs: [String: Int] = [:]
        ) {
            if debugPersistedRoutingFixtureBackup == nil {
                debugPersistedRoutingFixtureBackup = DebugPersistedRoutingFixtureBackup(
                    routingState: routingState,
                    lastWindowByClientSession: lastWindowByClientSession,
                    suppressRoutingStatePersistence: debugSuppressRoutingStatePersistenceForTesting,
                    routingWindowSnapshotOverride: debugRoutingWindowSnapshotOverride
                )
            }

            var recordsByClient: [String: [MCPRoutingState.ClientRecord]] = [:]
            for record in records {
                recordsByClient[record.clientID, default: []].append(record)
            }
            routingState = MCPRoutingState(records: recordsByClient)
            lastWindowByClientSession = [:]
            for record in records {
                guard let sessionKey = record.sessionKey,
                      let cachedWindowID = cachedWindowIDs[sessionKey]
                else {
                    continue
                }
                lastWindowByClientSession[record.clientID, default: [:]][sessionKey] = cachedWindowID
            }
            debugSuppressRoutingStatePersistenceForTesting = true
        }

        func debugRestorePersistedRoutingFixtureForTesting() {
            guard let backup = debugPersistedRoutingFixtureBackup else { return }
            routingState = backup.routingState
            lastWindowByClientSession = backup.lastWindowByClientSession
            debugSuppressRoutingStatePersistenceForTesting = backup.suppressRoutingStatePersistence
            debugRoutingWindowSnapshotOverride = backup.routingWindowSnapshotOverride
            debugPersistedRoutingFixtureBackup = nil
        }

        func debugSetRoutingWindowSnapshotForTesting(_ snapshot: [MCPRoutingWindowSnapshot]?) {
            debugRoutingWindowSnapshotOverride = snapshot
        }

        func debugPreferredWindowIDForTesting(clientName: String, sessionKey: String?) async -> Int? {
            await preferredWindowID(for: clientName, sessionKey: sessionKey)
        }

        func debugRoutingRecordsForTesting(clientName: String) -> [MCPRoutingState.ClientRecord] {
            routingState.records[clientName] ?? []
        }
    #endif

    /// Persists routing state to disk synchronously to avoid race conditions.
    /// Called on the actor so state is always consistent.
    func saveRoutingState() {
        #if DEBUG
            guard !debugSuppressRoutingStatePersistenceForTesting else { return }
        #endif
        MCPRoutingStateStore.save(routingState)
    }

    /// Updates the routing record for a connection after window assignment.
    /// Only persists routing/window affinity for token-backed clients; token-less clients are skipped
    /// to avoid incorrectly merging distinct client instances.
    func updateRoutingRecordForConnection(_ connectionID: UUID, clientID: String) async {
        guard let manager = connections[connectionID] else { return }

        let capability = manager.capabilityToken ?? capabilityTokenByConnection[connectionID]
        guard let sessionKey = capability else {
            connectionLog("Skipping routing persistence for token-less client: \(clientID)")
            return
        }

        let transport: MCPRoutingState.ClientRecord.Transport = manager.isFilesystemBacked ? .filesystem : .network
        let windowID = presentationWindowByConnection[connectionID]
        let runID = if let mappedRunID = runIDByConnectionID[connectionID] {
            mappedRunID
        } else {
            await runIDForConnection(connectionID)
        }
        let runPurpose = runID.flatMap { runPolicyStateByRunID[$0]?.purpose } ?? runPurposeByConnection[connectionID]
        updateLiveRunAffinity(
            clientName: clientID,
            sessionKey: sessionKey,
            runID: runID,
            windowID: windowID,
            purpose: runPurpose
        )

        let (workspaceID, instanceNumber): (UUID?, Int?) = await MainActor.run {
            guard
                let windowID,
                let win = WindowStatesManager.shared.window(withID: windowID)
            else { return (nil, nil) }
            // Pair the number with the same workspace ID; a pending assignment records nil.
            let workspaceID = win.workspaceManager.activeWorkspace?.id
            return (workspaceID, workspaceID.flatMap { win.workspaceInstanceNumber(for: $0) })
        }

        await pruneRoutingRecords()

        let storageKey = bestStorageKey(
            for: clientID,
            in: Array(Set(routingState.records.keys).union(lastWindowByClientSession.keys))
        )
        var records = routingState.records[storageKey] ?? []
        let now = Date()
        let matchedIdx = records.firstIndex(where: {
            $0.lastTransport == transport && $0.sessionKey == sessionKey
        })

        if let idx = matchedIdx {
            records[idx].lastWindowID = windowID
            records[idx].lastWorkspaceID = workspaceID
            records[idx].lastWorkspaceInstanceNumber = instanceNumber
            records[idx].lastConnectionUUID = connectionID
            records[idx].lastSeenAt = now
        } else {
            let record = MCPRoutingState.ClientRecord(
                clientID: storageKey,
                lastTransport: transport,
                sessionKey: sessionKey,
                lastWindowID: windowID,
                lastWorkspaceID: workspaceID,
                lastWorkspaceInstanceNumber: instanceNumber,
                lastConnectionUUID: connectionID,
                lastSeenAt: now
            )
            records.append(record)
        }

        routingState.records[storageKey] = records
        if let windowID {
            lastWindowByClientSession[storageKey, default: [:]][sessionKey] = windowID
        }
        saveRoutingState()
    }

    func persistedRoutingResolution(
        for clientName: String,
        sessionKey: String?
    ) async -> MCPPersistedRoutingResolution {
        guard sessionKey != nil else {
            return .none
        }

        await pruneRoutingRecords()
        let freshRecords = freshPersistedRoutingRecords(for: clientName, sessionKey: sessionKey)
        guard let record = freshRecords.sorted(by: { $0.lastSeenAt > $1.lastSeenAt }).first else {
            return .none
        }

        let windowSnapshot = await routingWindowSnapshot()
        for key in matchingClientKeys(for: clientName, in: Array(lastWindowByClientSession.keys)) {
            guard let sessionKey,
                  let cachedWindowID = lastWindowByClientSession[key]?[sessionKey],
                  let liveWindow = windowSnapshot.first(where: { $0.windowID == cachedWindowID }),
                  stableRoutingIdentityMatches(record, liveWindow)
            else {
                continue
            }
            return .resolved(windowID: cachedWindowID)
        }

        if let stableWindowID = stableRoutingWindowID(for: record, in: windowSnapshot) {
            return .resolved(windowID: stableWindowID)
        }
        return .unresolved
    }

    func persistedRoutingResolution(for connectionID: UUID) async -> MCPPersistedRoutingResolution {
        guard let clientName = clientIdentifier(forConnection: connectionID) else {
            return .none
        }
        let sessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]
        return await persistedRoutingResolution(for: clientName, sessionKey: sessionKey)
    }

    /// Returns the preferred window ID for a token-backed client session.
    /// Persisted routing is an affinity hint only; live run ownership is resolved separately
    /// from in-memory `liveRunAffinityByClientSession`.
    func preferredWindowID(for clientName: String, sessionKey: String?) async -> Int? {
        mcpRoutingInternalDebugLog("[preferredWindowID] looking up client '\(clientName)' sessionKey '\(sessionKey?.prefix(8) ?? "nil")...'")
        switch await persistedRoutingResolution(for: clientName, sessionKey: sessionKey) {
        case let .resolved(windowID):
            return windowID
        case .none:
            mcpRoutingInternalDebugLog("[preferredWindowID] no fresh records matching sessionKey - returning nil")
            return nil
        case .unresolved:
            mcpRoutingInternalDebugLog("[preferredWindowID] stable affinity has no unique matching live window - returning nil")
            return nil
        }
    }

    /// Record a tool call occurrence for value scoring and history
    func recordToolCall(for connectionID: UUID, toolName: String) {
        // Hidden coordination calls should not appear in dashboards/histories.
        let canonicalToolName = MCPIntegrationHelper.canonicalRepoPromptToolName(toolName) ?? toolName
        if canonicalToolName == "set_status" || canonicalToolName == "bind_context" {
            return
        }

        // If this connection dropped out of the active sets (e.g., after transport toggles),
        // re-associate it now that we have a live tool call.
        if let clientID = clientIdentifier(forConnection: connectionID),
           connections[connectionID] != nil
        {
            var set = activeConnectionsByClient[clientID] ?? []
            if !set.contains(connectionID) {
                set.insert(connectionID)
                activeConnectionsByClient[clientID] = set
                log.notice("Re-associated connection \(connectionID) for client \(clientID) after successful tool call")
            }
        }

        if var s = connectionStats[connectionID] {
            s.totalToolCalls += 1
            s.lastToolCallAt = Date()
            connectionStats[connectionID] = s
        } else {
            connectionStats[connectionID] = ConnectionStats(
                createdAt: Date(),
                totalToolCalls: 1,
                lastToolCallAt: Date()
            )
        }

        // Record in history for dashboard display
        let clientName = clientIdentifier(forConnection: connectionID) ?? "Unknown"
        let entry = ToolCallHistoryEntry(
            timestamp: Date(),
            toolName: toolName,
            clientName: clientName,
            connectionID: connectionID
        )
        recentToolCallHistory.insert(entry, at: 0)
        if recentToolCallHistory.count > maxToolCallHistoryCount {
            recentToolCallHistory.removeLast()
        }

        // Notify dashboard of tool call update
        emitDashboardUpdate()
    }

    /// Returns recent tool call history for dashboard display
    func getRecentToolCallHistory() -> [ToolCallHistoryEntry] {
        recentToolCallHistory
    }

    struct ConnectionCallLimiterResolution {
        let limiters: MCPConnectionCallLimiters
        let connectionIdentity: ObjectIdentifier
        let lifecycleGeneration: UInt64
    }

    func connectionCallLimiterResolution(
        for connectionID: UUID
    ) -> ConnectionCallLimiterResolution? {
        guard !connectionsBeingRemoved.contains(connectionID),
              let connection = connections[connectionID],
              let connectionLifecycleGeneration = connectionLifecycleGenerationByID[connectionID],
              isCurrentLifecycle(connectionLifecycleGeneration),
              let limiters = callLimiters[connectionID]
        else { return nil }
        return ConnectionCallLimiterResolution(
            limiters: limiters,
            connectionIdentity: ObjectIdentifier(connection as AnyObject),
            lifecycleGeneration: connectionLifecycleGeneration
        )
    }

    func isCurrentConnectionCallLimiterResolution(
        _ resolution: ConnectionCallLimiterResolution,
        connectionID: UUID
    ) -> Bool {
        guard !connectionsBeingRemoved.contains(connectionID),
              !executionWatchdogTerminalConnections.contains(connectionID),
              isCurrentLifecycle(resolution.lifecycleGeneration),
              connectionLifecycleGenerationByID[connectionID] == resolution.lifecycleGeneration,
              let connection = connections[connectionID]
        else { return false }
        return ObjectIdentifier(connection as AnyObject) == resolution.connectionIdentity
    }

    func contextBuilderDispatchRegistration(connectionID: UUID, toolName: String) -> MCPRunRoutingCleanupReceipt? {
        guard toolName == MCPWindowToolName.contextBuilder || runPurposeByConnection[connectionID] == .discoverRun,
              let receipt = ownedRunRoutingRegistration(for: connectionID), receipt.routeOwner?.identity.kind == .independent else { return nil }
        return receipt
    }

    func ownedRunRoutingRegistration(for connectionID: UUID) -> MCPRunRoutingCleanupReceipt? {
        guard let runID = runIDByConnectionID[connectionID],
              let receipt = runPolicyStateByRunID[runID]?.cleanupReceipt,
              receipt.routeOwner != nil else { return nil }
        return receipt
    }

    func toolDispatchAuthorization(
        connectionID: UUID,
        resolution: ConnectionCallLimiterResolution,
        windowIdentity: WindowToolDispatchIdentity? = nil,
        policyAdmissionToken: MCPToolPolicyAdmissionToken?
    ) -> ToolDispatchAuthorization {
        ToolDispatchAuthorization(
            connectionID: connectionID,
            connectionIdentity: resolution.connectionIdentity,
            lifecycleGeneration: resolution.lifecycleGeneration,
            windowIdentity: windowIdentity,
            policyAdmissionToken: policyAdmissionToken,
            runRoutingRegistrationID: ownedRunRoutingRegistration(for: connectionID)?.policyID
        )
    }

    func withConnectionCallPermit<T>(
        connectionID: UUID,
        lane: MCPConnectionCallLane,
        resolution: ConnectionCallLimiterResolution,
        toolName: String? = nil,
        lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
        admissionDeadline: MCPDomainAdmissionDeadline? = nil,
        _ operation: @Sendable () async -> T
    ) async throws -> T {
        #if DEBUG
            await debugAfterConnectionCallLimiterResolutionForTesting?(connectionID)
        #endif
        var attemptedLimiters = resolution.limiters
        var visitedLimiterIdentities: Set<ObjectIdentifier> = []

        while true {
            try Task.checkCancellation()
            guard isCurrentConnectionCallLimiterResolution(
                resolution,
                connectionID: connectionID
            ) else { throw CancellationError() }

            let attemptedIdentity = ObjectIdentifier(attemptedLimiters)
            guard visitedLimiterIdentities.insert(attemptedIdentity).inserted else {
                throw CancellationError()
            }

            do {
                #if DEBUG
                    let afterPermitAcquired = debugAfterConnectionCallPermitAcquiredForTesting
                #endif
                #if DEBUG
                    let ownerResource = "connection:\(connectionID.uuidString)"
                    let ownerWindowID = presentationWindowByConnection[connectionID]
                    let ownerRunID = runIDByConnectionID[connectionID]?.uuidString
                #else
                    let ownerResource: String? = nil
                    let ownerWindowID: Int? = nil
                    let ownerRunID: String? = nil
                #endif
                return try await attemptedLimiters.withPermit(
                    lane: lane,
                    toolName: toolName,
                    lifecycleCorrelation: lifecycleCorrelation,
                    ownerResource: ownerResource,
                    ownerWindowID: ownerWindowID,
                    ownerRunID: ownerRunID,
                    admissionDeadline: admissionDeadline
                ) {
                    #if DEBUG
                        await afterPermitAcquired?(connectionID)
                    #endif
                    guard await self.isCurrentConnectionCallLimiterResolution(
                        resolution,
                        connectionID: connectionID
                    ) else {
                        throw CancellationError()
                    }
                    return await operation()
                }
            } catch is MCPConnectionCallLimiters.AdmissionRejected {
                #if DEBUG
                    await debugAfterConnectionCallLimiterRejectionForTesting?(connectionID)
                #endif
                try Task.checkCancellation()
                guard isCurrentConnectionCallLimiterResolution(
                    resolution,
                    connectionID: connectionID
                ),
                    let replacementLimiters = try await attemptedLimiters.admissionRetryReplacement(
                        admissionDeadline: admissionDeadline
                    ),
                    replacementLimiters !== attemptedLimiters,
                    !Task.isCancelled,
                    isCurrentConnectionCallLimiterResolution(
                        resolution,
                        connectionID: connectionID
                    )
                else { throw CancellationError() }
                attemptedLimiters = replacementLimiters
            }
        }
    }

    func withConnectionCallPermit<T>(
        connectionID: UUID,
        lane: MCPConnectionCallLane,
        resolution: ConnectionCallLimiterResolution,
        toolName: String? = nil,
        lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
        admissionDeadline: MCPDomainAdmissionDeadline? = nil,
        admissionTimeoutResult: (@Sendable () -> T)? = nil,
        cancellationResult: @Sendable () -> T,
        _ operation: @Sendable () async -> T
    ) async -> T {
        do {
            return try await withConnectionCallPermit(
                connectionID: connectionID,
                lane: lane,
                resolution: resolution,
                toolName: toolName,
                lifecycleCorrelation: lifecycleCorrelation,
                admissionDeadline: admissionDeadline,
                operation
            )
        } catch is MCPDomainAdmissionDeadline.Expired {
            return admissionTimeoutResult?() ?? cancellationResult()
        } catch {
            return cancellationResult()
        }
    }

    func hasInFlightCalls(for connectionID: UUID) async -> Bool {
        guard let limiters = callLimiters[connectionID] else { return false }
        return await limiters.hasInFlightCalls()
    }

    func waitUntilResponseDeliveryDrained(for connectionID: UUID) async -> Bool {
        guard let connection = connections[connectionID] else { return false }
        return await connection.waitUntilResponseDeliveryDrained()
    }

    #if DEBUG
        func limiter(
            for connectionID: UUID,
            lane: MCPConnectionCallLane = .ordinary
        ) async -> AsyncLimiter? {
            guard let limiters = callLimiters[connectionID] else { return nil }
            return await limiters.limiterForTesting(lane)
        }

        func connectionLimiterDiagnosticsSnapshot(
            connectionID: UUID
        ) async -> MCPConnectionCallLimiterDebugSnapshot? {
            guard let limiters = callLimiters[connectionID] else { return nil }
            return await limiters.diagnosticsSnapshot()
        }

        func debugCloseConnectionLimiterTentativelyForTesting(
            connectionID: UUID,
            duringTentativeClose: @escaping @Sendable () async -> Void
        ) async -> Bool {
            guard let limiters = callLimiters[connectionID] else { return false }
            let didClose = await limiters.closeIfIdle(afterClosingBegan: duringTentativeClose)
            if didClose {
                await limiters.markTentativeCloseCommitted()
            }
            return didClose
        }

        func debugConnectionLimiterAdmissionRetryWaiterCountForTesting(
            connectionID: UUID
        ) async -> Int? {
            guard let limiters = callLimiters[connectionID] else { return nil }
            return await limiters.admissionRetryWaiterCountForTesting()
        }

        func connectionLimiterSnapshotForTesting(
            connectionID: UUID,
            lane: MCPConnectionCallLane = .ordinary
        ) async -> AsyncLimiter.DebugSnapshot? {
            guard let limiter = await limiter(for: connectionID, lane: lane) else { return nil }
            return await limiter.debugSnapshot()
        }

        func setConnectionLimiterStateObserverForTesting(
            connectionID: UUID,
            lane: MCPConnectionCallLane = .ordinary,
            observer: ((AsyncLimiter.DebugSnapshot) -> Void)?
        ) async -> Bool {
            guard let limiter = await limiter(for: connectionID, lane: lane) else { return false }
            await limiter.setDebugStateObserver(observer)
            return true
        }

        func withConnectionCallPermitForTesting<T>(
            connectionID: UUID,
            lane: MCPConnectionCallLane,
            toolName: String? = nil,
            lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
            _ operation: @Sendable () async -> T
        ) async throws -> T {
            if let resolution = connectionCallLimiterResolution(for: connectionID) {
                return try await withConnectionCallPermit(
                    connectionID: connectionID,
                    lane: lane,
                    resolution: resolution,
                    toolName: toolName,
                    lifecycleCorrelation: lifecycleCorrelation,
                    operation
                )
            }
            guard let limiters = callLimiters[connectionID] else { throw CancellationError() }
            await debugAfterConnectionCallLimiterResolutionForTesting?(connectionID)
            return try await limiters.withPermit(
                lane: lane,
                toolName: toolName,
                lifecycleCorrelation: lifecycleCorrelation,
                ownerResource: "connection:\(connectionID.uuidString)",
                ownerWindowID: presentationWindowByConnection[connectionID],
                ownerRunID: runIDByConnectionID[connectionID]?.uuidString,
                operation
            )
        }

        func connectionIsEvictableForTesting(_ connectionID: UUID) async -> Bool {
            await isEvictable(connectionID)
        }

        func closeConnectionCallLanesIfIdleForEvictionForTesting(_ connectionID: UUID) async -> Bool {
            guard let limiters = callLimiters[connectionID],
                  await closeConnectionCallLanesIfIdleForEviction(connectionID)
            else { return false }
            await limiters.markTentativeCloseCommitted()
            return true
        }

        func beginTentativeConnectionCallLaneCloseForTesting(_ connectionID: UUID) async -> Bool {
            await closeConnectionCallLanesIfIdleForEviction(connectionID)
        }

        func connectionCallAdmissionRetryWaiterCountForTesting(_ connectionID: UUID) async -> Int? {
            guard let limiters = callLimiters[connectionID] else { return nil }
            return await limiters.admissionRetryWaiterCountForTesting()
        }

        func closeAndRestoreConnectionCallLanesForTesting(_ connectionID: UUID) async -> Bool {
            guard let connection = connections[connectionID],
                  let clientID = clientIDByConnection[connectionID],
                  let limiters = callLimiters[connectionID]
            else { return false }
            let connectionIdentity = ObjectIdentifier(connection as AnyObject)
            guard await closeConnectionCallLanesIfIdleForEviction(
                connectionID,
                expectedConnectionIdentity: connectionIdentity,
                expectedLimiters: limiters
            ) else { return false }
            return await restoreConnectionCallLanesAfterAbortedIdleEviction(
                connectionID,
                clientID: clientID,
                connectionIdentity: connectionIdentity,
                replacing: limiters
            )
        }
    #endif

    func oldestPressureEvictionCandidate() async -> EvictionCandidate? {
        let threshold = pressureEvictIdleSeconds
        guard threshold > 0 else { return nil }
        var best: EvictionCandidate?
        for id in connections.keys {
            guard !creditedBootstrapPredecessorConnectionIDs().contains(id),
                  await isEvictable(id),
                  let candidate = await makeCandidate(for: id),
                  candidate.idleSeconds >= TimeInterval(threshold),
                  !isCreditedBootstrapPredecessor(candidate)
            else { continue }
            if best == nil || candidate.idleSeconds > best!.idleSeconds {
                best = candidate
            }
        }
        return best
    }

    /// ─────────────  Admission fairness helpers  ─────────────
    var effectiveRegisteredConnectionCount: Int {
        connections.keys.reduce(into: 0) { count, connectionID in
            if !connectionsBeingRemoved.contains(connectionID) {
                count += 1
            }
        }
    }

    func effectiveActiveConnectionIDs(for clientID: String) -> Set<UUID> {
        guard let indexedConnections = activeConnectionsByClient[clientID] else { return [] }
        return indexedConnections.filter { connectionID in
            connections[connectionID] != nil && !connectionsBeingRemoved.contains(connectionID)
        }
    }

    /// Remove client slots that are no longer backed by a live connection entry.
    func pruneDeadSlots(for clientID: String) {
        guard var set = activeConnectionsByClient[clientID] else { return }
        let live = Set(connections.keys)
        set = set.filter { live.contains($0) }
        if set.isEmpty {
            activeConnectionsByClient.removeValue(forKey: clientID)
        } else {
            activeConnectionsByClient[clientID] = set
        }
    }

    /// Connection is evictable if it has no in-flight calls and does not own an active tool.
    func isEvictable(_ id: UUID) async -> Bool {
        if connectionsBeingRemoved.contains(id) {
            return false
        }
        if let limiters = callLimiters[id], await limiters.hasInFlightCalls() {
            return false
        }
        if hasActiveToolScopes(ownedBy: id) {
            return false
        }
        return true
    }

    func isCurrentConnectionIdentity(
        _ connectionID: UUID,
        expectedIdentity: ObjectIdentifier
    ) -> Bool {
        guard let connection = connections[connectionID] else { return false }
        return ObjectIdentifier(connection as AnyObject) == expectedIdentity
    }

    func isCurrentEvictionCandidate(_ candidate: EvictionCandidate) -> Bool {
        connectionLifecycleGenerationByID[candidate.id] == candidate.lifecycleGeneration
            && isCurrentLifecycle(candidate.lifecycleGeneration)
            && isCurrentConnectionIdentity(
                candidate.id,
                expectedIdentity: candidate.connectionIdentity
            )
    }

    func isCreditedBootstrapPredecessor(_ candidate: EvictionCandidate) -> Bool {
        isCurrentEvictionCandidate(candidate)
            && creditedBootstrapPredecessorConnectionIDs().contains(candidate.id)
    }

    func closeConnectionCallLanesIfIdleForEviction(
        _ id: UUID,
        expectedConnectionIdentity: ObjectIdentifier? = nil,
        expectedLimiters: MCPConnectionCallLimiters? = nil
    ) async -> Bool {
        if let expectedConnectionIdentity,
           !isCurrentConnectionIdentity(id, expectedIdentity: expectedConnectionIdentity)
        {
            return false
        }
        guard !hasActiveToolScopes(ownedBy: id),
              let limiters = expectedLimiters ?? callLimiters[id],
              callLimiters[id] === limiters
        else { return false }
        #if DEBUG
            let didClose = await limiters.closeIfIdle { [debugDuringAdmissionEvictionCloseForTesting] in
                await debugDuringAdmissionEvictionCloseForTesting?(id)
            }
        #else
            let didClose = await limiters.closeIfIdle()
        #endif
        return didClose
    }

    func restoreConnectionCallLanesAfterAbortedIdleEviction(
        _ id: UUID,
        clientID: String,
        connectionIdentity: ObjectIdentifier,
        replacing closedLimiters: MCPConnectionCallLimiters,
        requiresClientMembership: Bool = true
    ) async -> Bool {
        guard !connectionsBeingRemoved.contains(id),
              isCurrentConnectionIdentity(id, expectedIdentity: connectionIdentity),
              callLimiters[id] === closedLimiters
        else {
            await closedLimiters.markTentativeCloseCommitted()
            return false
        }
        if requiresClientMembership {
            guard clientIDByConnection[id] == clientID,
                  activeConnectionsByClient[clientID]?.contains(id) == true
            else {
                await closedLimiters.markTentativeCloseCommitted()
                return false
            }
        }

        // closeIfIdle() admitted no owners before closing all lanes. Replacing that exact,
        // still-registered bundle is therefore a safe rollback: stale references can only
        // observe cancellation, while all subsequent calls resolve these fresh open lanes.
        let replacement = MCPConnectionCallLimiters()
        callLimiters[id] = replacement
        await closedLimiters.markTentativeCloseRestored(by: replacement)
        return true
    }

    enum PerClientAdmissionEvictionResult: Equatable {
        /// This invocation committed and completed removal of its selected victim.
        case evicted
        /// Another removal reduced this client's effective membership while this invocation awaited.
        case capacityChanged
        /// No victim was removed and effective membership did not change.
        case noProgress
    }

    enum GlobalAdmissionCapacityPredicate {
        case none
        case direct
        case bootstrap(prospectiveReplacementCredit: BootstrapReplacementCredit?)
    }

    enum GlobalAdmissionEvictionResult: Equatable {
        /// This invocation committed and completed removal of its selected victim.
        case evicted
        /// Another removal made effective capacity progress while this invocation preserved its victim.
        case capacityChanged
        /// No victim was removed and effective live capacity did not change.
        case noProgress
        /// The bootstrap listener or lifecycle generation became stale.
        case admissionContextInvalidated
    }

    struct EvictionCandidate {
        let id: UUID
        let connectionIdentity: ObjectIdentifier
        let lifecycleGeneration: UInt64
        let clientID: String
        let everCalled: Bool
        let totalCalls: Int
        let idleSeconds: TimeInterval
        let createdAt: Date
    }

    func makeCandidate(for id: UUID) async -> EvictionCandidate? {
        guard let clientID = clientIDByConnection[id],
              let mgr = connections[id],
              let candidateLifecycleGeneration = connectionLifecycleGenerationByID[id],
              isCurrentLifecycle(candidateLifecycleGeneration)
        else { return nil }
        let connectionIdentity = ObjectIdentifier(mgr as AnyObject)
        let stats = connectionStats[id]

        // If not viable, force to the front by giving infinite idle.
        let viable = await mgr.isViableForRetention()
        guard isCurrentConnectionIdentity(id, expectedIdentity: connectionIdentity),
              clientIDByConnection[id] == clientID
        else { return nil }
        if !viable {
            return EvictionCandidate(
                id: id,
                connectionIdentity: connectionIdentity,
                lifecycleGeneration: candidateLifecycleGeneration,
                clientID: clientID,
                everCalled: (stats?.totalToolCalls ?? 0) > 0,
                totalCalls: stats?.totalToolCalls ?? 0,
                idleSeconds: .infinity,
                createdAt: stats?.createdAt ?? Date.distantPast
            )
        }

        let idle = await mgr.secondsSinceLastActivity()
        guard isCurrentConnectionIdentity(id, expectedIdentity: connectionIdentity),
              clientIDByConnection[id] == clientID
        else { return nil }
        return EvictionCandidate(
            id: id,
            connectionIdentity: connectionIdentity,
            lifecycleGeneration: candidateLifecycleGeneration,
            clientID: clientID,
            everCalled: (stats?.totalToolCalls ?? 0) > 0,
            totalCalls: stats?.totalToolCalls ?? 0,
            idleSeconds: idle,
            createdAt: stats?.createdAt ?? Date.distantPast
        )
    }

    /// Sort ascending by value (least valuable first)
    func isLessValuable(_ a: EvictionCandidate, than b: EvictionCandidate) -> Bool {
        if a.everCalled != b.everCalled {
            return a.everCalled == false
        }
        if a.idleSeconds != b.idleSeconds {
            return a.idleSeconds > b.idleSeconds
        }
        if a.totalCalls != b.totalCalls {
            return a.totalCalls < b.totalCalls
        }
        return a.createdAt < b.createdAt
    }
}
