import RepoPromptMCPServer
import RepoPromptMCPToolOutput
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
    /// Rechecks committed route authority and, if it is absent, fences this run against
    /// any in-flight policy application before returning. The final actor-side route
    /// sample and fence installation share one actor turn; MainActor mapping checks are
    /// generation/identity sampled rather than treated as an atomic cross-actor section.
    func confirmCommittedRunRouteOrFenceRevocation(
        runID: UUID,
        windowID: Int,
        tabID: UUID?,
        registration: MCPRunRoutingCleanupReceipt? = nil
    ) async -> MCPRunRouteAuthorityDecision {
        guard registration.map({ ownsRunRegistration($0) && $0.runID == runID && $0.routeID == windowID }) ?? true else { return .revocationFenced }
        if await isRunRouteAuthoritativelyCommitted(
            runID: runID,
            windowID: windowID,
            tabID: tabID,
            registration: registration
        ) {
            guard registration.map(ownsRunRegistration) ?? true else { return .revocationFenced }
            #if DEBUG
                debugRecordRunRoutingEvent(
                    runID: runID,
                    event: "route_authority_decision",
                    fields: ["decision": "committed"]
                )
            #endif
            return .committed
        }

        #if DEBUG
            await debugSuspendConfirmOrFenceIfNeeded()
        #endif

        let connectionID = await MainActor.run { () -> UUID? in
            let bindings: MCPRunRouteBindings? = if let registration { registration.routeOwner?.runRouteBindings }
            else { WindowStatesManager.shared.window(withID: windowID)?.mcpServer.runRouteBindings }
            guard let bindings, let connectionID = bindings.connectionIDByRunID[runID],
                  bindings.hasCurrentMapping(runID: runID, connectionID: connectionID, expectedTabID: tabID)
            else { return nil }
            return connectionID
        }

        guard registration.map(ownsRunRegistration) ?? true else { return .revocationFenced }
        if let connectionID,
           let actorSnapshot = authoritativeRunRouteActorSnapshot(
               runID: runID,
               connectionID: connectionID,
               windowID: windowID,
               tabID: tabID
           )
        {
            let mappingIsStillCurrent = await MainActor.run {
                let bindings: MCPRunRouteBindings? = if let registration { registration.routeOwner?.runRouteBindings }
                else { WindowStatesManager.shared.window(withID: windowID)?.mcpServer.runRouteBindings }
                return bindings?.hasCurrentMapping(runID: runID, connectionID: connectionID, expectedTabID: tabID) == true
            }
            guard registration.map(ownsRunRegistration) ?? true else { return .revocationFenced }
            if mappingIsStillCurrent,
               let revalidatedActorSnapshot = authoritativeRunRouteActorSnapshot(
                   runID: runID,
                   connectionID: connectionID,
                   windowID: windowID,
                   tabID: tabID
               ),
               revalidatedActorSnapshot == actorSnapshot
            {
                #if DEBUG
                    debugRecordRunRoutingEvent(
                        runID: runID,
                        event: "route_authority_decision",
                        connectionID: connectionID,
                        fields: ["decision": "committed"]
                    )
                #endif
                return .committed
            }
        }

        #if DEBUG
            await debugSuspendConfirmOrFenceBeforeRevocationIfNeeded()
        #endif

        // The MainActor sample above may have returned just before a policy application
        // completed its actor-owned commit tail. Probe that completed candidate before
        // fencing; because it has no pending application, one bounded full double-sample
        // retry is sufficient and no newer commit can begin ahead of this fence turn.
        if lateCommittedRunRouteCandidate(
            runID: runID,
            windowID: windowID,
            tabID: tabID
        ) != nil,
            await isRunRouteAuthoritativelyCommitted(
                runID: runID,
                windowID: windowID,
                tabID: tabID,
                registration: registration
            )
        {
            guard registration.map(ownsRunRegistration) ?? true else { return .revocationFenced }
            #if DEBUG
                debugRecordRunRoutingEvent(
                    runID: runID,
                    event: "route_authority_decision",
                    fields: ["decision": "committed_after_late_candidate"]
                )
            #endif
            return .committed
        }

        guard registration.map(ownsRunRegistration) ?? true else { return .revocationFenced }
        // This synchronous fence is the ownership boundary for a racing policy commit.
        // A commit that already landed is observed above; one still in flight loses its
        // application ID/generation check before it can publish routing readiness.
        let hasLiveRunAuthority = runRoutingAuthorityGenerationByRunID[runID] != nil
            || pendingPolicyApplicationIDByRunID[runID] != nil
            || runPolicyStateByRunID[runID] != nil
        pendingPolicyApplicationIDByRunID.removeValue(forKey: runID)
        if hasLiveRunAuthority {
            runRoutingAuthorityGenerationByRunID[runID, default: 0] &+= 1
            revocationFenceGenerationByRunID[runID] = runRoutingAuthorityGenerationByRunID[runID]
            antigravityToolListPacer.dropWaiters(runID: runID)
        }
        #if DEBUG
            debugRecordRunRoutingEvent(
                runID: runID,
                event: "route_authority_decision",
                fields: ["decision": "revocation_fenced"]
            )
        #endif
        return .revocationFenced
    }

    func lateCommittedRunRouteCandidate(
        runID: UUID,
        windowID: Int,
        tabID: UUID?
    ) -> UUID? {
        guard pendingPolicyApplicationIDByRunID[runID] == nil,
              admittedPolicyRunIDs.contains(runID),
              runPolicyStateByRunID[runID]?.windowID == windowID,
              runPolicyStateByRunID[runID]?.tabID == tabID,
              presentationWindowByRun[runID] == windowID
        else { return nil }
        // A reconnect/handover can leave a displaced connection's actor-side mapping
        // behind until its removal completes, so several connections may map to this
        // run at once. Sampling one arbitrary mapping could observe only a stale
        // (terminal or lifecycle-superseded) connection and miss the committed route;
        // consider every matching connection until one holds a valid authoritative
        // snapshot.
        for (candidateConnectionID, mappedRunID) in runIDByConnectionID where mappedRunID == runID {
            guard authoritativeRunRouteActorSnapshot(
                runID: runID,
                connectionID: candidateConnectionID,
                windowID: windowID,
                tabID: tabID
            ) != nil else { continue }
            return candidateConnectionID
        }
        return nil
    }

    nonisolated static func isMemoryOnlyModelCall(toolName: String, arguments: [String: Value]) -> Bool {
        toolName == MCPWindowToolName.becomeOverseer || (
            toolName == MCPWindowToolName.agentSessionLink
                && AgentMCPToolHelpers.normalizedString(arguments["op"])?.lowercased() == "set_model"
        )
    }

    nonisolated static let modelRouteUnavailableMessage =
        "set_model requires an already-installed current Agent Mode run route. No state was repaired or changed. Retry once; if unavailable, ask the user to restart this Agent Mode run."

    struct CachedModelRunRoute: Equatable {
        let runID: UUID
        let windowID: Int
        let workspaceID: UUID
        let tabID: UUID
        let routingAuthorityGeneration: UInt64
        let connectionLifecycleGeneration: UInt64
    }

    /// A read-only admission snapshot, not a recovery request. Pending handovers, cold caches,
    /// revoked generations and terminal connections refuse without binding or persisting anything.
    func cachedModelRunRoute(connectionID: UUID) -> CachedModelRunRoute? {
        guard let runID = runIDByConnectionID[connectionID],
              runPurposeByConnection[connectionID] == .agentModeRun,
              let policy = runPolicyStateByRunID[runID], policy.purpose == .agentModeRun,
              let workspaceID = policy.workspaceID, let tabID = policy.tabID,
              let snapshot = authoritativeRunRouteActorSnapshot(
                  runID: runID, connectionID: connectionID, windowID: policy.windowID, tabID: tabID
              ), let lifecycleGeneration = snapshot.connectionLifecycleGeneration,
              let routingGeneration = runRoutingAuthorityGenerationByRunID[runID]
        else { return nil }
        return CachedModelRunRoute(
            runID: runID, windowID: policy.windowID, workspaceID: workspaceID, tabID: tabID,
            routingAuthorityGeneration: routingGeneration, connectionLifecycleGeneration: lifecycleGeneration
        )
    }

    /// Exact read-only transport route: both owners must agree across the actor hop. No
    /// context resolver, catalog discovery, persistent affinity or recovery helper is called.
    func cachedModelCatalogRouteToken(connectionID: UUID) async -> AgentSessionLinkRunCatalogRouteToken? {
        guard let route = cachedModelRunRoute(connectionID: connectionID) else { return nil }
        let admittedModelRouteToken = MCPInvocationContextBridge.current?.dispatchAuthorization?.windowIdentity?.modelRouteToken
        let registration = runPolicyStateByRunID[route.runID]?.cleanupReceipt
        let endpoint: DomainAgentSessionLinkEndpointIdentity?
        if let registration, let owner = registration.routeOwner {
            guard ownsRunRegistration(registration), registration.routeID == route.windowID else { return nil }
            endpoint = await owner.registeredModelObserverEndpoint(
                registration: registration, connectionID: connectionID, workspaceID: route.workspaceID, tabID: route.tabID
            )
            guard ownsRunRegistration(registration) else { return nil }
        } else {
            endpoint = await MainActor.run {
                guard let server = WindowStatesManager.shared.modelRoutingWindow(withID: route.windowID)?.mcpServer else { return nil }
                return server.cachedModelObserverEndpoint(
                    resources: server.routeResources, connectionID: connectionID,
                    route: route, modelRouteToken: admittedModelRouteToken
                )
            }
        }
        guard let endpoint, cachedModelRunRoute(connectionID: connectionID) == route else { return nil }
        let token = AgentSessionLinkRunCatalogRouteToken(
            runID: route.runID, observerEndpoint: endpoint, connectionID: connectionID,
            routingAuthorityGeneration: route.routingAuthorityGeneration,
            connectionLifecycleGeneration: route.connectionLifecycleGeneration
        )
        guard admittedModelRouteToken.map({ $0 == token }) ?? true else { return nil }
        return token
    }

    struct AuthoritativeRunRouteActorSnapshot: Equatable {
        let pendingRunApplicationID: UUID?
        let pendingConnectionApplicationID: UUID?
        let mappedRunID: UUID?
        let runWindowID: Int?
        let connectionWindowID: Int?
        let policyWindowID: Int?
        let policyTabID: UUID?
        let isRunAdmitted: Bool
        let connectionLifecycleGeneration: UInt64?
        let connectionIdentity: ObjectIdentifier?
        let observedPeerPID: Int?
        let connectionIsBeingRemoved: Bool
        let lifecycleIsCurrent: Bool
        let executionWatchdogIsTerminal: Bool
        let transportIsTerminal: Bool
        let routeIsRevocationFenced: Bool
    }

    func authoritativeRunRouteActorSnapshot(
        runID: UUID,
        connectionID: UUID,
        windowID: Int,
        tabID: UUID?
    ) -> AuthoritativeRunRouteActorSnapshot? {
        let connection = connections[connectionID]
        let snapshot = AuthoritativeRunRouteActorSnapshot(
            pendingRunApplicationID: pendingPolicyApplicationIDByRunID[runID],
            pendingConnectionApplicationID: pendingPolicyApplicationIDByConnectionID[connectionID],
            mappedRunID: runIDByConnectionID[connectionID],
            runWindowID: presentationWindowByRun[runID],
            connectionWindowID: presentationWindowByConnection[connectionID],
            policyWindowID: runPolicyStateByRunID[runID]?.windowID,
            policyTabID: runPolicyStateByRunID[runID]?.tabID,
            isRunAdmitted: admittedPolicyRunIDs.contains(runID),
            connectionLifecycleGeneration: connectionLifecycleGenerationByID[connectionID],
            connectionIdentity: connection.map { ObjectIdentifier($0 as AnyObject) },
            observedPeerPID: bootstrapObservedPeerPIDByConnectionID[connectionID],
            connectionIsBeingRemoved: connectionsBeingRemoved.contains(connectionID),
            lifecycleIsCurrent: connectionLifecycleGenerationByID[connectionID].map(isCurrentLifecycle) ?? false,
            executionWatchdogIsTerminal: executionWatchdogTerminalConnections.contains(connectionID),
            transportIsTerminal: transportTerminalConnections.contains(connectionID),
            routeIsRevocationFenced: revocationFenceGenerationByRunID[runID].map {
                $0 == runRoutingAuthorityGenerationByRunID[runID]
            } ?? false
        )
        guard snapshot.pendingRunApplicationID == nil,
              snapshot.pendingConnectionApplicationID == nil,
              snapshot.mappedRunID == runID,
              snapshot.runWindowID == windowID,
              snapshot.connectionWindowID == windowID,
              snapshot.policyWindowID == windowID,
              snapshot.policyTabID == tabID,
              snapshot.isRunAdmitted,
              snapshot.connectionLifecycleGeneration != nil,
              snapshot.connectionIdentity != nil,
              !snapshot.connectionIsBeingRemoved,
              snapshot.lifecycleIsCurrent,
              !snapshot.executionWatchdogIsTerminal,
              !snapshot.transportIsTerminal,
              !snapshot.routeIsRevocationFenced
        else { return nil }
        return snapshot
    }

    func toolTrackingRunIDForCompletion(
        callTimeRunID: UUID?,
        modelOnly: Bool = false,
        connectionID: UUID,
        toolName: String,
        invocationID: UUID,
        context: String
    ) async -> UUID? {
        // Completion must retain the original call attribution without invoking the generic
        // cold-route recovery sweep after a disconnect or handover.
        if modelOnly {
            return callTimeRunID
        }
        if let callTimeRunID {
            if MCPIntegrationHelper.isRepoPromptToolNameAfterNormalization(toolName),
               let completionTimeRunID = await runIDForConnection(connectionID),
               completionTimeRunID != callTimeRunID
            {
                mcpToolTrackingDiagnostic(
                    "MCP observer completion runID changed context=\(context) conn=\(connectionID.uuidString) " +
                        "tool=\(toolName) invocation=\(invocationID.uuidString) " +
                        "callRunID=\(callTimeRunID.uuidString) completionRunID=\(completionTimeRunID.uuidString) " +
                        "usingCallTimeRunID=true"
                )
            }
            return callTimeRunID
        }

        let completionTimeRunID = await runIDForConnection(connectionID)
        if let completionTimeRunID {
            if MCPIntegrationHelper.isRepoPromptToolNameAfterNormalization(toolName) {
                mcpToolTrackingDiagnostic(
                    "MCP observer completion re-resolved runID context=\(context) conn=\(connectionID.uuidString) " +
                        "tool=\(toolName) invocation=\(invocationID.uuidString) " +
                        "runID=\(completionTimeRunID.uuidString)"
                )
            }
            return completionTimeRunID
        }

        if MCPIntegrationHelper.isRepoPromptToolNameAfterNormalization(toolName) {
            mcpToolTrackingDiagnostic(
                "MCP observer completion skipped no runID context=\(context) conn=\(connectionID.uuidString) " +
                    "tool=\(toolName) invocation=\(invocationID.uuidString)"
            )
        }
        return nil
    }

    /// Map a connection to a runID for server-managed reconnect/handover scenarios.
    /// This creates the connectionID → runID mapping that enables tool tracking across connections.
    @discardableResult
    func mapConnectionToRunID(
        _ connectionID: UUID,
        runID: UUID,
        windowID explicitWindowID: Int? = nil,
        persistWindowBinding: Bool = true,
        signalRouting: Bool = true
    ) async -> Bool {
        if let receipt = runPolicyStateByRunID[runID]?.cleanupReceipt, let routeOwner = receipt.routeOwner {
            guard ownsRunRegistration(receipt), explicitWindowID == nil || explicitWindowID == receipt.routeID,
                  runCleanupOwnershipByConnectionID[connectionID]?.policyID == receipt.policyID else { return false }
            let mapped = await MainActor.run {
                routeOwner.runRouteBindings.hasCurrentMapping(runID: runID, connectionID: connectionID)
                    && routeOwner.runRouteBindings.cleanupOwnership(for: connectionID)?.policyID == receipt.policyID
            }
            guard mapped, ownsRunRegistration(receipt) else { return false }
            if signalRouting, let generation = receipt.routingWaitGeneration {
                await MCPRoutingWaiter.notifyRouted(runID: runID, generation: generation)
            }
            // An owned reconnect is installed by its policy transaction, never by an unqualified
            // run-ID repair. The captured registration must still own the final admission.
            return ownsRunRegistration(receipt)
        }
        let resolvedWindowID: Int? = if let explicitWindowID {
            explicitWindowID
        } else if let mappedWindowID = presentationWindowByConnection[connectionID] {
            mappedWindowID
        } else {
            await windowIDForRunID(runID)
        }
        guard let windowID = resolvedWindowID else {
            log.warning("mapConnectionToRunID: cannot map connection \(connectionID) to run \(runID) - no window assignment")
            return false
        }

        // Fast path: if this connection is already mapped to this run in this window,
        // avoid re-registering and re-binding on every tool call.
        let alreadyMapped = await MainActor.run { () -> Bool in
            guard let window = WindowStatesManager.shared.window(withID: windowID) else {
                return false
            }
            let mappedRun = window.mcpServer.runRouteBindings.connectionIDToRunID[connectionID]
            let mappedConnection = window.mcpServer.runRouteBindings.connectionID(forRunID: runID)
            return mappedRun == runID && mappedConnection == connectionID
        }
        if alreadyMapped {
            if signalRouting {
                await MCPRoutingWaiter.notifyRouted(runID: runID)
            }
            if persistWindowBinding, presentationWindowByConnection[connectionID] != windowID {
                setConnectionWindowMapping(connectionID, windowID: windowID)
            }
            if persistWindowBinding {
                setConnectionRunID(runID, for: connectionID)
            }
            presentationWindowByRun[runID] = windowID
            signalRunRouteChanged(runID: runID)
            return true
        }

        let registrationSucceeded = await MainActor.run { () -> Bool in
            guard let window = WindowStatesManager.shared.window(withID: windowID) else {
                log.warning("mapConnectionToRunID: window \(windowID) not found for connection \(connectionID)")
                return false
            }

            // Update bidirectional mappings in MCPServerViewModel
            let didRegister = window.mcpServer.registerRunIDMapping(
                route: window.mcpServer.routeResources,
                connectionID: connectionID,
                runID: runID,
                windowID: windowID,
                signalRouting: signalRouting
            )
            if didRegister {
                connectionLog("mapConnectionToRunID: mapped connection \(connectionID) to runID \(runID) in window \(windowID)")
            }
            return didRegister
        }
        guard registrationSucceeded else {
            log.warning("mapConnectionToRunID: registerRunIDMapping refused connection \(connectionID) run \(runID) window \(windowID)")
            return false
        }
        advanceRunCatalogCausalWatermark(for: runID)

        await retractRunCatalogObservationBeforeHandover(
            runID: runID,
            successorConnectionID: connectionID
        )

        if persistWindowBinding, presentationWindowByConnection[connectionID] != windowID {
            setConnectionWindowMapping(connectionID, windowID: windowID)
        }
        if persistWindowBinding {
            setConnectionRunID(runID, for: connectionID)
        }
        presentationWindowByRun[runID] = windowID
        updateLiveRunAffinity(
            clientName: clientIdentifier(forConnection: connectionID) ?? "",
            sessionKey: connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID],
            runID: runID,
            windowID: windowID,
            purpose: runPurposeByConnection[connectionID] ?? runPolicyStateByRunID[runID]?.purpose
        )

        // Rehydrate run-scoped policy grants/restrictions on reconnect handovers.
        await applyRunPolicyStateIfAvailable(
            runID: runID,
            connectionID: connectionID,
            persistWindowBinding: persistWindowBinding
        )
        signalRunRouteChanged(runID: runID)
        return true
    }

    func mapConnectionToRunIDForPendingPolicy(
        _ connectionID: UUID,
        runID: UUID,
        windowID: Int,
        clientName: String
    ) async -> MCPServerViewModel.PendingPolicyRunIDMappingToken? {
        let token = await MainActor.run { () -> MCPServerViewModel.PendingPolicyRunIDMappingToken? in
            guard let window = WindowStatesManager.shared.window(withID: windowID) else {
                log.warning("mapConnectionToRunIDForPendingPolicy: window \(windowID) not found for connection \(connectionID)")
                return nil
            }
            return window.mcpServer.registerPendingPolicyRunIDMapping(
                route: window.mcpServer.routeResources,
                connectionID: connectionID,
                runID: runID,
                windowID: windowID,
                clientName: clientName
            )
        }
        guard let token else {
            log.warning("mapConnectionToRunIDForPendingPolicy: registration refused connection \(connectionID) run \(runID) window \(windowID)")
            return nil
        }

        if presentationWindowByConnection[connectionID] != windowID {
            setConnectionWindowMapping(connectionID, windowID: windowID)
        }
        setConnectionRunID(runID, for: connectionID)
        presentationWindowByRun[runID] = windowID
        updateLiveRunAffinity(
            clientName: clientIdentifier(forConnection: connectionID) ?? "",
            sessionKey: connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID],
            runID: runID,
            windowID: windowID,
            purpose: runPurposeByConnection[connectionID] ?? runPolicyStateByRunID[runID]?.purpose
        )
        await applyRunPolicyStateIfAvailable(
            runID: runID,
            connectionID: connectionID,
            persistWindowBinding: true
        )
        return token
    }

    /// Keep the semantic fence with the existing run-policy owner. A restored
    /// snapshot cannot restore its old admission revision and reopen an ABA window.
    func setRunPolicyState(_ state: RunConnectionPolicyState, for runID: UUID) {
        var next = state
        if let current = runPolicyStateByRunID[runID], current.cleanupReceipt == state.cleanupReceipt {
            next.expectedAgentPIDsByClient = current.expectedAgentPIDsByClient
            next.expectedAgentPIDOriginsByClient = current.expectedAgentPIDOriginsByClient
        }
        if let current = runPolicyStateByRunID[runID], current.hasSameAdmissionPolicy(as: state) {
            next.admissionRevision = current.admissionRevision
        } else {
            if runPolicyStateByRunID[runID] != nil {
                antigravityToolListPacer.dropWaiters(runID: runID)
            }
            next.admissionRevision = UUID()
            advanceRunCatalogCausalWatermark(for: runID)
        }
        runPolicyStateByRunID[runID] = next
    }

    func seedRunPolicyState(
        runID: UUID,
        windowID: Int,
        workspaceID: UUID?,
        tabID: UUID?,
        restrictedTools: Set<String>,
        additionalTools: Set<String>?,
        purpose: MCPRunPurpose,
        taskLabelKind: AgentModelCatalog.TaskLabelKind? = nil,
        allowsAgentExternalControlTools: Bool = false,
        updatedAt: Date,
        cleanupReceipt: MCPRunRoutingCleanupReceipt? = nil,
        replacesRegistration: Bool = false
    ) {
        if let existing = runPolicyStateByRunID[runID], existing.updatedAt >= updatedAt,
           !replacesRegistration
        {
            return
        }
        setRunPolicyState(RunConnectionPolicyState(
            windowID: windowID,
            workspaceID: workspaceID,
            tabID: tabID,
            restrictedTools: restrictedTools,
            additionalTools: additionalTools,
            purpose: purpose,
            taskLabelKind: taskLabelKind,
            allowsAgentExternalControlTools: allowsAgentExternalControlTools,
            updatedAt: updatedAt,
            cleanupReceipt: cleanupReceipt ?? runPolicyStateByRunID[runID]?.cleanupReceipt
        ), for: runID)
        presentationWindowByRun[runID] = windowID
    }

    func cacheRunPolicyStateIfNeeded(_ policy: ClientConnectionPolicy) {
        guard let runID = policy.runID else { return }
        seedRunPolicyState(
            runID: runID,
            windowID: policy.windowID,
            workspaceID: nil,
            tabID: policy.tabID,
            restrictedTools: policy.restrictedTools,
            additionalTools: policy.additionalTools,
            purpose: policy.purpose,
            taskLabelKind: policy.taskLabelKind,
            allowsAgentExternalControlTools: policy.allowsAgentExternalControlTools,
            updatedAt: policy.createdAt,
            cleanupReceipt: policy.cleanupReceipt
        )
    }

    private nonisolated static func normalizedClientName(_ clientName: String) -> String {
        MCPClientIdentity.normalized(clientName) ?? ""
    }

    nonisolated static func clientStorageKey(_ clientName: String) -> String {
        MCPClientIdentity.storageKey(clientName) ?? normalizedClientName(clientName)
    }

    func matchingClientKeys(for clientName: String, in availableKeys: [String]) -> [String] {
        guard !Self.normalizedClientName(clientName).isEmpty else { return [] }
        let canonicalKey = Self.clientStorageKey(clientName)
        var seen = Set<String>()
        var matches: [String] = []

        if availableKeys.contains(clientName), seen.insert(clientName).inserted {
            matches.append(clientName)
        }
        if availableKeys.contains(canonicalKey), seen.insert(canonicalKey).inserted {
            matches.append(canonicalKey)
        }

        for key in availableKeys.sorted() where MCPClientIdentity.matches(key, clientName) {
            guard seen.insert(key).inserted else { continue }
            matches.append(key)
        }

        return matches
    }

    func bestStorageKey(for clientName: String, in availableKeys: [String]) -> String {
        matchingClientKeys(for: clientName, in: availableKeys).first ?? Self.clientStorageKey(clientName)
    }

    nonisolated static func isKnownAgentClientName(_ clientName: String) -> Bool {
        guard !normalizedClientName(clientName).isEmpty else { return false }
        for agent in AgentProviderKind.allCases {
            guard let hint = agent.mcpClientNameHint else { continue }
            if MCPClientIdentity.matches(clientName, hint) {
                return true
            }
        }
        return false
    }

    func shouldAllowPersistedAgentModeRestore(clientName: String, purpose: MCPRunPurpose) -> Bool {
        purpose != .agentModeRun || Self.isKnownAgentClientName(clientName)
    }

    func updateLiveRunAffinity(
        clientName: String,
        sessionKey: String?,
        runID: UUID?,
        windowID: Int?,
        purpose: MCPRunPurpose?,
        ticketOwner: LiveRunAffinity.TicketOwner? = nil
    ) {
        guard !clientName.isEmpty, let sessionKey, let runID, let windowID else { return }
        let resolvedPurpose = purpose ?? runPolicyStateByRunID[runID]?.purpose ?? .unknown
        guard shouldAllowPersistedAgentModeRestore(clientName: clientName, purpose: resolvedPurpose) else {
            return
        }
        let storageKey = bestStorageKey(
            for: clientName,
            in: Array(liveRunAffinityByClientSession.keys)
        )
        let previous = liveRunAffinityByClientSession[storageKey]?[sessionKey]
        liveRunAffinityByClientSession[storageKey, default: [:]][sessionKey] = LiveRunAffinity(
            ticketOwner: ticketOwner ?? (previous?.runID == runID ? previous?.ticketOwner : nil),
            windowID: windowID,
            runID: runID,
            purpose: resolvedPurpose,
            lastSeenAt: Date()
        )
    }

    func preferredLiveRunAffinity(
        for clientName: String,
        sessionKey: String?
    ) -> LiveRunAffinity? {
        guard let sessionKey else {
            return nil
        }
        let matchingKeys = matchingClientKeys(
            for: clientName,
            in: Array(liveRunAffinityByClientSession.keys)
        )
        guard let matchedKey = matchingKeys.first,
              let affinity = liveRunAffinityByClientSession[matchedKey]?[sessionKey]
        else {
            return nil
        }
        guard let cached = runPolicyStateByRunID[affinity.runID] else {
            liveRunAffinityByClientSession[matchedKey]?[sessionKey] = nil
            if liveRunAffinityByClientSession[matchedKey]?.isEmpty == true {
                liveRunAffinityByClientSession.removeValue(forKey: matchedKey)
            }
            return nil
        }
        let refreshed = LiveRunAffinity(
            ticketOwner: affinity.ticketOwner,
            windowID: cached.windowID,
            runID: affinity.runID,
            purpose: cached.purpose,
            lastSeenAt: affinity.lastSeenAt
        )
        liveRunAffinityByClientSession[matchedKey, default: [:]][sessionKey] = refreshed
        return refreshed
    }

    func preferredExpectedPIDRunAffinity(
        for clientName: String,
        clientPid: Int?
    ) -> LiveRunAffinity? {
        guard let clientPid else { return nil }
        let clientExpectedPIDs = expectedAgentPIDs(for: clientName)
        guard !clientExpectedPIDs.isEmpty else { return nil }

        let runIDs = Set(expectedAgentPIDsByRunID.keys).union(runPolicyStateByRunID.keys)
        return runIDs.compactMap { runID -> (affinity: LiveRunAffinity, updatedAt: Date)? in
            let expectedPIDs = expectedAgentPIDs(for: clientName, runID: runID).intersection(clientExpectedPIDs)
            guard admittedPolicyRunIDs.contains(runID),
                  !expectedPIDs.isEmpty,
                  isAncestor(expectedPIDs: expectedPIDs, ofPid: pid_t(clientPid)),
                  let cached = runPolicyStateByRunID[runID],
                  shouldAllowPersistedAgentModeRestore(clientName: clientName, purpose: cached.purpose)
            else {
                return nil
            }
            return (
                affinity: LiveRunAffinity(
                    windowID: cached.windowID,
                    runID: runID,
                    purpose: cached.purpose,
                    lastSeenAt: cached.updatedAt
                ),
                updatedAt: cached.updatedAt
            )
        }
        .max { lhs, rhs in lhs.updatedAt < rhs.updatedAt }?
        .affinity
    }

    func oldestPendingPolicyEntry(for clientName: String) -> (key: String, policy: ClientConnectionPolicy)? {
        guard let entry = oldestPendingPolicyEntry(for: clientName, where: { _ in true }) else { return nil }
        return (key: entry.key, policy: entry.policy)
    }

    func oldestPendingPolicyEntry(
        for clientName: String,
        where predicate: (ClientConnectionPolicy) -> Bool
    ) -> (key: String, index: Int, policy: ClientConnectionPolicy)? {
        pruneExpiredPolicies(for: clientName)
        let matchingKeys = matchingClientKeys(for: clientName, in: Array(pendingPoliciesByClient.keys))
        return matchingKeys
            .flatMap { key -> [(key: String, index: Int, policy: ClientConnectionPolicy)] in
                let queue = pendingPoliciesByClient[key] ?? []
                return queue.indices.compactMap { index in
                    let policy = queue[index]
                    guard predicate(policy) else { return nil }
                    return (key: key, index: index, policy: policy)
                }
            }
            .min { lhs, rhs in
                if lhs.policy.createdAt == rhs.policy.createdAt {
                    if lhs.key == rhs.key {
                        return lhs.index < rhs.index
                    }
                    return lhs.key < rhs.key
                }
                return lhs.policy.createdAt < rhs.policy.createdAt
            }
    }

    func hasAgentPolicyAdmissionTarget(
        clientName: String,
        sessionKey: String?,
        clientPid: Int? = nil
    ) -> Bool {
        if oldestPendingPolicyEntry(for: clientName) != nil {
            return true
        }
        if preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey) != nil {
            return true
        }
        return preferredExpectedPIDRunAffinity(for: clientName, clientPid: clientPid) != nil
    }

    private func hasPendingAgentBootstrapIntent(
        clientName: String,
        sessionKey: String?,
        clientPid: Int? = nil
    ) -> Bool {
        oldestPendingPolicyEntry(for: clientName) != nil
            || !expectedAgentPIDs(for: clientName).isEmpty
            || preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey) != nil
            || preferredExpectedPIDRunAffinity(for: clientName, clientPid: clientPid) != nil
    }

    private func clearLiveRunAffinity(for runID: UUID) {
        let clientNames = Array(liveRunAffinityByClientSession.keys)
        for clientName in clientNames {
            guard var sessionMap = liveRunAffinityByClientSession[clientName] else { continue }
            sessionMap = sessionMap.filter { $0.value.runID != runID }
            if sessionMap.isEmpty {
                liveRunAffinityByClientSession.removeValue(forKey: clientName)
            } else {
                liveRunAffinityByClientSession[clientName] = sessionMap
            }
        }
    }

    func applyRunPolicyStateIfAvailable(
        runID: UUID,
        connectionID: UUID,
        persistWindowBinding: Bool = true
    ) async {
        guard let cached = runPolicyStateByRunID[runID] else { return }

        setConnectionRestrictedTools(cached.restrictedTools, for: connectionID)
        if let additional = cached.additionalTools {
            setConnectionAdditionalTools(additional, for: connectionID)
        } else {
            setConnectionAdditionalTools(nil, for: connectionID)
        }
        setConnectionRunPurpose(cached.purpose, for: connectionID)
        setConnectionPreassigned(true, for: connectionID)
        if persistWindowBinding {
            setConnectionRunID(runID, for: connectionID)
        }

        if persistWindowBinding, presentationWindowByConnection[connectionID] != cached.windowID {
            setConnectionWindowMapping(connectionID, windowID: cached.windowID)
        }
        updateLiveRunAffinity(
            clientName: clientIdentifier(forConnection: connectionID) ?? "",
            sessionKey: connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID],
            runID: runID,
            windowID: cached.windowID,
            purpose: cached.purpose
        )

        _ = await ensureTabBoundForRunIfPossible(
            connectionID: connectionID,
            clientName: clientIdentifier(forConnection: connectionID),
            runID: runID,
            windowID: cached.windowID
        )

        if connections[connectionID] != nil {
            await notifyToolListChanged(connectionID: connectionID)
        }
    }

    func connectionID(for clientName: String, windowID: Int) -> UUID? {
        // Use canonical presentationWindowByConnection for consistency
        if let active = activeConnectionsByClient[clientName] {
            for id in active {
                if presentationWindowByConnection[id] == windowID {
                    return id
                }
            }
        }
        for (id, pendingName) in pendingConnections where pendingName == clientName {
            if presentationWindowByConnection[id] == windowID {
                return id
            }
        }
        return nil
    }

    func runPolicyPurpose(for runID: UUID) -> MCPRunPurpose? {
        runPolicyStateByRunID[runID]?.purpose
    }

    @discardableResult
    func rehydrateRunTabContextForConnectionIfPossible(_ connectionID: UUID) async -> Bool {
        guard let runID = await runIDForConnection(connectionID),
              let cached = runPolicyStateByRunID[runID],
              cached.purpose == .agentModeRun,
              cached.tabID != nil
        else {
            return false
        }
        await applyRunPolicyStateIfAvailable(runID: runID, connectionID: connectionID)
        return await ensureTabBoundForRunIfPossible(
            connectionID: connectionID,
            clientName: clientIdentifier(forConnection: connectionID),
            runID: runID,
            windowID: cached.windowID
        )
    }

    func isRunning() -> Bool {
        isRunningState
    }

    func setConnectionApprovalHandler(_ handler: @escaping ConnectionApprovalHandler) {
        connectionLog("Setting connection approval handler")
        connectionApprovalHandler = handler
    }

    /// Unregister all enhanced tool event observers for a specific run.
    /// This only removes observers and does not mutate run routing state.
    func unregisterToolObservers(for runID: UUID) async {
        await prepareToolObserverUnregistration(for: runID).value
    }

    /// Capture the original observers synchronously before a teardown can suspend or be replaced.
    private func prepareToolObserverUnregistration(for runID: UUID) -> Task<Void, Never> {
        if let unregistration = toolObserverUnregistrationsByRunID[runID] { return unregistration.task }

        let removedObservers = toolEventObservers.removeValue(forKey: runID).map { Array($0.values) } ?? []
        let unregistrationID = UUID()
        let task = Task {
            for observer in removedObservers {
                await observer.deliveryBarrier.waitUntilIdle()
            }
            if self.toolObserverUnregistrationsByRunID[runID]?.id == unregistrationID {
                self.toolObserverUnregistrationsByRunID.removeValue(forKey: runID)
            }
            connectionLog("Unregistered tool observers for runID: \(runID)")
        }
        toolObserverUnregistrationsByRunID[runID] = ToolObserverUnregistrationState(
            id: unregistrationID,
            task: task
        )
        return task
    }

    func ownsRunRegistration(_ receipt: MCPRunRoutingCleanupReceipt) -> Bool {
        !receipt.isConsumed && receipt.managerIdentity == ObjectIdentifier(self)
            && runPolicyStateByRunID[receipt.runID]?.cleanupReceipt == receipt
    }

    /// Consumes the originating registration's cleanup authority, not fresh command admission.
    /// A replacement policy may reuse both run and connection IDs; only UUID-tagged entries owned
    /// by this receipt are removed. The route owner is retained, never looked up after an await.
    func cleanupRunRoutingState(ownedBy receipt: MCPRunRoutingCleanupReceipt, completedDeferredTurn: Bool = false) async {
        guard receipt.managerIdentity == ObjectIdentifier(self), let routeOwner = receipt.routeOwner else { return }
        if !completedDeferredTurn { discardDeferredTransport(receipt) }
        if deferredCleanupWaiters[receipt.policyID] != nil {
            await joinDeferredCleanup(receipt)
            return
        }
        if completedDeferredTurn { deferredCleanupWaiters[receipt.policyID] = [] }
        defer {
            for waiter in deferredCleanupWaiters.removeValue(forKey: receipt.policyID) ?? [] {
                waiter.resume()
            }
        }
        if completedDeferredTurn, let transport = await captureDeferredTransport(receipt) {
            deferredTransports[receipt.runID] = transport
        }
        receipt.markConsumed()
        let runID = receipt.runID
        for key in Array(pendingPoliciesByClient.keys) {
            pendingPoliciesByClient[key]?.removeAll { $0.id == receipt.policyID }
            if pendingPoliciesByClient[key]?.isEmpty == true { pendingPoliciesByClient.removeValue(forKey: key) }
        }
        if routeOwner.identity.kind == .legacyWindow {
            await drainWindowDiscoveryChildren(ownedBy: receipt)
        }
        let connections = runCleanupOwnershipByConnectionID.compactMap { $0.value.policyID == receipt.policyID ? $0.key : nil }
        for connectionID in connections {
            guard runIDByConnectionID[connectionID] == runID else { continue }
            setConnectionRunID(nil, for: connectionID)
        }
        let ownsRun = runPolicyStateByRunID[runID]?.cleanupReceipt == receipt
        if ownsRun {
            // All synchronous network mutations precede publication/route actor hops. A later
            // installer cannot have its policy or connection state removed by this cleanup.
            antigravityToolListPacer.dropWaiters(runID: runID)
            runPolicyStateByRunID.removeValue(forKey: runID)
            admittedPolicyRunIDs.remove(runID)
            presentationWindowByRun.removeValue(forKey: runID)
            pendingPolicyApplicationIDByRunID.removeValue(forKey: runID)
            runRoutingAuthorityGenerationByRunID.removeValue(forKey: runID)
            revocationFenceGenerationByRunID.removeValue(forKey: runID)
            clearLiveRunAffinity(for: runID)
            signalRunRouteChanged(runID: runID)
            runRouteChangeGenerationByRunID.removeValue(forKey: runID)
            runCatalogCausalWatermarkByRunID.removeValue(forKey: runID)
            await terminateRunCatalogObservation(runID: runID)
        }
        routeOwner.toolExecutionRuntime.cancelActiveTools(ownedBy: receipt, reason: "originating_registration_cleanup")
        await routeOwner.consumeCleanup(receipt)
        // Owned bootstrap registrations supply their original waiter generation. Absence is not
        // permission to resolve today's generation or invoke the legacy run-ID-only cleanup.
        if ownsRun, let generation = receipt.routingWaitGeneration {
            await MCPRoutingWaiter.cleanup(runID: runID, generation: generation)
        }
    }

    /// Explicitly clears run-scoped routing/policy state.
    /// Use this at true end-of-scope boundaries (session deletion, tab/window close),
    /// not for normal observer lifecycle teardown.
    func cleanupRunRoutingState(for runID: UUID, windowID: Int? = nil, includingObserversAndWaiter: Bool = false) async {
        // Independent owners must supply their originating receipt. A legacy delayed run-ID
        // cleanup is not authority over a replacement host registration.
        let originalRegistration = runPolicyStateByRunID[runID]?.cleanupReceipt
        let originalAuthorityGeneration = runRoutingAuthorityGenerationByRunID[runID]
        guard originalRegistration?.routeOwner == nil else { return }
        if windowID == nil || deferredTransports[runID]?.route.observerEndpoint.windowID == windowID {
            deferredTransports.removeValue(forKey: runID)
        }
        let observerCleanup = includingObserversAndWaiter ? prepareToolObserverUnregistration(for: runID) : nil
        func stillOwnsOriginalRegistration() -> Bool {
            runPolicyStateByRunID[runID]?.cleanupReceipt == originalRegistration
                && runRoutingAuthorityGenerationByRunID[runID] == originalAuthorityGeneration
        }
        // Retiring a route also retires its unconsumed/reserved bootstrap intent.
        // Do this before the first actor hop: a late peer must not reinstall a terminal run.
        pendingPolicyApplicationIDByRunID.removeValue(forKey: runID)
        for key in Array(pendingPoliciesByClient.keys) {
            pendingPoliciesByClient[key]?.removeAll { $0.runID == runID }
            if pendingPoliciesByClient[key]?.isEmpty == true { pendingPoliciesByClient.removeValue(forKey: key) }
        }
        // Mapping cleanup signals asynchronously. Bind that signal to the retiring waiter before
        // any successor can register the same process run; an unqualified late signal could fail it.
        let routingWaitGeneration = await MCPRoutingWaiter.generation(runID: runID)
        #if DEBUG
            await debugAfterLegacyCleanupWaiterCapture?(runID)
        #endif
        await observerCleanup?.value
        guard stillOwnsOriginalRegistration() else { return }
        let retiringBindings: [(windowID: Int, connectionID: UUID, pendingToken: UUID?)] = await MainActor.run {
            WindowStatesManager.shared.allWindows.compactMap { window in
                guard windowID == nil || window.windowID == windowID,
                      let connectionID = window.mcpServer.runRouteBindings.connectionID(forRunID: runID),
                      window.mcpServer.runRouteBindings.allowsLegacyCleanup(runID: runID, connectionID: connectionID) else { return nil }
                return (window.windowID, connectionID, window.mcpServer.runRouteBindings.pendingPolicyTokenIDByRunID[runID])
            }
        }
        guard stillOwnsOriginalRegistration() else { return }
        antigravityToolListPacer.dropWaiters(runID: runID)
        runPolicyStateByRunID.removeValue(forKey: runID)
        admittedPolicyRunIDs.remove(runID)
        presentationWindowByRun.removeValue(forKey: runID)
        pendingPolicyApplicationIDByRunID.removeValue(forKey: runID)
        runRoutingAuthorityGenerationByRunID.removeValue(forKey: runID)
        revocationFenceGenerationByRunID.removeValue(forKey: runID)
        clearLiveRunAffinity(for: runID)
        let connectionIDsForRun = runIDByConnectionID.compactMap { connectionID, mappedRunID in
            mappedRunID == runID ? connectionID : nil
        }
        for connectionID in connectionIDsForRun {
            setConnectionRunID(nil, for: connectionID)
        }
        runCatalogCausalWatermarkByRunID.removeValue(forKey: runID)
        await terminateRunCatalogObservation(runID: runID)
        guard runPolicyStateByRunID[runID] == nil,
              runRoutingAuthorityGenerationByRunID[runID] == nil else { return }

        await MainActor.run {
            for binding in retiringBindings {
                guard let window = WindowStatesManager.shared.window(withID: binding.windowID),
                      window.mcpServer.runRouteBindings.pendingPolicyTokenIDByRunID[runID] == binding.pendingToken,
                      window.mcpServer.runRouteBindings.allowsLegacyCleanup(runID: runID, connectionID: binding.connectionID) else { continue }
                if window.mcpServer.runRouteBindings.connectionID(forRunID: runID) == binding.connectionID {
                    let connectionID = binding.connectionID
                    window.mcpServer.cleanupRunIDMapping(
                        route: window.mcpServer.routeResources,
                        runID: runID,
                        connectionID: connectionID,
                        signalRoutingFailure: routingWaitGeneration != nil,
                        routingWaitGeneration: routingWaitGeneration
                    )
                    connectionLog("Cleaned up runID mapping for runID \(runID) in window \(window.windowID)")
                }
            }
        }
        // The MainActor cleanup may have overlapped a replacement registration. Its own mapping
        // guards preserve owned routes; do not publish an unqualified pulse for the successor.
        guard runPolicyStateByRunID[runID] == nil,
              runRoutingAuthorityGenerationByRunID[runID] == nil else { return }
        // Wake route waiters so they observe the revocation now rather than at their next poll, then
        // drop the run's pulse generation so the map stays bounded; a waiter parked after this
        // falls back to its poll interval, which only delays a query that now finds no route.
        signalRunRouteChanged(runID: runID)
        runRouteChangeGenerationByRunID.removeValue(forKey: runID)
        if includingObserversAndWaiter, let routingWaitGeneration {
            await MCPRoutingWaiter.cleanup(runID: runID, generation: routingWaitGeneration)
        }
    }

    /// Explicitly clears cached run routing/policy state for any runs associated with a closed tab.
    /// Preserves window affinity while dropping tab-scoped run state.
    func cleanupRunRoutingState(forTabID tabID: UUID, windowID: Int? = nil) async {
        // Completed turns no longer have a live run policy to enumerate.
        deferredTransports = deferredTransports.filter { _, transport in
            let endpoint = transport.route.observerEndpoint
            return endpoint.tabID != tabID || (windowID != nil && endpoint.windowID != windowID)
        }
        let targetRunIDs = runPolicyStateByRunID.compactMap { runID, state -> UUID? in
            guard state.tabID == tabID else { return nil }
            if let windowID, state.windowID != windowID {
                return nil
            }
            // Fence capture before the first suspension. The originating cleanup still
            // owns route teardown and will revalidate this receipt before publishing.
            if let receipt = state.cleanupReceipt, deferredCleanupWaiters[receipt.policyID] != nil {
                discardDeferredTransport(receipt)
            }
            return runID
        }

        guard !targetRunIDs.isEmpty else { return }
        for runID in targetRunIDs {
            await cleanupRunRoutingState(for: runID, windowID: windowID)
        }
    }
}
