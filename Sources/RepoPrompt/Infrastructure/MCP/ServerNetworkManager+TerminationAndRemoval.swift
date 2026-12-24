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
    // MARK: - Termination & Kill Semantics

    /// Controls which termination side-effects are applied.
    /// Used to differentiate between hard kills (user boot) and soft disconnects (reconnection churn).
    struct TerminationSemantics {
        var writeKillSignal: Bool
        var markSessionKilled: Bool
        var markClientUserKilled: Bool

        static let hardKill = TerminationSemantics(
            writeKillSignal: true,
            markSessionKilled: true,
            markClientUserKilled: true
        )

        static let softDisconnect = TerminationSemantics(
            writeKillSignal: false,
            markSessionKilled: false,
            markClientUserKilled: false
        )
    }

    /// Returns the default termination semantics for a given reason.
    private func defaultSemantics(for reason: TerminationReason) -> TerminationSemantics {
        switch reason {
        case .userBootFromDashboard:
            // User explicitly killed - full blocking
            TerminationSemantics(
                writeKillSignal: true,
                markSessionKilled: true,
                markClientUserKilled: true
            )
        case .runCompleted, .runCancelled, .serverShutdown, .approvalDenied, .toolExecutionWatchdog:
            // Expected terminations - kill signal but no client cooldown
            TerminationSemantics(
                writeKillSignal: true,
                markSessionKilled: true,
                markClientUserKilled: false
            )
        case .idleTimeout:
            // Hygiene cleanup - allow clean reconnects.
            .softDisconnect
        case .connectionReplaced:
            // Default to hard behavior; caller can override for same-session replacement
            TerminationSemantics(
                writeKillSignal: true,
                markSessionKilled: true,
                markClientUserKilled: false
            )
        }
    }

    /// Checks if a session token is in termination cooldown (recently killed).
    /// Sessions in cooldown should be rejected on reconnect attempt.
    private func isSessionInTerminationCooldown(_ sessionToken: String?) -> Bool {
        guard let token = sessionToken,
              let killedAt = killedSessionTimestamps[token]
        else { return false }

        let elapsed = Date().timeIntervalSince(killedAt)
        if elapsed >= killedSessionTTL {
            // Expired - clean up
            killedSessionTokens.remove(token)
            killedSessionTimestamps.removeValue(forKey: token)
            return false
        }
        return true
    }

    /// Marks a session as killed (for cooldown deny on reconnect).
    private func markSessionAsKilled(_ sessionToken: String) {
        killedSessionTokens.insert(sessionToken)
        killedSessionTimestamps[sessionToken] = Date()
    }

    /// Cleans up expired killed session entries.
    func cleanupExpiredKilledSessions() {
        let now = Date()
        for (token, killedAt) in killedSessionTimestamps {
            if now.timeIntervalSince(killedAt) >= killedSessionTTL {
                killedSessionTokens.remove(token)
                killedSessionTimestamps.removeValue(forKey: token)
            }
        }
    }

    /// Checks if a session token is blocked (killed and in cooldown).
    /// Called during admission to reject reconnection attempts from killed sessions.
    func isSessionBlocked(_ sessionToken: String?) -> Bool {
        isSessionInTerminationCooldown(sessionToken)
    }

    /// Checks if a clientID is in user-initiated kill cooldown.
    /// Returns true if the client was killed by user action within the cooldown period.
    func isClientInUserKillCooldown(_ clientID: String) -> Bool {
        guard let killedAt = userKilledClientIDs[clientID] else { return false }

        let elapsed = Date().timeIntervalSince(killedAt)
        if elapsed >= userKilledClientCooldown {
            // Expired - clean up
            userKilledClientIDs.removeValue(forKey: clientID)
            return false
        }
        return true
    }

    /// Returns remaining TTL for a killed session, or nil if not blocked.
    private func remainingKilledSessionTTL(_ token: String) -> TimeInterval? {
        guard let killedAt = killedSessionTimestamps[token] else { return nil }
        let elapsed = Date().timeIntervalSince(killedAt)
        let remaining = killedSessionTTL - elapsed
        return remaining > 0 ? remaining : nil
    }

    /// Returns remaining TTL for a user-killed client, or nil if not in cooldown.
    func remainingUserKillCooldown(_ clientID: String) -> TimeInterval? {
        guard let killedAt = userKilledClientIDs[clientID] else { return nil }
        let elapsed = Date().timeIntervalSince(killedAt)
        let remaining = userKilledClientCooldown - elapsed
        return remaining > 0 ? remaining : nil
    }

    /// Marks a clientID as killed by user action (for brief reconnection cooldown).
    private func markClientAsUserKilled(_ clientID: String) {
        userKilledClientIDs[clientID] = Date()
        connectionLog("Marked clientID '\(clientID)' for \(Int(userKilledClientCooldown))s reconnection cooldown")
    }

    /// Cleans up expired user-killed client entries.
    func cleanupExpiredUserKilledClients() {
        let now = Date()
        for (clientID, killedAt) in userKilledClientIDs {
            if now.timeIntervalSince(killedAt) >= userKilledClientCooldown {
                userKilledClientIDs.removeValue(forKey: clientID)
            }
        }
    }

    /// Terminates a connection with explicit kill semantics.
    /// - Writes a kill signal file (filesystem side-channel) so CLI exits without retry
    /// - Marks the session for cooldown deny to block immediate reconnection
    /// - Terminates and removes the connection
    /// - Parameters:
    ///   - id: The connection UUID to terminate
    ///   - reason: Why the connection is being terminated
    ///   - message: Optional human-readable message
    func terminateConnection(_ id: UUID, reason: TerminationReason, message: String? = nil) async {
        await terminateConnection(id, reason: reason, message: message, semanticsOverride: nil)
    }

    /// Internal termination with configurable semantics.
    private func terminateConnection(
        _ id: UUID,
        reason: TerminationReason,
        message: String?,
        semanticsOverride: TerminationSemantics?
    ) async {
        guard let connection = connections[id] else {
            log.warning("terminateConnection: connection \(id) not found in connections dictionary")
            return
        }
        // Registered connections always acquire their lifecycle generation before yielding.
        // Revoke admission before transport closure becomes observable to a reentrant caller.
        guard let generation = connectionLifecycleGenerationByID[id] else {
            log.warning("terminateConnection: connection \(id) has no lifecycle generation")
            return
        }
        guard let committedRemoval = commitConnectionRemoval(
            connectionID: id,
            expectedIdentity: ObjectIdentifier(connection as AnyObject),
            expectedLifecycleGeneration: generation
        ) else {
            connectionLog("terminateConnection: \(id) cleanup already in progress; ignoring duplicate call")
            return
        }

        let sem = semanticsOverride ?? defaultSemantics(for: reason)
        let sessionToken = capabilityTokenByConnection[id] ?? connection.capabilityToken
        connectionLog("Terminating connection \(id) with reason: \(reason.rawValue), session: \(sessionToken?.prefix(8) ?? "nil")..., semantics: killSignal=\(sem.writeKillSignal), markSession=\(sem.markSessionKilled), markClient=\(sem.markClientUserKilled)")
        #if DEBUG
            debugRecordConnectionEvent("terminated", connectionID: id, reason: reason.rawValue, sessionToken: sessionToken)
        #endif
        let closeContext = MCPConnectionCloseContext(
            reason: reason.rawValue,
            initiator: .app,
            errorDescription: message
        )
        persistAcceptedSocketTerminalRecord(connectionID: id, context: closeContext)

        // 1. Write kill signal file (works for both transport types)
        if sem.writeKillSignal, let token = sessionToken {
            do {
                try MCPKillSignal.writeKillSignal(
                    sessionToken: token,
                    reason: reason,
                    message: message,
                    directory: MCPFilesystemConstants.identity.killSignalsDirectoryURL()
                )
                connectionLog("Wrote kill signal for session \(token.prefix(8))...")
            } catch {
                log.warning("Failed to write kill signal: \(error)")
            }
        }

        // 2. Mark session for cooldown deny (only if semantics require it)
        if sem.markSessionKilled, let token = sessionToken {
            markSessionAsKilled(token)
        }

        // 2b. Mark clientID for brief cooldown (only if semantics require it)
        if sem.markClientUserKilled, let clientID = clientIDByConnection[id] {
            markClientAsUserKilled(clientID)
        }

        // 3. Terminate the connection (writes "killed" to meta.json for filesystem)
        #if DEBUG
            if let beforeTerminate = toolListDebugHooks.beforeConnectionTerminate {
                await beforeTerminate(id)
            }
        #endif
        await connection.terminate(reason: reason, message: message)

        // 4. Finish the same removal owner committed before transport termination.
        await removeConnection(
            id, committedRemoval: committedRemoval, connectionAlreadyStopped: false, context: closeContext
        )

        connectionLog("Successfully terminated and removed connection \(id)")

        // Periodic cleanup of expired entries
        cleanupExpiredKilledSessions()
        cleanupExpiredUserKilledClients()
        MCPKillSignal.cleanupStaleSignals(in: MCPFilesystemConstants.identity.killSignalsDirectoryURL())
    }

    /// Soft-disconnects a connection without kill signals or cooldowns.
    /// Used for internal connection churn (e.g., same-session reconnection).
    private func softDisconnectConnection(_ id: UUID, reason: TerminationReason, message: String?) async {
        guard let connection = connections[id] else {
            connectionLog("softDisconnectConnection: connection \(id) not found")
            return
        }
        guard let generation = connectionLifecycleGenerationByID[id] else {
            log.warning("softDisconnectConnection: connection \(id) has no lifecycle generation")
            return
        }
        guard let committedRemoval = commitConnectionRemoval(
            connectionID: id,
            expectedIdentity: ObjectIdentifier(connection as AnyObject),
            expectedLifecycleGeneration: generation
        ) else {
            connectionLog("softDisconnectConnection: \(id) cleanup already in progress; ignoring duplicate call")
            return
        }
        connectionLog("Soft-disconnecting connection \(id) reason=\(reason.rawValue)")
        #if DEBUG
            debugRecordConnectionEvent("soft_disconnected", connectionID: id, reason: reason.rawValue)
        #endif
        let closeContext = MCPConnectionCloseContext(
            reason: reason.rawValue,
            initiator: .app,
            errorDescription: message
        )
        persistAcceptedSocketTerminalRecord(connectionID: id, context: closeContext)
        await connection.stop()
        await removeConnection(
            id, committedRemoval: committedRemoval, connectionAlreadyStopped: true, context: closeContext
        )
    }

    func currentBootstrapReplacementConnectionID(forSessionToken token: String) -> UUID? {
        guard let connectionID = connectionIDBySessionToken[token] else { return nil }
        guard connections[connectionID] != nil else {
            if connectionIDBySessionToken[token] == connectionID {
                invalidateBootstrapReplacementCredits(
                    sessionToken: token,
                    predecessorConnectionID: connectionID
                )
                sessionTokenBindingGeneration[token, default: 0] &+= 1
                connectionIDBySessionToken.removeValue(forKey: token)
            }
            return nil
        }
        guard !connectionsBeingRemoved.contains(connectionID) else { return nil }
        return connectionID
    }

    /// Returns the existing connection ID for a given session token, if any.
    func existingConnectionID(forSessionToken token: String) -> UUID? {
        if let id = connectionIDBySessionToken[token],
           !connectionsBeingRemoved.contains(id),
           let mgr = connections[id],
           !mgr.isFilesystemBacked
        {
            return id
        }
        // Fallback scan in case mapping got out of sync.
        for (id, mgr) in connections {
            if mgr.isFilesystemBacked || connectionsBeingRemoved.contains(id) {
                continue
            }
            let stored = capabilityTokenByConnection[id] ?? mgr.capabilityToken
            if stored == token {
                bindSessionToken(token, to: id)
                return id
            }
        }
        if let staleConnectionID = connectionIDBySessionToken[token] {
            invalidateBootstrapReplacementCredits(
                sessionToken: token,
                predecessorConnectionID: staleConnectionID
            )
            sessionTokenBindingGeneration[token, default: 0] &+= 1
            connectionIDBySessionToken.removeValue(forKey: token)
        }
        return nil
    }

    /// Binds a session token to a connection for fast lookup and routing persistence.
    func bindSessionToken(_ token: String, to connectionID: UUID) {
        if connectionIDBySessionToken[token] != connectionID {
            invalidateBootstrapReplacementCredits(sessionToken: token)
            sessionTokenBindingGeneration[token, default: 0] &+= 1
        }
        connectionIDBySessionToken[token] = connectionID
        capabilityTokenByConnection[connectionID] = token
    }

    /// Removes session-token mappings for a connection.
    func unbindSessionToken(_ token: String?, forConnectionID id: UUID) {
        guard let token else {
            capabilityTokenByConnection.removeValue(forKey: id)
            return
        }
        if connectionIDBySessionToken[token] == id {
            invalidateBootstrapReplacementCredits(
                sessionToken: token,
                predecessorConnectionID: id
            )
            sessionTokenBindingGeneration[token, default: 0] &+= 1
            connectionIDBySessionToken.removeValue(forKey: token)
        }
        capabilityTokenByConnection.removeValue(forKey: id)
    }

    /// Returns the session token for a connection (from capability token cache or connection itself).
    func sessionToken(for connectionID: UUID) -> String? {
        capabilityTokenByConnection[connectionID] ?? connections[connectionID]?.capabilityToken
    }

    func persistAcceptedSocketTerminalRecord(
        connectionID: UUID,
        context: MCPConnectionCloseContext
    ) {
        guard connections[connectionID] != nil || connectionsBeingRemoved.contains(connectionID) else { return }
        transportTerminalConnections.insert(connectionID)
        guard let peerPID = bootstrapObservedPeerPIDByConnectionID[connectionID] else { return }

        let candidate = MCPTerminalRecord(
            layer: .appAcceptedSocket,
            initiator: context.initiator,
            reason: context.reason,
            sessionToken: sessionToken(for: connectionID),
            localPID: Int(getpid()),
            peerPID: peerPID,
            appConnectionID: connectionID,
            connectionGeneration: connectionLifecycleGenerationByID[connectionID],
            errno: context.errno,
            errorDescription: context.errorDescription,
            toolName: context.toolExecution?.toolName,
            invocationID: context.toolExecution?.invocationID,
            elapsedMilliseconds: context.toolExecution?.elapsedMilliseconds,
            handlerPhase: context.toolExecution?.handlerPhase,
            handlerPhaseAgeMilliseconds: context.toolExecution?.handlerPhaseAgeMilliseconds,
            executionDeadlineMilliseconds: context.toolExecution?.executionDeadlineMilliseconds,
            cleanupGraceMilliseconds: context.toolExecution?.cleanupGraceMilliseconds
        )
        var claim = terminalRecordClaimsByConnectionID[connectionID] ?? MCPFirstTerminalRecordClaim()
        // First terminal cause wins, including a generic peer/transport cause that
        // races ahead of watchdog attribution. Durable records are never enriched later.
        guard let record = claim.claim(candidate) else { return }
        terminalRecordClaimsByConnectionID[connectionID] = claim

        #if DEBUG
            let terminalRecordDirectoryURL = debugTerminalRecordDirectoryURLForTesting
                ?? MCPFilesystemConstants.eventsDirectoryURL()
        #else
            let terminalRecordDirectoryURL = MCPFilesystemConstants.eventsDirectoryURL()
        #endif
        if MCPTerminalRecordStore.writeBestEffort(
            record,
            to: terminalRecordDirectoryURL
        ) != nil {
            claim.markPersisted()
            terminalRecordClaimsByConnectionID[connectionID] = claim
        }
    }

    /// Handles connection replacement when a new connection registers with the same runID.
    /// Uses soft-disconnect for same-session replacements to avoid blocking legitimate reconnects.
    func handleConnectionReplaced(
        existing oldID: UUID,
        by newID: UUID,
        runID: UUID,
        message: String? = nil
    ) async {
        let oldToken = sessionToken(for: oldID)
        let newToken = sessionToken(for: newID)

        // If both tokens exist and are equal, this is a reconnect churn from the same CLI.
        // Soft-disconnect the old connection without kill signals or session blocking.
        if let oldToken, let newToken, oldToken == newToken {
            connectionLog("RunID \(runID) collision: same session (\(oldToken.prefix(8))…) - soft-disconnect old=\(oldID) for new=\(newID)")
            await softDisconnectConnection(oldID, reason: .connectionReplaced, message: message)
            return
        }

        // Different session or unknown: treat as true replacement (kill old session)
        connectionLog("RunID \(runID) collision: different session - hard-terminate old=\(oldID) (token=\(oldToken?.prefix(8) ?? "nil")) for new=\(newID) (token=\(newToken?.prefix(8) ?? "nil"))")
        let hardSemantics = TerminationSemantics(
            writeKillSignal: true,
            markSessionKilled: true,
            markClientUserKilled: false
        )
        await terminateConnection(oldID, reason: .connectionReplaced, message: message, semanticsOverride: hardSemantics)
    }

    /// Captured before a committed handover removes the old socket's live run mapping.
    /// This receipt is only read by teardown and carries no routing admission.
    struct DisplacedRunTeardownReceipt {
        let socket: MCPRunCatalogSocketIncarnation
        let runID: UUID
        let purpose: MCPRunPurpose
        let windowID: Int
        let routeOwner: MCPHostRouteResources?
    }

    /// A displaced child may outlive both its mapping and the replacement task.
    /// Drain only the exact registration's discovery sockets. A successor may
    /// already be using the same provider session, so never block that session.
    func drainWindowDiscoveryChildren(ownedBy receipt: MCPRunRoutingCleanupReceipt) async {
        guard receipt.managerIdentity == ObjectIdentifier(self), receipt.routeOwner?.identity.kind == .legacyWindow else { return }
        let children = runCleanupOwnershipByConnectionID.compactMap { id, owner in
            owner.policyID == receipt.policyID ? runCatalogSocketIncarnation(for: id) : nil
        }
        for child in children {
            let id = child.connectionID
            guard runCatalogSocketIsCurrent(child),
                  runCleanupOwnershipByConnectionID[id]?.policyID == receipt.policyID,
                  runPurposeByConnection[id] == .discoverRun,
                  runIDByConnectionID[id] == receipt.runID || displacedRunTeardownByConnectionID[id]?.socket == child
            else { continue }
            await softDisconnectConnection(id, reason: .runCompleted, message: "discovery registration ended")
        }
    }

    func schedulePendingPolicyConnectionReplacement(
        _ token: MCPServerViewModel.PendingPolicyRunIDMappingToken,
        windowID: Int,
        registration: MCPRunRoutingCleanupReceipt? = nil
    ) {
        guard let displacedConnectionID = token.displacedConnectionID else { return }
        if runIDByConnectionID[displacedConnectionID] == token.runID {
            // The token displaces a connection on these exact route bindings. Retain the
            // owner here so teardown never resolves it through a later policy for the run.
            let originatingOwner = registration?.routeOwner
            if token.displacedConnectionRunID == token.runID,
               originatingOwner == nil || runCleanupOwnershipByConnectionID[displacedConnectionID]?.policyID == token.displacedCleanupOwnership?.policyID,
               let connection = connections[displacedConnectionID],
               let generation = connectionLifecycleGenerationByID[displacedConnectionID]
            {
                displacedRunTeardownByConnectionID[displacedConnectionID] = .init(
                    socket: .init(
                        connectionID: displacedConnectionID, connectionIdentity: ObjectIdentifier(connection),
                        lifecycleGeneration: generation
                    ),
                    runID: token.runID,
                    purpose: runPurposeByConnection[displacedConnectionID] ?? .unknown,
                    windowID: windowID,
                    routeOwner: originatingOwner
                )
            }
            runIDByConnectionID.removeValue(forKey: displacedConnectionID)
            antigravityToolListPacer.dropWaiters(connectionID: displacedConnectionID)
            advanceRunCatalogCausalWatermark(for: token.runID)
        }
        #if DEBUG
            debugPendingPolicyReplacementSchedules.append((
                existing: displacedConnectionID,
                replacement: token.connectionID,
                runID: token.runID
            ))
        #endif
        Task {
            await ServerNetworkManager.shared.handlePendingPolicyConnectionReplacement(
                token,
                windowID: windowID,
                registration: registration
            )
        }
    }

    private func handlePendingPolicyConnectionReplacement(
        _ token: MCPServerViewModel.PendingPolicyRunIDMappingToken,
        windowID: Int,
        registration: MCPRunRoutingCleanupReceipt? = nil
    ) async {
        guard let displacedConnectionID = token.displacedConnectionID else { return }
        if let registration, registration.routeOwner != nil, !ownsRunRegistration(registration) { return }
        let replacementStillOwnsRun = await MainActor.run {
            if let registration, let routeOwner = registration.routeOwner {
                return !registration.isConsumed && routeOwner.runRouteBindings.isCurrent(token)
                    && routeOwner.runRouteBindings.connectionIDToRunID[displacedConnectionID] == nil
            }
            guard let window = WindowStatesManager.shared.window(withID: windowID) else { return false }
            return window.mcpServer.isCurrentPendingPolicyRunIDMapping(route: window.mcpServer.routeResources, token)
                && window.mcpServer.runRouteBindings.connectionIDToRunID[displacedConnectionID] == nil
        }
        if let registration, registration.routeOwner != nil {
            guard ownsRunRegistration(registration),
                  runCleanupOwnershipByConnectionID[displacedConnectionID]?.policyID == token.displacedCleanupOwnership?.policyID
            else { return }
        }
        guard replacementStillOwnsRun else {
            connectionLog("Skipping stale pending-policy replacement old=\(displacedConnectionID) new=\(token.connectionID) runID=\(token.runID)")
            return
        }
        await handleConnectionReplaced(
            existing: displacedConnectionID,
            by: token.connectionID,
            runID: token.runID,
            message: "Connection replaced by new connection for same runID"
        )
    }

    func recordTransportIngressTerminal(
        connectionID: UUID,
        clientName: String?,
        sessionToken: String?,
        snapshot: MCPTransportIngressSnapshot,
        closeSnapshot: MCPTransportCloseSnapshot
    ) {
        persistAcceptedSocketTerminalRecord(
            connectionID: connectionID,
            context: MCPConnectionCloseContext(transport: closeSnapshot)
        )
        if snapshot.terminalCause == .receiveBufferOverflow {
            log.error(
                "MCP connection \(connectionID) ingress terminated: cause=\(closeSnapshot.cause.rawValue) capacity=\(snapshot.receiveBufferCapacity) highWaterMark=\(snapshot.receiveBufferHighWaterMark)"
            )
        } else {
            connectionLog(
                "MCP connection \(connectionID) transport terminated: cause=\(closeSnapshot.cause.rawValue)"
            )
        }
        #if DEBUG
            if let runID = runIDByConnectionID[connectionID],
               runPurposeByConnection[connectionID] == .discoverRun
            {
                debugRecordRunRoutingEvent(
                    runID: runID,
                    event: "context_builder.transport_close_accepted",
                    connectionID: connectionID,
                    fields: [
                        "cause": closeSnapshot.cause.rawValue,
                        "initiator": closeSnapshot.initiator.rawValue
                    ]
                )
            }
            let retained = DebugRetainedTransportIngress(
                snapshot: snapshot,
                clientName: clientName,
                sessionToken: sessionToken
            )
            debugRetainedTransportIngressByConnectionID[connectionID] = retained
            debugRetainedTransportIngressOrder.removeAll { $0 == connectionID }
            debugRetainedTransportIngressOrder.append(connectionID)
            while debugRetainedTransportIngressOrder.count > debugRetainedTransportIngressLimit {
                let expiredID = debugRetainedTransportIngressOrder.removeFirst()
                debugRetainedTransportIngressByConnectionID.removeValue(forKey: expiredID)
                debugRecordedTransportTerminalConnectionIDs.remove(expiredID)
            }
            if debugRecordedTransportTerminalConnectionIDs.insert(connectionID).inserted {
                debugRecordConnectionEvent(
                    "transport_terminal",
                    connectionID: connectionID,
                    reason: closeSnapshot.cause.rawValue,
                    clientName: clientName,
                    sessionToken: sessionToken,
                    transportIngress: snapshot
                )
            }
        #endif
    }

    func abortConnectionForExecutionWatchdog(
        _ id: UUID,
        toolName: String,
        invocationID: UUID,
        elapsedMilliseconds: Double,
        handlerPhase: MCPToolExecutionHandlerPhaseSnapshot?,
        handlerPhaseAgeMilliseconds: Double?,
        executionDeadlineMilliseconds: Double?,
        cleanupGraceMilliseconds: Double?
    ) async {
        guard executionWatchdogTerminalConnections.insert(id).inserted else { return }
        MCPLifecycleDiagnostics.shared.record(.watchdogAbort, connectionID: id, invocationID: invocationID)
        let activeToolExecutionScopeCount = activeToolScopeIDs(ownedBy: id).values.reduce(0) { $0 + $1.count }
        let limiterDiagnostics = await callLimiters[id]?.executionWatchdogDiagnostics()
        let phaseDescription = handlerPhase.map {
            "\($0.phase.rawValue):\($0.transition.rawValue) entered_ms=\(String(format: "%.3f", $0.elapsedMilliseconds)) age_ms=\(String(format: "%.3f", handlerPhaseAgeMilliseconds ?? 0))"
        } ?? "unreported"
        log.error(
            "MCP execution watchdog abort connection_id=\(id) tool=\(toolName) invocation_id=\(invocationID) elapsed_ms=\(String(format: "%.3f", elapsedMilliseconds)) handler_phase=\(phaseDescription) connection_in_flight_request_count=\(limiterDiagnostics?.admittedCallCount ?? 0) active_tool_execution_scope_count=\(activeToolExecutionScopeCount)"
        )
        connectionLog("Execution watchdog marked connection terminal: \(id)")
        #if DEBUG
            debugRecordConnectionEvent(
                "tool_execution_watchdog_abort",
                connectionID: id,
                reason: "tool_execution_watchdog"
            )
        #endif
        let closeContext = MCPConnectionCloseContext(
            reason: "tool_execution_watchdog",
            initiator: .app,
            errorDescription: "Unresponsive tool execution exceeded the watchdog deadline",
            toolExecution: MCPTerminalToolExecutionContext(
                toolName: toolName,
                invocationID: invocationID,
                elapsedMilliseconds: elapsedMilliseconds,
                handlerPhase: handlerPhase?.phase.rawValue,
                handlerPhaseAgeMilliseconds: handlerPhaseAgeMilliseconds,
                executionDeadlineMilliseconds: executionDeadlineMilliseconds,
                cleanupGraceMilliseconds: cleanupGraceMilliseconds
            )
        )
        persistAcceptedSocketTerminalRecord(connectionID: id, context: closeContext)

        let connection: (any MCPServerConnection)? = if let registeredConnection = connections[id] {
            registeredConnection
        } else {
            #if DEBUG
                debugExecutionWatchdogAbortTargets[id]
            #else
                nil
            #endif
        }
        guard let connection else { return }
        // Before the peer can learn of the abort: its replacement may arrive immediately.
        MCPWatchdogReplacementAdmission.queue(for: id, in: self)
        await connection.abortForExecutionWatchdog(context: MCPExecutionWatchdogTerminalContext(
            reason: closeContext.reason,
            toolName: toolName,
            handlerPhase: handlerPhase?.phase.rawValue ?? "unreported",
            invocationID: invocationID
        ))
        Task { [weak self] in
            await self?.removeConnection(id, context: closeContext)
        }
    }

    struct CommittedConnectionRemoval {
        let connectionID: UUID
        let connectionIdentity: ObjectIdentifier
        let lifecycleGeneration: UInt64
        let connection: any MCPServerConnection
        #if DEBUG
            let debugOperationToken = UUID()
        #endif
    }

    func commitConnectionRemoval(
        connectionID: UUID,
        expectedIdentity: ObjectIdentifier,
        expectedLifecycleGeneration: UInt64
    ) -> CommittedConnectionRemoval? {
        guard !connectionsBeingRemoved.contains(connectionID),
              connectionLifecycleGenerationByID[connectionID] == expectedLifecycleGeneration,
              let connection = connections[connectionID],
              ObjectIdentifier(connection as AnyObject) == expectedIdentity
        else { return nil }
        connectionsBeingRemoved.insert(connectionID)
        invalidateBootstrapReplacementCredits(predecessorConnectionID: connectionID)
        antigravityToolListPacer.dropWaiters(connectionID: connectionID)
        toolListChangedDeliveries.cancel(connectionID: connectionID)
        let removal = CommittedConnectionRemoval(
            connectionID: connectionID,
            connectionIdentity: expectedIdentity,
            lifecycleGeneration: expectedLifecycleGeneration,
            connection: connection
        )
        #if DEBUG
            debugConnectionRemovalOperations[connectionID] = DebugConnectionRemovalOperation(
                token: removal.debugOperationToken
            )
        #endif
        return removal
    }

    @MainActor
    private static func finishReadFileAutoSelectionAndRemoveTabContext(
        connectionID: UUID,
        clientName: String?,
        assignedWindowID: Int?,
        contextBuilderRunID: UUID?,
        detachContextBuilderRunID: UUID?,
        independentOwner: MCPHostRouteResources?,
        closeContext: MCPConnectionCloseContext,
        responseDeliverySnapshot: MCPResponseDeliverySnapshot?
    ) async -> Bool {
        if let independentOwner, independentOwner.identity.kind == .independent {
            guard let runID = detachContextBuilderRunID, let run = independentOwner.contextBuilderRuns[runID] else { return false }
            return run.detach(connectionID: connectionID, close: closeContext, delivery: responseDeliverySnapshot)
        }
        let windows = WindowStatesManager.shared.allWindows
        let targets: [WindowState]
        let cleanupWindowID: Int?
        if let assignedWindowID,
           let assignedWindow = windows.first(where: { $0.windowID == assignedWindowID })
        {
            targets = [assignedWindow]
            cleanupWindowID = assignedWindowID
        } else {
            targets = windows
            cleanupWindowID = nil
        }

        for state in targets {
            await state.mcpServer.finishReadFileAutoSelectionForConnectionTeardown(
                route: state.mcpServer.routeResources,
                connectionID: connectionID
            )
        }
        var didDetachContextBuilderContext = false
        if let detachContextBuilderRunID {
            for state in targets {
                didDetachContextBuilderContext = state.mcpServer.detachContextBuilderTabContextForDiscoveryTeardown(
                    route: state.mcpServer.routeResources,
                    connectionID: connectionID,
                    runID: detachContextBuilderRunID
                ) || didDetachContextBuilderContext
            }
        }
        for state in targets {
            state.mcpServer.removeTabContext(
                route: state.mcpServer.routeResources,
                forConnectionID: connectionID,
                clientName: clientName,
                windowID: cleanupWindowID,
                runID: nil
            )
        }
        if let contextBuilderRunID {
            let isOrderlyPeerEOF = closeContext.reason == MCPTransportTerminalCause.peerEOF.rawValue
                && closeContext.initiator == .peer
            for state in targets {
                let wasDetached = state.mcpServer.isDetachedContextBuilderConnection(
                    route: state.mcpServer.routeResources,
                    connectionID: connectionID,
                    runID: contextBuilderRunID
                )
                let outcome: ContextBuilderTeardownPublicationOutcome = if wasDetached {
                    if isOrderlyPeerEOF {
                        .peerEOFDetached
                    } else if responseDeliverySnapshot?.acceptedRequestsFullyResponded == true {
                        .detachedAfterResponseDeliveryDrained(reason: closeContext.reason)
                    } else {
                        .detachedWithoutOrderlyPeerEOF(reason: closeContext.reason)
                    }
                } else {
                    .resolvedWithoutPeerEOFDetachment(reason: closeContext.reason)
                }
                state.mcpServer.contextBuilderTeardownPublicationCoordinator.publish(
                    outcome,
                    runID: contextBuilderRunID,
                    connectionID: connectionID
                )
            }
        }
        return didDetachContextBuilderContext
    }

    func removeConnection(
        _ id: UUID,
        context: MCPConnectionCloseContext = .cleanupUnspecified
    ) async {
        _ = await removeConnection(
            id,
            committedRemoval: nil,
            connectionAlreadyStopped: false,
            context: context
        )
    }

    @discardableResult
    func removeConnection(
        _ id: UUID,
        committedRemoval: CommittedConnectionRemoval?,
        connectionAlreadyStopped: Bool,
        context: MCPConnectionCloseContext
    ) async -> Bool {
        if let committedRemoval {
            guard committedRemoval.connectionID == id,
                  connectionsBeingRemoved.contains(id),
                  connectionLifecycleGenerationByID[id] == committedRemoval.lifecycleGeneration,
                  let connection = connections[id],
                  ObjectIdentifier(connection as AnyObject) == committedRemoval.connectionIdentity
            else {
                #if DEBUG
                    debugFinishConnectionRemoval(id, token: committedRemoval.debugOperationToken)
                #endif
                return false
            }
        } else {
            guard !connectionsBeingRemoved.contains(id) else {
                connectionLog("removeConnection: \(id) cleanup already in progress; ignoring duplicate call")
                return false
            }
        }

        // Idempotent guard – if already gone, do nothing (and do not log)
        guard connections[id] != nil
            || connectionTasks[id] != nil
            || pendingConnections[id] != nil
            || callLimiters[id] != nil
        else {
            connectionLog("removeConnection: \(id) already removed; ignoring duplicate call")
            connectionsBeingRemoved.remove(id)
            displacedRunTeardownByConnectionID.removeValue(forKey: id)
            #if DEBUG
                if let committedRemoval {
                    debugFinishConnectionRemoval(id, token: committedRemoval.debugOperationToken)
                }
            #endif
            return false
        }

        if committedRemoval == nil {
            connectionsBeingRemoved.insert(id)
            invalidateBootstrapReplacementCredits(predecessorConnectionID: id)
        }
        antigravityToolListPacer.dropWaiters(connectionID: id)
        toolListChangedDeliveries.cancel(connectionID: id)
        #if DEBUG
            let debugRemovalToken = committedRemoval?.debugOperationToken ?? UUID()
            if committedRemoval == nil {
                debugConnectionRemovalOperations[id] = DebugConnectionRemovalOperation(token: debugRemovalToken)
            }
        #endif
        defer {
            connectionsBeingRemoved.remove(id)
            #if DEBUG
                debugFinishConnectionRemoval(id, token: debugRemovalToken)
            #endif
        }

        MCPLifecycleDiagnostics.shared.record(.removalStarted, connectionID: id)

        // Claim and persist the first terminal cause before any suspension.
        // Later termination/watchdog cleanup must not overwrite the event that
        // actually initiated removal.
        persistAcceptedSocketTerminalRecord(connectionID: id, context: context)

        // Capture run ownership before any suspension or connection-dictionary cleanup.
        // A discovery child can finish successfully and then disappear through several
        // transport shapes (server terminate, write hangup/stall, read error, TTL, etc.).
        // Preserve its final tab context for commit whenever the connection still has
        // authoritative discover-run ownership; cancellation/staleness is enforced later
        // by the commit path's isStillCurrent checks.
        let removedConnectionGeneration = connectionLifecycleGenerationByID[id]
        let liveRunID = runIDByConnectionID[id]
        let displacedRun: DisplacedRunTeardownReceipt? = if let receipt = displacedRunTeardownByConnectionID.removeValue(forKey: id),
                                                            liveRunID == nil,
                                                            receipt.socket.lifecycleGeneration == removedConnectionGeneration,
                                                            receipt.socket.connectionIdentity == connections[id].map(ObjectIdentifier.init)
        {
            receipt
        } else {
            nil
        }
        let independentOwner = displacedRun?.routeOwner ?? ownedRunRoutingRegistration(for: id)?.routeOwner
        let cleanupRunPurpose = displacedRun?.purpose ?? runPurposeByConnection[id] ?? .unknown
        let cleanupRunID = liveRunID ?? displacedRun?.runID

        // Fence this exact connection generation in the domain host before any
        // cleanup suspension can let a parked invocation cross final admission.
        var catalogCleanupRunID = cleanupRunID
        if let cleanupRunID {
            let observed = runCatalogObservationByRunID[cleanupRunID]?.routeToken
            let anotherLiveConnection = runIDByConnectionID.contains {
                $0.key != id && $0.value == cleanupRunID && runCatalogSocketIncarnation(for: $0.key) != nil
            }
            // Handover already retracted the old catalog. Late socket cleanup must not
            // disturb a successor's samples or waiters, even before its first tools/list.
            if displacedRun != nil, anotherLiveConnection {
                catalogCleanupRunID = nil
            } else if !anotherLiveConnection || (observed?.connectionID == id && observed?.connectionLifecycleGeneration == removedConnectionGeneration) {
                advanceRunCatalogCausalWatermark(for: cleanupRunID)
            }
        }
        if let removedConnectionGeneration {
            await domainHost.cancelInvocations(
                connectionID: id,
                connectionGeneration: removedConnectionGeneration
            )
        }

        if let catalogCleanupRunID, let removedConnectionGeneration {
            await terminateRunCatalogObservation(
                runID: catalogCleanupRunID,
                ownedByConnectionID: id,
                lifecycleGeneration: removedConnectionGeneration
            )
        }
        let detachContextBuilderRunID: UUID? = cleanupRunPurpose == .discoverRun ? cleanupRunID : nil
        let responseDeliverySnapshot = await connections[id]?.responseDeliverySnapshot()

        // Always drop any lingering bootstrap reservation (commit/rollback should handle it,
        // but this is a leak safety-net for edge cases)
        if let reservation = bootstrapReservations.removeValue(forKey: id) {
            releaseBootstrapAdmissionClaim(
                sessionToken: reservation.sessionToken,
                connectionID: id,
                lifecycleGeneration: reservation.lifecycleGeneration
            )
            closeTransferredBootstrapSocket(
                connectionID: id,
                lifecycleGeneration: reservation.lifecycleGeneration
            )
            await reservation.committingConnection?.stop()
        }

        connectionLog("Removing connection: \(id)")

        let limiters = callLimiters.removeValue(forKey: id)
        await limiters?.cancelAll()

        let assignedWindowID = displacedRun?.windowID ?? presentationWindowByConnection[id]
        let cleanupClientID = clientIDByConnection[id]
        let cleanupClientName = pendingConnections[id] ?? cleanupClientID
        let sessionToken = capabilityTokenByConnection[id] ?? connections[id]?.capabilityToken
        #if DEBUG
            debugRecordConnectionEvent(
                "removed",
                connectionID: id,
                reason: context.reason,
                clientName: cleanupClientName,
                sessionToken: sessionToken,
                windowID: assignedWindowID
            )
        #endif

        setConnectionRestrictedTools(nil, for: id)
        setConnectionAdditionalTools(nil, for: id)
        setConnectionRunPurpose(nil, for: id)
        setConnectionRunID(nil, for: id)
        pendingPolicyApplicationIDByConnectionID.removeValue(forKey: id)
        resolvedPresentationWindowByConnection.removeValue(forKey: id)
        setConnectionPreassigned(false, for: id)
        policyGenerationByConnectionID.removeValue(forKey: id)
        windowCountAtConnectionTime.removeValue(forKey: id)
        identityContextByConnection.removeValue(forKey: id)

        let cancelledToolCount = await cancelActiveToolsOwnedByConnection(
            id,
            reason: context.reason
        )
        MCPLifecycleDiagnostics.shared.record(.ownedToolsCancelled, connectionID: id)
        if cancelledToolCount > 0 {
            connectionLog("Cancelled \(cancelledToolCount) active tool execution(s) owned by disconnected connection \(id)")
        }

        let finalResponseDeliverySnapshot =
            await connections[id]?.responseDeliverySnapshot() ?? responseDeliverySnapshot
        let didDetachContextBuilderContext = await Self.finishReadFileAutoSelectionAndRemoveTabContext(
            connectionID: id,
            clientName: cleanupClientName,
            assignedWindowID: assignedWindowID,
            contextBuilderRunID: cleanupRunPurpose == .discoverRun ? cleanupRunID : nil,
            detachContextBuilderRunID: detachContextBuilderRunID, independentOwner: independentOwner,
            closeContext: context,
            responseDeliverySnapshot: finalResponseDeliverySnapshot
        )
        #if DEBUG
            if cleanupRunPurpose == .discoverRun, let cleanupRunID {
                debugRecordRunRoutingEvent(
                    runID: cleanupRunID,
                    event: didDetachContextBuilderContext
                        ? "context_builder.tab_context_detach_published"
                        : "context_builder.teardown_resolved_without_detach",
                    connectionID: id,
                    fields: [
                        "cause": context.reason,
                        "initiator": context.initiator.rawValue,
                        "detached": String(didDetachContextBuilderContext)
                    ]
                )
            }
        #endif
        presentationWindowByConnection[id] = nil

        // Stop the connection manager unless the exact committed owner was already stopped
        // before entering cleanup (bootstrap predecessor handoff).
        if !connectionAlreadyStopped, let connectionManager = connections[id] {
            await connectionManager.stop()
        }

        MCPLifecycleDiagnostics.shared.record(.connectionStopped, connectionID: id)

        // Cancel any associated tasks
        if let task = connectionTasks[id] {
            task.cancel()
        }

        // Remove from all collections
        connections.removeValue(forKey: id)
        connectionLifecycleGenerationByID.removeValue(forKey: id)
        runCatalogListSuccessByConnectionID.removeValue(forKey: id)
        bootstrapClaimedPIDByConnectionID.removeValue(forKey: id)
        bootstrapObservedPeerPIDByConnectionID.removeValue(forKey: id)
        bootstrapRunBindingTicketByConnectionID.removeValue(forKey: id)
        agentsMapApprovedPeers.removeValue(forKey: id)
        automaticAgentAdmissions.removeValue(forKey: id)
        connectionTasks.removeValue(forKey: id)
        pendingConnections.removeValue(forKey: id)
        connectionStats.removeValue(forKey: id)
        // Note: run-scoped tool event observers are cleaned up when the discovery run completes,
        // not when an individual connection is removed.
        // Note: connectionIDToRunID mapping is managed by MCPServerViewModel, not here

        // Release admission slot & limiter
        if let clientID = clientIDByConnection[id] {
            var set = activeConnectionsByClient[clientID] ?? []
            set.remove(id)
            if set.isEmpty {
                activeConnectionsByClient.removeValue(forKey: clientID)
            } else {
                activeConnectionsByClient[clientID] = set
            }
            clientIDByConnection.removeValue(forKey: id)
        }
        // Clean up routing metadata before any bounded drain wait so the disconnected
        // connection cannot remain discoverable while an active owner ignores cancellation.
        unbindSessionToken(sessionToken, forConnectionID: id)
        terminalRecordClaimsByConnectionID.removeValue(forKey: id)
        transportTerminalConnections.remove(id)

        if let limiters {
            let results = await limiters.waitUntilIdle(
                timeout: MCPTimeoutPolicy.boundedToolCancellationCleanupGrace
            )
            for (lane, drained) in results where !drained {
                connectionLog(
                    "Connection limiter cleanup grace expired; detached active owner may settle later: \(id) lane=\(lane.rawValue)"
                )
            }
        }

        // Removal is terminal for this connection ID. Sweep any scope that raced the initial
        // cancellation snapshot; exact deferred completions remain harmless no-ops.
        _ = removeActiveToolScopes(activeToolScopeIDs(ownedBy: id))

        MCPLifecycleDiagnostics.shared.record(.removalFinished, connectionID: id)

        // Notify dashboard of connection removal
        emitDashboardUpdate()
        return true
    }

    // Reads the cached TCP client name from all CLI instance cache files.
    // (Legacy TCP transport has been removed; this helper now returns nil.)
    // - Parameter remotePort: The remote port from the incoming connection for precise matching
    // - Returns: Always nil now that TCP transport and cache files are deprecated
}
