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

#if DEBUG
    extension ServerNetworkManager {
        func debugClearPersistedRoutingState() {
            routingState.records.removeAll()
            lastWindowByClientSession.removeAll()
            saveRoutingState()
        }

        func debugClearPersistedRoutingState(for clientName: String) {
            for key in matchingClientKeys(for: clientName, in: Array(routingState.records.keys)) {
                routingState.records.removeValue(forKey: key)
            }
            for key in matchingClientKeys(for: clientName, in: Array(lastWindowByClientSession.keys)) {
                lastWindowByClientSession.removeValue(forKey: key)
            }
            for key in matchingClientKeys(for: clientName, in: Array(liveRunAffinityByClientSession.keys)) {
                liveRunAffinityByClientSession.removeValue(forKey: key)
            }
            saveRoutingState()
        }

        /// Test cleanup must join the existing removal owner, not merely request removal.
        /// Keep production duplicate-removal calls non-joining: an owner can depend on them.
        func debugRemoveConnection(_ id: UUID, onJoiningRemoval: (@Sendable () -> Void)? = nil) async {
            #if DEBUG
                debugExecutionWatchdogAbortTargets.removeValue(forKey: id)
            #endif
            await removeConnection(
                id,
                context: MCPConnectionCloseContext(
                    reason: "debug_remove_connection",
                    initiator: .app
                )
            )
            // Joining the exact operation also covers the committed-before-body interval.
            // A bare removal flag can outlive an invalidated commit and is not a completion owner.
            guard debugConnectionRemovalOperations[id] != nil else { return }
            await withCheckedContinuation { continuation in
                debugConnectionRemovalOperations[id]?.waiters.append(continuation)
                onJoiningRemoval?()
            }
        }

        func debugFinishConnectionRemoval(_ id: UUID, token: UUID) {
            guard debugConnectionRemovalOperations[id]?.token == token,
                  let operation = debugConnectionRemovalOperations.removeValue(forKey: id)
            else { return }
            operation.waiters.forEach { $0.resume() }
        }

        func debugConnectionRemovalWaiterCount(for id: UUID) -> Int {
            debugConnectionRemovalOperations[id]?.waiters.count ?? 0
        }

        func debugHasConnectionRemovalOperation(for id: UUID) -> Bool {
            debugConnectionRemovalOperations[id] != nil
        }

        #if DEBUG
            func debugInstallConnectionLimiterForTesting(
                connectionID: UUID,
                fileReadLimit: Int? = nil,
                idleWaitSleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
                    try await Task.sleep(for: duration)
                }
            ) async -> AsyncLimiter {
                let limiters = MCPConnectionCallLimiters(
                    fileReadLimit: fileReadLimit ?? MCPDomainToolAdmissionLimits.fileReadConnection,
                    idleWaitSleep: idleWaitSleep
                )
                callLimiters[connectionID] = limiters
                return await limiters.limiterForTesting(.ordinary)
            }

            struct DebugDirectAdmissionState: Equatable {
                let pendingClientID: String?
                let indexedClientID: String?
                let activeClientIDs: [String]
                let hasStats: Bool
                let lifecycleGeneration: UInt64
                let connectionLifecycleGeneration: UInt64?
            }

            func debugInstallAdmissionEvictionCandidateForTesting(
                connectionID: UUID,
                connection: any MCPServerConnection,
                clientID: String,
                totalToolCalls: Int,
                createdAt: Date
            ) {
                if !isRunningState {
                    lifecycleGeneration &+= 1
                    isRunningState = true
                }
                connections[connectionID] = connection
                connectionLifecycleGenerationByID[connectionID] = lifecycleGeneration
                activeConnectionsByClient[clientID, default: []].insert(connectionID)
                clientIDByConnection[connectionID] = clientID
                callLimiters[connectionID] = MCPConnectionCallLimiters()
                connectionStats[connectionID] = ConnectionStats(
                    createdAt: createdAt,
                    totalToolCalls: totalToolCalls,
                    lastToolCallAt: nil
                )
            }

            func debugInstallDirectAdmissionConnectionForTesting(
                connectionID: UUID,
                connection: any MCPServerConnection,
                pendingClientID: String? = nil,
                advanceLifecycleGeneration: Bool = false
            ) {
                if !isRunningState || advanceLifecycleGeneration {
                    lifecycleGeneration &+= 1
                }
                isRunningState = true
                connections[connectionID] = connection
                connectionLifecycleGenerationByID[connectionID] = lifecycleGeneration
                if let pendingClientID {
                    pendingConnections[connectionID] = pendingClientID
                } else {
                    pendingConnections.removeValue(forKey: connectionID)
                }
                if let indexedClientID = clientIDByConnection.removeValue(forKey: connectionID) {
                    var indexedConnections = activeConnectionsByClient[indexedClientID] ?? []
                    indexedConnections.remove(connectionID)
                    if indexedConnections.isEmpty {
                        activeConnectionsByClient.removeValue(forKey: indexedClientID)
                    } else {
                        activeConnectionsByClient[indexedClientID] = indexedConnections
                    }
                }
                connectionStats.removeValue(forKey: connectionID)
            }

            func debugSetObservedPeerPIDForTesting(_ peerPID: Int?, connectionID: UUID) {
                if let peerPID {
                    bootstrapObservedPeerPIDByConnectionID[connectionID] = peerPID
                } else {
                    bootstrapObservedPeerPIDByConnectionID.removeValue(forKey: connectionID)
                }
            }

            func debugSetBootstrapRunBindingTicketForTesting(
                _ ticket: String?,
                connectionID: UUID,
                pendingClientName: String? = nil
            ) {
                if let ticket = MCPBootstrapProtocol.sanitizedRunBindingTicket(ticket) {
                    bootstrapRunBindingTicketByConnectionID[connectionID] = ticket
                    if let pendingClientName {
                        pendingConnections[connectionID] = pendingClientName
                    }
                } else {
                    bootstrapRunBindingTicketByConnectionID.removeValue(forKey: connectionID)
                    pendingConnections.removeValue(forKey: connectionID)
                }
            }

            func debugDirectAdmissionStateForTesting(connectionID: UUID) -> DebugDirectAdmissionState {
                DebugDirectAdmissionState(
                    pendingClientID: pendingConnections[connectionID],
                    indexedClientID: clientIDByConnection[connectionID],
                    activeClientIDs: activeConnectionsByClient.compactMap { clientID, connectionIDs in
                        connectionIDs.contains(connectionID) ? clientID : nil
                    }.sorted(),
                    hasStats: connectionStats[connectionID] != nil,
                    lifecycleGeneration: lifecycleGeneration,
                    connectionLifecycleGeneration: connectionLifecycleGenerationByID[connectionID]
                )
            }

            func debugBindSessionTokenForAdmissionTesting(_ sessionToken: String, to connectionID: UUID) {
                bindSessionToken(sessionToken, to: connectionID)
            }

            func debugUnbindSessionTokenForAdmissionTesting(_ sessionToken: String, from connectionID: UUID) {
                unbindSessionToken(sessionToken, forConnectionID: connectionID)
            }

            func debugConnectionIDForSessionTokenForTesting(_ sessionToken: String) -> UUID? {
                connectionIDBySessionToken[sessionToken]
            }

            func debugSetAfterDirectAdmissionPendingPublishedForTesting(
                _ handler: (@Sendable (UUID) async -> Void)?
            ) {
                debugAfterDirectAdmissionPendingPublishedForTesting = handler
            }

            func debugSetAfterBootstrapPolicyReadinessForTesting(
                _ handler: (@Sendable (String) async -> Void)?
            ) {
                debugAfterBootstrapPolicyReadinessForTesting = handler
            }

            func debugSetAfterConnectionCallLimiterResolutionForTesting(
                _ handler: (@Sendable (UUID) async -> Void)?
            ) {
                debugAfterConnectionCallLimiterResolutionForTesting = handler
            }

            func debugSetAfterConnectionCallPermitAcquiredForTesting(
                _ handler: (@Sendable (UUID) async -> Void)?
            ) {
                debugAfterConnectionCallPermitAcquiredForTesting = handler
            }

            func debugSetAfterConnectionCallLimiterRejectionForTesting(
                _ handler: (@Sendable (UUID) async -> Void)?
            ) {
                debugAfterConnectionCallLimiterRejectionForTesting = handler
            }

            func debugSetBeforeAdmissionEvictionCloseForTesting(
                _ handler: (@Sendable (UUID) async -> Void)?
            ) {
                debugBeforeAdmissionEvictionCloseForTesting = handler
            }

            func debugSetDuringAdmissionEvictionCloseForTesting(
                _ handler: (@Sendable (UUID) async -> Void)?
            ) {
                debugDuringAdmissionEvictionCloseForTesting = handler
            }

            func debugSetAfterAdmissionEvictionRemovalCommittedForTesting(
                _ handler: (@Sendable (UUID) async -> Void)?
            ) {
                debugAfterAdmissionEvictionRemovalCommittedForTesting = handler
            }

            func debugSetBootstrapPredecessorStopGraceSleepForTesting(
                _ sleep: (@Sendable (Duration) async throws -> Void)?
            ) {
                debugBootstrapPredecessorStopGraceSleepForTesting = sleep
            }

            func debugEvictLeastValuableForTesting(clientID: String) async -> Bool {
                await evictLeastValuable(for: clientID) == .evicted
            }

            func debugEvictLeastValuableGlobalForAdmissionForTesting(
                preserveOnePerClient: Bool
            ) async -> Bool {
                await evictLeastValuableGlobalForAdmission(
                    preserveOnePerClient: preserveOnePerClient
                ) == .evicted
            }

            func debugConfigureGlobalAdmissionForTesting(
                maxGlobalConnections: Int?,
                preserveOnePerClient: Bool?
            ) {
                debugMaxGlobalConnectionsForTesting = maxGlobalConnections
                debugPreserveOnePerClientForTesting = preserveOnePerClient
            }

            func debugConfigurePerClientAdmissionForTesting(maxConnectionsPerClient: Int?) {
                debugMaxConnectionsPerClientForTesting = maxConnectionsPerClient
            }

            func debugConfigurePressureEvictionForTesting(idleSeconds: Int?) {
                debugPressureEvictIdleSecondsForTesting = idleSeconds
            }

            func debugPressureEvictIdleConnectionsForTesting() async {
                await pressureEvictIdleConnectionsIfNeeded()
            }

            func debugBootstrapAdmissionHasCapacityForTesting() async -> Bool {
                await ensureGlobalCapacityForBootstrapAdmission(
                    sourceListener: nil,
                    lifecycleGeneration: nil,
                    prospectiveReplacementCredit: nil
                ) == .available
            }

            func debugBootstrapAdmissionHasCapacityForTesting(sessionToken: String) async -> Bool {
                await debugAfterBootstrapPolicyReadinessForTesting?(sessionToken)
                if !isRunningState {
                    lifecycleGeneration &+= 1
                    isRunningState = true
                }
                let connectionID = UUID()
                guard claimBootstrapAdmission(
                    sessionToken: sessionToken,
                    connectionID: connectionID,
                    lifecycleGeneration: lifecycleGeneration
                ) else { return false }
                let replacementCredit = bootstrapAdmissionClaimsBySessionToken[sessionToken]?.replacementCredit
                let result = await ensureGlobalCapacityForBootstrapAdmission(
                    sourceListener: nil,
                    lifecycleGeneration: nil,
                    prospectiveReplacementCredit: replacementCredit
                ) == .available
                releaseBootstrapAdmissionClaim(
                    sessionToken: sessionToken,
                    connectionID: connectionID,
                    lifecycleGeneration: lifecycleGeneration
                )
                return result
            }

            func debugEffectiveRegisteredConnectionCountForTesting() -> Int {
                effectiveRegisteredConnectionCount
            }

            func debugEffectiveGlobalAdmissionLoadForTesting() -> Int {
                effectiveGlobalAdmissionLoad()
            }

            func debugGlobalAdmissionLoadComponentsForTesting() -> (
                registeredConnections: Int,
                reservations: Int,
                replacementCredits: Int,
                effectiveLoad: Int
            ) {
                let snapshot = globalAdmissionLoadSnapshot()
                return (
                    registeredConnections: snapshot.registeredConnectionCount,
                    reservations: snapshot.reservationCount,
                    replacementCredits: snapshot.replacementCreditCount,
                    effectiveLoad: snapshot.effectiveLoad
                )
            }

            func debugClaimBootstrapAdmissionForTesting(
                connectionID: UUID,
                sessionToken: String
            ) -> Bool {
                if !isRunningState {
                    lifecycleGeneration &+= 1
                    isRunningState = true
                }
                return claimBootstrapAdmission(
                    sessionToken: sessionToken,
                    connectionID: connectionID,
                    lifecycleGeneration: lifecycleGeneration
                )
            }

            func debugProtectedBootstrapPredecessorConnectionIDsForTesting() -> Set<UUID> {
                creditedBootstrapPredecessorConnectionIDs()
            }

            func debugReserveBootstrapSlotForTesting(
                connectionID: UUID,
                sessionToken: String
            ) -> Bool {
                if !isRunningState {
                    lifecycleGeneration &+= 1
                    isRunningState = true
                }
                guard claimBootstrapAdmission(
                    sessionToken: sessionToken,
                    connectionID: connectionID,
                    lifecycleGeneration: lifecycleGeneration
                ) else { return false }
                guard reserveBootstrapSlot(
                    connectionID: connectionID,
                    lifecycleGeneration: lifecycleGeneration,
                    sessionToken: sessionToken
                ) else {
                    releaseBootstrapAdmissionClaim(
                        sessionToken: sessionToken,
                        connectionID: connectionID,
                        lifecycleGeneration: lifecycleGeneration
                    )
                    return false
                }
                return true
            }

            func debugReleaseBootstrapAdmissionClaimForTesting(
                connectionID: UUID,
                sessionToken: String
            ) {
                releaseBootstrapAdmissionClaim(
                    sessionToken: sessionToken,
                    connectionID: connectionID,
                    lifecycleGeneration: lifecycleGeneration
                )
            }

            func debugRollbackBootstrapReservationForTesting(connectionID: UUID) async {
                await rollbackBootstrapReservation(
                    connectionID: connectionID,
                    lifecycleGeneration: lifecycleGeneration,
                    reason: "DEBUG test rollback"
                )
            }

            func debugCommitBootstrapReservationAccountingForTesting(connectionID: UUID) async -> Bool {
                guard let reservation = bootstrapReservations[connectionID],
                      Date().timeIntervalSince(reservation.createdAt) < bootstrapReservationTTL
                else {
                    await abandonPendingBootstrapCommit(
                        connectionID: connectionID,
                        lifecycleGeneration: lifecycleGeneration,
                        reason: "DEBUG expired commit"
                    )
                    return false
                }
                return takeBootstrapReservation(
                    connectionID: connectionID,
                    lifecycleGeneration: lifecycleGeneration
                ) != nil
            }

            func debugAgeBootstrapReservationPastExpiryForTesting(connectionID: UUID) {
                guard var reservation = bootstrapReservations[connectionID] else { return }
                reservation.createdAt = Date(
                    timeIntervalSinceNow: -(bootstrapReservationTTL + 1)
                )
                bootstrapReservations[connectionID] = reservation
            }

            func debugExpireBootstrapReservationForTesting(connectionID: UUID) {
                debugAgeBootstrapReservationPastExpiryForTesting(connectionID: connectionID)
                cleanupExpiredBootstrapReservations()
            }

            func debugRegisterConnectionForSocketFixture(
                connectionID: UUID,
                connection: any MCPServerConnection,
                clientName: String,
                sessionToken: String,
                bootstrapPeerPID: Int? = nil
            ) {
                if !isRunningState {
                    lifecycleGeneration &+= 1
                    isRunningState = true
                }
                debugExecutionWatchdogAbortTargets[connectionID] = connection
                connections[connectionID] = connection
                connectionLifecycleGenerationByID[connectionID] = lifecycleGeneration
                if let bootstrapPeerPID {
                    bootstrapClaimedPIDByConnectionID[connectionID] = bootstrapPeerPID
                    bootstrapObservedPeerPIDByConnectionID[connectionID] = bootstrapPeerPID
                }
                pendingConnections[connectionID] = clientName
                bindSessionToken(sessionToken, to: connectionID)
                if callLimiters[connectionID] == nil {
                    callLimiters[connectionID] = MCPConnectionCallLimiters()
                }
            }

            func debugConnectionIDForSessionToken(_ sessionToken: String) -> UUID? {
                existingConnectionID(forSessionToken: sessionToken)
            }

            func debugBootstrapProcessIdentityForTesting(
                connectionID: UUID
            ) -> BootstrapClientProcessIdentity? {
                guard let claimedPID = bootstrapClaimedPIDByConnectionID[connectionID] else { return nil }
                return BootstrapClientProcessIdentity(
                    claimedPID: claimedPID,
                    observedKernelPID: bootstrapObservedPeerPIDByConnectionID[connectionID]
                )
            }

            func debugSetTerminalRecordDirectoryURLForTesting(_ directoryURL: URL?) {
                debugTerminalRecordDirectoryURLForTesting = directoryURL
            }

            func debugSetToolExecutionWatchdogEnvironment(_ environment: MCPToolExecutionWatchdogEnvironment) {
                toolExecutionWatchdogEnvironment = environment
            }

            func debugResetToolExecutionWatchdogEnvironment() {
                toolExecutionWatchdogEnvironment = .continuous()
            }

            func debugSetAfterPromptExportProviderEntryForTesting(
                _ handler: (@Sendable (UUID, String) async -> Void)?
            ) {
                debugAfterPromptExportProviderEntryForTesting = handler
            }

            func debugSetAfterPromptExportHostCompletionForTesting(
                _ handler: (@Sendable (UUID, String, Duration) -> Void)?
            ) {
                debugAfterPromptExportHostCompletionForTesting = handler
            }

            func debugSetResolvedToolOperationOverride(
                toolName: String,
                operation: (@Sendable () async throws -> Value)?
            ) {
                if let operation {
                    debugResolvedToolOperationOverrides[toolName] = operation
                } else {
                    debugResolvedToolOperationOverrides.removeValue(forKey: toolName)
                }
            }

            func debugSetDomainPeerIdentityForTesting(
                connectionID: UUID,
                identity: DebugDomainPeerIdentity?
            ) {
                if let identity {
                    debugDomainPeerIdentityByConnectionID[connectionID] = identity
                } else {
                    debugDomainPeerIdentityByConnectionID.removeValue(forKey: connectionID)
                }
            }

            func debugDomainInvocationSecurityContextForTesting(
                connectionID: UUID,
                invocationID: UUID = UUID(),
                toolName: String
            ) async -> DomainToolInvocationSecurityContext {
                await domainInvocationSecurityContext(
                    connectionID: connectionID,
                    invocationID: invocationID,
                    toolName: toolName
                )
            }

            func debugSetBeforeToolRequestIdentityClaimForTesting(
                _ handler: (@Sendable (UUID, JSONRPCBridgeID) async -> Void)?
            ) {
                debugBeforeToolRequestIdentityClaimForTesting = handler
            }

            func debugSetBeforeToolResultFormattingForTesting(
                _ handler: (@Sendable (UUID, String) async -> Void)?
            ) {
                debugBeforeToolResultFormattingForTesting = handler
            }

            /// Existing outer-handler ownership outlives wrapper cleanup and observer suspension.
            nonisolated func debugHasPendingToolCardObservations(windowID: Int, runID: UUID) -> Bool {
                toolCardOwnershipLedger.snapshots().contains { $0.key.windowID == windowID && $0.key.runID == runID && !$0.invocationIDs.isEmpty }
            }

            func debugSetBeforeToolCompletionObserversForTesting(
                _ handler: (@Sendable (UUID, String) async -> Void)?
            ) {
                debugBeforeToolCompletionObserversForTesting = handler
            }

            func debugSetBeforePromptExportPublicationClaimForTesting(
                _ handler: (@Sendable (UUID, String) async -> Void)?
            ) {
                debugBeforePromptExportPublicationClaimForTesting = handler
            }

            func debugIsExecutionWatchdogTerminal(connectionID: UUID) -> Bool {
                executionWatchdogTerminalConnections.contains(connectionID)
            }

            func debugExecutionWatchdogAdmittedCallCount(connectionID: UUID) async -> Int {
                await callLimiters[connectionID]?.executionWatchdogDiagnostics().admittedCallCount ?? 0
            }

            func debugCodeStructureSettlementSnapshot(
                windowID: Int
            ) -> MCPCodeStructureSettlementRegistry.Snapshot {
                codeStructureSettlementRegistry.snapshot(windowID: windowID)
            }

            func debugAwaitCodeStructureSettlementDrain(windowID: Int) async {
                await codeStructureSettlementRegistry.awaitDrained(windowID: windowID)
            }
        #endif

        struct DebugActiveToolScopeSnapshot: Equatable {
            let scopeID: UUID
            let windowID: Int
            let connectionID: UUID
            let toolName: String
            let sequence: UInt64
        }

        func debugBeginActiveToolScopeForTesting(
            windowID: Int,
            connectionID: UUID,
            toolName: String,
            scopeID: UUID
        ) -> UUID? {
            beginActiveToolScope(
                windowID: windowID,
                connectionID: connectionID,
                toolName: toolName,
                scopeID: scopeID
            )?.scopeID
        }

        func debugEndActiveToolScopeForTesting(windowID: Int, scopeID: UUID) -> Bool {
            endActiveToolScope(ActiveToolScopeHandle(windowID: windowID, scopeID: scopeID))
        }

        func debugActiveToolScopesForTesting() -> [DebugActiveToolScopeSnapshot] {
            activeToolScopesByWindow.flatMap { windowID, scopes in
                scopes.map { scopeID, scope in
                    DebugActiveToolScopeSnapshot(
                        scopeID: scopeID,
                        windowID: windowID,
                        connectionID: scope.connectionID,
                        toolName: scope.toolName,
                        sequence: scope.sequence
                    )
                }
            }
            .sorted { lhs, rhs in
                if lhs.sequence != rhs.sequence {
                    return lhs.sequence < rhs.sequence
                }
                return lhs.scopeID.uuidString < rhs.scopeID.uuidString
            }
        }

        func debugSetBeforeActiveToolCancellationScanForTesting(
            _ handler: (@Sendable (UUID, [UUID]) async -> Void)?
        ) {
            debugBeforeActiveToolCancellationScanForTesting = handler
        }

        func debugSetConnectionWindowForTesting(connectionID: UUID, windowID: Int?) {
            if let windowID {
                presentationWindowByConnection[connectionID] = windowID
                resolvedPresentationWindowByConnection[connectionID] = windowID
            } else {
                presentationWindowByConnection.removeValue(forKey: connectionID)
                resolvedPresentationWindowByConnection.removeValue(forKey: connectionID)
            }
        }

        func debugCancelActiveToolsOwnedByConnection(
            _ connectionID: UUID,
            assignedWindowID: Int? = nil,
            reason: String = "test"
        ) async -> Int {
            _ = assignedWindowID
            return await cancelActiveToolsOwnedByConnection(
                connectionID,
                reason: reason
            )
        }

        func debugSetAdditionalTools(for connectionID: UUID, additionalTools: Set<String>?) async {
            if let additionalTools {
                setConnectionAdditionalTools(additionalTools, for: connectionID)
            } else {
                setConnectionAdditionalTools(nil, for: connectionID)
            }
            if connections[connectionID] != nil {
                await notifyToolListChanged(connectionID: connectionID)
            }
        }

        func debugListToolNames(
            for connectionID: UUID,
            hydratePersistedPolicy: Bool = true
        ) async throws -> [String] {
            let windowID = await ensureWindowBindingIfUnambiguous(connectionID: connectionID, reason: "debug/tools/list")
            let isReady = await MCPToolCatalogReadiness.shared.awaitReady(
                windowID: windowID,
                timeout: 5.0
            )
            guard isReady else {
                throw MCPError.internalError("Tool catalog not ready. Please retry.")
            }

            if hydratePersistedPolicy {
                _ = await hydratePersistedAgentModePolicyForConnectionIfNeeded(
                    connectionID: connectionID,
                    reason: "debug/tools/list"
                )
            }

            let disabled = await MainActor.run {
                ToolAvailabilityStore.shared.effectiveDisabledTools
            }
            let policy = effectivePolicyState(for: connectionID)
            let sessionLinkGrantSnapshot = await liveSessionLinkGrantSnapshot(connectionID: connectionID)
            let domainPolicy = MCPToolAdmissionPolicy.clientPolicySnapshot(
                restricted: policy.restricted,
                additional: policy.additional.union(
                    sessionLinkGrantSnapshot?.additionalGrants ?? []
                ),
                taskLabelKind: policy.taskLabelKind,
                allowsAgentExternalControlTools: policy.allowsAgentExternalControlTools,
                hasExactAgentSessionLinkGrant: sessionLinkGrantSnapshot?.hasAnyActiveLink == true,
                canBecomeOverseer: sessionLinkGrantSnapshot?.canListBecomeOverseer == true,
                hasActivatedOverseer: sessionLinkGrantSnapshot?.hasActivatedOverseer == true
            )
            let routeSupport = await resolvedRouteToolSupport(forConnection: connectionID, windowID: presentationWindowByConnection[connectionID] ?? windowID)
            let advertisement = await domainHost.advertisedCatalog(
                MCPDomainCatalogAdvertisementRequest(
                    isGloballyEnabled: isEnabledState,
                    disabledToolNames: disabled,
                    policy: domainPolicy,
                    agentSessionLinkSurface: sessionLinkGrantSnapshot?.toolSurface ?? .full, routeToolSupport: routeSupport,
                    hasActiveAgentRoute: isCurrentCatalogRouteToken(sessionLinkGrantSnapshot?.routeToken)
                )
            )
            let names = advertisement.definitions.map(\.name).sorted()
            await completeRunCatalogObservation(
                connectionID: connectionID,
                initialRouteToken: sessionLinkGrantSnapshot?.routeToken,
                returnedSessionLinkPresence: names.contains(MCPWindowToolName.agentSessionLink),
                returnedSurface: expectedSessionLinkCatalogSurface(connectionID: connectionID, snapshot: sessionLinkGrantSnapshot)
            )
            return names
        }

        /// Exercises the production cache without starting a transport or contacting a provider.
        func debugCachedToolSchema(
            definition: MCPDomainToolDefinition,
            purpose: MCPRunPurpose,
            surface: AgentSessionLinkToolSurface, routeToolSupport: MCPRouteToolSupport = .unrestricted
        ) async throws -> Value {
            let projected = routeToolSupport.project(surface.project(definition))
            return try await cachedSchema(
                for: projected.name,
                schema: projected.inputSchema,
                purpose: purpose,
                agentSessionLinkSurface: surface, routeToolSupport: routeToolSupport
            )
        }

        /// Compatibility helper for tests whose linked endpoints are all outbound observers.
        func debugSetActiveSessionLinkEndpointsForTesting(
            _ endpoints: Set<DomainAgentSessionLinkEndpointIdentity>?
        ) {
            debugAnyActiveSessionLinkEndpointsForTesting = endpoints
            debugOutboundSessionLinkEndpointsForTesting = endpoints
        }

        /// Models catalog reachability independently from outbound observer authority.
        func debugSetSessionLinkCatalogEndpointsForTesting(
            anyActive: Set<DomainAgentSessionLinkEndpointIdentity>?,
            outbound: Set<DomainAgentSessionLinkEndpointIdentity>?
        ) {
            debugAnyActiveSessionLinkEndpointsForTesting = anyActive
            debugOutboundSessionLinkEndpointsForTesting = outbound
        }

        func debugRunCatalogProjection(for runID: UUID) -> AgentSessionLinkRunCatalogProjection? {
            runCatalogObservationByRunID[runID]?.projection
        }

        func debugCurrentRunCatalogOfferInputs(for runID: UUID) async -> MCPRunCatalogOfferInputs? {
            guard let route = await authoritativeRunCatalogRouteToken(for: runID) else { return nil }
            return await runCatalogOfferInputs(route: route)
        }

        func debugSetBeforeCatalogResponseCommitForTesting(_ hook: (@Sendable () async -> Void)?) {
            debugBeforeCatalogResponseCommitForTesting = hook
        }

        func debugHasRunCatalogState(for runID: UUID) -> Bool {
            runCatalogObservationByRunID[runID] != nil || runCatalogWaitersByRunID[runID] != nil
                || runCatalogCausalWatermarkByRunID[runID] != nil
        }

        func debugRunCatalogWaiterCount(for runID: UUID) -> Int {
            runCatalogWaitersByRunID[runID]?.count ?? 0
        }

        func debugRunRouteChangeWaiterCount(for runID: UUID) -> Int {
            runRouteChangeWaitersByRunID[runID]?.count ?? 0
        }

        func debugPublishRunCatalogObservation(
            routeToken: AgentSessionLinkRunCatalogRouteToken,
            hasAgentSessionLink: Bool?
        ) async -> AgentSessionLinkRunCatalogProjection {
            await publishRunCatalogObservation(
                runID: routeToken.runID,
                routeToken: routeToken,
                hasAgentSessionLink: hasAgentSessionLink,
                hasAnyActiveLink: hasAgentSessionLink,
                hasActiveOutboundLink: hasAgentSessionLink,
                supersedesWaiters: false,
                origin: .syntheticDebug
            )
        }

        func debugCompleteRunCatalogObservation(
            connectionID: UUID,
            initialRouteToken: AgentSessionLinkRunCatalogRouteToken?,
            returnedSessionLinkPresence: Bool
        ) async {
            await completeRunCatalogObservation(
                connectionID: connectionID,
                initialRouteToken: initialRouteToken,
                returnedSessionLinkPresence: returnedSessionLinkPresence
            )
        }

        func debugSetBeforeToolEventObserverDeliveryForTesting(
            _ handler: (@Sendable () async -> Void)?
        ) {
            debugBeforeToolEventObserverDeliveryForTesting = handler
        }

        @discardableResult
        func debugFireToolCalledObservers(
            runID: UUID,
            invocationID: UUID,
            toolName: String,
            args: [String: Value]? = nil
        ) async -> Int {
            await fireToolCalledObservers(
                runID: runID,
                invocationID: invocationID,
                toolName: toolName,
                args: args
            )
        }

        @discardableResult
        func debugFireToolCompletedObservers(
            runID: UUID,
            invocationID: UUID,
            toolName: String,
            args: [String: Value]? = nil,
            resultJSON: String,
            isError: Bool
        ) async -> Int {
            await fireToolCompletedObservers(
                runID: runID,
                invocationID: invocationID,
                toolName: toolName,
                args: args,
                resultJSON: resultJSON,
                isError: isError
            )
        }

        func debugClearActiveToolOwner(windowID: Int) {
            removeActiveToolScopesForWindow(windowID)
        }

        func debugPublishTransportTerminalForTesting(connectionID: UUID) {
            persistAcceptedSocketTerminalRecord(
                connectionID: connectionID,
                context: MCPConnectionCloseContext(reason: "test_transport_terminal", initiator: .peer)
            )
        }

        func debugIsTransportTerminalForTesting(connectionID: UUID) -> Bool {
            transportTerminalConnections.contains(connectionID)
        }
    }
#endif
