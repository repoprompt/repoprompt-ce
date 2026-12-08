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
    // MARK: - Dashboard Snapshot

    /// Creates a snapshot of the current network state for the dashboard UI.
    /// This provides a comprehensive view of all connections and their status.
    /// Connections without identity (haven't completed MCP handshake) are excluded.
    func dashboardSnapshot() async -> NetworkDashboardSnapshot {
        var entries: [ConnectionDashboardEntry] = []
        // Capture ownership and assignment together before this method suspends on connection actors.
        let activeToolScopesSnapshot = activeToolScopesByWindow
        let assignedWindowSnapshot = presentationWindowByConnection

        for (id, manager) in connections {
            guard !connectionsBeingRemoved.contains(id) else { continue }
            // Use known client name or placeholder for connections still completing handshake
            let admittedName = clientIDByConnection[id]
            let pendingName = pendingConnections[id]
            let clientName = admittedName ?? pendingName ?? "Connecting..."

            if admittedName == nil, pendingName == nil {
                log.warning("Dashboard: Connection \(id) has no client name (admitted=nil, pending=nil)")
            }

            let windowID = assignedWindowSnapshot[id]
            let stats = connectionStats[id]

            // Get connection state
            let rawState = await manager.connectionState()
            let stateSummary: ConnectionStateSummary = switch rawState {
            case .ready: .ready
            case .connecting: .setup
            case .failed: .failed
            case .cancelled: .cancelled
            }

            // Get idle time
            let idle = await manager.secondsSinceLastActivity()
            let hasInFlight = await hasInFlightCalls(for: id)

            // Prefer the newest active scope in the assigned window, then the newest scope anywhere.
            // Preserve the selected scope's actual window so callers never project B onto assigned A.
            let activeToolScope = preferredActiveToolScope(
                connectionID: id,
                assignedWindowID: windowID,
                scopesByWindow: activeToolScopesSnapshot
            )
            let activeToolScopes = activeToolScopesSnapshot.flatMap { windowID, scopes in
                scopes.values.compactMap { scope -> ConnectionDashboardActiveToolScope? in
                    guard scope.connectionID == id else { return nil }
                    return ConnectionDashboardActiveToolScope(
                        windowID: windowID,
                        toolName: scope.toolName,
                        sequence: scope.sequence
                    )
                }
            }.sorted { lhs, rhs in
                if lhs.sequence != rhs.sequence {
                    return lhs.sequence > rhs.sequence
                }
                if lhs.windowID != rhs.windowID {
                    return lhs.windowID < rhs.windowID
                }
                return lhs.toolName < rhs.toolName
            }

            // Determine transport type
            let transport: ConnectionTransport = manager.isFilesystemBacked ? .filesystem : .network

            // Get routing metadata (no longer track per-connection remote TCP port)
            let sessionKey = manager.capabilityToken ?? capabilityTokenByConnection[id]

            entries.append(
                ConnectionDashboardEntry(
                    id: id,
                    clientName: clientName,
                    windowID: windowID,
                    transport: transport,
                    state: stateSummary,
                    createdAt: stats?.createdAt ?? Date.distantPast,
                    lastToolCallAt: stats?.lastToolCallAt,
                    totalToolCalls: stats?.totalToolCalls ?? 0,
                    idleSeconds: idle > 0 ? idle : nil,
                    hasInFlightCalls: hasInFlight,
                    activeToolScope: activeToolScope,
                    activeToolScopes: activeToolScopes,
                    sessionKey: sessionKey
                )
            )
        }

        return NetworkDashboardSnapshot(
            isRunning: isRunningState,
            connections: entries.sorted { $0.createdAt < $1.createdAt },
            recentToolCalls: recentToolCallHistory
        )
    }

    // MARK: - Identity Context Debug Inspection

    /// Returns debug snapshots of identity context for all active connections.
    /// Useful for dashboard debugging to understand how identity was derived.
    func identityContextSnapshots() -> [IdentityContextSnapshot] {
        identityContextByConnection.map { connectionID, ctx in
            let source: IdentityContextSnapshot.Source = switch ctx.source {
            case .unknown: .unknown
            case .filesystemMeta: .filesystemMeta
            case .handshake: .handshake
            }

            return IdentityContextSnapshot(
                connectionID: connectionID,
                clientName: ctx.clientName,
                capabilityToken: ctx.capabilityToken,
                source: source,
                hasHandshake: ctx.hasHandshake,
                lastUpdated: ctx.lastUpdated
            )
        }.sorted { $0.lastUpdated < $1.lastUpdated }
    }

    /// Returns identity context for a specific connection, if available.
    func identityContext(for connectionID: UUID) -> IdentityContextSnapshot? {
        guard let ctx = identityContextByConnection[connectionID] else { return nil }

        let source: IdentityContextSnapshot.Source = switch ctx.source {
        case .unknown: .unknown
        case .filesystemMeta: .filesystemMeta
        case .handshake: .handshake
        }

        return IdentityContextSnapshot(
            connectionID: connectionID,
            clientName: ctx.clientName,
            capabilityToken: ctx.capabilityToken,
            source: source,
            hasHandshake: ctx.hasHandshake,
            lastUpdated: ctx.lastUpdated
        )
    }

    /// set_model has no protected filesystem capability. Do not stat the executable or
    /// canonicalize roots just to populate unused grants. This context deliberately carries
    /// *less* authority: no verified-process claim, roots, or ephemeral mutation grants.
    /// The normal host validates the existing connection generation; the model service still
    /// requires the original exact Manage lease. Missing registration never gets repaired here.
    func modelInvocationSecurityContext(
        connectionID: UUID,
        invocationID: UUID,
        expectedRoute: AgentSessionLinkRunCatalogRouteToken?
    ) async throws -> DomainToolInvocationSecurityContext {
        let runtime = AppDomainRuntimeComposition.shared.runtime
        let registration = try await runtime.routingCoordinator.currentRegistration(connectionID: connectionID)
        guard let expectedRoute,
              await cachedModelCatalogRouteToken(connectionID: connectionID) == expectedRoute
        else {
            throw MCPError.invalidParams(Self.modelRouteUnavailableMessage)
        }
        let displayName = clientIdentifier(forConnection: connectionID) ?? "unknown"
        return DomainToolInvocationSecurityContext(
            principal: DomainClientPrincipal(
                principalID: connectionID, stableKey: MCPClientIdentity.storageKey(displayName),
                displayName: displayName, kind: .runScoped, assurance: .displayNameOnly,
                processID: nil, runID: expectedRoute.runID, provider: nil
            ),
            connectionID: connectionID, connectionGeneration: registration.generation,
            invocationID: invocationID, runtimeID: runtime.identity.runtimeID,
            runtimeGeneration: runtime.identity.lifecycleGeneration,
            hasAuthoritativeRoutingContext: false, ephemeralGrantedToolNames: []
        )
    }

    func domainInvocationSecurityContext(
        connectionID: UUID,
        invocationID: UUID,
        toolName: String
    ) async -> DomainToolInvocationSecurityContext {
        let policy = effectivePolicyState(for: connectionID)
        let runID = runIDByConnectionID[connectionID]
        let displayName = clientIdentifier(forConnection: connectionID) ?? "unknown"
        let stableKey = MCPClientIdentity.storageKey(displayName)

        let peerIdentity: (
            observedProcessID: Int?,
            claimedProcessID: Int?,
            fingerprint: String?,
            verificationFailure: DomainClientPrincipalVerificationFailure?
        )
        #if DEBUG
            switch debugDomainPeerIdentityByConnectionID[connectionID] {
            case let .verified(processID, fingerprint):
                peerIdentity = (processID, processID, fingerprint, nil)
            case .unverified:
                peerIdentity = (nil, bootstrapClaimedPIDByConnectionID[connectionID], nil, nil)
            case nil:
                let processID = bootstrapObservedPeerPIDByConnectionID[connectionID]
                let verification = processID.map(Self.peerExecutableVerification)
                peerIdentity = (
                    processID,
                    bootstrapClaimedPIDByConnectionID[connectionID],
                    verification?.fingerprint,
                    verification?.failure
                )
            }
        #else
            let processID = bootstrapObservedPeerPIDByConnectionID[connectionID]
            let verification = processID.map(Self.peerExecutableVerification)
            peerIdentity = (
                processID,
                bootstrapClaimedPIDByConnectionID[connectionID],
                verification?.fingerprint,
                verification?.failure
            )
        #endif
        let kind: DomainClientPrincipalKind = policy.purpose == .unknown ? .appProxy : .runScoped
        let assurance: DomainClientPrincipalAssurance = peerIdentity.fingerprint == nil ? .displayNameOnly : .verifiedProcess
        let roleAllows = AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
            toolName: toolName,
            taskLabelKind: policy.taskLabelKind,
            allowsAgentExternalControlTools: policy.allowsAgentExternalControlTools
        )
        let gatedAllows = !MCPPolicyGatedTools.names.contains(toolName)
            || policy.additional.contains(toolName)
        let ephemeralGrantedToolNames: Set<String> = if !policy.restricted.contains(toolName),
                                                        roleAllows,
                                                        gatedAllows
        {
            [toolName]
        } else {
            []
        }

        let runtime = AppDomainRuntimeComposition.shared.runtime
        let runtimeIdentity = runtime.identity
        var registration: DomainConnectionRegistration?
        var hasAuthoritativeRoutingContext = true
        do {
            registration = try await runtime.routingCoordinator.currentRegistration(connectionID: connectionID)
        } catch DomainReadContextResolutionError.connectionUnavailable {
            // A connection may invoke bind_context before any window has projected a binding.
            // Establish the coordinator-owned token here, then read that exact token back; never
            // synthesize a generation from the transport/server lifecycle namespace.
            _ = await runtime.routingCoordinator.registerConnection(
                connectionID: connectionID,
                operationID: UUID()
            )
            do {
                registration = try await runtime.routingCoordinator.currentRegistration(connectionID: connectionID)
            } catch {
                hasAuthoritativeRoutingContext = false
            }
        } catch {
            hasAuthoritativeRoutingContext = false
        }
        let connectionGeneration = registration?.generation ?? 0
        var workspaceID: UUID?
        var workspaceRevision: UInt64?
        var authorizedCanonicalRoots: Set<String> = []
        if let registration {
            do {
                let resolved = try await runtime.routingCoordinator.resolveReadContextWithWorkspace(connection: registration)
                workspaceID = resolved.handle.context.workspaceID
                workspaceRevision = resolved.handle.workspaceRevision
                authorizedCanonicalRoots = Set(resolved.workspace.document.metadata.canonicalLoadableRepoPaths.compactMap {
                    DomainMutationPathFence.canonicalPath($0)
                })
            } catch {
                // Registration is authoritative only together with a resolved domain context.
                // Never normalize stale, unbound, or unavailable routing into an empty root set.
                hasAuthoritativeRoutingContext = false
            }
        }
        let principal = DomainClientPrincipal(
            principalID: connectionID,
            stableKey: stableKey,
            displayName: displayName,
            kind: kind,
            assurance: assurance,
            processID: peerIdentity.observedProcessID.map(Int32.init),
            runID: runID,
            provider: stableKey,
            verifiedIdentityFingerprint: peerIdentity.fingerprint,
            claimedProcessID: peerIdentity.claimedProcessID.map(Int32.init),
            verificationFailure: peerIdentity.verificationFailure
        )
        return DomainToolInvocationSecurityContext(
            principal: principal,
            connectionID: connectionID,
            connectionGeneration: connectionGeneration,
            invocationID: invocationID,
            runtimeID: runtimeIdentity.runtimeID,
            runtimeGeneration: runtimeIdentity.lifecycleGeneration,
            workspaceID: workspaceID,
            workspaceRevision: workspaceRevision,
            authorizedCanonicalRoots: authorizedCanonicalRoots,
            hasAuthoritativeRoutingContext: hasAuthoritativeRoutingContext,
            ephemeralGrantedToolNames: ephemeralGrantedToolNames
        )
    }

    /// Binds a kernel-authenticated peer PID to the executable identity currently on disk.
    /// Display names never participate. Replacing the executable changes the inode and fingerprint;
    /// deleting it, as an app update does to a running helper's old bundle, leaves the peer unverifiable.
    private nonisolated static func peerExecutableVerification(
        _ processID: Int
    ) -> (fingerprint: String?, failure: DomainClientPrincipalVerificationFailure?) {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid_t(processID), &buffer, UInt32(buffer.count)) > 0 else {
            return (nil, errno == ENOENT ? .executableMissing : nil)
        }
        let path = String(cString: buffer)
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return (nil, errno == ENOENT ? .executableMissing : nil)
        }
        let material = "\(URL(fileURLWithPath: path).standardizedFileURL.path)|\(info.st_dev)|\(info.st_ino)"
        let fingerprint = SHA256.hash(data: Data(material.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return (fingerprint, nil)
    }

    /// Liveness fence for queued approval UI; process identity may be unavailable
    /// even for a live connection, so a missing peer PID is not a close signal.
    func isConnectionLiveForApproval(_ connectionID: UUID) -> Bool {
        guard let generation = connectionLifecycleGenerationByID[connectionID] else { return false }
        return isCurrentConnection(connectionID, lifecycleGeneration: generation)
    }

    /// Returns the verified peer PID for a bootstrap socket connection, if available.
    func peerPID(for connectionID: UUID) async -> Int? {
        guard let connection = connections[connectionID] else { return nil }
        guard let bootstrap = connection as? BootstrapSocketConnectionManager else { return nil }
        return await bootstrap.peerPID()
    }

    /// Update service bindings - no longer needed but kept for compatibility
    func updateServiceBindings(_ newBindings: [String: Binding<Bool>]) async {
        // No-op since we don't use individual service bindings anymore
        // All services are controlled by the master enabled state
    }

    // MARK: - Admission helpers

    private static var emitResourceContent: Bool {
        UserDefaults.standard.bool(forKey: "mcp.emitResourceContent")
    }

    static func formatToolResult(
        toolName: String,
        args: [String: Value],
        value: Value
    ) -> [MCP.Tool.Content] {
        let emit = Self.emitResourceContent
        return ToolOutputFormatter.buildContentBlocks(
            toolName: toolName,
            args: args,
            result: value,
            emitResources: emit
        )
    }

    /// Extract text content from tool result content blocks for observer callbacks
    static func extractTextFromContentBlocks(_ blocks: [MCP.Tool.Content]) -> String {
        blocks.compactMap { block -> String? in
            switch block {
            case .text(text: let text, annotations: _, _meta: _):
                text
            default:
                nil
            }
        }.joined(separator: "\n")
    }

    private static func languageTag(forPath path: String) -> String {
        // Deprecated: use ToolOutputFormatter.languageTag(forPath:) instead
        ToolOutputFormatter.languageTag(forPath: path)
    }

    private static func prettyJSON(_ value: Value) -> String {
        do {
            let encoder = JSONEncoder()
            encoder.userInfo[Ontology.DateTime.timeZoneOverrideKey] = TimeZone.current
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
            let data = try encoder.encode(value)
            return String(data: data, encoding: .utf8) ?? "{}"
        } catch {
            return "{}"
        }
    }

    // MARK: - Admission helpers

    private struct DirectAdmissionFence {
        let connectionIdentity: ObjectIdentifier
        let lifecycleGeneration: UInt64
    }

    private func captureDirectAdmissionFence(connectionID: UUID) -> DirectAdmissionFence? {
        guard !connectionsBeingRemoved.contains(connectionID),
              let connection = connections[connectionID],
              let connectionLifecycleGeneration = connectionLifecycleGenerationByID[connectionID],
              isCurrentLifecycle(connectionLifecycleGeneration)
        else { return nil }
        return DirectAdmissionFence(
            connectionIdentity: ObjectIdentifier(connection as AnyObject),
            lifecycleGeneration: connectionLifecycleGeneration
        )
    }

    private func isCurrentDirectAdmission(
        connectionID: UUID,
        fence: DirectAdmissionFence
    ) -> Bool {
        guard !connectionsBeingRemoved.contains(connectionID),
              isCurrentLifecycle(fence.lifecycleGeneration),
              connectionLifecycleGenerationByID[connectionID] == fence.lifecycleGeneration,
              let connection = connections[connectionID]
        else { return false }
        return ObjectIdentifier(connection as AnyObject) == fence.connectionIdentity
    }

    private func removePendingDirectAdmissionIfOwned(
        connectionID: UUID,
        clientID: String,
        fence: DirectAdmissionFence
    ) {
        guard isCurrentDirectAdmission(connectionID: connectionID, fence: fence),
              pendingConnections[connectionID] == clientID
        else { return }
        pendingConnections.removeValue(forKey: connectionID)
    }

    func tryReserveConnectionSlot(connectionID: UUID, clientID: String) async -> Bool {
        guard let admissionFence = captureDirectAdmissionFence(connectionID: connectionID) else {
            return false
        }

        // 0a) Check if this clientID is in user-kill cooldown (prevents auto-reconnect race)
        if isClientInUserKillCooldown(clientID) {
            let remainingTTL = remainingUserKillCooldown(clientID) ?? 0
            log.notice("Rejecting connection \(connectionID) from '\(clientID)' - in user-kill cooldown (remaining: \(String(format: "%.1f", remainingTTL))s of \(Int(userKilledClientCooldown))s)")
            return false
        }

        // 0b) Prune dead slots for this client (defensive cleanup)
        pruneDeadSlots(for: clientID)
        // Ensure the handshake name is visible even if admission blocks briefly.
        pendingConnections[connectionID] = clientID
        #if DEBUG
            await debugAfterDirectAdmissionPendingPublishedForTesting?(connectionID)
            guard isCurrentDirectAdmission(connectionID: connectionID, fence: admissionFence) else {
                return false
            }
        #endif

        // Global and per-client admission may suspend independently. Stabilize both predicates
        // before committing the direct admission so a bootstrap reservation created during a
        // per-client await cannot be missed.
        cleanupExpiredBootstrapReservations()
        while true {
            // Ensure global headroom using the same replacement-aware load as bootstrap admission.
            if effectiveGlobalAdmissionLoad() >= maxGlobalConnections {
                await pruneNonViableConnections()
                guard isCurrentDirectAdmission(connectionID: connectionID, fence: admissionFence) else {
                    return false
                }
            }
            while effectiveGlobalAdmissionLoad() >= maxGlobalConnections {
                let evictionResult = await evictLeastValuableGlobalForAdmission(
                    preserveOnePerClient: preserveOnePerClient,
                    capacityPredicate: .direct
                )
                guard isCurrentDirectAdmission(connectionID: connectionID, fence: admissionFence) else {
                    return false
                }
                if effectiveGlobalAdmissionLoad() < maxGlobalConnections {
                    break
                }
                switch evictionResult {
                case .evicted, .capacityChanged:
                    continue
                case .noProgress, .admissionContextInvalidated:
                    removePendingDirectAdmissionIfOwned(
                        connectionID: connectionID,
                        clientID: clientID,
                        fence: admissionFence
                    )
                    log.notice("Rejecting connection \(connectionID) from '\(clientID)' - global capacity full (effective=\(effectiveGlobalAdmissionLoad()), cap=\(maxGlobalConnections))")
                    return false
                }
            }

            // Enforce per-client cap with hygiene + eviction using effective membership.
            var effectiveSet = effectiveActiveConnectionIDs(for: clientID)
            while effectiveSet.count >= maxConnectionsPerClient {
                await pruneNonViableConnections()
                guard isCurrentDirectAdmission(connectionID: connectionID, fence: admissionFence) else {
                    return false
                }
                pruneDeadSlots(for: clientID)
                effectiveSet = effectiveActiveConnectionIDs(for: clientID)
                if effectiveSet.count < maxConnectionsPerClient {
                    break
                }

                let evictionResult = await evictLeastValuable(
                    for: clientID,
                    capacityLimit: maxConnectionsPerClient
                )
                guard isCurrentDirectAdmission(connectionID: connectionID, fence: admissionFence) else {
                    return false
                }
                effectiveSet = effectiveActiveConnectionIDs(for: clientID)
                if effectiveSet.count < maxConnectionsPerClient {
                    break
                }

                switch evictionResult {
                case .evicted, .capacityChanged:
                    continue
                case .noProgress:
                    removePendingDirectAdmissionIfOwned(
                        connectionID: connectionID,
                        clientID: clientID,
                        fence: admissionFence
                    )
                    log.notice("Rejecting connection \(connectionID) from '\(clientID)' - per-client capacity full (active=\(effectiveSet.count), cap=\(maxConnectionsPerClient))")
                    return false
                }
            }

            guard isCurrentDirectAdmission(connectionID: connectionID, fence: admissionFence) else {
                return false
            }
            if effectiveGlobalAdmissionLoad() < maxGlobalConnections {
                break
            }
        }

        // Reserve & index without discarding any removing member that still owns cleanup identity.
        var set = activeConnectionsByClient[clientID, default: []]
        set.insert(connectionID)
        activeConnectionsByClient[clientID] = set
        if clientIDByConnection[connectionID] != clientID, let runID = runIDByConnectionID[connectionID] {
            advanceRunCatalogCausalWatermark(for: runID)
        }
        clientIDByConnection[connectionID] = clientID
        connectionLog("Admitted connection \(connectionID) with clientID='\(clientID)'")
        // Once admitted, the authoritative map is set — drop only the pending label this admission owns.
        if pendingConnections[connectionID] == clientID {
            pendingConnections.removeValue(forKey: connectionID)
        }

        // 4) Initialize stats if not already present
        if connectionStats[connectionID] == nil {
            connectionStats[connectionID] = ConnectionStats(
                createdAt: Date(),
                totalToolCalls: 0,
                lastToolCallAt: nil
            )
        }
        return true
    }

    func releaseConnectionSlot(connectionID: UUID) async {
        if let clientID = clientIDByConnection[connectionID] {
            var set = activeConnectionsByClient[clientID] ?? []
            set.remove(connectionID)
            if set.isEmpty {
                activeConnectionsByClient.removeValue(forKey: clientID)
            } else {
                activeConnectionsByClient[clientID] = set
            }
            clientIDByConnection.removeValue(forKey: connectionID)
        }
    }

    /// Evict least valuable eligible connection for this client.
    func evictLeastValuable(
        for clientID: String,
        capacityLimit: Int? = nil
    ) async -> PerClientAdmissionEvictionResult {
        let initialEffectiveConnections = effectiveActiveConnectionIDs(for: clientID)
        guard !initialEffectiveConnections.isEmpty else { return .noProgress }
        func noEvictionResult() -> PerClientAdmissionEvictionResult {
            effectiveActiveConnectionIDs(for: clientID).count < initialEffectiveConnections.count
                ? .capacityChanged
                : .noProgress
        }

        var candidates: [EvictionCandidate] = []
        for id in initialEffectiveConnections {
            guard !creditedBootstrapPredecessorConnectionIDs().contains(id) else { continue }
            guard await isEvictable(id) else {
                if effectiveActiveConnectionIDs(for: clientID).count < initialEffectiveConnections.count {
                    return .capacityChanged
                }
                continue
            }
            if effectiveActiveConnectionIDs(for: clientID).count < initialEffectiveConnections.count {
                return .capacityChanged
            }
            if let candidate = await makeCandidate(for: id),
               !isCreditedBootstrapPredecessor(candidate)
            {
                if effectiveActiveConnectionIDs(for: clientID).count < initialEffectiveConnections.count {
                    return .capacityChanged
                }
                candidates.append(candidate)
            }
        }

        for victim in candidates.sorted(by: isLessValuable) {
            #if DEBUG
                if let debugBeforeAdmissionEvictionCloseForTesting {
                    await debugBeforeAdmissionEvictionCloseForTesting(victim.id)
                }
            #endif
            if effectiveActiveConnectionIDs(for: clientID).count < initialEffectiveConnections.count {
                return .capacityChanged
            }
            guard isCurrentEvictionCandidate(victim),
                  !isCreditedBootstrapPredecessor(victim),
                  clientIDByConnection[victim.id] == clientID,
                  effectiveActiveConnectionIDs(for: clientID).contains(victim.id),
                  let closedLimiters = callLimiters[victim.id]
            else { continue }

            let didClose = await closeConnectionCallLanesIfIdleForEviction(
                victim.id,
                expectedConnectionIdentity: victim.connectionIdentity,
                expectedLimiters: closedLimiters
            )
            guard didClose else {
                if effectiveActiveConnectionIDs(for: clientID).count < initialEffectiveConnections.count {
                    return .capacityChanged
                }
                continue
            }
            guard isCurrentEvictionCandidate(victim),
                  callLimiters[victim.id] === closedLimiters
            else {
                await closedLimiters.markTentativeCloseCommitted()
                return noEvictionResult()
            }

            if isCreditedBootstrapPredecessor(victim) {
                let restored = await restoreConnectionCallLanesAfterAbortedIdleEviction(
                    victim.id,
                    clientID: clientID,
                    connectionIdentity: victim.connectionIdentity,
                    replacing: closedLimiters,
                    requiresClientMembership: false
                )
                if restored {
                    log.notice(
                        "Per-client eviction aborted because \(victim.id) became a credited bootstrap predecessor; restored idle call lanes."
                    )
                }
                continue
            }

            if let capacityLimit,
               effectiveActiveConnectionIDs(for: clientID).count < capacityLimit
            {
                let restored = await restoreConnectionCallLanesAfterAbortedIdleEviction(
                    victim.id,
                    clientID: clientID,
                    connectionIdentity: victim.connectionIdentity,
                    replacing: closedLimiters
                )
                if restored {
                    log.notice(
                        "Per-client eviction aborted after capacity changed during lane closure for \(victim.id); restored idle call lanes."
                    )
                    return .capacityChanged
                }
                guard isCurrentEvictionCandidate(victim),
                      callLimiters[victim.id] === closedLimiters
                else { return .capacityChanged }
            }

            guard !isCreditedBootstrapPredecessor(victim),
                  let committedRemoval = commitConnectionRemoval(
                      connectionID: victim.id,
                      expectedIdentity: victim.connectionIdentity,
                      expectedLifecycleGeneration: victim.lifecycleGeneration
                  )
            else {
                await closedLimiters.markTentativeCloseCommitted()
                return noEvictionResult()
            }
            #if DEBUG
                await debugAfterAdmissionEvictionRemovalCommittedForTesting?(victim.id)
            #endif
            await closedLimiters.markTentativeCloseCommitted()

            log.warning("Per-client eviction: evicting \(victim.id) for client \(clientID) to admit a new connection.")
            _ = await removeConnection(
                victim.id,
                committedRemoval: committedRemoval,
                connectionAlreadyStopped: false,
                context: MCPConnectionCloseContext(
                    reason: "per_client_admission_eviction",
                    initiator: .app
                )
            )
            return .evicted
        }
        return noEvictionResult()
    }

    /// Evict least valuable eligible connection across all clients.
    func evictLeastValuableGlobalForAdmission(
        preserveOnePerClient: Bool,
        sourceListener: BootstrapSocketServer? = nil,
        lifecycleGeneration: UInt64? = nil,
        capacityPredicate: GlobalAdmissionCapacityPredicate = .none
    ) async -> GlobalAdmissionEvictionResult {
        guard isCurrentBootstrapAdmissionContext(
            sourceListener: sourceListener,
            lifecycleGeneration: lifecycleGeneration
        ) else { return .admissionContextInvalidated }

        let initialEffectiveLoad = globalAdmissionLoad(for: capacityPredicate)
        func noEvictionResult() -> GlobalAdmissionEvictionResult {
            globalAdmissionLoad(for: capacityPredicate) < initialEffectiveLoad ? .capacityChanged : .noProgress
        }
        func isCreditedPredecessor(_ connectionID: UUID) -> Bool {
            let prospectiveReplacementCredit: BootstrapReplacementCredit? = switch capacityPredicate {
            case .none, .direct:
                nil
            case let .bootstrap(prospectiveReplacementCredit):
                prospectiveReplacementCredit
            }
            return creditedBootstrapPredecessorConnectionIDs(
                prospectiveReplacementCredit: prospectiveReplacementCredit
            ).contains(connectionID)
        }

        var countsByClient: [String: Int] = [:]
        for clientID in activeConnectionsByClient.keys {
            countsByClient[clientID] = effectiveActiveConnectionIDs(for: clientID).count
        }

        var candidates: [EvictionCandidate] = []
        for id in connections.keys {
            guard isCurrentBootstrapAdmissionContext(
                sourceListener: sourceListener,
                lifecycleGeneration: lifecycleGeneration
            ) else { return .admissionContextInvalidated }
            guard !isCreditedPredecessor(id) else { continue }
            guard await isEvictable(id) else { continue }
            guard isCurrentBootstrapAdmissionContext(
                sourceListener: sourceListener,
                lifecycleGeneration: lifecycleGeneration
            ) else { return .admissionContextInvalidated }
            guard !isCreditedPredecessor(id) else { continue }
            if preserveOnePerClient, let cid = clientIDByConnection[id], (countsByClient[cid] ?? 0) <= 1 {
                continue
            }
            if let candidate = await makeCandidate(for: id) {
                guard isCurrentBootstrapAdmissionContext(
                    sourceListener: sourceListener,
                    lifecycleGeneration: lifecycleGeneration
                ) else { return .admissionContextInvalidated }
                guard !isCreditedPredecessor(id) else { continue }
                candidates.append(candidate)
            }
        }

        if candidates.isEmpty, preserveOnePerClient {
            var anyHasMoreThanOne = false
            for count in countsByClient.values where count > 1 {
                anyHasMoreThanOne = true
                break
            }
            if !anyHasMoreThanOne {
                return await evictLeastValuableGlobalForAdmission(
                    preserveOnePerClient: false,
                    sourceListener: sourceListener,
                    lifecycleGeneration: lifecycleGeneration,
                    capacityPredicate: capacityPredicate
                )
            }
        }

        guard isCurrentBootstrapAdmissionContext(
            sourceListener: sourceListener,
            lifecycleGeneration: lifecycleGeneration
        ) else { return .admissionContextInvalidated }
        for victim in candidates.sorted(by: isLessValuable) {
            guard isCurrentBootstrapAdmissionContext(
                sourceListener: sourceListener,
                lifecycleGeneration: lifecycleGeneration
            ) else { return .admissionContextInvalidated }
            guard !isCreditedPredecessor(victim.id) else { continue }
            #if DEBUG
                if let debugBeforeAdmissionEvictionCloseForTesting {
                    await debugBeforeAdmissionEvictionCloseForTesting(victim.id)
                    guard isCurrentBootstrapAdmissionContext(
                        sourceListener: sourceListener,
                        lifecycleGeneration: lifecycleGeneration
                    ) else { return .admissionContextInvalidated }
                    guard !isCreditedPredecessor(victim.id) else { continue }
                }
            #endif

            guard isCurrentConnectionIdentity(victim.id, expectedIdentity: victim.connectionIdentity),
                  clientIDByConnection[victim.id] == victim.clientID
            else { continue }

            if preserveOnePerClient {
                let currentClientConnections = effectiveActiveConnectionIDs(for: victim.clientID)
                guard currentClientConnections.contains(victim.id),
                      currentClientConnections.count > 1
                else { continue }
            }

            if globalAdmissionHasCapacity(for: capacityPredicate) {
                return .capacityChanged
            }

            guard let closedLimiters = callLimiters[victim.id] else { continue }
            let didClose = await closeConnectionCallLanesIfIdleForEviction(
                victim.id,
                expectedConnectionIdentity: victim.connectionIdentity,
                expectedLimiters: closedLimiters
            )
            let lifecycleStillCurrentAfterClose = isCurrentBootstrapAdmissionContext(
                sourceListener: sourceListener,
                lifecycleGeneration: lifecycleGeneration
            )
            guard didClose else {
                guard lifecycleStillCurrentAfterClose else { return .admissionContextInvalidated }
                continue
            }
            guard isCurrentConnectionIdentity(victim.id, expectedIdentity: victim.connectionIdentity),
                  callLimiters[victim.id] === closedLimiters
            else {
                await closedLimiters.markTentativeCloseCommitted()
                guard lifecycleStillCurrentAfterClose else { return .admissionContextInvalidated }
                continue
            }

            // Once the exact victim's lanes close, a stale lifecycle cannot leave it registered.
            guard lifecycleStillCurrentAfterClose else {
                guard let committedRemoval = commitConnectionRemoval(
                    connectionID: victim.id,
                    expectedIdentity: victim.connectionIdentity,
                    expectedLifecycleGeneration: victim.lifecycleGeneration
                ) else {
                    await closedLimiters.markTentativeCloseCommitted()
                    return .admissionContextInvalidated
                }
                await closedLimiters.markTentativeCloseCommitted()
                log.warning("Global eviction: removing closed victim \(victim.id) after admission lifecycle invalidation.")
                _ = await removeConnection(
                    victim.id,
                    committedRemoval: committedRemoval,
                    connectionAlreadyStopped: false,
                    context: MCPConnectionCloseContext(
                        reason: "global_admission_eviction_lifecycle_invalidated",
                        initiator: .app
                    )
                )
                return .admissionContextInvalidated
            }

            let currentClientConnections = effectiveActiveConnectionIDs(for: victim.clientID)
            let becameCreditedPredecessor = isCreditedPredecessor(victim.id)
            let becameSoleProtectedConnection = preserveOnePerClient
                && currentClientConnections.contains(victim.id)
                && currentClientConnections.count == 1
            if becameCreditedPredecessor || becameSoleProtectedConnection {
                let restored = await restoreConnectionCallLanesAfterAbortedIdleEviction(
                    victim.id,
                    clientID: victim.clientID,
                    connectionIdentity: victim.connectionIdentity,
                    replacing: closedLimiters,
                    requiresClientMembership: !becameCreditedPredecessor
                )
                if restored {
                    let reason = becameCreditedPredecessor
                        ? "became a credited bootstrap predecessor"
                        : "became the sole connection for client \(victim.clientID)"
                    log.notice(
                        "Global eviction aborted after \(victim.id) \(reason); restored idle call lanes."
                    )
                    continue
                }

                // Restoration failure means the exact identity or lifecycle changed; never
                // remove a newly protected/current replacement through the stale victim ID.
                continue
            }

            if globalAdmissionHasCapacity(for: capacityPredicate) {
                let restored = await restoreConnectionCallLanesAfterAbortedIdleEviction(
                    victim.id,
                    clientID: victim.clientID,
                    connectionIdentity: victim.connectionIdentity,
                    replacing: closedLimiters
                )
                if restored {
                    log.notice(
                        "Global eviction aborted after capacity changed during lane closure for \(victim.id); restored idle call lanes."
                    )
                    return .capacityChanged
                }

                guard !isCreditedPredecessor(victim.id),
                      let committedRemoval = commitConnectionRemoval(
                          connectionID: victim.id,
                          expectedIdentity: victim.connectionIdentity,
                          expectedLifecycleGeneration: victim.lifecycleGeneration
                      )
                else {
                    await closedLimiters.markTentativeCloseCommitted()
                    return .capacityChanged
                }
                log.warning("Global eviction could not restore closed victim \(victim.id); removing it.")
                _ = await removeConnection(
                    victim.id,
                    committedRemoval: committedRemoval,
                    connectionAlreadyStopped: false,
                    context: MCPConnectionCloseContext(
                        reason: "global_admission_eviction_restore_failed",
                        initiator: .app
                    )
                )
                guard isCurrentBootstrapAdmissionContext(
                    sourceListener: sourceListener,
                    lifecycleGeneration: lifecycleGeneration
                ) else { return .admissionContextInvalidated }
                return .evicted
            }

            // Atomic lane closure commits this exact victim to eviction. Claim exact removal
            // ownership before the cross-actor limiter notification so credit cannot appear in between.
            guard !isCreditedPredecessor(victim.id),
                  let committedRemoval = commitConnectionRemoval(
                      connectionID: victim.id,
                      expectedIdentity: victim.connectionIdentity,
                      expectedLifecycleGeneration: victim.lifecycleGeneration
                  )
            else {
                await closedLimiters.markTentativeCloseCommitted()
                continue
            }
            await closedLimiters.markTentativeCloseCommitted()
            log.warning("Global eviction: evicting \(victim.id) (client \(victim.clientID)) to admit a new connection.")
            _ = await removeConnection(
                victim.id,
                committedRemoval: committedRemoval,
                connectionAlreadyStopped: false,
                context: MCPConnectionCloseContext(
                    reason: "global_admission_eviction",
                    initiator: .app
                )
            )
            guard isCurrentBootstrapAdmissionContext(
                sourceListener: sourceListener,
                lifecycleGeneration: lifecycleGeneration
            ) else { return .admissionContextInvalidated }
            return .evicted
        }
        return noEvictionResult()
    }

    private func globalAdmissionLoad(
        for predicate: GlobalAdmissionCapacityPredicate
    ) -> Int {
        switch predicate {
        case .none, .direct:
            effectiveGlobalAdmissionLoad()
        case let .bootstrap(prospectiveReplacementCredit):
            effectiveGlobalAdmissionLoad(
                prospectiveReplacementCredit: prospectiveReplacementCredit
            )
        }
    }

    private func globalAdmissionHasCapacity(
        for predicate: GlobalAdmissionCapacityPredicate
    ) -> Bool {
        switch predicate {
        case .none:
            false
        case .direct, .bootstrap:
            globalAdmissionLoad(for: predicate) < maxGlobalConnections
        }
    }

    func isCurrentBootstrapAdmissionContext(
        sourceListener: BootstrapSocketServer?,
        lifecycleGeneration: UInt64?
    ) -> Bool {
        switch (sourceListener, lifecycleGeneration) {
        case (nil, nil):
            true
        case let (sourceListener?, lifecycleGeneration?):
            isCurrentBootstrapAdmissionListener(sourceListener, lifecycleGeneration: lifecycleGeneration)
        default:
            false
        }
    }
}
