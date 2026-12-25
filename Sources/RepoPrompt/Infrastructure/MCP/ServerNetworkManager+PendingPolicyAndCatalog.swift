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
    func clearClientConnectionPolicy(
        for clientName: String,
        windowID: Int? = nil,
        runID: UUID? = nil
    ) async {
        pruneExpiredPolicies(for: clientName)
        let keys = matchingClientKeys(for: clientName, in: Array(pendingPoliciesByClient.keys))
        guard !keys.isEmpty else {
            #if DEBUG
                if let runID {
                    debugRecordRunRoutingEvent(
                        runID: runID,
                        event: "policy_cleared",
                        fields: [
                            "client_name": clientName,
                            "removed_count": "0",
                            "remaining_count": "0",
                            "reason": "no_matching_policy"
                        ]
                    )
                }
            #endif
            return
        }
        var removedCount = 0
        var remainingCount = 0
        for key in keys {
            guard var queue = pendingPoliciesByClient[key] else { continue }
            let beforeCount = queue.count
            queue.removeAll { policy in
                guard policy.cleanupReceipt?.routeOwner == nil else { return false }
                if let runID, policy.runID != runID { return false }
                if let windowID, policy.windowID != windowID { return false }
                return true
            }
            removedCount += beforeCount - queue.count
            remainingCount += queue.count
            if queue.isEmpty {
                pendingPoliciesByClient.removeValue(forKey: key)
            } else {
                pendingPoliciesByClient[key] = queue
            }
        }
        mcpPolicyLog(
            "cleared policy client=\(clientName) window=\(windowID.map(String.init) ?? "all") runID=\(runID?.uuidString ?? "all") removed=\(removedCount) remaining=\(remainingCount)"
        )
        #if DEBUG
            if let runID {
                debugRecordRunRoutingEvent(
                    runID: runID,
                    event: "policy_cleared",
                    fields: [
                        "client_name": clientName,
                        "window_id": windowID.map(String.init) ?? "all",
                        "removed_count": String(removedCount),
                        "remaining_count": String(remainingCount)
                    ]
                )
            }
        #endif
    }

    /// Revokes a run-scoped pending policy and invalidates any reserved/in-flight application
    /// before removing live routing state. This is the terminal cleanup counterpart to
    /// PID-owned early gate release.
    func revokeClientConnectionPolicy(
        for clientName: String,
        windowID: Int,
        runID: UUID
    ) async {
        guard runPolicyStateByRunID[runID]?.cleanupReceipt?.routeOwner == nil else { return }
        // Any application already past reservation must fail its next ownership check.
        pendingPolicyApplicationIDByRunID.removeValue(forKey: runID)
        await clearClientConnectionPolicy(
            for: clientName,
            windowID: windowID,
            runID: runID
        )
        await cleanupRunRoutingState(for: runID, windowID: windowID)
        #if DEBUG
            debugRecordRunRoutingEvent(
                runID: runID,
                event: "policy_revoked",
                fields: [
                    "client_name": clientName,
                    "window_id": String(windowID)
                ]
            )
        #endif
    }

    func setRestrictedTools(for connectionID: UUID, tools: Set<String>) async {
        let sanitized = Self.sanitizedRoutingRestrictedTools(tools)
        setConnectionRestrictedTools(sanitized, for: connectionID)
        if connections[connectionID] != nil {
            await notifyToolListChanged(connectionID: connectionID)
        }
    }

    func addRestrictedTools(for connectionID: UUID, names: [String]) async {
        let sanitized = Self.sanitizedRoutingRestrictedTools(Set(names))
        guard !sanitized.isEmpty else { return }
        var existing = restrictedToolsByConnection[connectionID] ?? []
        existing.formUnion(sanitized)
        setConnectionRestrictedTools(existing, for: connectionID)
        if connections[connectionID] != nil {
            await notifyToolListChanged(connectionID: connectionID)
        }
    }

    func clearRestrictedTools(for connectionID: UUID) async {
        let hadRestrictions = restrictedToolsByConnection[connectionID] != nil
        setConnectionRestrictedTools(nil, for: connectionID)
        if hadRestrictions, connections[connectionID] != nil {
            await notifyToolListChanged(connectionID: connectionID)
        }
    }

    func notifyToolListChanged(connectionID: UUID, force: Bool = false) async {
        guard let incarnation = runCatalogSocketIncarnation(for: connectionID) else { return }
        await withCheckedContinuation { completion in
            enqueueToolListChangedNotification(for: incarnation, force: force, completion: completion)
        }
    }

    /// Sends a progress notification to a specific connection.
    /// Used during long-running tool calls to prevent agent timeouts.
    func sendProgress(
        for connectionID: UUID,
        tool: String,
        kind: RepoPromptProgressKind,
        stage: String,
        message: String
    ) async {
        let standardProgressState = Self.currentConnectionID == connectionID
            ? Self.currentProgressState
            : nil
        let supportsRepoPromptControl = supportsControlNotifications(connectionID: connectionID)
        guard standardProgressState != nil || supportsRepoPromptControl else { return }
        #if DEBUG
            let clientName = clientIdentifier(forConnection: connectionID) ?? "unknown"
            connectionLog("progress client=\(clientName) connection=\(connectionID) tool=\(tool) kind=\(kind.rawValue) stage=\(stage) message=\(message)")
        #endif
        guard let mgr = connections[connectionID] else { return }
        if let standardProgressState {
            await domainHost.sendRequestProgress(
                standardProgressState,
                through: mgr,
                message: "\(tool) [\(stage)]: \(message)"
            )
        } else if supportsRepoPromptControl {
            await mgr.sendProgress(tool: tool, kind: kind, stage: stage, message: message)
        }
    }

    /// Returns true when the current request can observe either standard MCP
    /// progress or the RepoPrompt CLI compatibility notification.
    func supportsProgressNotifications(connectionID: UUID) -> Bool {
        if Self.currentConnectionID == connectionID, Self.currentProgressState != nil {
            return true
        }
        return supportsControlNotifications(connectionID: connectionID)
    }

    /// RepoPrompt control notifications are only supported by the bundled CLI.
    func supportsControlNotifications(connectionID: UUID) -> Bool {
        guard let clientName = clientIdentifier(forConnection: connectionID) else { return false }
        return clientName.hasPrefix(Self.repoCLIPrefix)
    }

    func pruneExpiredPolicies(for clientName: String) {
        let keys = matchingClientKeys(for: clientName, in: Array(pendingPoliciesByClient.keys))
        let now = Date()
        for key in keys {
            guard var queue = pendingPoliciesByClient[key], !queue.isEmpty else { continue }
            queue.removeAll {
                !$0.prunesOnlyAfterSettlement && now.timeIntervalSince($0.createdAt) > $0.ttl
                    || !MCPWatchdogReplacementAdmission.isCurrent($0, in: self)
            }
            if queue.isEmpty {
                pendingPoliciesByClient.removeValue(forKey: key)
            } else {
                pendingPoliciesByClient[key] = queue
            }
        }
    }

    @discardableResult
    func hydratePersistedAgentModePolicyForConnectionIfNeeded(
        connectionID: UUID,
        reason: String,
        deferRelist: Bool = false
    ) async -> Bool {
        guard let incarnation = runCatalogSocketIncarnation(for: connectionID) else { return false }
        let existingRestricted = restrictedToolsByConnection[connectionID] ?? []
        let existingAdditional = additionalToolsByConnection[connectionID] ?? []
        let existingPurpose = runPurposeByConnection[connectionID] ?? .unknown
        if !existingRestricted.isEmpty || !existingAdditional.isEmpty || existingPurpose != .unknown {
            return false
        }

        #if DEBUG
            incrementDebugCatalogHydrationWorkCount()
        #endif
        guard let clientName = clientIdentifier(forConnection: connectionID) else { return false }
        let sessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]
        if let liveAffinity = preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey) {
            guard shouldAllowPersistedAgentModeRestore(clientName: clientName, purpose: liveAffinity.purpose) else {
                return false
            }
            setConnectionWindowMapping(connectionID, windowID: liveAffinity.windowID)
            let restored = await mapConnectionToRunID(
                connectionID,
                runID: liveAffinity.runID,
                windowID: liveAffinity.windowID
            )
            if restored {
                guard runCatalogSocketIsCurrent(incarnation), runIDByConnectionID[connectionID] == liveAffinity.runID else { return false }
                await updateRoutingRecordForConnection(connectionID, clientID: clientName)
                guard runCatalogSocketIsCurrent(incarnation), runIDByConnectionID[connectionID] == liveAffinity.runID else { return false }
                if !deferRelist { await notifyToolListChanged(connectionID: connectionID) }
                mcpPolicyLog(
                    "hydrated live run affinity reason=\(reason) client=\(clientName) connection=\(connectionID) window=\(liveAffinity.windowID) runID=\(liveAffinity.runID.uuidString)"
                )
            }
            return restored
        }

        if let preferredWindowID = await preferredWindowID(for: clientName, sessionKey: sessionKey),
           runCatalogSocketIsCurrent(incarnation),
           await setAutomaticConnectionWindowMapping(connectionID, windowID: preferredWindowID),
           runCatalogSocketIsCurrent(incarnation)
        {
            await updateRoutingRecordForConnection(connectionID, clientID: clientName)
        }
        return false
    }

    private func applyLiveRunAffinity(
        _ liveAffinity: LiveRunAffinity,
        clientName: String,
        connectionID: UUID,
        reason: String
    ) async {
        connectionLog("Applying live run affinity (\(reason)): client \(clientName) → window \(liveAffinity.windowID) runID=\(liveAffinity.runID)")
        setConnectionWindowMapping(connectionID, windowID: liveAffinity.windowID)
        let mapped = await mapConnectionToRunID(
            connectionID,
            runID: liveAffinity.runID,
            windowID: liveAffinity.windowID
        )
        if !mapped {
            await applyRunPolicyStateIfAvailable(runID: liveAffinity.runID, connectionID: connectionID)
        }
        await updateRoutingRecordForConnection(connectionID, clientID: clientName)
        await notifyToolListChanged(connectionID: connectionID)
    }

    private func applyRoutingFallback(
        clientName: String,
        connectionID: UUID,
        clientPid: Int? = nil,
        pendingPolicyWasReserved: Bool = false
    ) async {
        if pendingPolicyWasReserved {
            mcpPolicyLog("pending policy reserved for different pid client=\(clientName) connection=\(connectionID)")
        } else {
            mcpRoutingLog("No pending policy for client=\(clientName) connectionID=\(connectionID)")
            mcpPolicyLog("no pending policy client=\(clientName) connection=\(connectionID)")
        }

        let sessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]
        if let liveAffinity = preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey) {
            await applyLiveRunAffinity(liveAffinity, clientName: clientName, connectionID: connectionID, reason: "session-token")
            return
        }

        if let liveAffinity = preferredExpectedPIDRunAffinity(for: clientName, clientPid: clientPid) {
            connectionLog(
                "Expected-PID fallback matched established run \(liveAffinity.runID); refusing implicit run mapping without a pending per-connection policy"
            )
            return
        }

        if let preferredWindowID = await preferredWindowID(for: clientName, sessionKey: sessionKey),
           await setAutomaticConnectionWindowMapping(connectionID, windowID: preferredWindowID)
        {
            connectionLog("Applying persisted routing affinity: client \(clientName) → window \(preferredWindowID)")
            await updateRoutingRecordForConnection(connectionID, clientID: clientName)
            await notifyToolListChanged(connectionID: connectionID)
        }
    }

    func isCurrentTicket(_ ticket: String, receipt: MCPRunRoutingCleanupReceipt?) -> Bool {
        guard let receipt, receipt.runBindingTicket == ticket, ownsRunRegistration(receipt) else { return false }
        return runRoutingAuthorityGenerationByRunID[receipt.runID] == receipt.routingAuthorityGeneration
            && revocationFenceGenerationByRunID[receipt.runID] != receipt.routingAuthorityGeneration
    }

    func pendingPolicyEntry(
        matchingRunBindingTicket ticket: String, for clientName: String, peerPID: Int?
    ) -> (key: String, index: Int, policy: ClientConnectionPolicy)? {
        oldestPendingPolicyEntry(for: clientName) { policy in
            policy.runBindingTicket == ticket && self.isCurrentTicket(ticket, receipt: policy.cleanupReceipt)
                && MCPWatchdogReplacementAdmission.acceptsPeer(policy, client: clientName, observedPID: peerPID, in: self)
        }
    }

    /// A consumed ticket is never a second admission. Only the same kernel-observed helper
    /// with its original live token may reconnect, using the current restrictions for that
    /// exact registration. Run the full route transaction again, without requeueing a ticket.
    func ticketReconnectPolicy(
        for clientName: String, connectionID: UUID, ticket: String
    ) -> ClientConnectionPolicy? {
        guard let sessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID],
              connectionIDBySessionToken[sessionKey] == connectionID
        else { return nil }
        return ticketReconnectPolicy(
            for: clientName, sessionKey: sessionKey,
            observedHelperPID: bootstrapObservedPeerPIDByConnectionID[connectionID], ticket: ticket
        )
    }

    func ticketReconnectPolicy(
        for clientName: String, sessionKey: String, observedHelperPID: Int?, ticket: String
    ) -> ClientConnectionPolicy? {
        guard let affinity = preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey),
              let owner = affinity.ticketOwner,
              observedHelperPID == owner.helperPID,
              admittedPolicyRunIDs.contains(affinity.runID),
              let state = runPolicyStateByRunID[affinity.runID],
              let receipt = state.cleanupReceipt, receipt.policyID == owner.policyID,
              isCurrentTicket(ticket, receipt: receipt)
        else { return nil }
        return receipt.reconnectPolicy(state: state, oneShot: false, reason: "live helper reconnect", createdAt: state.updatedAt, ttl: 0)
    }

    private func expectedDiscoverRunID(
        forClientName clientName: String,
        clientPid: Int?
    ) -> UUID? {
        guard let clientPid else { return nil }
        for (runID, state) in runPolicyStateByRunID where state.purpose == .discoverRun {
            let expectedPIDs = expectedAgentPIDs(for: clientName, runID: runID)
            if !expectedPIDs.isEmpty, isAncestor(expectedPIDs: expectedPIDs, ofPid: pid_t(clientPid)) {
                return runID
            }
        }
        return nil
    }

    func canConsumePendingPolicy(
        _ policy: ClientConnectionPolicy,
        clientName: String,
        clientPid: Int?
    ) -> Bool {
        guard policy.requiresExpectedAgentPID else { return true }
        guard let clientPid else { return false }
        return isExpectedAgentDescendant(clientName: clientName, clientPid: clientPid, runID: policy.runID) == true
    }

    private func oldestReservedPendingPolicyEntry(
        for clientName: String
    ) -> (key: String, index: Int, policy: ClientConnectionPolicy)? {
        oldestPendingPolicyEntry(for: clientName) { $0.reservationConnectionID != nil && !$0.isWatchdogReplacement }
    }

    private func reserveOneShotPendingPolicy(
        _ matchedQueueEntry: (key: String, index: Int, policy: ClientConnectionPolicy),
        for connectionID: UUID
    ) -> ClientConnectionPolicy? {
        guard matchedQueueEntry.policy.oneShot,
              var queue = pendingPoliciesByClient[matchedQueueEntry.key],
              queue.indices.contains(matchedQueueEntry.index),
              queue[matchedQueueEntry.index].id == matchedQueueEntry.policy.id,
              queue[matchedQueueEntry.index].reservationConnectionID == nil
        else {
            return nil
        }
        queue[matchedQueueEntry.index].reservationConnectionID = connectionID
        let policy = queue[matchedQueueEntry.index]
        pendingPoliciesByClient[matchedQueueEntry.key] = queue
        return policy
    }

    private func consumeOneShotPendingPolicy(
        id: UUID,
        key: String,
        connectionID: UUID
    ) -> Bool {
        guard var queue = pendingPoliciesByClient[key],
              let index = queue.firstIndex(where: {
                  $0.id == id && $0.reservationConnectionID == connectionID
              })
        else {
            return false
        }
        queue.remove(at: index)
        if queue.isEmpty {
            pendingPoliciesByClient.removeValue(forKey: key)
        } else {
            pendingPoliciesByClient[key] = queue
        }
        return true
    }

    private func rollbackOneShotPendingPolicyReservation(
        id: UUID,
        key: String,
        connectionID: UUID
    ) -> Bool {
        guard var queue = pendingPoliciesByClient[key],
              let index = queue.firstIndex(where: {
                  $0.id == id && $0.reservationConnectionID == connectionID
              })
        else {
            return false
        }
        queue[index].reservationConnectionID = nil
        pendingPoliciesByClient[key] = queue
        return true
    }

    private func logReservedPendingPolicy(
        _ policy: ClientConnectionPolicy,
        clientName: String,
        connectionID: UUID,
        clientPid: Int?,
        bootstrapClientName: String?
    ) {
        mcpPolicyLog(
            "reserved pid-gated policy client=\(clientName) bootstrapClient=\(bootstrapClientName ?? "nil") connection=\(connectionID) clientPid=\(clientPid.map(String.init) ?? "nil") runID=\(policy.runID?.uuidString ?? "nil")"
        )
    }

    func applyPendingPolicyIfAvailable(
        clientName: String,
        connectionID: UUID,
        clientPid: Int? = nil,
        bootstrapClientName: String? = nil,
        pidGateTimeout: TimeInterval = 2.0,
        requireRunRouting: Bool = true,
        expectedLifecycleGeneration: UInt64? = nil,
        deferredPolicyID: UUID? = nil,
        onDeferredReservation: (@Sendable () async -> Void)? = nil
    ) async -> PendingPolicyApplicationOutcome {
        /// Recheck after each actor hop because a provider can exit without changing the run's routing generation.
        func registrationIsCurrent(_ policy: ClientConnectionPolicy) -> Bool {
            deferredRegistrationIsCurrent(policy, client: clientName)
                && MCPWatchdogReplacementAdmission.acceptsPeer(
                    policy, client: clientName, observedPID: bootstrapObservedPeerPIDByConnectionID[connectionID], in: self
                )
        }
        func canSelect(_ policy: ClientConnectionPolicy) -> Bool {
            if policy.isWatchdogReplacement { return registrationIsCurrent(policy) }
            return canConsumePendingPolicy(policy, clientName: clientName, clientPid: clientPid)
        }
        // Only an internal re-arm can retain an already verified socket. The old
        // bootstrap ticket belongs to the completed turn, never to its successor.
        let connectionRunBindingTicket = deferredPolicyID == nil ? bootstrapRunBindingTicketByConnectionID[connectionID] : nil
        let initialSessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]
        let initialRunID = runIDByConnectionID[connectionID]
            ?? preferredLiveRunAffinity(for: clientName, sessionKey: initialSessionKey)?.runID
        let matchedQueueEntry: (key: String, index: Int, policy: ClientConnectionPolicy)?
        var reconnectPolicy: ClientConnectionPolicy?
        let liveAffinity: LiveRunAffinity?
        if let deferredPolicyID {
            let boundRunID = await runIDForConnection(connectionID)
            let sessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]
            liveAffinity = preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey)
            guard boundRunID == nil, runIDByConnectionID[connectionID] == nil,
                  let entry = oldestPendingPolicyEntry(for: clientName, where: { $0.id == deferredPolicyID }),
                  entry.policy.reservationConnectionID == nil,
                  let transport = entry.policy.deferredTransport, transport.socket.connectionID == connectionID,
                  entry.policy.runID == transport.route.runID,
                  liveAffinity == nil || liveAffinity?.runID == transport.route.runID,
                  deferredRegistrationIsCurrent(entry.policy, client: clientName),
                  canConsumePendingPolicy(entry.policy, clientName: clientName, clientPid: clientPid),
                  pendingPolicyApplicationIDByConnectionID[connectionID] == nil,
                  !admittedPolicyRunIDs.contains(transport.route.runID), pendingPolicyApplicationIDByRunID[transport.route.runID] == nil
            else { return .rejected(runID: nil, reason: "stale_connection") }
            matchedQueueEntry = entry
        } else if let connectionRunBindingTicket {
            // Deterministic v3 ticket binding: match the exact one-time policy ticket without
            // PID-table polling, and fail closed if the ticket is unknown, reserved, or stale.
            let boundRunID = await runIDForConnection(connectionID)
            let sessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]
            liveAffinity = preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey)
            if let boundRunID, let liveAffinity, boundRunID != liveAffinity.runID {
                return .rejected(runID: boundRunID, reason: "session_token_bound_to_other_run")
            }
            matchedQueueEntry = pendingPolicyEntry(
                matchingRunBindingTicket: connectionRunBindingTicket, for: clientName, peerPID: bootstrapObservedPeerPIDByConnectionID[connectionID]
            )
            if matchedQueueEntry == nil {
                reconnectPolicy = ticketReconnectPolicy(for: clientName, connectionID: connectionID, ticket: connectionRunBindingTicket)
            }
            guard let selected = matchedQueueEntry?.policy ?? reconnectPolicy else {
                return .rejected(runID: nil, reason: "invalid_run_binding_ticket")
            }
            guard selected.reservationConnectionID == nil, selected.deferredTransport == nil else {
                return .rejected(runID: selected.runID, reason: "policy_reserved")
            }
            if let exactRunID = boundRunID ?? liveAffinity?.runID, selected.runID != exactRunID {
                return .rejected(runID: selected.runID, reason: "session_token_bound_to_other_run")
            }
        } else {
            if let reservedEntry = oldestPendingPolicyEntry(for: clientName, where: {
                $0.reservationConnectionID != nil
                    && (initialRunID == nil || $0.runID == initialRunID)
                    && canSelect($0)
            }) {
                mcpPolicyLog(
                    "pending policy route installation already reserved client=\(clientName) connection=\(connectionID) reservedConnection=\(reservedEntry.policy.reservationConnectionID?.uuidString ?? "nil") runID=\(reservedEntry.policy.runID?.uuidString ?? "nil")"
                )
                return .rejected(runID: reservedEntry.policy.runID, reason: "policy_reserved")
            }

            if let reservedEntry = oldestPendingPolicyEntry(for: clientName, where: {
                $0.reservationConnectionID == nil && $0.requiresExpectedAgentPID && !$0.isWatchdogReplacement
            }),
                oldestPIDGatedPendingPolicyEntry(for: clientName, matching: clientPid ?? -1) == nil
            {
                let runID = reservedEntry.policy.runID
                let ancestorDescription = clientPid.map { pidAncestorChainDescription(from: pid_t($0)) } ?? "nil"
                let expectedDescription = expectedAgentPIDs(for: clientName, runID: runID)
                    .map(String.init)
                    .sorted()
                    .joined(separator: ",")
                mcpPolicyLog(
                    "holding pid-gated policy consumption client=\(clientName) bootstrapClient=\(bootstrapClientName ?? "nil") connection=\(connectionID) clientPid=\(clientPid.map(String.init) ?? "nil") ancestorChain=[\(ancestorDescription)] expectedAgentPIDs=[\(expectedDescription)] runID=\(runID?.uuidString ?? "nil") timeout=\(pidGateTimeout)s"
                )
                #if DEBUG
                    if let runID {
                        debugRecordRunRoutingEvent(
                            runID: runID,
                            event: "pid_gate_wait_started",
                            connectionID: connectionID,
                            fields: [
                                "client_name": clientName,
                                "bootstrap_client_name": bootstrapClientName ?? "nil",
                                "helper_peer_pid": clientPid.map(String.init) ?? "nil",
                                "ancestor_chain": ancestorDescription,
                                "expected_pids": expectedDescription,
                                "pending_policy_key": reservedEntry.key,
                                "timeout_ms": String(Int((pidGateTimeout * 1000).rounded()))
                            ]
                        )
                    }
                #endif

                let deadline = Date().addingTimeInterval(pidGateTimeout)
                while oldestPIDGatedPendingPolicyEntry(for: clientName, matching: clientPid ?? -1) == nil {
                    if Task.isCancelled {
                        #if DEBUG
                            if let runID {
                                debugRecordRunRoutingEvent(
                                    runID: runID,
                                    event: "pid_gate_wait_rejected",
                                    connectionID: connectionID,
                                    fields: ["reason": "cancelled"]
                                )
                            }
                        #endif
                        return .rejected(runID: runID, reason: "cancelled")
                    }
                    guard hasPIDGatedPendingPolicy(for: clientName) else {
                        #if DEBUG
                            if let runID {
                                debugRecordRunRoutingEvent(
                                    runID: runID,
                                    event: "pid_gate_wait_rejected",
                                    connectionID: connectionID,
                                    fields: ["reason": "policy_removed"]
                                )
                            }
                        #endif
                        return .rejected(runID: runID, reason: "policy_removed")
                    }
                    guard Date() < deadline else {
                        logReservedPendingPolicy(
                            reservedEntry.policy,
                            clientName: clientName,
                            connectionID: connectionID,
                            clientPid: clientPid,
                            bootstrapClientName: bootstrapClientName
                        )
                        #if DEBUG
                            if let runID {
                                debugRecordRunRoutingEvent(
                                    runID: runID,
                                    event: "pid_gate_wait_rejected",
                                    connectionID: connectionID,
                                    fields: [
                                        "reason": "ownership_timeout",
                                        "helper_peer_pid": clientPid.map(String.init) ?? "nil",
                                        "ancestor_chain": ancestorDescription,
                                        "expected_pids": expectedAgentPIDs(for: clientName, runID: runID)
                                            .map(String.init)
                                            .sorted()
                                            .joined(separator: ",")
                                    ]
                                )
                            }
                        #endif
                        return .rejected(runID: runID, reason: "ownership_timeout")
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                #if DEBUG
                    if let matchedEntry = oldestPIDGatedPendingPolicyEntry(for: clientName, matching: clientPid ?? -1),
                       let matchedRunID = matchedEntry.policy.runID
                    {
                        debugRecordRunRoutingEvent(
                            runID: matchedRunID,
                            event: "pid_gate_wait_completed",
                            connectionID: connectionID,
                            fields: [
                                "helper_peer_pid": clientPid.map(String.init) ?? "nil",
                                "expected_pids": expectedAgentPIDs(for: clientName, runID: matchedRunID)
                                    .map(String.init)
                                    .sorted()
                                    .joined(separator: ","),
                                "pending_policy_key": matchedEntry.key
                            ]
                        )
                    }
                #endif
            }

            // A PID proves ancestry, not which run a shared provider process is serving.
            // Prefer the exact connection/token binding before selecting a pending policy;
            // never assign an unbound peer to an arbitrary run by FIFO.
            let boundRunID = await runIDForConnection(connectionID)
            let sessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]
            liveAffinity = preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey)
            if let boundRunID, let liveAffinity, boundRunID != liveAffinity.runID {
                return .rejected(runID: boundRunID, reason: "session_token_bound_to_other_run")
            }
            let exactRunID = boundRunID ?? liveAffinity?.runID
            let hasPIDGatedPolicy = hasPIDGatedPendingPolicy(for: clientName)
            let eligible: (ClientConnectionPolicy) -> Bool = { policy in
                policy.reservationConnectionID == nil
                    && (!hasPIDGatedPolicy || policy.requiresExpectedAgentPID)
                    && canSelect(policy)
                    && (exactRunID == nil || policy.runID == exactRunID)
            }
            if exactRunID == nil,
               let first = oldestPendingPolicyEntry(for: clientName, where: eligible),
               first.policy.purpose == .agentModeRun, let firstRunID = first.policy.runID,
               oldestPendingPolicyEntry(for: clientName, where: {
                   eligible($0) && $0.runID != nil && $0.runID != firstRunID
               }) != nil || admittedPolicyRunIDs.contains(where: { otherRunID in
                   otherRunID != firstRunID
                       && runPolicyStateByRunID[otherRunID]?.purpose == .agentModeRun
                       && clientPid.map {
                           isExpectedAgentDescendant(clientName: clientName, clientPid: $0, runID: otherRunID) == true
                       } == true
               })
            {
                return .rejected(runID: nil, reason: "ambiguous_run_policy")
            }
            guard let resolvedEntry = oldestPendingPolicyEntry(for: clientName, where: eligible) else {
                if liveAffinity != nil {
                    await applyRoutingFallback(clientName: clientName, connectionID: connectionID, clientPid: clientPid)
                    return .fallback
                }
                #if DEBUG
                    debugPolicyDiagnostic("pendingPolicyMiss", connectionID: connectionID, extra: [
                        "clientName": clientName,
                        "clientPid": clientPid.map(String.init) ?? "nil",
                        "bootstrapClientName": bootstrapClientName ?? "nil",
                        "reason": oldestPendingPolicyEntry(for: clientName) == nil ? "no_pending_policy" : "pending_policy_not_consumable"
                    ])
                #endif
                if let reservedEntry = oldestReservedPendingPolicyEntry(for: clientName) {
                    return .rejected(runID: reservedEntry.policy.runID, reason: "policy_reserved")
                }
                if let reservedEntry = oldestPendingPolicyEntry(for: clientName, where: { !$0.isWatchdogReplacement }) {
                    logReservedPendingPolicy(
                        reservedEntry.policy,
                        clientName: clientName,
                        connectionID: connectionID,
                        clientPid: clientPid,
                        bootstrapClientName: bootstrapClientName
                    )
                    return .rejected(runID: reservedEntry.policy.runID, reason: "not_consumable")
                }
                // Never silently misroute an unrouted Context Builder discovery child to a random
                // persisted window via `.fallback`; fail closed so discovery retries or reports clearly.
                if let discoverRunID = expectedDiscoverRunID(forClientName: clientName, clientPid: clientPid) {
                    mcpPolicyLog(
                        "rejected unrouted discovery child without pending policy client=\(clientName) connection=\(connectionID) runID=\(discoverRunID.uuidString)"
                    )
                    return .rejected(runID: discoverRunID, reason: "unrouted_discovery_child")
                }
                await applyRoutingFallback(clientName: clientName, connectionID: connectionID, clientPid: clientPid)
                return .fallback
            }
            guard resolvedEntry.policy.deferredTransport == nil else {
                return .rejected(runID: nil, reason: "policy_reserved")
            }
            matchedQueueEntry = resolvedEntry
        }
        let matchedKey = matchedQueueEntry?.key ?? Self.clientStorageKey(clientName)
        var queue = pendingPoliciesByClient[matchedKey] ?? []
        let policy: ClientConnectionPolicy
        let remainingAfterPop: Int
        let remainingAfterRequeue: Int
        if let reconnectPolicy {
            policy = reconnectPolicy
            remainingAfterPop = queue.count
            remainingAfterRequeue = queue.count
        } else if let matchedQueueEntry, matchedQueueEntry.policy.oneShot {
            guard let reservedPolicy = reserveOneShotPendingPolicy(matchedQueueEntry, for: connectionID) else {
                return .rejected(runID: matchedQueueEntry.policy.runID, reason: "policy_reservation_failed")
            }
            policy = reservedPolicy
            remainingAfterPop = max(0, queue.count - 1)
            remainingAfterRequeue = remainingAfterPop
        } else if let matchedQueueEntry {
            policy = queue.remove(at: matchedQueueEntry.index)
            remainingAfterPop = queue.count
            queue.append(policy)
            remainingAfterRequeue = queue.count
            pendingPoliciesByClient[matchedKey] = queue
        } else {
            return .rejected(runID: nil, reason: "invalid_run_binding_ticket")
        }

        if let policyRunID = policy.runID,
           let boundRunID = await runIDForConnection(connectionID),
           boundRunID != policyRunID
        {
            if policy.oneShot {
                _ = rollbackOneShotPendingPolicyReservation(
                    id: policy.id,
                    key: matchedKey,
                    connectionID: connectionID
                )
            }
            #if DEBUG
                debugRecordRunRoutingEvent(
                    runID: policyRunID,
                    event: "policy_rejected",
                    connectionID: connectionID,
                    fields: [
                        "client_name": clientName,
                        "reason": "connection_bound_to_other_run",
                        "bound_run_id": boundRunID.uuidString
                    ]
                )
            #endif
            return .rejected(runID: policyRunID, reason: "connection_bound_to_other_run")
        }

        if let policyRunID = policy.runID,
           let liveAffinity,
           liveAffinity.runID != policyRunID
        {
            if policy.oneShot {
                _ = rollbackOneShotPendingPolicyReservation(
                    id: policy.id,
                    key: matchedKey,
                    connectionID: connectionID
                )
            }
            #if DEBUG
                debugRecordRunRoutingEvent(
                    runID: policyRunID,
                    event: "policy_rejected",
                    connectionID: connectionID,
                    fields: [
                        "client_name": clientName,
                        "reason": "session_token_bound_to_other_run",
                        "bound_run_id": liveAffinity.runID.uuidString
                    ]
                )
            #endif
            return .rejected(runID: policyRunID, reason: "session_token_bound_to_other_run")
        }

        if let receipt = policy.cleanupReceipt, receipt.routeOwner != nil || connectionRunBindingTicket != nil || policy.isWatchdogReplacement,
           !ownsRunRegistration(receipt) || runRoutingAuthorityGenerationByRunID[receipt.runID] != receipt.routingAuthorityGeneration
           || revocationFenceGenerationByRunID[receipt.runID] == receipt.routingAuthorityGeneration
        {
            if policy.oneShot {
                _ = rollbackOneShotPendingPolicyReservation(id: policy.id, key: matchedKey, connectionID: connectionID)
            }
            return .rejected(runID: policy.runID, reason: "stale_connection")
        }
        let pendingPolicyApplicationID = UUID()
        let routingAuthorityGeneration = policy.runID.map {
            runRoutingAuthorityGenerationByRunID[$0, default: 0]
        }
        pendingPolicyApplicationIDByConnectionID[connectionID] = pendingPolicyApplicationID
        if let runID = policy.runID {
            pendingPolicyApplicationIDByRunID[runID] = pendingPolicyApplicationID
        }

        // Capture readiness ownership before any application await. A restarted process may
        // acquire a new waiter for this same run while this application's tail is suspended.
        let routingWaitGeneration: UUID? = if let receipt = policy.cleanupReceipt, receipt.routeOwner != nil {
            receipt.routingWaitGeneration
        } else if requireRunRouting, let runID = policy.runID {
            await MCPRoutingWaiter.generation(runID: runID)
        } else {
            nil
        }

        // Both the socket and run are exclusively reserved before releasing the global gate.
        if deferredPolicyID != nil { await onDeferredReservation?() }
        guard registrationIsCurrent(policy), isPendingPolicyApplicationOwner(
            pendingPolicyApplicationID,
            connectionID: connectionID,
            runID: policy.runID,
            routingAuthorityGeneration: routingAuthorityGeneration
        ) else {
            if policy.oneShot {
                _ = rollbackOneShotPendingPolicyReservation(
                    id: policy.id, key: matchedKey, connectionID: connectionID
                )
            }
            finishPendingPolicyApplication(pendingPolicyApplicationID, connectionID: connectionID, runID: policy.runID)
            return .rejected(runID: policy.runID, reason: "stale_connection")
        }

        // This is the authoritative child-observation boundary: the connection has
        // matched and reserved the exact run-owned name/PID policy and passed existing
        // run-affinity checks, but run-route installation has not started. Observation
        // remains sticky if a later route installation is rolled back.
        if requireRunRouting, let runID = policy.runID, let routingWaitGeneration {
            #if DEBUG
                await debugSuspendPendingPolicyObservationIfNeeded()
            #endif
            let wasFirstObservation = await MCPRoutingWaiter.notifyConnectionObserved(runID: runID, generation: routingWaitGeneration)
            #if DEBUG
                if wasFirstObservation {
                    debugRecordRunRoutingEvent(
                        runID: runID,
                        event: "connection_observed",
                        connectionID: connectionID,
                        fields: [
                            "client_name": clientName,
                            "window_id": String(policy.windowID),
                            "one_shot": String(policy.oneShot)
                        ]
                    )
                }
            #endif
        }

        guard isPendingPolicyApplicationOwner(
            pendingPolicyApplicationID,
            connectionID: connectionID,
            runID: policy.runID,
            routingAuthorityGeneration: routingAuthorityGeneration
        ) else {
            if policy.oneShot {
                _ = rollbackOneShotPendingPolicyReservation(
                    id: policy.id, key: matchedKey, connectionID: connectionID
                )
            }
            finishPendingPolicyApplication(pendingPolicyApplicationID, connectionID: connectionID, runID: policy.runID)
            return .rejected(runID: policy.runID, reason: "stale_connection")
        }

        let restorePoint = PendingPolicyRestorePoint(
            restrictedTools: restrictedToolsByConnection[connectionID],
            additionalTools: additionalToolsByConnection[connectionID],
            runPurpose: runPurposeByConnection[connectionID],
            windowID: presentationWindowByConnection[connectionID],
            windowAssignment: resolvedPresentationWindowByConnection[connectionID],
            runID: runIDByConnectionID[connectionID],
            runCleanupOwnership: runCleanupOwnershipByConnectionID[connectionID],
            wasPreassigned: preassignedConnections.contains(connectionID),
            wasRunAdmitted: policy.runID.map { admittedPolicyRunIDs.contains($0) } ?? false,
            runPolicyState: policy.runID.flatMap { runPolicyStateByRunID[$0] },
            runWindowID: policy.runID.flatMap { presentationWindowByRun[$0] }
        )
        // Stage the complete policy before registering the run mapping. The mapping
        // signals MCPRoutingWaiter, so restrictions and run identity must already be
        // visible before the bootstrap gate can be released.
        setConnectionRestrictedTools(policy.restrictedTools, for: connectionID)
        setConnectionPreassigned(true, for: connectionID)
        setConnectionRunPurpose(policy.purpose, for: connectionID)
        cacheRunPolicyStateIfNeeded(policy)
        if let runID = policy.runID {
            admittedPolicyRunIDs.insert(runID)
            setConnectionRunID(runID, for: connectionID)
            runCleanupOwnershipByConnectionID[connectionID] = policy.cleanupReceipt?.mappingOwnership
        }
        if let additional = policy.additionalTools {
            setConnectionAdditionalTools(additional, for: connectionID)
        } else {
            setConnectionAdditionalTools(nil, for: connectionID)
        }
        presentationWindowByConnection[connectionID] = policy.windowID
        resolvedPresentationWindowByConnection[connectionID] = policy.windowID

        #if DEBUG
            await debugSuspendPendingPolicyRouteInstallationIfNeeded()
        #endif

        guard isPendingPolicyApplicationOwner(
            pendingPolicyApplicationID,
            connectionID: connectionID,
            runID: policy.runID,
            routingAuthorityGeneration: routingAuthorityGeneration
        ),
            isPendingPolicyApplicationCurrent(
                connectionID: connectionID,
                clientName: clientName,
                expectedLifecycleGeneration: expectedLifecycleGeneration
            )
        else {
            if policy.oneShot {
                _ = rollbackOneShotPendingPolicyReservation(
                    id: policy.id,
                    key: matchedKey,
                    connectionID: connectionID
                )
            }
            await rollbackPendingPolicyApplication(
                policy,
                clientName: clientName,
                connectionID: connectionID,
                restorePoint: restorePoint,
                applicationID: pendingPolicyApplicationID,
                routingWaitGeneration: routingWaitGeneration,
                signalRoutingFailure: false
            )
            return .rejected(runID: policy.runID, reason: "stale_connection")
        }

        var pendingPolicyRunIDMappingToken: MCPServerViewModel.PendingPolicyRunIDMappingToken?
        if requireRunRouting, let runID = policy.runID {
            let routed: Bool
            if let receipt = policy.cleanupReceipt, let routeOwner = receipt.routeOwner {
                let installation = await routeOwner.installPendingPolicy(
                    receipt, connectionID: connectionID, clientName: clientName, tabID: policy.tabID,
                    deferredBinding: policy.deferredTransport?.binding
                )
                pendingPolicyRunIDMappingToken = installation?.token
                routed = installation != nil && ownsRunRegistration(receipt)
                if routed, let installation, let cached = runPolicyStateByRunID[runID] {
                    seedRunPolicyState(
                        runID: runID, windowID: policy.windowID, workspaceID: installation.workspaceID,
                        tabID: installation.tabID ?? policy.tabID, restrictedTools: cached.restrictedTools,
                        additionalTools: cached.additionalTools, purpose: cached.purpose,
                        taskLabelKind: cached.taskLabelKind, allowsAgentExternalControlTools: cached.allowsAgentExternalControlTools,
                        updatedAt: Date(), cleanupReceipt: receipt
                    )
                }
            } else if let tabID = policy.tabID {
                mcpRoutingLog("Policy includes tab context - installing for tab=\(tabID) run=\(runID)")
                let installation = await installTabContextFromPolicy(
                    clientID: connectionID.uuidString,
                    clientName: clientName,
                    windowID: policy.windowID,
                    tabID: tabID,
                    runID: runID,
                    signalRouting: false
                )
                routed = installation.routed
                pendingPolicyRunIDMappingToken = installation.replacementToken
            } else {
                pendingPolicyRunIDMappingToken = await mapConnectionToRunIDForPendingPolicy(
                    connectionID,
                    runID: runID,
                    windowID: policy.windowID,
                    clientName: clientName
                )
                routed = pendingPolicyRunIDMappingToken != nil
            }
            #if DEBUG
                debugRecordRunRoutingEvent(
                    runID: runID,
                    event: routed ? "run_route_mapped" : "run_route_mapping_failed",
                    connectionID: connectionID,
                    fields: [
                        "client_name": clientName,
                        "window_id": String(policy.windowID),
                        "tab_id": policy.tabID?.uuidString ?? "nil"
                    ]
                )
            #endif
            guard routed else {
                let reservationRolledBack = !policy.oneShot || rollbackOneShotPendingPolicyReservation(
                    id: policy.id,
                    key: matchedKey,
                    connectionID: connectionID
                )
                await rollbackPendingPolicyApplication(
                    policy,
                    clientName: clientName,
                    connectionID: connectionID,
                    restorePoint: restorePoint,
                    applicationID: pendingPolicyApplicationID,
                    routingWaitGeneration: routingWaitGeneration,
                    pendingPolicyRunIDMappingToken: pendingPolicyRunIDMappingToken
                )
                return .rejected(
                    runID: runID,
                    reason: reservationRolledBack ? "route_mapping_failed" : "policy_removed"
                )
            }

            #if DEBUG
                await debugSuspendPendingPolicyCommitIfNeeded()
            #endif

            let routeMappingToken = pendingPolicyRunIDMappingToken
            let routeMappingIsCurrent: Bool = if let token = routeMappingToken, let receipt = policy.cleanupReceipt, let routeOwner = receipt.routeOwner {
                await routeOwner.canCommitPendingPolicy(receipt, token: token, deferredTransport: policy.deferredTransport)
            } else {
                await MainActor.run {
                    routeMappingToken.map { token in
                        guard let window = WindowStatesManager.shared.window(withID: policy.windowID) else {
                            return false
                        }
                        return window.mcpServer.isCurrentPendingPolicyRunIDMapping(route: window.mcpServer.routeResources, token)
                    } ?? true
                }
            }
            guard routeMappingIsCurrent,
                  registrationIsCurrent(policy),
                  (policy.cleanupReceipt.map { $0.routeOwner == nil || ownsRunRegistration($0) } ?? true),
                  isPendingPolicyApplicationOwner(
                      pendingPolicyApplicationID,
                      connectionID: connectionID,
                      runID: policy.runID,
                      routingAuthorityGeneration: routingAuthorityGeneration
                  ),
                  isPendingPolicyApplicationCurrent(
                      connectionID: connectionID,
                      clientName: clientName,
                      expectedLifecycleGeneration: expectedLifecycleGeneration
                  )
            else {
                if policy.oneShot {
                    _ = rollbackOneShotPendingPolicyReservation(
                        id: policy.id,
                        key: matchedKey,
                        connectionID: connectionID
                    )
                }
                await rollbackPendingPolicyApplication(
                    policy,
                    clientName: clientName,
                    connectionID: connectionID,
                    restorePoint: restorePoint,
                    applicationID: pendingPolicyApplicationID,
                    routingWaitGeneration: routingWaitGeneration,
                    pendingPolicyRunIDMappingToken: pendingPolicyRunIDMappingToken,
                    signalRoutingFailure: false
                )
                return .rejected(runID: runID, reason: "stale_connection")
            }
        }

        if policy.oneShot,
           !consumeOneShotPendingPolicy(
               id: policy.id,
               key: matchedKey,
               connectionID: connectionID
           )
        {
            await rollbackPendingPolicyApplication(
                policy,
                clientName: clientName,
                connectionID: connectionID,
                restorePoint: restorePoint,
                applicationID: pendingPolicyApplicationID,
                routingWaitGeneration: routingWaitGeneration,
                pendingPolicyRunIDMappingToken: pendingPolicyRunIDMappingToken
            )
            return .rejected(runID: policy.runID, reason: "policy_removed")
        }

        if let runID = policy.runID {
            await retractRunCatalogObservationBeforeHandover(
                runID: runID,
                successorConnectionID: connectionID
            )
        }

        // Catalog publication crosses actors after one-shot consumption. Revocation or a
        // successor install during that await must also fence this completion tail.
        let finalRouteIsCurrent: Bool = if let token = pendingPolicyRunIDMappingToken, token.validateProviderCarrier != nil || policy.deferredTransport != nil,
                                           let receipt = policy.cleanupReceipt, let routeOwner = receipt.routeOwner
        {
            await routeOwner.canCommitPendingPolicy(
                receipt, token: token, deferredTransport: policy.deferredTransport,
                startupSocket: policy.purpose == .agentModeRun && deferredPolicyID == nil ? runCatalogSocketIncarnation(for: connectionID) : nil,
                admissionRevision: runPolicyStateByRunID[receipt.runID]?.admissionRevision
            )
        } else {
            true
        }
        guard finalRouteIsCurrent, registrationIsCurrent(policy),
              isPendingPolicyApplicationOwner(
                  pendingPolicyApplicationID,
                  connectionID: connectionID,
                  runID: policy.runID,
                  routingAuthorityGeneration: routingAuthorityGeneration
              ),
              isPendingPolicyApplicationCurrent(
                  connectionID: connectionID,
                  clientName: clientName,
                  expectedLifecycleGeneration: expectedLifecycleGeneration
              )
        else {
            await rollbackPendingPolicyApplication(
                policy,
                clientName: clientName,
                connectionID: connectionID,
                restorePoint: restorePoint,
                applicationID: pendingPolicyApplicationID,
                routingWaitGeneration: routingWaitGeneration,
                pendingPolicyRunIDMappingToken: pendingPolicyRunIDMappingToken,
                signalRoutingFailure: false
            )
            return .rejected(runID: policy.runID, reason: "stale_connection")
        }

        finishPendingPolicyApplication(
            pendingPolicyApplicationID,
            connectionID: connectionID,
            runID: policy.runID
        )
        if let runID = policy.runID {
            // The run's route is committed here; wake any bounded route waiter for it.
            signalRunRouteChanged(runID: runID)
        }
        if policy.purpose == .discoverRun, let receipt = policy.cleanupReceipt, let owner = receipt.routeOwner {
            await MainActor.run { owner.contextBuilderRuns[receipt.runID]?.didCommit(connectionID: connectionID, receipt: receipt) }
        }
        if let pendingPolicyRunIDMappingToken {
            schedulePendingPolicyConnectionReplacement(
                pendingPolicyRunIDMappingToken,
                windowID: policy.windowID,
                registration: policy.cleanupReceipt
            )
        }
        let committedSocket = runCatalogSocketIncarnation(for: connectionID)
        let committedRoutingGeneration = policy.runID.flatMap { runRoutingAuthorityGenerationByRunID[$0] }
        let committedRegistration = policy.runID.flatMap { runPolicyStateByRunID[$0]?.cleanupReceipt }
        func committedPolicyIsCurrent() -> Bool {
            guard connectionRunBindingTicket.map({ isCurrentTicket($0, receipt: policy.cleanupReceipt) }) ?? true,
                  !policy.isWatchdogReplacement || registrationIsCurrent(policy),
                  runIDByConnectionID[connectionID] == policy.runID,
                  policy.runID.flatMap({ runRoutingAuthorityGenerationByRunID[$0] }) == committedRoutingGeneration,
                  policy.runID.flatMap({ runPolicyStateByRunID[$0]?.cleanupReceipt }) == committedRegistration
            else { return false }
            if let committedSocket { return runCatalogSocketIsCurrent(committedSocket) }
            return expectedLifecycleGeneration == nil
        }
        if requireRunRouting, let runID = policy.runID, let routingWaitGeneration {
            await MCPRoutingWaiter.notifyRouted(runID: runID, generation: routingWaitGeneration, connectionID: connectionID)
        }
        guard committedPolicyIsCurrent() else { return .rejected(runID: policy.runID, reason: "stale_connection") }
        if let receipt = policy.cleanupReceipt, receipt.routeOwner != nil, !ownsRunRegistration(receipt) {
            return .rejected(runID: policy.runID, reason: "stale_connection")
        }

        let grantDescription = Self.describeGrantedTools(restricted: policy.restrictedTools)
        let restrictedDescription = Self.describeToolList(policy.restrictedTools)
        connectionLog(
            "Applying connection policy to \(connectionID) client=\(clientName) window=\(policy.windowID) grants=\(grantDescription) restricted=\(restrictedDescription) reason=\(policy.reason ?? "-") tabID=\(policy.tabID?.uuidString ?? "nil") runID=\(policy.runID?.uuidString ?? "nil")"
        )
        mcpPolicyLog(
            "applied policy client=\(clientName) matchedKey=\(matchedKey) connection=\(connectionID) window=\(policy.windowID) purpose=\(policy.purpose.rawValue) oneShot=\(policy.oneShot) runID=\(policy.runID?.uuidString ?? "nil") tabID=\(policy.tabID?.uuidString ?? "nil") queueAfterPop=\(remainingAfterPop) queueAfterStore=\(remainingAfterRequeue)"
        )
        #if DEBUG
            if let runID = policy.runID {
                debugRecordRunRoutingEvent(
                    runID: runID,
                    event: "policy_applied",
                    connectionID: connectionID,
                    fields: [
                        "client_name": clientName,
                        "bootstrap_client_name": bootstrapClientName ?? "nil",
                        "helper_peer_pid": clientPid.map(String.init) ?? "nil",
                        "pending_policy_key": matchedKey,
                        "window_id": String(policy.windowID),
                        "tab_id": policy.tabID?.uuidString ?? "nil",
                        "purpose": policy.purpose.rawValue,
                        "queue_after_store": String(remainingAfterRequeue)
                    ]
                )
            }
            perfRecorder.event("mcp.policy.pendingPolicyApplied", fields: [
                "connectionID": connectionID.uuidString,
                "clientName": clientName,
                "clientPid": clientPid.map(String.init) ?? "nil",
                "bootstrapClientName": bootstrapClientName ?? "nil",
                "matchedKey": matchedKey,
                "windowID": String(policy.windowID),
                "tabID": policy.tabID?.uuidString ?? "nil",
                "runID": policy.runID?.uuidString ?? "nil",
                "purpose": policy.purpose.rawValue,
                "taskLabel": policy.taskLabelKind?.rawValue ?? "nil",
                "additionalTools": Self.debugDescribeToolSet(policy.additionalTools ?? []),
                "restrictedTools": Self.debugDescribeToolSet(policy.restrictedTools),
                "allowsAgentExternalControlTools": String(policy.allowsAgentExternalControlTools),
                "requiresExpectedAgentPID": String(policy.requiresExpectedAgentPID),
                "queueAfterPop": String(remainingAfterPop),
                "queueAfterStore": String(remainingAfterRequeue)
            ])
        #endif
        if let runID = policy.runID {
            let ticketOwner: LiveRunAffinity.TicketOwner? = if let connectionRunBindingTicket, isCurrentTicket(connectionRunBindingTicket, receipt: policy.cleanupReceipt),
                                                               let helperPID = bootstrapObservedPeerPIDByConnectionID[connectionID], helperPID > 1
            {
                .init(policyID: policy.id, helperPID: helperPID)
            } else {
                nil
            }
            updateLiveRunAffinity(
                clientName: clientName,
                sessionKey: connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID],
                runID: runID,
                windowID: policy.windowID,
                purpose: policy.purpose,
                ticketOwner: ticketOwner
            )
        }

        setConnectionWindowMapping(connectionID, windowID: policy.windowID)
        mcpRoutingLog("Set window mapping connectionID=\(connectionID) → window=\(policy.windowID)")

        // setConnectionWindowMapping already scheduled persistence. The admitted host's
        // ticket and live affinity above do not depend on a second UI inventory pass.
        if committedSocket.flatMap({ MCPStartupCatalog.current(for: $0, in: self) }) == nil {
            await updateRoutingRecordForConnection(connectionID, clientID: clientName)
        }
        guard committedPolicyIsCurrent() else { return .rejected(runID: policy.runID, reason: "stale_connection") }
        if let receipt = policy.cleanupReceipt, receipt.routeOwner != nil, !ownsRunRegistration(receipt) {
            return .rejected(runID: policy.runID, reason: "stale_connection")
        }
        await notifyToolListChanged(connectionID: connectionID)
        guard committedPolicyIsCurrent() else { return .rejected(runID: policy.runID, reason: "stale_connection") }
        if let receipt = policy.cleanupReceipt, receipt.routeOwner != nil, !ownsRunRegistration(receipt) {
            return .rejected(runID: policy.runID, reason: "stale_connection")
        }
        if let runID = policy.runID {
            signalRunRouteChanged(runID: runID)
        }
        return .applied(runID: policy.runID)
    }

    private func isPendingPolicyApplicationOwner(
        _ applicationID: UUID,
        connectionID: UUID,
        runID: UUID?,
        routingAuthorityGeneration: UInt64? = nil
    ) -> Bool {
        guard pendingPolicyApplicationIDByConnectionID[connectionID] == applicationID else { return false }
        guard let runID else { return true }
        guard pendingPolicyApplicationIDByRunID[runID] == applicationID else { return false }
        if let routingAuthorityGeneration {
            guard runRoutingAuthorityGenerationByRunID[runID] == routingAuthorityGeneration,
                  revocationFenceGenerationByRunID[runID] != routingAuthorityGeneration
            else { return false }
        }
        return true
    }

    private func isPendingPolicyApplicationCurrent(
        connectionID: UUID,
        clientName: String,
        expectedLifecycleGeneration: UInt64?
    ) -> Bool {
        if let expectedLifecycleGeneration {
            return isCurrentConnection(connectionID, lifecycleGeneration: expectedLifecycleGeneration)
        }
        return pendingConnections[connectionID] == clientName
    }

    private func rollbackPendingPolicyApplication(
        _ policy: ClientConnectionPolicy,
        clientName: String,
        connectionID: UUID,
        restorePoint: PendingPolicyRestorePoint,
        applicationID: UUID,
        routingWaitGeneration: UUID? = nil,
        pendingPolicyRunIDMappingToken: MCPServerViewModel.PendingPolicyRunIDMappingToken? = nil,
        signalRoutingFailure: Bool = true
    ) async {
        var mappingRollbackResult: MCPServerViewModel.PendingPolicyRunIDMappingRollbackResult?
        if let runID = policy.runID {
            mappingRollbackResult = await MainActor.run {
                if let receipt = policy.cleanupReceipt, let routeOwner = receipt.routeOwner {
                    guard let pendingPolicyRunIDMappingToken else { return nil }
                    return routeOwner.rollbackPendingPolicy(receipt, token: pendingPolicyRunIDMappingToken, clientName: clientName)
                }
                guard let window = WindowStatesManager.shared.window(withID: policy.windowID) else { return nil }
                if let pendingPolicyRunIDMappingToken {
                    return window.mcpServer.rollbackPendingPolicyRunIDMapping(
                        route: window.mcpServer.routeResources,
                        pendingPolicyRunIDMappingToken,
                        clientName: clientName,
                        windowID: policy.windowID,
                        signalRoutingFailure: signalRoutingFailure && routingWaitGeneration != nil,
                        routingWaitGeneration: routingWaitGeneration
                    )
                }
                window.mcpServer.removeTabContext(
                    route: window.mcpServer.routeResources,
                    forConnectionID: connectionID,
                    clientName: clientName,
                    windowID: policy.windowID,
                    runID: runID
                )
                window.mcpServer.cleanupRunIDMapping(
                    route: window.mcpServer.routeResources,
                    runID: runID,
                    connectionID: connectionID,
                    signalRoutingFailure: signalRoutingFailure && routingWaitGeneration != nil,
                    routingWaitGeneration: routingWaitGeneration
                )
                return .restored
            }
        }

        var ownsConnectionState = pendingPolicyApplicationIDByConnectionID[connectionID] == applicationID
        var ownsRunState = policy.runID.map { pendingPolicyApplicationIDByRunID[$0] == applicationID } ?? false
        switch mappingRollbackResult {
        case .supersededBySameConnection:
            ownsConnectionState = false
            ownsRunState = false
        case .supersededByOtherConnection:
            ownsRunState = false
        case .restored, nil:
            break
        }
        restorePendingPolicyState(
            restorePoint,
            connectionID: connectionID,
            policyRunID: policy.runID,
            restoreConnectionScopedState: ownsConnectionState,
            restoreRunScopedState: ownsRunState
        )
        finishPendingPolicyApplication(
            applicationID,
            connectionID: connectionID,
            runID: policy.runID
        )
    }

    private func finishPendingPolicyApplication(
        _ applicationID: UUID,
        connectionID: UUID,
        runID: UUID?
    ) {
        if pendingPolicyApplicationIDByConnectionID[connectionID] == applicationID {
            pendingPolicyApplicationIDByConnectionID.removeValue(forKey: connectionID)
        }
        if let runID, pendingPolicyApplicationIDByRunID[runID] == applicationID {
            pendingPolicyApplicationIDByRunID.removeValue(forKey: runID)
        }
    }

    private func restorePendingPolicyState(
        _ restorePoint: PendingPolicyRestorePoint,
        connectionID: UUID,
        policyRunID: UUID?,
        restoreConnectionScopedState: Bool,
        restoreRunScopedState: Bool
    ) {
        if restoreConnectionScopedState {
            if let restrictedTools = restorePoint.restrictedTools {
                setConnectionRestrictedTools(restrictedTools, for: connectionID)
            } else {
                setConnectionRestrictedTools(nil, for: connectionID)
            }
            if let additionalTools = restorePoint.additionalTools {
                setConnectionAdditionalTools(additionalTools, for: connectionID)
            } else {
                setConnectionAdditionalTools(nil, for: connectionID)
            }
            if let runPurpose = restorePoint.runPurpose {
                setConnectionRunPurpose(runPurpose, for: connectionID)
            } else {
                setConnectionRunPurpose(nil, for: connectionID)
            }
            if let windowID = restorePoint.windowID {
                presentationWindowByConnection[connectionID] = windowID
            } else {
                presentationWindowByConnection.removeValue(forKey: connectionID)
            }
            if let windowAssignment = restorePoint.windowAssignment {
                resolvedPresentationWindowByConnection[connectionID] = windowAssignment
            } else {
                resolvedPresentationWindowByConnection.removeValue(forKey: connectionID)
            }
            if let runID = restorePoint.runID, restorePoint.runCleanupOwnership?.isConsumed != true {
                setConnectionRunID(runID, for: connectionID)
            } else {
                setConnectionRunID(nil, for: connectionID)
            }
            runCleanupOwnershipByConnectionID[connectionID] = restorePoint.runCleanupOwnership?.isConsumed == true ? nil : restorePoint.runCleanupOwnership
            if restorePoint.wasPreassigned {
                setConnectionPreassigned(true, for: connectionID)
            } else {
                setConnectionPreassigned(false, for: connectionID)
            }
        }

        guard restoreRunScopedState, let policyRunID else { return }
        advanceRunCatalogCausalWatermark(for: policyRunID)
        let registrationWasRetired = restorePoint.runPolicyState?.cleanupReceipt?.isConsumed == true
        if restorePoint.wasRunAdmitted, !registrationWasRetired {
            admittedPolicyRunIDs.insert(policyRunID)
        } else {
            admittedPolicyRunIDs.remove(policyRunID)
            antigravityToolListPacer.dropWaiters(runID: policyRunID)
        }
        if let runPolicyState = restorePoint.runPolicyState, !registrationWasRetired {
            setRunPolicyState(runPolicyState, for: policyRunID)
        } else {
            runPolicyStateByRunID.removeValue(forKey: policyRunID)
            runCatalogCausalWatermarkByRunID.removeValue(forKey: policyRunID)
            antigravityToolListPacer.dropWaiters(runID: policyRunID)
        }
        if let runWindowID = restorePoint.runWindowID, !registrationWasRetired {
            presentationWindowByRun[policyRunID] = runWindowID
        } else {
            presentationWindowByRun.removeValue(forKey: policyRunID)
        }
    }

    /// Install tab context from a connection policy (for Context Builder agents)
    private func installTabContextFromPolicy(
        clientID: String,
        clientName: String,
        windowID: Int,
        tabID: UUID,
        runID: UUID,
        signalRouting: Bool = true
    ) async -> (routed: Bool, replacementToken: MCPServerViewModel.PendingPolicyRunIDMappingToken?) {
        let resolved = await MainActor.run {
            () -> (
                workspaceID: UUID,
                snapshot: ComposeTabState,
                routed: Bool,
                replacementToken: MCPServerViewModel.PendingPolicyRunIDMappingToken?
            )? in
            guard let windowState = WindowStatesManager.shared.window(withID: windowID) else {
                return nil
            }
            guard let resolved = windowState.workspaceManager.resolveComposeTabRoutingSnapshot(
                for: tabID,
                captureActiveUIState: false
            ) else {
                return nil
            }
            let replacementToken = windowState.mcpServer.installTabContext(
                route: windowState.mcpServer.routeResources,
                clientID: clientID,
                clientName: clientName,
                windowID: windowID,
                workspaceID: resolved.workspaceID,
                snapshot: resolved.snapshot,
                runID: runID,
                signalRouting: signalRouting,
                deferRunIDReplacementForPendingPolicy: true
            )
            let routed = replacementToken != nil
            return (resolved.workspaceID, resolved.snapshot, routed, replacementToken)
        }

        guard let resolved else {
            log.warning("installTabContextFromPolicy: tab \(tabID) could not resolve routing snapshot in window \(windowID)")
            return (false, nil)
        }

        if resolved.routed, let cached = runPolicyStateByRunID[runID] {
            seedRunPolicyState(
                runID: runID,
                windowID: windowID,
                workspaceID: resolved.workspaceID,
                tabID: resolved.snapshot.id,
                restrictedTools: cached.restrictedTools,
                additionalTools: cached.additionalTools,
                purpose: cached.purpose,
                taskLabelKind: cached.taskLabelKind,
                allowsAgentExternalControlTools: cached.allowsAgentExternalControlTools,
                updatedAt: Date()
            )
        }
        connectionLog("Installed tab context from policy: tab=\(tabID) run=\(runID) window=\(windowID) workspace=\(resolved.workspaceID) client=\(clientName)")
        return (resolved.routed, resolved.replacementToken)
    }

    @discardableResult
    func ensureTabBoundForRunIfPossible(
        connectionID: UUID,
        clientName: String?,
        runID: UUID,
        windowID: Int
    ) async -> Bool {
        guard
            let cached = runPolicyStateByRunID[runID],
            let tabID = cached.tabID
        else {
            return false
        }
        if let receipt = cached.cleanupReceipt, let routeOwner = receipt.routeOwner {
            guard ownsRunRegistration(receipt), receipt.routeID == windowID else { return false }
            let bound = await MainActor.run {
                routeOwner.runRouteBindings.hasCurrentMapping(runID: runID, connectionID: connectionID, expectedTabID: tabID)
                    && routeOwner.runRouteBindings.cleanupOwnership(for: connectionID)?.policyID == receipt.policyID
            }
            return bound && ownsRunRegistration(receipt)
        }
        let resolvedClientName = clientName ?? clientIdentifier(forConnection: connectionID)
        do {
            let bindingResult = try await MainActor.run { () throws -> (didBind: Bool, workspaceID: UUID?) in
                guard let windowState = WindowStatesManager.shared.window(withID: windowID) else {
                    throw MCPError.invalidParams("Window \(windowID) not found")
                }
                // Fast path: already bound to this exact tab+run in this window.
                let alreadyBoundTab = windowState.mcpServer.boundTabID(route: windowState.mcpServer.routeResources, forConnection: connectionID) == tabID
                let alreadyBoundRun = windowState.mcpServer.runRouteBindings.connectionIDToRunID[connectionID] == runID
                if alreadyBoundTab, alreadyBoundRun {
                    return (false, cached.workspaceID)
                }
                let resolvedWorkspaceID = cached.workspaceID ?? windowState.workspaceManager.resolveComposeTabRoutingSnapshot(for: tabID)?.workspaceID
                guard let workspaceID = resolvedWorkspaceID else {
                    throw MCPError.invalidParams("Tab \(tabID) not found in any workspace for window \(windowID)")
                }
                try windowState.mcpServer.bindTabForConnection(
                    route: windowState.mcpServer.routeResources,
                    connectionID: connectionID,
                    clientName: resolvedClientName,
                    tabID: tabID,
                    workspaceID: workspaceID,
                    windowID: windowID,
                    runID: runID,
                    explicitlyBound: false
                )
                return (true, workspaceID)
            }
            if let workspaceID = bindingResult.workspaceID, workspaceID != cached.workspaceID {
                seedRunPolicyState(
                    runID: runID,
                    windowID: cached.windowID,
                    workspaceID: workspaceID,
                    tabID: cached.tabID,
                    restrictedTools: cached.restrictedTools,
                    additionalTools: cached.additionalTools,
                    purpose: cached.purpose,
                    taskLabelKind: cached.taskLabelKind,
                    allowsAgentExternalControlTools: cached.allowsAgentExternalControlTools,
                    updatedAt: Date()
                )
            }
            if bindingResult.didBind {
                connectionLog("Tab binding: rebound connection \(connectionID) to cached run tab \(tabID) for run \(runID) in window \(windowID)")
            }
            return true
        } catch {
            log.warning("ensureTabBoundForRunIfPossible: failed run=\(runID) tab=\(tabID) window=\(windowID) connection=\(connectionID) error=\(error.localizedDescription)")
            return false
        }
    }

    func workflowPromptContext(for connectionID: UUID) async -> MCPPromptRegistry.AgentContext? {
        _ = await hydratePersistedAgentModePolicyForConnectionIfNeeded(connectionID: connectionID, reason: "workflow prompts")
        let policy = effectivePolicyState(for: connectionID)
        guard policy.purpose == .agentModeRun else { return nil }
        let runID = runIDByConnectionID[connectionID]
        let runPolicy = runID.flatMap { runPolicyStateByRunID[$0] }
        let registration = runPolicy?.cleanupReceipt
        let windowID = presentationWindowByConnection[connectionID] ?? runPolicy?.windowID
        let policyGeneration = policyGenerationByConnectionID[connectionID, default: 0]
        // Run cleanup can clear the policy before it clears the connection's purpose and window.
        var support: MCPRouteToolSupport = if runPolicy?.purpose == .agentModeRun, let windowID {
            await resolvedRouteToolSupport(forConnection: connectionID, windowID: windowID)
        } else { .none }
        let disabled = ToolAvailabilityStore.sharedEffectiveDisabledToolsSnapshot()
        var isParented = false
        if let registration, let owner = registration.routeOwner, owner.identity.kind == .independent {
            let runID = registration.runID
            let policyID = registration.policyID
            let parentage = await MainActor.run { () -> Bool? in
                let metadata = MCPRequestMetadata(connectionID: connectionID, clientName: nil, windowID: owner.identity.routeID)
                guard owner.runRouteBindings.cleanupOwnership(for: connectionID)?.policyID == policyID,
                      owner.runRouteBindings.hasCurrentMapping(runID: runID, connectionID: connectionID),
                      let origin = owner.canonicalHostInvocation(metadata) else { return nil }
                return origin.command.writer.session.workflowSessionPolicy.isParented
            }
            if let parentage, runIDByConnectionID[connectionID] == runID,
               runCleanupOwnershipByConnectionID[connectionID]?.policyID == policyID
            {
                isParented = parentage
            } else {
                support = .none
            }
        }
        if policyGenerationByConnectionID[connectionID, default: 0] != policyGeneration
            || runID.flatMap({ runPolicyStateByRunID[$0]?.admissionRevision }) != runPolicy?.admissionRevision
            || registration.map({ !ownsRunRegistration($0) }) == true
        {
            support = .none
        }
        return .init(
            support: support,
            sessionPolicy: .init(
                role: AgentModeMCPToolAdvertisementPolicy.domainRole(policy.taskLabelKind),
                isParented: isParented,
                allowsAgentExternalControlTools: policy.allowsAgentExternalControlTools
            ),
            disabledTools: disabled.union(policy.restricted).union(MCPPolicyGatedTools.names.subtracting(policy.additional)),
            mcpEnabled: isEnabledState
        )
    }
}
