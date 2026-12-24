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
    // MARK: - Identity Failure Recording & Escalation

    /// Transport type for identity failure tracking
    enum IdentityFailureSource {
        /// Identity failures observed on filesystem/bootstrap-socket connections
        case filesystem
    }

    /// Records an identity recovery failure and potentially escalates diagnostics.
    /// With TCP transport removed, this is only used for filesystem/bootstrap-socket failures.
    /// - Parameters:
    ///   - connectionID: The connection that failed identity recovery
    ///   - source: Where the failure was observed (currently always `.filesystem`)
    ///   - reason: Human-readable description of the failure
    func recordIdentityFailure(for connectionID: UUID, source: IdentityFailureSource, reason: String) async {
        log.error("Identity recovery failed for connection \(connectionID): \(reason)")

        let now = Date()
        if let start = identityFailureWindowStart,
           now.timeIntervalSince(start) <= identityFailureWindow
        {
            identityFailureCount += 1
        } else {
            identityFailureWindowStart = now
            identityFailureCount = 1
        }

        // Escalate after threshold
        if identityFailureCount >= identityFailureThreshold {
            await escalateIdentityFailures(reason: reason)
        }
    }

    /// Escalates repeated identity failures - placeholder for future handling.
    private func escalateIdentityFailures(reason: String) async {
        // Log the escalation for diagnostics
        log.error("Identity failure escalation (count=\(identityFailureCount)): \(reason)")
    }

    typealias BindingCandidate = (binding: MCPConnectionBindingSnapshot, independentOwner: MCPHostRouteResources?)

    /// A retained snapshot remains available to cleanup after its receipt stops routing.
    @MainActor
    private static func currentIndependentBindingContext(
        for connectionID: UUID,
        owner: MCPHostRouteResources
    ) -> MCPTabContextSnapshot? {
        let bindings = owner.runRouteBindings
        guard let context = bindings.tabContextByConnectionID[connectionID],
              context.windowID == owner.identity.routeID,
              context.routeOwnerIdentity == ObjectIdentifier(owner),
              let runID = context.runID,
              bindings.hasCurrentMapping(runID: runID, connectionID: connectionID, expectedTabID: context.tabID)
        else { return nil }
        return context
    }

    @MainActor
    static func bindingSnapshots(for connectionID: UUID) async -> [BindingCandidate] {
        let independent = await AppDomainRuntimeComposition.shared.liveIndependentRouteOwners()
        let windows = WindowStatesManager.shared.allWindows.map { window in
            window.mcpServer.connectionBindingSnapshot(route: window.mcpServer.routeResources, forConnection: connectionID)
        }
        return windows.map { ($0, nil) } + independent.compactMap { owner in
            guard let context = currentIndependentBindingContext(for: connectionID, owner: owner) else { return nil }
            return (MCPConnectionBindingSnapshot(
                windowID: context.windowID, tabID: context.tabID, workspaceID: context.workspaceID,
                workspaceName: nil, tabName: context.tabName, repoPaths: [],
                explicitlyBound: context.explicitlyBound, runID: context.runID
            ), owner)
        }
    }

    @MainActor
    static func resolvedBinding(_ candidate: BindingCandidate, for connectionID: UUID) async -> MCPConnectionBindingSnapshot? {
        let binding = candidate.binding
        guard let owner = candidate.independentOwner else { return binding }
        let app = AppDomainRuntimeComposition.shared
        let routeID = owner.identity.routeID
        let metadata: DomainWorkspaceMetadata? = if let workspaceID = binding.workspaceID {
            await app.runtime.contextStore.workspaceSnapshot(workspaceID)?.document.metadata
        } else {
            nil
        }
        guard case let .available(current) = await app.independentRouteResources(routeID: routeID), current === owner,
              let context = currentIndependentBindingContext(for: connectionID, owner: owner),
              context.tabID == binding.tabID, context.workspaceID == binding.workspaceID, context.runID == binding.runID,
              context.explicitlyBound == binding.explicitlyBound
        else { return nil }
        return MCPConnectionBindingSnapshot(
            windowID: routeID, tabID: context.tabID, workspaceID: context.workspaceID, workspaceName: metadata?.name,
            tabName: context.tabName, repoPaths: metadata?.repoPaths ?? [], explicitlyBound: context.explicitlyBound, runID: context.runID
        )
    }

    @MainActor
    static func collectMatchesForContextID(_ connectionID: UUID, contextID: UUID) async -> [MCPContextBindingMatch] {
        let snapshots = await bindingSnapshots(for: connectionID)
        let authoritative = snapshots.first { $0.binding.explicitlyBound && $0.binding.runID == nil }
            ?? snapshots.first { $0.binding.runID != nil }
        if let authoritative, authoritative.binding.tabID == contextID,
           let workspaceID = authoritative.binding.workspaceID, let routeID = authoritative.binding.windowID
        {
            guard let binding = await resolvedBinding(authoritative, for: connectionID) else { return [] }
            if let name = binding.workspaceName {
                return [.init(windowID: routeID, tabID: contextID, workspaceID: workspaceID, workspaceName: name, repoPaths: binding.repoPaths)]
            }
        }
        return WindowStatesManager.shared.allWindows.compactMap { window in
            guard let candidate = window.workspaceManager.bindingCandidate(forContextID: contextID) else { return nil }
            return .init(
                windowID: window.windowID,
                tabID: candidate.tabID,
                workspaceID: candidate.workspaceID,
                workspaceName: candidate.workspaceName,
                repoPaths: candidate.repoPaths
            )
        }
    }

    var bindingResolver: MCPBindingResolver {
        MCPBindingResolver(
            collectMatchesForContextID: Self.collectMatchesForContextID,
            collectMatchesForWorkingDirs: { workingDirs in
                await MainActor.run {
                    WindowStatesManager.shared.allWindows.flatMap { windowState in
                        windowState.workspaceManager.bindingCandidates(matchingWorkingDirs: workingDirs, includeHidden: false).map { candidate in
                            MCPContextBindingMatch(
                                windowID: windowState.windowID,
                                tabID: candidate.tabID,
                                workspaceID: candidate.workspaceID,
                                workspaceName: candidate.workspaceName,
                                repoPaths: candidate.repoPaths
                            )
                        }
                    }
                }
            },
            collectActiveMatchForWindowID: { windowID in
                await MainActor.run {
                    guard let window = WindowStatesManager.shared.allWindows.first(where: { $0.windowID == windowID }),
                          let workspace = window.workspaceManager.activeWorkspace,
                          let tab = workspace.composeTabs.first(where: { $0.id == workspace.activeComposeTabID })
                          ?? workspace.composeTabs.first
                    else { return nil }
                    return MCPContextBindingMatch(
                        windowID: window.windowID,
                        tabID: tab.id,
                        workspaceID: workspace.id,
                        workspaceName: workspace.name,
                        repoPaths: workspace.repoPaths
                    )
                }
            },
            existingWindowIDForConnection: { [self] connectionID in
                presentationWindowByConnection[connectionID]
            },
            clientIdentifier: { [self] connectionID in
                clientIdentifier(forConnection: connectionID)
            },
            reusableWindowForClient: { [self] connectionID, clientName in
                await reusableWindowForClient(newConnectionID: connectionID, clientName: clientName)
            },
            sessionKeyForConnection: { [self] connectionID in
                connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]
            },
            preferredLiveRunWindowID: { [self] clientName, sessionKey in
                preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey)?.windowID
            },
            preferredWindowID: { [self] clientName, sessionKey in
                await preferredWindowID(for: clientName, sessionKey: sessionKey)
            }
        )
    }

    func cachedSchema(
        for name: String,
        schema: Value,
        purpose: MCPRunPurpose,
        agentSessionLinkSurface: AgentSessionLinkToolSurface = .full,
        routeToolSupport: MCPRouteToolSupport = .unrestricted
    ) async throws -> Value {
        let cacheKey = ToolSchemaCacheKey(
            name: name,
            purpose: purpose,
            agentSessionLinkSurface: name == MCPWindowToolName.agentSessionLink ? agentSessionLinkSurface : .full,
            routeProjection: routeToolSupport.projectionKey(for: name),
            offersOwnedSubagentCleanup: name == MCPWindowToolName.agentManage
                && schema.objectValue?["properties"]?.objectValue?["action"] != nil
        )
        if let cached = toolSchemaCache[cacheKey] {
            return cached
        }

        let schemaValue = Self.projectedToolSchema(schema, toolName: name, purpose: purpose)

        // Prevent unbounded cache growth (safety net for buggy/malicious clients)
        if toolSchemaCache.count >= maxToolSchemaCacheEntries {
            connectionLog("toolSchemaCache flushed (exceeded cap=\(maxToolSchemaCacheEntries))")
            toolSchemaCache.removeAll(keepingCapacity: true)
        }

        toolSchemaCache[cacheKey] = schemaValue
        return schemaValue
    }

    nonisolated static func projectedToolSchema(_ schema: Value, toolName: String, purpose: MCPRunPurpose) -> Value {
        var schemaValue = schema
        if case var .object(dict) = schemaValue, dict["type"]?.stringValue == "object", dict["properties"] == nil {
            dict["properties"] = .object([:])
            schemaValue = .object(dict)
        }
        return augmentSchemaWithCanonicalBindingParams(schemaValue, toolName: toolName, purpose: purpose)
    }

    func invalidateToolSchemaCache() {
        toolSchemaCache.removeAll(keepingCapacity: false)
    }

    nonisolated static func augmentSchemaWithCanonicalBindingParams(
        _ schemaValue: Value,
        toolName: String,
        purpose: MCPRunPurpose
    ) -> Value {
        guard case var .object(dict) = schemaValue,
              dict["type"]?.stringValue == "object"
        else {
            return schemaValue
        }

        var properties = dict["properties"]?.objectValue ?? [:]

        let shouldAdvertiseCanonicalBindingParams = shouldAdvertiseCanonicalBindingParams(for: toolName)
        let shouldKeepContextID = shouldRehydrateContextID(for: toolName)
        if !shouldAdvertiseCanonicalBindingParams {
            if !shouldKeepContextID {
                properties.removeValue(forKey: "context_id")
            }
            properties.removeValue(forKey: "working_dirs")
        }

        dict["properties"] = .object(properties)

        if var required = dict["required"]?.arrayValue {
            if !shouldAdvertiseCanonicalBindingParams {
                required.removeAll { value in
                    guard let stringValue = value.stringValue else { return false }
                    if stringValue == "context_id" {
                        return !shouldKeepContextID
                    }
                    return stringValue == "working_dirs"
                }
            }
            dict["required"] = .array(required)
        }

        return .object(dict)
    }

    nonisolated func advertisedToolDescription(
        for name: String,
        baseDescription: String,
        purpose: MCPRunPurpose
    ) -> String {
        baseDescription
    }

    /// Checks if a tool's schema declares a `window_id` parameter.
    /// Pure function - doesn't access actor state.
    nonisolated func schemaDeclaresWindowID(schema: Value) -> Bool {
        guard case let .object(dict) = schema,
              let props = dict["properties"]?.objectValue
        else {
            return false
        }
        return props.keys.contains("window_id")
    }

    #if DEBUG
        nonisolated func debugInjectWindowIDIfNeeded(
            schema: Value,
            routingWindowID: Int?,
            args: [String: Value]
        ) -> [String: Value] {
            injectWindowIDIfNeeded(
                schemaDeclaresWindowID: schemaDeclaresWindowID(schema: schema),
                routingWindowID: routingWindowID,
                args: args
            )
        }
    #endif

    /// Injects `window_id` into tool arguments if:
    /// 1. The tool schema declares a `window_id` parameter
    /// 2. The caller provided `_windowID` for routing
    /// 3. The caller didn't explicitly provide `window_id`
    /// Pure function - doesn't access actor state.
    nonisolated func injectWindowIDIfNeeded(
        schemaDeclaresWindowID: Bool,
        routingWindowID: Int?,
        args: [String: Value]
    ) -> [String: Value] {
        // Priority 1: explicit window_id in args -> keep unchanged
        if args["window_id"] != nil {
            return args
        }

        // Priority 2: _windowID routing + schema has window_id -> inject
        guard let windowID = routingWindowID,
              schemaDeclaresWindowID
        else {
            return args
        }

        var mutableArgs = args
        mutableArgs["window_id"] = .int(windowID)
        return mutableArgs
    }

    /// Admission-only exception for app-launched providers. The controller verifies the helper
    /// executable; this actor rechecks the same observed peer against current run-owned evidence.
    /// Claimed PIDs, names alone, and expected ancestry without a policy/token never authorize it.
    /// The one-initialize proof must survive normal policy consumption; fallback cannot widen it.
    func authorizeAutomaticAppManagedAgentAdmission(
        connectionID: UUID,
        clientName: String,
        verifiedBundledHelperPID: Int
    ) async -> Bool {
        automaticAgentAdmissions.removeValue(forKey: connectionID)
        guard let generation = connectionLifecycleGenerationByID[connectionID] else { return false }
        let helper = MCPClientIdentity.sameFamily(clientName, AgentProviderKind.antigravity.mcpClientNameHint)
            ? pid_t(exactly: verifiedBundledHelperPID).flatMap { MCPApprovalProcessIdentity.read(pid: $0) } : nil
        let deadline = Date().addingTimeInterval(2)
        // Launchers register the parent PID just after Process.run(). The helper may win
        // that race. Wait only while a PID-gated policy exists, using observed identity
        // throughout; absence of proof never becomes approval when the bound expires.
        repeat {
            guard !Task.isCancelled,
                  isCurrentConnection(connectionID, lifecycleGeneration: generation),
                  bootstrapObservedPeerPIDByConnectionID[connectionID] == verifiedBundledHelperPID
            else { return false }
            if tryAuthorizeAutomaticAppManagedAgentAdmission(
                connectionID: connectionID, clientName: clientName,
                verifiedBundledHelperPID: verifiedBundledHelperPID
            ) {
                automaticAgentAdmissions[connectionID]?.helperIdentity = helper
                return true
            }
            guard hasPIDGatedPendingPolicy(for: clientName), Date() < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        } while true
    }

    private func tryAuthorizeAutomaticAppManagedAgentAdmission(
        connectionID: UUID,
        clientName: String,
        verifiedBundledHelperPID: Int
    ) -> Bool {
        automaticAgentAdmissions.removeValue(forKey: connectionID)
        guard let generation = connectionLifecycleGenerationByID[connectionID],
              isCurrentConnection(connectionID, lifecycleGeneration: generation),
              verifiedBundledHelperPID > 1,
              bootstrapObservedPeerPIDByConnectionID[connectionID] == verifiedBundledHelperPID
        else { return false }

        func ownsLiveRun(_ runID: UUID) -> Bool {
            guard runPolicyStateByRunID[runID] != nil,
                  let authorityGeneration = runRoutingAuthorityGenerationByRunID[runID],
                  revocationFenceGenerationByRunID[runID] != authorityGeneration
            else { return false }
            return MCPWatchdogReplacementAdmission.hasLiveAncestry(runID, client: clientName, observedPID: verifiedBundledHelperPID, in: self)
        }

        // Deterministic v3 run-binding ticket proof: if the helper presented a ticket,
        // it must match an unreserved live policy's exact ticket (fail-closed otherwise).
        if let ticket = bootstrapRunBindingTicketByConnectionID[connectionID] {
            if let token = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID],
               let policy = ticketReconnectPolicy(for: clientName, connectionID: connectionID, ticket: ticket),
               let receipt = policy.cleanupReceipt,
               runIDByConnectionID[connectionID].map({ $0 == receipt.runID }) ?? true
            {
                automaticAgentAdmissions[connectionID] = AutomaticAgentAdmission(
                    runID: receipt.runID, authorityGeneration: receipt.routingAuthorityGeneration,
                    observedHelperPID: verifiedBundledHelperPID, source: .liveToken(token)
                )
                return true
            }
            guard let entry = pendingPolicyEntry(matchingRunBindingTicket: ticket, for: clientName, peerPID: verifiedBundledHelperPID),
                  entry.policy.reservationConnectionID == nil,
                  let runID = entry.policy.runID,
                  runPolicyStateByRunID[runID] != nil,
                  let authorityGeneration = runRoutingAuthorityGenerationByRunID[runID],
                  revocationFenceGenerationByRunID[runID] != authorityGeneration
            else { return false }
            let boundRunID = runIDByConnectionID[connectionID]
            let sessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]
            let affinity = preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey)
            guard boundRunID == nil || boundRunID == runID,
                  affinity == nil || affinity?.runID == runID
            else { return false }
            automaticAgentAdmissions[connectionID] = AutomaticAgentAdmission(
                runID: runID, authorityGeneration: authorityGeneration,
                observedHelperPID: verifiedBundledHelperPID,
                source: .pendingTicket(key: entry.key, id: entry.policy.id, ticket: ticket, replacement: entry.policy.isWatchdogReplacement)
            )
            return true
        }

        if let entry = oldestPendingPolicyEntry(for: clientName, where: { policy in
            guard policy.requiresExpectedAgentPID,
                  policy.reservationConnectionID == nil,
                  let runID = policy.runID
            else { return false }
            return ownsLiveRun(runID)
        }) {
            // Do not let an old connection's token or mapping borrow a successor run's policy.
            let boundRunID = runIDByConnectionID[connectionID]
            let sessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]
            let affinity = preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey)
            guard let runID = entry.policy.runID,
                  let authorityGeneration = runRoutingAuthorityGenerationByRunID[runID],
                  boundRunID == nil || boundRunID == runID,
                  affinity == nil || affinity?.runID == runID
            else { return false }
            automaticAgentAdmissions[connectionID] = AutomaticAgentAdmission(
                runID: runID, authorityGeneration: authorityGeneration,
                observedHelperPID: verifiedBundledHelperPID,
                source: .pendingPolicy(key: entry.key, id: entry.policy.id)
            )
            return true
        }

        // Reconnects require the exact live capability token as well as current ancestry.
        // An expected process alone cannot join an established run under a new token.
        let sessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]
        guard let sessionKey,
              let affinity = preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey),
              admittedPolicyRunIDs.contains(affinity.runID),
              ownsLiveRun(affinity.runID),
              let authorityGeneration = runRoutingAuthorityGenerationByRunID[affinity.runID],
              runIDByConnectionID[connectionID].map({ $0 == affinity.runID }) ?? true
        else { return false }
        automaticAgentAdmissions[connectionID] = AutomaticAgentAdmission(
            runID: affinity.runID, authorityGeneration: authorityGeneration,
            observedHelperPID: verifiedBundledHelperPID, source: .liveToken(sessionKey)
        )
        return true
    }

    private func isCurrentAutomaticAgentAdmission(
        _ proof: AutomaticAgentAdmission,
        connectionID: UUID,
        clientName: String,
        requiresPendingPolicy: Bool
    ) -> Bool {
        guard runPolicyStateByRunID[proof.runID] != nil,
              runRoutingAuthorityGenerationByRunID[proof.runID] == proof.authorityGeneration,
              revocationFenceGenerationByRunID[proof.runID] != proof.authorityGeneration,
              bootstrapObservedPeerPIDByConnectionID[connectionID] == proof.observedHelperPID
        else { return false }
        switch proof.source {
        case let .pendingPolicy(key, id):
            guard MCPWatchdogReplacementAdmission.hasLiveAncestry(proof.runID, client: clientName, observedPID: proof.observedHelperPID, in: self) else {
                return false
            }
            guard requiresPendingPolicy else { return true }
            pruneExpiredPolicies(for: clientName)
            return pendingPoliciesByClient[key]?.contains {
                $0.id == id && $0.runID == proof.runID && $0.reservationConnectionID == nil
            } == true
        case let .pendingTicket(key, id, ticket, replacement):
            guard bootstrapRunBindingTicketByConnectionID[connectionID] == ticket,
                  !replacement || MCPWatchdogReplacementAdmission.hasLiveAncestry(proof.runID, client: clientName, observedPID: proof.observedHelperPID, in: self)
            else {
                return false
            }
            guard requiresPendingPolicy else { return true }
            guard let entry = pendingPolicyEntry(matchingRunBindingTicket: ticket, for: clientName, peerPID: proof.observedHelperPID) else { return false }
            return entry.key == key && entry.policy.id == id && entry.policy.runID == proof.runID
                && entry.policy.reservationConnectionID == nil
        case let .liveToken(token):
            if let ticket = bootstrapRunBindingTicketByConnectionID[connectionID] {
                return (connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]) == token
                    && ticketReconnectPolicy(for: clientName, connectionID: connectionID, ticket: ticket)?.runID == proof.runID
            }
            guard isExpectedAgentDescendant(clientName: clientName, clientPid: proof.observedHelperPID, runID: proof.runID) == true else {
                return false
            }
            return (connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]) == token
                && preferredLiveRunAffinity(for: clientName, sessionKey: token)?.runID == proof.runID
                && admittedPolicyRunIDs.contains(proof.runID)
        }
    }

    /// Shared post-approval initialize sequence. Routing is still PID/run-admitted and lifecycle fenced.
    func completeApprovedAgentInitialization(
        clientName: String,
        bootstrapClientName: String?,
        connectionID: UUID,
        sessionToken: String,
        clientPid: Int,
        expectedLifecycleGeneration: UInt64
    ) async -> Bool {
        let automaticAdmission = automaticAgentAdmissions.removeValue(forKey: connectionID)
        if let automaticAdmission,
           !isCurrentAutomaticAgentAdmission(automaticAdmission, connectionID: connectionID, clientName: clientName, requiresPendingPolicy: true)
        { return false }
        let readiness = await awaitAgentPolicyAdmissionIfNeeded(
            clientName: clientName,
            bootstrapClientName: bootstrapClientName,
            connectionID: connectionID,
            sessionKey: sessionToken,
            clientPid: clientPid
        )
        guard isCurrentConnection(connectionID, lifecycleGeneration: expectedLifecycleGeneration) else { return false }
        if readiness == .timedOut {
            pendingConnections.removeValue(forKey: connectionID)
            return false
        }

        if let automaticAdmission,
           !isCurrentAutomaticAgentAdmission(automaticAdmission, connectionID: connectionID, clientName: clientName, requiresPendingPolicy: true)
        { return false }
        let policyOutcome = await applyPendingPolicyIfAvailable(
            clientName: clientName,
            connectionID: connectionID,
            clientPid: clientPid,
            bootstrapClientName: bootstrapClientName,
            expectedLifecycleGeneration: expectedLifecycleGeneration
        )
        guard isCurrentConnection(connectionID, lifecycleGeneration: expectedLifecycleGeneration) else { return false }
        if case let .rejected(runID, reason) = policyOutcome {
            mcpPolicyLog(
                "rejected MCP initialize after pid-gated policy wait client=\(clientName) connection=\(connectionID) runID=\(runID?.uuidString ?? "nil") reason=\(reason)"
            )
            pendingConnections.removeValue(forKey: connectionID)
            return false
        }
        if let automaticAdmission {
            guard isCurrentAutomaticAgentAdmission(
                automaticAdmission, connectionID: connectionID, clientName: clientName, requiresPendingPolicy: false
            ),
                runIDByConnectionID[connectionID] == automaticAdmission.runID,
                admittedPolicyRunIDs.contains(automaticAdmission.runID)
            else { return false }
            if MCPClientIdentity.sameFamily(clientName, AgentProviderKind.antigravity.mcpClientNameHint),
               let peer = automaticAdmission.helperIdentity, MCPApprovalProcessIdentity.read(pid: peer.pid) == peer
            {
                identityContextByConnection[connectionID]?.verifiedAgentHelper = peer
            }
        }
        notifyConnectionWaiters(
            connectionID: connectionID,
            clientName: clientName,
            lifecycleGeneration: expectedLifecycleGeneration
        )
        return true
    }

    #if DEBUG
        /// Socket fixtures substitute user approval only, never run routing or pending-policy admission.
        func debugCompleteApprovedAgentInitialization(
            clientName: String,
            connectionID: UUID,
            sessionToken: String,
            clientPid: Int
        ) async -> Bool {
            guard let generation = connectionLifecycleGenerationByID[connectionID],
                  isCurrentConnection(connectionID, lifecycleGeneration: generation)
            else { return false }
            // Direct socket fixtures do not pass through registerAndStartBootstrapConnection.
            // Carry the registered transport's real peer identity; never synthesize verification.
            guard let bootstrap = connections[connectionID] as? BootstrapSocketConnectionManager else { return false }
            let observedPID = await bootstrap.peerPID()
            let claimedPID = await bootstrap.claimedPID()
            guard isCurrentConnection(connectionID, lifecycleGeneration: generation) else { return false }
            bootstrapClaimedPIDByConnectionID[connectionID] = claimedPID
            bootstrapObservedPeerPIDByConnectionID[connectionID] = observedPID
            identityContextByConnection[connectionID] = ConnectionIdentityContext(
                clientName: clientName, capabilityToken: sessionToken, source: .handshake,
                hasHandshake: true, lastUpdated: Date()
            )
            bindSessionToken(sessionToken, to: connectionID)
            return await completeApprovedAgentInitialization(
                clientName: clientName, bootstrapClientName: clientName,
                connectionID: connectionID, sessionToken: sessionToken, clientPid: clientPid,
                expectedLifecycleGeneration: generation
            )
        }
    #endif

    func registerExpectedAgentPID(_ pid: pid_t, for clientName: String, runID: UUID? = nil, registration: MCPRunRoutingCleanupReceipt? = nil) {
        let storageKey = Self.clientStorageKey(clientName)
        if let registration {
            guard registration.runID == runID, ownsRunRegistration(registration) else { return }
            runPolicyStateByRunID[registration.runID]?.expectedAgentPIDsByClient[storageKey, default: []].insert(pid)
            runPolicyStateByRunID[registration.runID]?.expectedAgentPIDOriginsByClient[storageKey, default: [:]][pid] = registration.policyID
            return
        }
        if let runID, runPolicyStateByRunID[runID]?.cleanupReceipt?.routeOwner != nil { return }
        var pids = expectedAgentPIDsByClient[storageKey] ?? []
        pids.insert(pid)
        expectedAgentPIDsByClient[storageKey] = pids
        if let runID {
            var runPIDs = expectedAgentPIDsByRunID[runID] ?? []
            runPIDs.insert(pid)
            expectedAgentPIDsByRunID[runID] = runPIDs
        }
        mcpPolicyLog(
            "registered expected agent pid client=\(clientName) storageKey=\(storageKey) pid=\(pid) runID=\(runID?.uuidString ?? "nil") count=\(pids.count)"
        )
        #if DEBUG
            if let runID {
                debugRecordRunRoutingEvent(
                    runID: runID,
                    event: "expected_pid_registered",
                    fields: [
                        "client_name": clientName,
                        "expected_pid": String(pid),
                        "expected_pid_count": String((expectedAgentPIDsByRunID[runID] ?? []).count)
                    ]
                )
            }
        #endif
    }

    func clearExpectedAgentPID(_ pid: pid_t, for clientName: String, runID: UUID? = nil, registration: MCPRunRoutingCleanupReceipt? = nil) {
        if let registration {
            if registration.managerIdentity == ObjectIdentifier(self), let runID, registration.runID == runID,
               let transport = deferredTransports[runID], transport.provider.pid == pid,
               transport.origin == registration.policyID || transport.policyID == registration.policyID
            {
                deferredTransports.removeValue(forKey: runID)
            }
            guard registration.runID == runID, registration.managerIdentity == ObjectIdentifier(self),
                  var state = runPolicyStateByRunID[registration.runID] else { return }
            let ownsCurrent = ownsRunRegistration(registration)
            guard ownsCurrent || (registration.routeOwner != nil && state.cleanupReceipt?.routeOwner === registration.routeOwner) else { return }
            for key in matchingClientKeys(for: clientName, in: Array(state.expectedAgentPIDsByClient.keys)) {
                guard ownsCurrent || state.expectedAgentPIDOriginsByClient[key]?[pid] == registration.policyID else { continue }
                state.expectedAgentPIDsByClient[key]?.remove(pid)
                state.expectedAgentPIDOriginsByClient[key]?.removeValue(forKey: pid)
                if state.expectedAgentPIDsByClient[key]?.isEmpty == true {
                    state.expectedAgentPIDsByClient.removeValue(forKey: key)
                    state.expectedAgentPIDOriginsByClient.removeValue(forKey: key)
                }
            }
            runPolicyStateByRunID[registration.runID] = state
            return
        }
        if let runID, runPolicyStateByRunID[runID]?.cleanupReceipt?.routeOwner != nil { return }
        let keys = matchingClientKeys(for: clientName, in: Array(expectedAgentPIDsByClient.keys))
        guard !keys.isEmpty || runID != nil else { return }
        var removedCount = 0
        for key in keys {
            guard var pids = expectedAgentPIDsByClient[key] else { continue }
            if pids.remove(pid) != nil {
                removedCount += 1
            }
            if pids.isEmpty {
                expectedAgentPIDsByClient.removeValue(forKey: key)
            } else {
                expectedAgentPIDsByClient[key] = pids
            }
        }
        if let runID {
            removeExpectedAgentPID(pid, forRunID: runID)
        } else {
            for candidateRunID in Array(expectedAgentPIDsByRunID.keys) {
                removeExpectedAgentPID(pid, forRunID: candidateRunID)
            }
        }
        guard removedCount > 0 else { return }
        mcpPolicyLog(
            "cleared expected agent pid client=\(clientName) pid=\(pid) runID=\(runID?.uuidString ?? "nil") removed=\(removedCount)"
        )
        #if DEBUG
            if let runID {
                debugRecordRunRoutingEvent(
                    runID: runID,
                    event: "expected_pid_cleared",
                    fields: [
                        "client_name": clientName,
                        "expected_pid": String(pid),
                        "removed_count": String(removedCount)
                    ]
                )
            }
        #endif
    }

    private func removeExpectedAgentPID(_ pid: pid_t, forRunID runID: UUID) {
        guard var pids = expectedAgentPIDsByRunID[runID] else { return }
        pids.remove(pid)
        if pids.isEmpty {
            expectedAgentPIDsByRunID.removeValue(forKey: runID)
        } else {
            expectedAgentPIDsByRunID[runID] = pids
        }
    }

    func expectedAgentPIDs(for clientName: String, runID: UUID? = nil) -> Set<pid_t> {
        func ownedPIDs(_ state: RunConnectionPolicyState) -> Set<pid_t> {
            guard let receipt = state.cleanupReceipt, receipt.routeOwner != nil, ownsRunRegistration(receipt) else { return [] }
            let keys = matchingClientKeys(for: clientName, in: Array(state.expectedAgentPIDsByClient.keys))
            return keys.reduce(into: Set<pid_t>()) { result, key in
                result.formUnion(state.expectedAgentPIDsByClient[key] ?? [])
            }
        }
        if let runID {
            if let state = runPolicyStateByRunID[runID], state.cleanupReceipt?.routeOwner != nil { return ownedPIDs(state) }
            return expectedAgentPIDsByRunID[runID] ?? []
        }
        let owned = runPolicyStateByRunID.values.reduce(into: Set<pid_t>()) { result, state in result.formUnion(ownedPIDs(state)) }
        let keys = matchingClientKeys(for: clientName, in: Array(expectedAgentPIDsByClient.keys))
        return keys.reduce(into: owned) { partialResult, key in
            partialResult.formUnion(expectedAgentPIDsByClient[key] ?? [])
        }
    }

    func hasPIDGatedPendingPolicy(for clientName: String) -> Bool {
        oldestPendingPolicyEntry(for: clientName) { $0.requiresExpectedAgentPID && !$0.isWatchdogReplacement } != nil
    }

    func oldestPIDGatedPendingPolicyEntry(
        for clientName: String,
        matching clientPid: Int
    ) -> (key: String, index: Int, policy: ClientConnectionPolicy)? {
        oldestPendingPolicyEntry(for: clientName) { policy in
            policy.reservationConnectionID == nil
                && policy.requiresExpectedAgentPID
                && canConsumePendingPolicy(policy, clientName: clientName, clientPid: clientPid)
        }
    }

    private func directAgentBootstrapAdmissionStatus(
        clientName: String,
        sessionKey: String?,
        clientPid: Int,
        isReplacementForSession: Bool
    ) -> AgentPolicyAdmissionReadiness? {
        if oldestPIDGatedPendingPolicyEntry(for: clientName, matching: clientPid) != nil {
            return .ready
        }

        let descendantStatus = isExpectedAgentDescendant(clientName: clientName, clientPid: clientPid)
        if isReplacementForSession,
           preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey) != nil,
           descendantStatus != false
        {
            return .ready
        }

        let hasReservedPIDGatedPolicy = hasPIDGatedPendingPolicy(for: clientName)
        switch descendantStatus {
        case true:
            return hasReservedPIDGatedPolicy ? nil : .ready
        case false:
            return hasReservedPIDGatedPolicy ? nil : .notRequired
        case nil:
            return nil
        }
    }

    func awaitAgentBootstrapPolicyBeforeAcceptIfNeeded(
        bootstrapClientName: String?,
        connectionID: UUID,
        sessionKey: String?,
        clientPid: Int,
        isReplacementForSession: Bool,
        timeout: TimeInterval = 2.0
    ) async -> AgentPolicyAdmissionReadiness {
        guard let bootstrapClientName,
              Self.isKnownAgentClientName(bootstrapClientName)
        else {
            return .notRequired
        }
        // Do not spend the ownership wait twice. A PID-gated policy is checked and
        // consumed atomically after the authoritative MCP initialize identity arrives.
        if hasPIDGatedPendingPolicy(for: bootstrapClientName) {
            return .ready
        }
        if let readiness = directAgentBootstrapAdmissionStatus(
            clientName: bootstrapClientName,
            sessionKey: sessionKey,
            clientPid: clientPid,
            isReplacementForSession: isReplacementForSession
        ) {
            return readiness
        }
        guard hasPIDGatedPendingPolicy(for: bootstrapClientName)
            || preferredLiveRunAffinity(for: bootstrapClientName, sessionKey: sessionKey) != nil
        else {
            return .notRequired
        }

        let expectedDescription = expectedAgentPIDs(for: bootstrapClientName).map(String.init).sorted().joined(separator: ",")
        let ancestorDescription = pidAncestorChainDescription(from: pid_t(clientPid))
        mcpPolicyLog(
            "holding direct agent bootstrap client=\(bootstrapClientName) connection=\(connectionID) clientPid=\(clientPid) ancestorChain=[\(ancestorDescription)] expectedAgentPIDs=[\(expectedDescription)] timeout=\(timeout)s"
        )

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled {
                return .timedOut
            }
            try? await Task.sleep(for: .milliseconds(50))
            if let readiness = directAgentBootstrapAdmissionStatus(
                clientName: bootstrapClientName,
                sessionKey: sessionKey,
                clientPid: clientPid,
                isReplacementForSession: isReplacementForSession
            ) {
                return readiness
            }
        }

        log.warning(
            "Rejecting direct agent bootstrap \(connectionID) for known client '\(bootstrapClientName)' - expected policy or live run affinity did not become consumable within \(timeout)s"
        )
        mcpPolicyLog(
            "rejected direct agent bootstrap client=\(bootstrapClientName) connection=\(connectionID) reason=policy_admission_timeout clientPid=\(clientPid) ancestorChain=[\(ancestorDescription)] timeout=\(timeout)s"
        )
        return .timedOut
    }

    func awaitAgentPolicyAdmissionIfNeeded(
        clientName: String,
        bootstrapClientName: String?,
        connectionID: UUID,
        sessionKey: String?,
        clientPid: Int,
        timeout: TimeInterval = 2.0
    ) async -> AgentPolicyAdmissionReadiness {
        guard Self.isKnownAgentClientName(clientName) else {
            return .notRequired
        }

        // Ticket-carrying connections resolve deterministically in applyPendingPolicyIfAvailable
        // without polling the process table.
        if bootstrapRunBindingTicketByConnectionID[connectionID] != nil {
            return .ready
        }

        // PID-gated ownership is resolved atomically at policy consumption. This covers
        // helper bootstrap identities (for example repoprompt_ce_cli_debug) that transition
        // to an authoritative provider identity before the ACP parent PID is registered.
        if hasPIDGatedPendingPolicy(for: clientName) {
            return .ready
        }

        if hasAgentPolicyAdmissionTarget(clientName: clientName, sessionKey: sessionKey, clientPid: clientPid) {
            return .ready
        }

        switch isExpectedAgentDescendant(clientName: clientName, clientPid: clientPid) {
        case true:
            break
        case false, nil:
            return .notRequired
        }
        return await waitForAgentPolicyAdmission(
            clientName: clientName,
            connectionID: connectionID,
            sessionKey: sessionKey,
            clientPid: clientPid,
            timeout: timeout,
            holdReason: "mcp_initialize"
        )
    }

    private func waitForAgentPolicyAdmission(
        clientName: String,
        connectionID: UUID,
        sessionKey: String?,
        clientPid: Int,
        timeout: TimeInterval,
        holdReason: String
    ) async -> AgentPolicyAdmissionReadiness {
        let expectedPIDs = expectedAgentPIDs(for: clientName)
        let expectedDescription = expectedPIDs.map(String.init).sorted().joined(separator: ",")
        let ancestorDescription = pidAncestorChainDescription(from: pid_t(clientPid))
        mcpPolicyLog(
            "holding bootstrap for agent policy client=\(clientName) connection=\(connectionID) reason=\(holdReason) clientPid=\(clientPid) ancestorChain=[\(ancestorDescription)] expectedAgentPIDs=[\(expectedDescription)] timeout=\(timeout)s"
        )

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled {
                return .timedOut
            }
            try? await Task.sleep(for: .milliseconds(50))
            if hasAgentPolicyAdmissionTarget(clientName: clientName, sessionKey: sessionKey, clientPid: clientPid) {
                mcpPolicyLog(
                    "agent policy admission ready client=\(clientName) connection=\(connectionID) reason=\(holdReason)"
                )
                return .ready
            }
        }

        log.warning(
            "Rejecting bootstrap connection \(connectionID) for known agent client '\(clientName)' - no pending policy or live run affinity appeared within \(timeout)s (\(holdReason))"
        )
        mcpPolicyLog(
            "rejected bootstrap client=\(clientName) connection=\(connectionID) reason=policy_admission_timeout holdReason=\(holdReason) clientPid=\(clientPid) ancestorChain=[\(ancestorDescription)] expectedAgentPIDs=[\(expectedDescription)]"
        )
        return .timedOut
    }

    /// Returns nil when no expected PID is registered yet; otherwise checks whether
    /// the trusted peer pid belongs to one of the currently expected agent processes.
    func isExpectedAgentDescendant(clientName: String, clientPid: Int, runID: UUID? = nil) -> Bool? {
        let expectedAgentPIDs = expectedAgentPIDs(for: clientName, runID: runID)
        guard !expectedAgentPIDs.isEmpty else { return nil }
        return isAncestor(expectedPIDs: expectedAgentPIDs, ofPid: pid_t(clientPid))
    }

    /// Walks the process ancestor chain from `pid` upward, checking if any ancestor
    /// matches one of the expected PIDs. Stops at PID 1 (launchd) or after a
    /// reasonable depth limit to avoid infinite loops on broken process tables.
    nonisolated func isAncestor(expectedPIDs: Set<pid_t>, ofPid startPid: pid_t) -> Bool {
        var current = startPid
        for _ in 0 ..< 16 {
            if expectedPIDs.contains(current) {
                return true
            }
            guard let parent = parentPID(of: current), parent > 1, parent != current else {
                return false
            }
            current = parent
        }
        return false
    }

    nonisolated func pidAncestorChainDescription(from startPid: pid_t) -> String {
        var chain = [String(startPid)]
        var current = startPid
        for _ in 0 ..< 16 {
            guard let parent = parentPID(of: current), parent > 1, parent != current else {
                break
            }
            chain.append(String(parent))
            current = parent
        }
        return chain.joined(separator: "<-")
    }

    nonisolated func parentPID(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout.stride(ofValue: info)
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        return info.kp_eproc.e_ppid
    }

    @discardableResult
    func installClientConnectionPolicy(
        for clientName: String,
        windowID: Int,
        restrictedTools: Set<String>,
        oneShot: Bool = true,
        reason: String? = nil,
        ttl: TimeInterval = 15,
        tabID: UUID? = nil,
        runID: UUID? = nil,
        additionalTools: Set<String>? = nil,
        purpose: MCPRunPurpose = .unknown,
        taskLabelKind: AgentModelCatalog.TaskLabelKind? = nil,
        allowsAgentExternalControlTools: Bool = false,
        requiresExpectedAgentPID: Bool = false,
        prunesOnlyAfterSettlement: Bool = false,
        routingOwner: MCPHostRouteResources? = nil,
        originatingContextSource: MCPHostRouteResources.ProviderContextSource? = nil,
        routingWaitGeneration: UUID? = nil,
        reusingProcess: MCPRunRoutingProcessRegistration? = nil
    ) async -> MCPRunRoutingCleanupReceipt? {
        guard originatingContextSource == nil || (routingOwner?.identity.routeID == windowID && runID != nil) else { return nil }
        if let origin = reusingProcess?.receipt, origin.runID == runID, origin.routeOwner === routingOwner {
            await joinDeferredCleanup(origin)
            guard !Task.isCancelled else { return nil }
        }
        let storageKey = Self.clientStorageKey(clientName)
        pruneExpiredPolicies(for: clientName)
        let sanitizedRestricted = Self.sanitizedRoutingRestrictedTools(restrictedTools)
        let issuedRunBindingTicket: String? = if oneShot, runID != nil, purpose == .discoverRun || purpose == .agentModeRun {
            "\(UUID().uuidString.lowercased())-\(UUID().uuidString.lowercased())"
        } else {
            nil
        }
        var policy = ClientConnectionPolicy(
            id: UUID(),
            windowID: windowID,
            restrictedTools: sanitizedRestricted,
            oneShot: oneShot,
            reason: reason,
            createdAt: Date(),
            ttl: ttl,
            prunesOnlyAfterSettlement: prunesOnlyAfterSettlement,
            tabID: tabID,
            runID: runID,
            additionalTools: additionalTools,
            purpose: purpose,
            taskLabelKind: taskLabelKind,
            allowsAgentExternalControlTools: allowsAgentExternalControlTools,
            requiresExpectedAgentPID: requiresExpectedAgentPID,
            reservationConnectionID: nil,
            runBindingTicket: issuedRunBindingTicket
        )
        let grantDescription = Self.describeGrantedTools(restricted: sanitizedRestricted)
        let restrictedDescription = Self.describeToolList(sanitizedRestricted)
        connectionLog(
            "Installing connection policy for client \(clientName) window=\(windowID) grants=\(grantDescription) restricted=\(restrictedDescription) oneShot=\(oneShot) ttl=\(ttl) reason=\(reason ?? "-") role=\(taskLabelKind?.rawValue ?? "-")"
        )
        if let runID {
            let previousGeneration = runRoutingAuthorityGenerationByRunID[runID, default: 0]
            let providerContextResolver: MCPHostRouteResources.ProviderContextResolver?
            if let routingOwner {
                let admission = await routingOwner.admitProviderContext(runID: runID, tabID: tabID, originatingContextSource: originatingContextSource)
                guard runRoutingAuthorityGenerationByRunID[runID, default: 0] == previousGeneration else { return nil }
                switch admission {
                case .compatibility: providerContextResolver = nil
                case .refused: return nil
                case let .canonical(resolve): providerContextResolver = resolve
                }
            } else {
                providerContextResolver = nil
            }
            // A new attempt can reuse the already-admitted provider connection without
            // another tools/list. Retain only that exact live route's workspace; a cold,
            // revoked, pending or differently addressed route still requires admission.
            let committedConnectionID = purpose == .agentModeRun
                ? lateCommittedRunRouteCandidate(runID: runID, windowID: windowID, tabID: tabID) : nil
            let committedWorkspaceID = committedConnectionID.flatMap { cachedModelRunRoute(connectionID: $0)?.workspaceID }
            let deferred = deferredTransports[runID]
            if let deferred, deferredCleanupWaiters[deferred.policyID] != nil { return nil }
            let generation = max(previousGeneration, deferred?.route.routingAuthorityGeneration ?? 0)
            guard generation < UInt64.max else { return nil }
            let receipt = MCPRunRoutingCleanupReceipt(
                managerIdentity: ObjectIdentifier(self), policyID: policy.id, runID: runID,
                routeID: windowID, routingAuthorityGeneration: generation + 1,
                routingWaitGeneration: routingWaitGeneration, routeOwner: routingOwner,
                providerContextResolver: providerContextResolver,
                usesExplicitProviderContext: originatingContextSource != nil,
                runBindingTicket: issuedRunBindingTicket
            )
            var transferredPIDOrigin: UUID?
            if let deferred, let process = reusingProcess, let routingOwner,
               process.receipt.isConsumed, process.receipt.managerIdentity == ObjectIdentifier(self),
               process.receipt.policyID == deferred.policyID, process.receipt.routeOwner === routingOwner,
               process.receipt.runID == runID, process.receipt.routeID == windowID,
               process.receipt.routingAuthorityGeneration == deferred.route.routingAuthorityGeneration,
               process.pid == deferred.provider.pid, deferred.route.observerEndpoint.tabID == tabID,
               deferred.route.observerEndpoint.windowID == windowID, deferred.role == taskLabelKind,
               deferred.allowsControl == allowsAgentExternalControlTools, purpose == .agentModeRun,
               requiresExpectedAgentPID, oneShot, runPolicyStateByRunID[runID] == nil,
               runIDByConnectionID[deferred.socket.connectionID] == nil, revocationFenceGenerationByRunID[runID] == nil,
               transportIsCurrent(deferred, client: clientName)
            {
                policy.deferredTransport = deferred
                transferredPIDOrigin = deferred.origin
            } else if purpose == .agentModeRun, let process = reusingProcess, let routingOwner,
                      process.receipt.routeOwner === routingOwner, process.receipt.runID == runID,
                      process.receipt.routeID == windowID, ownsRunRegistration(process.receipt),
                      runPolicyStateByRunID[runID]?.tabID == tabID,
                      revocationFenceGenerationByRunID[runID] != previousGeneration,
                      runPolicyStateByRunID[runID]?.expectedAgentPIDsByClient[storageKey]?.contains(process.pid) == true
            {
                let origin = process.receipt
                transferredPIDOrigin = runPolicyStateByRunID[runID]?.expectedAgentPIDOriginsByClient[storageKey]?[process.pid] ?? origin.policyID
                if let connectionID = committedConnectionID {
                    let originalConnection = authoritativeRunRouteActorSnapshot(runID: runID, connectionID: connectionID, windowID: windowID, tabID: tabID)
                    guard runCleanupOwnershipByConnectionID[connectionID]?.policyID == origin.policyID,
                          await routingOwner.transferProcessConnection(connectionID, from: origin, to: receipt)
                    else { return nil }
                    // The MainActor hop may admit a different policy, disconnect, or clear/replace
                    // the process registration. Never resurrect a captured PID or its old provenance.
                    guard ownsRunRegistration(origin), runRoutingAuthorityGenerationByRunID[runID] == previousGeneration,
                          runPolicyStateByRunID[runID]?.expectedAgentPIDsByClient[storageKey]?.contains(process.pid) == true,
                          runPolicyStateByRunID[runID]?.expectedAgentPIDOriginsByClient[storageKey]?[process.pid] == transferredPIDOrigin,
                          authoritativeRunRouteActorSnapshot(runID: runID, connectionID: connectionID, windowID: windowID, tabID: tabID) == originalConnection
                    else {
                        await routingOwner.consumeCleanup(receipt)
                        return nil
                    }
                }
            }
            deferredTransports.removeValue(forKey: runID)
            antigravityToolListPacer.dropWaiters(runID: runID)
            runRoutingAuthorityGenerationByRunID[runID] = receipt.routingAuthorityGeneration
            revocationFenceGenerationByRunID.removeValue(forKey: runID)
            policy.cleanupReceipt = receipt
            if let connectionID = committedConnectionID, routingOwner == nil || transferredPIDOrigin != nil {
                runCleanupOwnershipByConnectionID[connectionID] = receipt.mappingOwnership
            }
            seedRunPolicyState(
                runID: runID,
                windowID: windowID,
                workspaceID: routingOwner == nil || transferredPIDOrigin != nil ? committedWorkspaceID : nil,
                tabID: tabID,
                restrictedTools: sanitizedRestricted,
                additionalTools: additionalTools,
                purpose: purpose,
                taskLabelKind: taskLabelKind,
                allowsAgentExternalControlTools: allowsAgentExternalControlTools,
                updatedAt: policy.createdAt,
                cleanupReceipt: policy.cleanupReceipt,
                replacesRegistration: true
            )
            if let originID = transferredPIDOrigin, let process = reusingProcess {
                runPolicyStateByRunID[runID]?.expectedAgentPIDsByClient[storageKey, default: []].insert(process.pid)
                runPolicyStateByRunID[runID]?.expectedAgentPIDOriginsByClient[storageKey, default: [:]][process.pid] = originID
            }
        }
        var queue = pendingPoliciesByClient[storageKey] ?? []
        // Agent-mode and discovery runs can enqueue replacement one-shot policies on retry/reconnect.
        // Keep only the newest pending one-shot policy for the same run (and same tab/legacy scope
        // for agent-mode runs). Do NOT collapse policies across different runs/tabs in the same window.
        if oneShot, purpose == .agentModeRun || purpose == .discoverRun {
            let beforeCount = queue.count
            queue.removeAll {
                guard
                    $0.reservationConnectionID == nil,
                    $0.oneShot,
                    $0.purpose == purpose,
                    $0.windowID == windowID
                else {
                    return false
                }

                if let newRunID = policy.runID,
                   let existingRunID = $0.runID,
                   existingRunID == newRunID
                {
                    return true
                }
                if purpose == .agentModeRun {
                    if let newTabID = policy.tabID,
                       let existingTabID = $0.tabID,
                       existingTabID == newTabID
                    {
                        return true
                    }

                    // Legacy fallback when tab/run context is unavailable: only collapse other
                    // legacy policies lacking tab/run context.
                    if policy.runID == nil,
                       policy.tabID == nil,
                       $0.runID == nil,
                       $0.tabID == nil
                    {
                        return true
                    }
                }

                return false
            }
            let removedCount = beforeCount - queue.count
            if removedCount > 0 {
                connectionLog(
                    "Collapsed \(removedCount) stale pending \(purpose.rawValue) policy entries for client \(clientName) storageKey=\(storageKey) window=\(windowID) tabID=\(policy.tabID?.uuidString ?? "nil") runID=\(policy.runID?.uuidString ?? "nil")"
                )
                mcpPolicyLog(
                    "collapsed stale pending policies client=\(clientName) storageKey=\(storageKey) window=\(windowID) purpose=\(purpose.rawValue) tabID=\(policy.tabID?.uuidString ?? "nil") runID=\(policy.runID?.uuidString ?? "nil") removed=\(removedCount)"
                )
            }
        }
        queue.append(policy)
        pendingPoliciesByClient[storageKey] = queue
        mcpPolicyLog(
            "installed policy client=\(clientName) storageKey=\(storageKey) window=\(windowID) purpose=\(purpose.rawValue) oneShot=\(oneShot) ttl=\(ttl)s runID=\(runID?.uuidString ?? "nil") tabID=\(tabID?.uuidString ?? "nil") requiresExpectedPID=\(requiresExpectedAgentPID) queueCount=\(queue.count)"
        )
        #if DEBUG
            if let runID {
                debugRecordRunRoutingEvent(
                    runID: runID,
                    event: "policy_installed",
                    fields: [
                        "client_name": clientName,
                        "pending_policy_key": storageKey,
                        "window_id": String(windowID),
                        "tab_id": tabID?.uuidString ?? "nil",
                        "purpose": purpose.rawValue,
                        "one_shot": String(oneShot),
                        "requires_expected_pid": String(requiresExpectedAgentPID),
                        "queue_count": String(queue.count)
                    ]
                )
            }
        #endif
        return policy.cleanupReceipt
    }

    @discardableResult
    func requireExpectedAgentPIDForPendingPolicy(
        for clientName: String,
        runID: UUID,
        windowID: Int? = nil,
        registration: MCPRunRoutingCleanupReceipt? = nil,
        onDeferredReservation: (@Sendable () async -> Void)? = nil
    ) async -> Bool {
        guard registration.map({ ownsRunRegistration($0) && $0.runID == runID && (windowID == nil || $0.routeID == windowID) }) ?? true else { return false }
        pruneExpiredPolicies(for: clientName)
        let keys = matchingClientKeys(for: clientName, in: Array(pendingPoliciesByClient.keys))
        var matchedCount = 0
        var updatedCount = 0
        for key in keys {
            guard var queue = pendingPoliciesByClient[key] else { continue }
            for index in queue.indices {
                guard queue[index].runID == runID else { continue }
                if let windowID, queue[index].windowID != windowID {
                    continue
                }
                matchedCount += 1
                if !queue[index].requiresExpectedAgentPID {
                    queue[index].requiresExpectedAgentPID = true
                    updatedCount += 1
                }
            }
            pendingPoliciesByClient[key] = queue
        }
        let armed = matchedCount == 1
        mcpPolicyLog(
            "marked policy requires expected pid client=\(clientName) runID=\(runID.uuidString) window=\(windowID.map(String.init) ?? "any") matched=\(matchedCount) updated=\(updatedCount) armed=\(armed)"
        )
        #if DEBUG
            debugRecordRunRoutingEvent(
                runID: runID,
                event: "expected_pid_policy_armed",
                fields: [
                    "client_name": clientName,
                    "window_id": windowID.map(String.init) ?? "any",
                    "matched_count": String(matchedCount),
                    "updated_count": String(updatedCount),
                    "armed": String(armed)
                ]
            )
        #endif
        guard armed, let registration, let transport = oldestPendingPolicyEntry(for: clientName, where: {
            $0.id == registration.policyID
        })?.policy.deferredTransport else { return armed }
        let id = transport.socket.connectionID
        guard transportIsCurrent(transport, client: clientName), runIDByConnectionID[id] == nil,
              pendingPolicyApplicationIDByConnectionID[id] == nil, !admittedPolicyRunIDs.contains(runID)
        else { return false }
        let result = await applyPendingPolicyIfAvailable(
            clientName: clientName, connectionID: id, clientPid: Int(transport.peer.pid), pidGateTimeout: 0,
            expectedLifecycleGeneration: transport.socket.lifecycleGeneration, deferredPolicyID: registration.policyID,
            onDeferredReservation: onDeferredReservation
        )
        return result == .applied(runID: runID) && ownsRunRegistration(registration)
    }
}
