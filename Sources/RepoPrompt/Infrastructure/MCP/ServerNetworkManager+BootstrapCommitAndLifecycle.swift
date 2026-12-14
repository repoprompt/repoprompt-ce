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
    func commitAcceptedBootstrapConnection(
        connectionID: UUID,
        lifecycleGeneration admissionLifecycleGeneration: UInt64,
        sessionToken: String,
        processIdentity: BootstrapClientProcessIdentity,
        clientName: String?
    ) async {
        let clientPid = processIdentity.admissionPID
        guard let reservation = bootstrapReservations[connectionID],
              reservation.lifecycleGeneration == admissionLifecycleGeneration,
              !reservation.isCommitting,
              isCurrentLifecycle(admissionLifecycleGeneration)
        else {
            closeTransferredBootstrapSocket(
                connectionID: connectionID,
                lifecycleGeneration: admissionLifecycleGeneration
            )
            if isRunningState {
                log.warning("commitAcceptedBootstrapConnection: no current reservation found for \(connectionID) while running")
            }
            return
        }
        guard Date().timeIntervalSince(reservation.createdAt) < bootstrapReservationTTL,
              isCurrentBootstrapCommit(
                  connectionID: connectionID,
                  lifecycleGeneration: admissionLifecycleGeneration
              )
        else {
            await abandonPendingBootstrapCommit(
                connectionID: connectionID,
                lifecycleGeneration: admissionLifecycleGeneration,
                reason: "reservation expired or invalid before commit"
            )
            return
        }

        guard let committedFD = transferredBootstrapSockets.claim(
            connectionID: connectionID,
            lifecycleGeneration: admissionLifecycleGeneration
        ) else {
            await abandonPendingBootstrapCommit(
                connectionID: connectionID,
                lifecycleGeneration: admissionLifecycleGeneration,
                reason: "transferred fd missing before preparation"
            )
            return
        }

        let preparedConnection: BootstrapSocketConnectionManager
        do {
            preparedConnection = try prepareBootstrapConnection(
                connectionID: connectionID,
                sessionToken: sessionToken,
                clientPid: clientPid,
                observedKernelPeerPID: processIdentity.observedKernelPID,
                runBindingTicket: processIdentity.runBindingTicket,
                clientName: clientName,
                clientFD: committedFD
            )
        } catch {
            log.error("Failed to prepare bootstrap connection manager \(connectionID): \(String(describing: error))")
            await abandonPendingBootstrapCommit(
                connectionID: connectionID,
                lifecycleGeneration: admissionLifecycleGeneration,
                reason: "connection preparation failed"
            )
            return
        }

        guard var committingReservation = bootstrapReservations[connectionID],
              committingReservation.lifecycleGeneration == admissionLifecycleGeneration,
              !committingReservation.isCommitting,
              isCurrentLifecycle(admissionLifecycleGeneration),
              isCurrentBootstrapAdmissionClaim(
                  sessionToken: sessionToken,
                  connectionID: connectionID,
                  lifecycleGeneration: admissionLifecycleGeneration
              )
        else {
            await preparedConnection.stop()
            await abandonPendingBootstrapCommit(
                connectionID: connectionID,
                lifecycleGeneration: admissionLifecycleGeneration,
                reason: "reservation invalidated during preparation"
            )
            return
        }
        committingReservation.committingConnection = preparedConnection
        bootstrapReservations[connectionID] = committingReservation

        guard isCurrentBootstrapCommit(
            connectionID: connectionID,
            lifecycleGeneration: admissionLifecycleGeneration,
            preparedConnection: preparedConnection
        ) else {
            await abandonPendingBootstrapCommit(
                connectionID: connectionID,
                lifecycleGeneration: admissionLifecycleGeneration,
                reason: "commit invalidated before publication"
            )
            return
        }

        let committedPredecessorRemoval: CommittedConnectionRemoval?
        if let replacementCredit = committingReservation.replacementCredit {
            guard isValidBootstrapReplacementCredit(
                replacementCredit,
                reservationConnectionID: connectionID,
                reservationLifecycleGeneration: admissionLifecycleGeneration
            ),
                let committedRemoval = commitConnectionRemoval(
                    connectionID: replacementCredit.predecessorConnectionID,
                    expectedIdentity: replacementCredit.predecessorConnectionIdentity,
                    expectedLifecycleGeneration: replacementCredit.predecessorLifecycleGeneration
                )
            else {
                await abandonPendingBootstrapCommit(
                    connectionID: connectionID,
                    lifecycleGeneration: admissionLifecycleGeneration,
                    reason: "replacement predecessor fence invalidated"
                )
                return
            }
            committedPredecessorRemoval = committedRemoval
        } else {
            guard existingConnectionID(forSessionToken: sessionToken) == nil else {
                await abandonPendingBootstrapCommit(
                    connectionID: connectionID,
                    lifecycleGeneration: admissionLifecycleGeneration,
                    reason: "session rebound without exact replacement credit"
                )
                return
            }
            committedPredecessorRemoval = nil
        }

        // From exact predecessor-removal commitment through successor publication and
        // reservation consumption there is no suspension. A hung predecessor stop can no
        // longer retain the successor FD inside a non-expiring committing reservation.
        guard registerAndStartBootstrapConnection(
            connectionID: connectionID,
            lifecycleGeneration: admissionLifecycleGeneration,
            sessionToken: sessionToken,
            processIdentity: processIdentity,
            clientName: clientName,
            manager: preparedConnection
        ) else {
            if let committedPredecessorRemoval {
                _ = rollbackCommittedConnectionRemoval(committedPredecessorRemoval)
            }
            await abandonPendingBootstrapCommit(
                connectionID: connectionID,
                lifecycleGeneration: admissionLifecycleGeneration,
                reason: "registration context invalidated"
            )
            return
        }
        let consumedReservation = takeBootstrapReservation(
            connectionID: connectionID,
            lifecycleGeneration: admissionLifecycleGeneration
        )
        if consumedReservation == nil {
            log.critical("Published bootstrap connection \(connectionID) without its exact committing reservation")
            releaseBootstrapAdmissionClaim(
                sessionToken: sessionToken,
                connectionID: connectionID,
                lifecycleGeneration: admissionLifecycleGeneration
            )
        }
        if let committedPredecessorRemoval {
            scheduleBootstrapPredecessorCleanup(committedPredecessorRemoval)
        }
    }

    private func isCurrentBootstrapCommit(
        connectionID: UUID,
        lifecycleGeneration: UInt64,
        preparedConnection: BootstrapSocketConnectionManager? = nil
    ) -> Bool {
        guard isCurrentLifecycle(lifecycleGeneration),
              let reservation = bootstrapReservations[connectionID],
              reservation.lifecycleGeneration == lifecycleGeneration,
              isCurrentBootstrapAdmissionClaim(
                  sessionToken: reservation.sessionToken,
                  connectionID: connectionID,
                  lifecycleGeneration: lifecycleGeneration
              )
        else { return false }
        if let preparedConnection {
            return reservation.committingConnection === preparedConnection
        }
        guard !reservation.isCommitting,
              Date().timeIntervalSince(reservation.createdAt) < bootstrapReservationTTL
        else { return false }
        return transferredBootstrapSockets.contains(
            connectionID: connectionID,
            lifecycleGeneration: lifecycleGeneration
        )
    }

    private func rollbackCommittedConnectionRemoval(
        _ committedRemoval: CommittedConnectionRemoval
    ) -> Bool {
        #if DEBUG
            defer {
                debugFinishConnectionRemoval(
                    committedRemoval.connectionID,
                    token: committedRemoval.debugOperationToken
                )
            }
        #endif
        guard connectionsBeingRemoved.contains(committedRemoval.connectionID),
              connectionLifecycleGenerationByID[committedRemoval.connectionID] == committedRemoval.lifecycleGeneration,
              let connection = connections[committedRemoval.connectionID],
              ObjectIdentifier(connection as AnyObject) == committedRemoval.connectionIdentity
        else { return false }
        connectionsBeingRemoved.remove(committedRemoval.connectionID)
        return true
    }

    private func scheduleBootstrapPredecessorCleanup(
        _ committedRemoval: CommittedConnectionRemoval
    ) {
        #if DEBUG
            let graceSleep = debugBootstrapPredecessorStopGraceSleepForTesting ?? { duration in
                try await Task.sleep(for: duration)
            }
        #else
            let graceSleep: @Sendable (Duration) async throws -> Void = { duration in
                try await Task.sleep(for: duration)
            }
        #endif
        Task { [weak self] in
            guard let self else { return }
            let closeContext = MCPConnectionCloseContext(
                reason: TerminationReason.connectionReplaced.rawValue,
                initiator: .app
            )
            await persistAcceptedSocketTerminalRecord(
                connectionID: committedRemoval.connectionID,
                context: closeContext
            )
            let race = MCPConnectionStopRace()
            Task {
                await committedRemoval.connection.stop()
                await race.resolve(.stopped)
            }
            Task {
                do {
                    try await graceSleep(MCPTimeoutPolicy.bootstrapReplacementPredecessorStopGrace)
                } catch {
                    return
                }
                await race.resolve(.deadlineElapsed)
            }

            let outcome = await race.wait()
            if case .deadlineElapsed = outcome {
                log.warning(
                    "Bootstrap predecessor stop grace elapsed; detaching exact committed removal \(committedRemoval.connectionID) while its stop task continues."
                )
            }
            _ = await removeConnection(
                committedRemoval.connectionID,
                committedRemoval: committedRemoval,
                connectionAlreadyStopped: true,
                context: closeContext
            )
        }
    }

    func abandonPendingBootstrapCommit(
        connectionID: UUID,
        lifecycleGeneration: UInt64,
        reason: String
    ) async {
        let reservation = takeBootstrapReservation(
            connectionID: connectionID,
            lifecycleGeneration: lifecycleGeneration
        )
        closeTransferredBootstrapSocket(
            connectionID: connectionID,
            lifecycleGeneration: lifecycleGeneration
        )
        await reservation?.committingConnection?.stop()
        connectionLog("Abandoned pending bootstrap commit \(connectionID) (\(reason))")
    }

    #if DEBUG
        func debugMakeReservedBootstrapAdmissionForShutdownTest(
            connectionID: UUID,
            sessionToken: String,
            clientPid: Int,
            clientName: String?,
            clientFD: Int32
        ) async -> BootstrapSocketServer.Admission? {
            guard isRunningState,
                  claimBootstrapAdmission(
                      sessionToken: sessionToken,
                      connectionID: connectionID,
                      lifecycleGeneration: lifecycleGeneration
                  )
            else { return nil }
            let admission = makeAcceptedBootstrapAdmission(
                connectionID: connectionID,
                lifecycleGeneration: lifecycleGeneration,
                sessionToken: sessionToken,
                processIdentity: BootstrapClientProcessIdentity(
                    claimedPID: clientPid,
                    observedKernelPID: clientPid
                ),
                clientName: clientName
            )
            guard admission.publishTransferredFD?(clientFD) == true else {
                await rollbackBootstrapReservation(
                    connectionID: connectionID,
                    lifecycleGeneration: lifecycleGeneration,
                    reason: "DEBUG test publication failed"
                )
                return nil
            }
            return admission
        }

        func debugContainsConnection(_ id: UUID) -> Bool {
            connections[id] != nil
        }

        func debugBootstrapReservationCount() -> Int {
            bootstrapReservations.count
        }

        func debugTransferredBootstrapSocketCountForShutdownTest() -> Int {
            transferredBootstrapSockets.debugEntryCount
        }
    #endif

    private func prepareBootstrapConnection(
        connectionID: UUID,
        sessionToken: String,
        clientPid: Int,
        observedKernelPeerPID: Int?,
        runBindingTicket: String?,
        clientName: String?,
        clientFD: Int32
    ) throws -> BootstrapSocketConnectionManager {
        let purpose = purposeForNewBootstrapConnection(
            clientName: clientName, sessionToken: sessionToken,
            runBindingTicket: runBindingTicket, observedKernelPeerPID: observedKernelPeerPID
        )

        // Do not block first-frame MCP startup on MainActor/global settings during bootstrap.
        // The instructions resource path reads the live Code Maps setting later; defaulting
        // the initial server instructions to enabled keeps CLI initialize responsive.
        let codeMapsDisabled = false
        return try BootstrapSocketConnectionManager(
            connectionID: connectionID,
            sessionToken: sessionToken,
            clientPid: clientPid,
            observedKernelPeerPID: observedKernelPeerPID,
            clientName: clientName,
            purpose: purpose,
            codeMapsDisabled: codeMapsDisabled,
            connectedFD: clientFD,
            parentManager: self
        )
    }

    /// Registers a prepared bootstrap connection and starts its MCP server.
    /// Called from postAccept AFTER the "accepted" response has been successfully sent.
    @discardableResult
    func registerAndStartBootstrapConnection(
        connectionID: UUID,
        lifecycleGeneration: UInt64,
        sessionToken: String,
        processIdentity: BootstrapClientProcessIdentity,
        clientName: String?,
        manager: BootstrapSocketConnectionManager
    ) -> Bool {
        let clientPid = processIdentity.admissionPID
        guard isRunningState, self.lifecycleGeneration == lifecycleGeneration else {
            return false
        }

        // Initialize identity context only after manager construction succeeds.
        let identityContext = ConnectionIdentityContext(
            clientName: clientName,
            capabilityToken: sessionToken,
            source: .handshake,
            hasHandshake: false,
            lastUpdated: Date()
        )
        identityContextByConnection[connectionID] = identityContext

        if let name = clientName, !name.isEmpty {
            pendingConnections[connectionID] = name
        }
        mcpACPLog("[MCP-ACP] registered bootstrap connection connection=\(connectionID) pendingClientName=\(clientName ?? "unknown")")

        connections[connectionID] = manager
        bootstrapClaimedPIDByConnectionID[connectionID] = processIdentity.claimedPID
        if let observedKernelPID = processIdentity.observedKernelPID {
            bootstrapObservedPeerPIDByConnectionID[connectionID] = observedKernelPID
        }
        if let runBindingTicket = processIdentity.runBindingTicket {
            bootstrapRunBindingTicketByConnectionID[connectionID] = runBindingTicket
        }
        callLimiters[connectionID] = MCPConnectionCallLimiters()
        connectionLifecycleGenerationByID[connectionID] = lifecycleGeneration
        bindSessionToken(sessionToken, to: connectionID)
        if connectionStats[connectionID] == nil {
            connectionStats[connectionID] = ConnectionStats(
                createdAt: Date(),
                totalToolCalls: 0,
                lastToolCallAt: nil
            )
        }
        #if DEBUG
            debugRecordConnectionEvent(
                "registered",
                connectionID: connectionID,
                reason: "bootstrap",
                clientName: clientName,
                sessionToken: sessionToken
            )
        #endif

        // Notify dashboard
        emitDashboardUpdate()

        // Start MCP server FIRST to minimize time-to-first-MCP-frame
        // (CLI may send MCP frames immediately after receiving "accepted")
        startMCPServerForConnection(
            connectionID: connectionID,
            lifecycleGeneration: lifecycleGeneration,
            sessionToken: sessionToken,
            clientPid: clientPid,
            manager: manager
        )

        // Capture window count concurrently (don't block MCP server startup on MainActor).
        // Note: There's a brief window where windowCountAtConnectionTime[id] is nil.
        // Routing logic treats nil as unknown and falls back to current window topology.
        Task { @MainActor [weak self] in
            guard let self else { return }
            let count = WindowStatesManager.shared.allWindows.count
            await setWindowCountAtConnectionTime(
                connectionID: connectionID,
                lifecycleGeneration: lifecycleGeneration,
                count: count
            )
        }
        return true
    }

    /// Sets the window count at connection time (called from MainActor task)
    private func setWindowCountAtConnectionTime(connectionID: UUID, lifecycleGeneration expectedLifecycleGeneration: UInt64, count: Int) {
        guard isCurrentConnection(connectionID, lifecycleGeneration: expectedLifecycleGeneration) else { return }
        windowCountAtConnectionTime[connectionID] = count
    }

    func purposeForNewBootstrapConnection(
        clientName: String?, sessionToken: String,
        runBindingTicket: String?, observedKernelPeerPID: Int?
    ) -> MCPRunPurpose {
        // Initialize instructions are fixed before admission. A ticketed helper must never
        // inherit the oldest same-client policy while another run is starting.
        if let runBindingTicket {
            guard let clientName, !clientName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .unknown }
            pruneExpiredPolicies(for: clientName)
            if let entry = pendingPolicyEntry(matchingRunBindingTicket: runBindingTicket, for: clientName) {
                return entry.policy.reservationConnectionID == nil ? entry.policy.purpose : .unknown
            }
            return ticketReconnectPolicy(
                for: clientName, sessionKey: sessionToken,
                observedHelperPID: observedKernelPeerPID, ticket: runBindingTicket
            )?.purpose ?? .unknown
        }

        if let existingConnectionID = existingConnectionID(forSessionToken: sessionToken),
           let existingPurpose = runPurposeByConnection[existingConnectionID],
           existingPurpose != .unknown
        {
            return existingPurpose
        }

        guard let clientName,
              !clientName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return .unknown
        }

        pruneExpiredPolicies(for: clientName)
        let matchingKeys = matchingClientKeys(for: clientName, in: Array(pendingPoliciesByClient.keys))
        let pendingPurpose = matchingKeys
            .compactMap { key -> (key: String, createdAt: Date, purpose: MCPRunPurpose)? in
                guard let policy = pendingPoliciesByClient[key]?.first else { return nil }
                return (key: key, createdAt: policy.createdAt, purpose: policy.purpose)
            }
            .min { lhs, rhs in
                if lhs.createdAt == rhs.createdAt {
                    return lhs.key < rhs.key
                }
                return lhs.createdAt < rhs.createdAt
            }?
            .purpose
        if let pendingPurpose {
            return pendingPurpose
        }

        if let livePurpose = preferredLiveRunAffinity(for: clientName, sessionKey: sessionToken)?.purpose {
            return livePurpose
        }

        return .unknown
    }

    func isCurrentConnection(_ connectionID: UUID, lifecycleGeneration expectedLifecycleGeneration: UInt64) -> Bool {
        isCurrentLifecycle(expectedLifecycleGeneration)
            && !connectionsBeingRemoved.contains(connectionID)
            && connectionLifecycleGenerationByID[connectionID] == expectedLifecycleGeneration
            && connections[connectionID] != nil
    }

    /// Starts the MCP server for a bootstrap connection.
    /// Called from postAccept after the "accepted" response has been sent to the CLI.
    private func startMCPServerForConnection(
        connectionID: UUID,
        lifecycleGeneration expectedLifecycleGeneration: UInt64,
        sessionToken: String,
        clientPid: Int,
        manager: BootstrapSocketConnectionManager
    ) {
        // Spawn the MCP server task - this runs after CLI has received "accepted"
        let lifecycleCorrelation = EditFlowPerf.currentLifecycleCorrelation
        connectionTasks[connectionID] = Task {
            let startupState = EditFlowPerf.begin(EditFlowPerf.Stage.Bootstrap.postAcceptStartup)
            var startupOutcome = "cancelled"
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.Bootstrap.postAcceptStartupBegan,
                correlation: lifecycleCorrelation
            )
            defer {
                self.connectionTasks.removeValue(forKey: connectionID)
                EditFlowPerf.end(
                    EditFlowPerf.Stage.Bootstrap.postAcceptStartup,
                    startupState,
                    EditFlowPerf.Dimensions(outcome: startupOutcome)
                )
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.Bootstrap.postAcceptStartupEnded,
                    correlation: lifecycleCorrelation,
                    EditFlowPerf.Dimensions(outcome: startupOutcome)
                )
            }
            guard self.isCurrentConnection(connectionID, lifecycleGeneration: expectedLifecycleGeneration) else {
                startupOutcome = "stale"
                return
            }
            do {
                guard let approvalHandler = self.connectionApprovalHandler else {
                    log.error("No connection approval handler set, rejecting bootstrap connection")
                    await removeConnection(
                        connectionID,
                        context: MCPConnectionCloseContext(
                            reason: "connection_approval_handler_unavailable",
                            initiator: .app
                        )
                    )
                    return
                }

                connectionLog("Starting MCP server for bootstrap connection \(connectionID)")
                mcpACPLog("[MCP-ACP] starting MCP server connection=\(connectionID)")
                try await manager.start { clientInfo in
                    guard self.isCurrentConnection(connectionID, lifecycleGeneration: expectedLifecycleGeneration) else { return false }
                    connectionLog("MCP handshake callback for \(connectionID): clientName='\(clientInfo.name)'")
                    mcpACPLog("[MCP-ACP] handshake connection=\(connectionID) clientName=\(clientInfo.name)")

                    // Update identity context
                    if var ctx = self.identityContextByConnection[connectionID] {
                        ctx.clientName = clientInfo.name
                        ctx.hasHandshake = true
                        ctx.source = .handshake
                        ctx.lastUpdated = Date()
                        self.identityContextByConnection[connectionID] = ctx
                    }

                    let bootstrapClientName = self.pendingConnections[connectionID]
                    guard Self.directSendIdentityMatches(
                        bootstrap: bootstrapClientName, initialized: clientInfo.name,
                        hasRunBindingTicket: self.bootstrapRunBindingTicketByConnectionID[connectionID] != nil
                    ) else {
                        self.pendingConnections.removeValue(forKey: connectionID)
                        return false
                    }
                    self.pendingConnections[connectionID] = clientInfo.name
                    self.emitDashboardUpdate()

                    // Validate client name
                    let trimmedName = clientInfo.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmedName.isEmpty {
                        await self.recordIdentityFailure(for: connectionID, source: .filesystem, reason: "Bootstrap handshake provided empty client name")
                        return false
                    }

                    // Check cooldown
                    if self.isSessionBlocked(sessionToken) {
                        log.warning("Rejecting bootstrap connection \(connectionID) - session in cooldown")
                        return false
                    }

                    connectionLog("Calling approval handler for \(connectionID) client='\(clientInfo.name)'")
                    let approved = await approvalHandler(connectionID, clientInfo)
                    guard self.isCurrentConnection(connectionID, lifecycleGeneration: expectedLifecycleGeneration) else { return false }
                    connectionLog("Approval handler returned \(approved) for \(connectionID)")
                    if clientInfo.name == AgentsMapDirectSend.clientName || clientInfo.name == ExternalClientSend.clientName {
                        // This one-shot connection does not bind a window or warm the tool catalog.
                        self.pendingConnections.removeValue(forKey: connectionID)
                        return approved && bootstrapClientName == clientInfo.name
                            && self.agentsMapApprovedPeers[connectionID]?.clientName == clientInfo.name
                    }
                    if approved {
                        #if DEBUG
                            let diagnosticPolicy = self.oldestPendingPolicyEntry(for: clientInfo.name) { policy in
                                self.canConsumePendingPolicy(
                                    policy,
                                    clientName: clientInfo.name,
                                    clientPid: clientPid
                                )
                            }
                            if let diagnosticPolicy, let runID = diagnosticPolicy.policy.runID {
                                let expectedPIDs = self.expectedAgentPIDs(for: clientInfo.name, runID: runID)
                                    .map(String.init)
                                    .sorted()
                                    .joined(separator: ",")
                                self.debugRecordRunRoutingEvent(
                                    runID: runID,
                                    event: "client_identity_observed",
                                    connectionID: connectionID,
                                    fields: [
                                        "bootstrap_client_name": bootstrapClientName ?? "nil",
                                        "authoritative_client_name": clientInfo.name,
                                        "helper_peer_pid": String(clientPid),
                                        "ancestor_chain": self.pidAncestorChainDescription(from: pid_t(clientPid)),
                                        "expected_pids": expectedPIDs,
                                        "pending_policy_key": diagnosticPolicy.key,
                                        "policy_consumable": String(self.canConsumePendingPolicy(
                                            diagnosticPolicy.policy,
                                            clientName: clientInfo.name,
                                            clientPid: clientPid
                                        ))
                                    ]
                                )
                            }
                        #endif
                        guard await self.completeApprovedAgentInitialization(
                            clientName: clientInfo.name,
                            bootstrapClientName: bootstrapClientName,
                            connectionID: connectionID,
                            sessionToken: sessionToken,
                            clientPid: clientPid,
                            expectedLifecycleGeneration: expectedLifecycleGeneration
                        ) else { return false }

                        // Do not block MCP initialize on window binding/readiness/cache warming.
                        // Policy admission and waiter notification are complete; finish catalog prep opportunistically.
                        Task {
                            guard self.isCurrentConnection(connectionID, lifecycleGeneration: expectedLifecycleGeneration) else { return }
                            let windowID = await self.ensureWindowBindingIfUnambiguous(connectionID: connectionID, reason: "handshake")
                            guard self.isCurrentConnection(connectionID, lifecycleGeneration: expectedLifecycleGeneration) else { return }
                            let ready = await MCPToolCatalogReadiness.shared.awaitReady(
                                windowID: windowID,
                                timeout: MCPToolCatalogReadiness.defaultTimeout
                            )
                            guard self.isCurrentConnection(connectionID, lifecycleGeneration: expectedLifecycleGeneration) else { return }
                            if !ready {
                                connectionLog(
                                    "Tool catalog not ready after handshake for connection \(connectionID) "
                                        + "window=\(windowID.map(String.init) ?? "nil"); tools/list remains fail-closed"
                                )
                                return
                            }
                        }
                    } else {
                        self.pendingConnections.removeValue(forKey: connectionID)
                    }
                    return approved
                }

                guard self.isCurrentConnection(connectionID, lifecycleGeneration: expectedLifecycleGeneration) else { return }

                // Update identity after successful start
                if var ctx = self.identityContextByConnection[connectionID] {
                    ctx.hasHandshake = true
                    self.identityContextByConnection[connectionID] = ctx
                }
                self.emitDashboardUpdate()
                startupOutcome = "started"

            } catch {
                startupOutcome = error is CancellationError ? "cancelled" : "error"
                log.error("Bootstrap connection \(connectionID) start failed: \(error)")
                let transportSnapshot = await manager.startupFailureTransportCloseSnapshot()
                guard self.isCurrentConnection(connectionID, lifecycleGeneration: expectedLifecycleGeneration) else { return }
                await removeConnection(
                    connectionID,
                    context: MCPConnectionCloseContext.startupFailure(
                        error: error,
                        transportSnapshot: transportSnapshot
                    )
                )
            }
        }
    }

    /// Stops one published bootstrap listener. Actor reentrancy means a replacement
    /// listener may be published while the cross-actor stop awaits; only clear the
    /// listener slot when the identity and lifecycle generation still match.
    func stopBootstrapSocketServer(server: BootstrapSocketServer?, lifecycleGeneration expectedLifecycleGeneration: UInt64) async {
        guard let server,
              bootstrapSocketServer === server,
              bootstrapSocketServerLifecycleGeneration == expectedLifecycleGeneration
        else { return }

        await server.stop()
        #if DEBUG
            await debugSuspendLifecycleFenceCheckpointIfNeeded(.listenerStopReturnedBeforeConditionalClear)
        #endif

        guard bootstrapSocketServer === server,
              bootstrapSocketServerLifecycleGeneration == expectedLifecycleGeneration
        else { return }
        bootstrapSocketServer = nil
        bootstrapSocketServerLifecycleGeneration = nil

        scheduleBootstrapSocketServerStartForCurrentLifecycleIfNeeded(excluding: expectedLifecycleGeneration)
    }

    /// Stops one startup candidate without granting stale teardown authority over a newer
    /// candidate. BootstrapSocketOwnership independently inode-fences pathname removal.
    func stopBootstrapStartingSocketServer(
        server: BootstrapSocketServer?,
        lifecycleGeneration expectedLifecycleGeneration: UInt64
    ) async {
        guard let server,
              bootstrapStartingSocketServer === server,
              bootstrapStartingSocketServerLifecycleGeneration == expectedLifecycleGeneration
        else { return }

        await server.stop()

        guard bootstrapStartingSocketServer === server,
              bootstrapStartingSocketServerLifecycleGeneration == expectedLifecycleGeneration
        else { return }
        bootstrapStartingSocketServer = nil
        bootstrapStartingSocketServerLifecycleGeneration = nil

        scheduleBootstrapSocketServerStartForCurrentLifecycleIfNeeded(excluding: expectedLifecycleGeneration)
    }

    /// If stale listener teardown or startup failure cleared an older publication after a
    /// cold start began, restore the current lifecycle promptly. Maintenance is the fallback.
    private func scheduleBootstrapSocketServerStartForCurrentLifecycleIfNeeded(excluding staleLifecycleGeneration: UInt64) {
        let replacementLifecycleGeneration = lifecycleGeneration
        guard replacementLifecycleGeneration != staleLifecycleGeneration,
              isCurrentLifecycle(replacementLifecycleGeneration),
              bootstrapSocketServer == nil,
              bootstrapStartingSocketServer == nil
        else { return }

        Task { [weak self] in
            await self?.startBootstrapSocketServer(lifecycleGeneration: replacementLifecycleGeneration)
        }
    }

    func stop() async {
        connectionLog("Stopping network manager")
        let stoppedLifecycleGeneration = lifecycleGeneration
        let listenerToStop = bootstrapSocketServerLifecycleGeneration == stoppedLifecycleGeneration
            ? bootstrapSocketServer
            : nil
        let startingListenerToStop = bootstrapStartingSocketServerLifecycleGeneration == stoppedLifecycleGeneration
            ? bootstrapStartingSocketServer
            : nil
        let connectionsToStop = connections.compactMap { connectionID, connectionManager -> (UUID, any MCPServerConnection)? in
            guard connectionLifecycleGenerationByID[connectionID] == stoppedLifecycleGeneration else { return nil }
            return (connectionID, connectionManager)
        }
        let shutdownContext = MCPConnectionCloseContext(
            reason: "server_shutdown",
            initiator: .app
        )
        for (connectionID, _) in connectionsToStop {
            persistAcceptedSocketTerminalRecord(
                connectionID: connectionID,
                context: shutdownContext
            )
        }
        let limitersToStop = Array(callLimiters.snapshot())
        let committingBootstrapConnectionsToStop = bootstrapReservations.values.compactMap { reservation in
            reservation.lifecycleGeneration == stoppedLifecycleGeneration
                ? reservation.committingConnection
                : nil
        }

        // This synchronous invalidation boundary executes before the first await. New starts
        // receive a new generation and stale listener/restart/connection resumptions can no
        // longer publish into that lifecycle.
        isRunningState = false
        lifecycleGeneration &+= 1
        invalidateBootstrapRestartState()
        if bootstrapStartLifecycleGeneration == stoppedLifecycleGeneration {
            bootstrapStartLifecycleGeneration = nil
            bootstrapStartInProgress = false
        }
        bootstrapSocketTask?.cancel()
        bootstrapSocketTask = nil
        maintenanceTask?.cancel()
        maintenanceTask = nil

        // Invalidate synchronous transfer publication and close transferred-but-unregistered
        // sockets before awaiting listener teardown. This prevents old-lifecycle commits
        // from surviving a full stop followed by restart.
        let transferredBootstrapFDs = transferredBootstrapSockets.invalidateAndDrain(
            lifecycleGeneration: stoppedLifecycleGeneration
        )
        for fd in transferredBootstrapFDs {
            closeUnregisteredBootstrapFD(fd)
        }
        bootstrapReservations.removeAll()
        bootstrapAdmissionClaimsBySessionToken.removeAll()
        let waiterIDsToResume = connectionWaiters.compactMap { waiterID, waiter in
            waiter.lifecycleGeneration == stoppedLifecycleGeneration ? waiterID : nil
        }
        for waiterID in waiterIDsToResume {
            resumeWaiter(
                waiterID,
                lifecycleGeneration: stoppedLifecycleGeneration,
                with: nil
            )
        }

        // Detach only captured old-generation connection registries before yielding. Their
        // managers are stopped below, but a slow cross-actor stop must not leave stale sessions
        // visible to a replacement lifecycle or clear replacement registries when it resumes.
        for (id, _) in connectionsToStop {
            connectionTasks[id]?.cancel()
            connections.removeValue(forKey: id)
            connectionLifecycleGenerationByID.removeValue(forKey: id)
            bootstrapClaimedPIDByConnectionID.removeValue(forKey: id)
            bootstrapObservedPeerPIDByConnectionID.removeValue(forKey: id)
            bootstrapRunBindingTicketByConnectionID.removeValue(forKey: id)
            agentsMapApprovedPeers.removeValue(forKey: id)
            automaticAgentAdmissions.removeValue(forKey: id)
            #if DEBUG
                debugDomainPeerIdentityByConnectionID.removeValue(forKey: id)
            #endif
            connectionTasks.removeValue(forKey: id)
            pendingConnections.removeValue(forKey: id)
            identityContextByConnection.removeValue(forKey: id)
            capabilityTokenByConnection.removeValue(forKey: id)
            connectionStats.removeValue(forKey: id)
        }
        callLimiters.removeAll()

        // Clear shared in-memory routing caches before yielding. A replacement lifecycle
        // may repopulate them while this shutdown awaits, so stale teardown must never
        // perform broad removeAll() operations after the first suspension point.
        pendingConnections.removeAll()
        identityContextByConnection.removeAll()
        capabilityTokenByConnection.removeAll()
        connectionIDBySessionToken.removeAll()
        sessionTokenBindingGeneration.removeAll()
        transportTerminalConnections.removeAll()
        signalRoutingOwnershipLossBeforeReset()
        await resetInMemoryRoutingCachesForRestart()
        for (connectionID, _) in connectionsToStop {
            terminalRecordClaimsByConnectionID.removeValue(forKey: connectionID)
            transportTerminalConnections.remove(connectionID)
        }

        for (_, limiters) in limitersToStop {
            await limiters.cancelAll()
        }
        for (connectionID, _) in limitersToStop {
            let cancelledToolCount = await cancelActiveToolsOwnedByConnection(
                connectionID,
                reason: shutdownContext.reason
            )
            if cancelledToolCount > 0 {
                connectionLog(
                    "Cancelled \(cancelledToolCount) active tool execution(s) owned by connection \(connectionID) during server shutdown"
                )
            }
        }

        await stopBootstrapSocketServer(server: listenerToStop, lifecycleGeneration: stoppedLifecycleGeneration)
        await stopBootstrapStartingSocketServer(
            server: startingListenerToStop,
            lifecycleGeneration: stoppedLifecycleGeneration
        )

        // The registry detach above was synchronous; stale resumptions below only stop the
        // captured manager objects and never mutate a replacement lifecycle's registries.
        for connectionManager in committingBootstrapConnectionsToStop {
            await connectionManager.stop()
        }
        for (id, connectionManager) in connectionsToStop {
            connectionLog("Stopping connection: \(id)")
            #if DEBUG
                debugRecordConnectionEvent("removed", connectionID: id, reason: shutdownContext.reason)
            #endif
            await connectionManager.stop()
        }
        await withTaskGroup(of: (UUID, [(MCPConnectionCallLane, Bool)]).self) { group in
            for (connectionID, limiters) in limitersToStop {
                group.addTask {
                    let results = await limiters.waitUntilIdle(
                        timeout: MCPTimeoutPolicy.boundedToolCancellationCleanupGrace
                    )
                    return (connectionID, results)
                }
            }
            for await (connectionID, results) in group {
                for (lane, drained) in results where !drained {
                    connectionLog(
                        "Connection limiter cleanup grace expired during server shutdown: \(connectionID) lane=\(lane.rawValue)"
                    )
                }
            }
        }
        emitDashboardUpdate()
    }

    /// Resolve parked indefinite routing waits before their policy/PID ownership is erased.
    private func signalRoutingOwnershipLossBeforeReset() {
        let pendingRunIDs = pendingPoliciesByClient.values
            .flatMap { $0.compactMap(\.runID) }
        let ownedRunIDs = Set(pendingRunIDs).union(runPolicyStateByRunID.keys)
        for runID in ownedRunIDs {
            MCPRoutingWaiter.signalFailed(runID)
        }
    }

    private func resetInMemoryRoutingCachesForRestart() async {
        presentationWindowByConnection.removeAll()
        runIDByConnectionID.removeAll()
        runCleanupOwnershipByConnectionID.removeAll()
        displacedRunTeardownByConnectionID.removeAll()
        resolvedPresentationWindowByConnection.removeAll()
        restrictedToolsByConnection.removeAll()
        additionalToolsByConnection.removeAll()
        runPurposeByConnection.removeAll()
        windowCountAtConnectionTime.removeAll()
        preassignedConnections.removeAll()
        policyGenerationByConnectionID.removeAll()
        pendingPoliciesByClient.removeAll()
        bootstrapRunBindingTicketByConnectionID.removeAll()
        agentsMapApprovedPeers.removeAll()
        expectedAgentPIDsByClient.removeAll()
        expectedAgentPIDsByRunID.removeAll()
        runPolicyStateByRunID.removeAll()
        deferredTransports.removeAll()
        admittedPolicyRunIDs.removeAll()
        presentationWindowByRun.removeAll()
        pendingPolicyApplicationIDByConnectionID.removeAll()
        pendingPolicyApplicationIDByRunID.removeAll()
        runRoutingAuthorityGenerationByRunID.removeAll()
        revocationFenceGenerationByRunID.removeAll()
        activeConnectionsByClient.removeAll()
        clientIDByConnection.removeAll()
        capabilityTokenByConnection.removeAll()
        connectionIDBySessionToken.removeAll()
        lastWindowByClientSession.removeAll()
        liveRunAffinityByClientSession.removeAll()
        activeToolScopesByWindow.removeAll()
        connectionStats.removeAll()

        let catalogRunIDs = Set(runCatalogObservationByRunID.keys).union(runCatalogWaitersByRunID.keys)
        let invalidatedProjections = catalogRunIDs.map { runID -> AgentSessionLinkRunCatalogProjection in
            runCatalogProjectionRevision &+= 1
            let projection = AgentSessionLinkRunCatalogProjection(
                runID: runID,
                routeToken: runCatalogObservationByRunID[runID]?.routeToken,
                projectionRevision: runCatalogProjectionRevision,
                hasAgentSessionLink: nil,
                hasAnyActiveLink: nil,
                hasActiveOutboundLink: nil
            )
            settleRunCatalogWaiters(for: runID, projection: projection, superseded: true)
            return projection
        }
        runCatalogObservationByRunID.removeAll()
        runCatalogListSuccessByConnectionID.removeAll()
        runCatalogCausalWatermarkByRunID.removeAll()
        runCatalogWaitersByRunID.removeAll()
        for projection in invalidatedProjections {
            await MainActor.run {
                WindowStatesManager.shared.agentSessionLinkPublishRunCatalogProjection(projection)
            }
        }
    }
}
