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
    func registerHandlers(for server: MCP.Server, connectionID: UUID) async {
        // ------------------------------------------------------------------
        //  prompts/list
        // ------------------------------------------------------------------
        await server.withMethodHandler(ListPrompts.self) { _ in
            connectionLog("Handling ListPrompts request for \(connectionID)")
            return await ListPrompts.Result(prompts: MCPPromptRegistry.listPrompts(agent: self.workflowPromptContext(for: connectionID)))
        }

        // ------------------------------------------------------------------
        //  prompts/get
        // ------------------------------------------------------------------
        await server.withMethodHandler(GetPrompt.self) { params in
            connectionLog("Handling GetPrompt request name=\(params.name) for \(connectionID)")
            let promptArguments = params.arguments?.mapValues { Value.string($0) }
            return try await MCPPromptRegistry.getPrompt(named: params.name, arguments: promptArguments, agent: self.workflowPromptContext(for: connectionID))
        }

        // ------------------------------------------------------------------
        //  resources/list
        // ------------------------------------------------------------------
        await server.withMethodHandler(ListResources.self) { _ in
            connectionLog("Handling ListResources request for \(connectionID)")
            return ListResources.Result(
                resources: [
                    Resource(
                        name: "RepoPrompt Instructions",
                        uri: "repoprompt://instructions",
                        description: "Usage instructions for RepoPrompt MCP tools - read this to understand how to effectively use the available tools",
                        mimeType: "text/plain"
                    )
                ],
                nextCursor: nil
            )
        }

        // ------------------------------------------------------------------
        //  resources/templates/list
        // ------------------------------------------------------------------
        await server.withMethodHandler(ListResourceTemplates.self) { _ in
            connectionLog("Handling ListResourceTemplates request for \(connectionID)")
            return ListResourceTemplates.Result(templates: [], nextCursor: nil)
        }

        // ------------------------------------------------------------------
        //  resources/read
        // ------------------------------------------------------------------
        await server.withMethodHandler(ReadResource.self) { [weak self] params in
            guard let self else { throw MCPError.internalError("Server unavailable") }
            connectionLog("Handling ReadResource request for \(connectionID), uri=\(params.uri)")

            switch params.uri {
            case "repoprompt://instructions":
                let hydratedPolicy = await hydratePersistedAgentModePolicyForConnectionIfNeeded(
                    connectionID: connectionID,
                    reason: "resources/read-instructions"
                )
                let purpose = await effectivePolicyState(for: connectionID).purpose
                if hydratedPolicy {
                    mcpPolicyLog("hydrated policy before resources/read instructions connection=\(connectionID) purpose=\(purpose.rawValue)")
                }
                let codeMapsDisabled = await MainActor.run { GlobalSettingsStore.shared.globalCodeMapsDisabled() }
                return ReadResource.Result(
                    contents: [
                        .text(RepoPromptMCPInstructions.text(for: purpose, codeMapsDisabled: codeMapsDisabled), uri: params.uri, mimeType: "text/plain")
                    ]
                )
            default:
                throw MCPError.invalidParams("Unknown resource URI: \(params.uri)")
            }
        }

        // ------------------------------------------------------------------
        //  tools/list  (UPDATED)
        // ------------------------------------------------------------------
        await server.withMethodHandler(ListTools.self) { [weak self] _ in
            guard let self else { return ListTools.Result(tools: []) }
            let catalogStartRevision = await runCatalogProjectionRevision

            connectionLog("Handling ListTools request for \(connectionID)")
            let clientIdentifier = await clientIdentifier(forConnection: connectionID)

            // Safety net: ensure tool catalog is ready before returning list.
            // The primary readiness wait happens during handshake, but this catches edge cases.
            // Use ensureWindowBindingIfUnambiguous to treat nil as single-window fallback,
            // preventing failures for clients that call tools/list before explicit window selection.
            let windowID = await ensureWindowBindingIfUnambiguous(connectionID: connectionID, reason: "tools/list")
            let isReady = await MCPToolCatalogReadiness.shared.awaitReady(
                windowID: windowID,
                timeout: 2.0 // Shorter timeout here since handshake should have waited
            )
            guard isReady else {
                connectionLog(
                    "Tool catalog not ready for tools/list - failing closed for connection \(connectionID) "
                        + "window=\(windowID.map(String.init) ?? "ambiguous")"
                )
                throw MCPError.internalError("Tool catalog not ready. Please retry.")
            }

            // Opportunistic persisted hydration for resumed agent-mode sessions.
            // Persisted routing metadata may restore window/run mapping, and cached
            // run policy (if available) can restore gated tool visibility.
            _ = await hydratePersistedAgentModePolicyForConnectionIfNeeded(
                connectionID: connectionID,
                reason: "tools/list"
            )

            let offerRunID = await runIDByConnectionID[connectionID]
            let resolvedOfferRoute: AgentSessionLinkRunCatalogRouteToken? = if let offerRunID {
                await authoritativeRunCatalogRouteToken(for: offerRunID)
            } else {
                nil
            }
            #if DEBUG
                let offerRoute: AgentSessionLinkRunCatalogRouteToken? = if let transform = await debugCatalogOfferRouteForTesting {
                    transform(resolvedOfferRoute)
                } else {
                    resolvedOfferRoute
                }
            #else
                let offerRoute = resolvedOfferRoute
            #endif
            let offerInputs: MCPRunCatalogOfferInputs? = if let offerRoute {
                await runCatalogOfferInputs(route: offerRoute)
            } else {
                nil
            }
            let (disabled, scopeExpiry) = await MainActor.run {
                (
                    ToolAvailabilityStore.shared.effectiveDisabledTools,
                    offerRoute.flatMap {
                        AgentSessionLinkRuntimeBridge.shared.delegationScopes.catalogOfferExpiresAt(grantedTo: $0.observerEndpoint.sessionID)
                    }
                )
            }
            let linkExpiry: Date? = if let endpoint = offerRoute?.observerEndpoint {
                await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.catalogConsentExpiresAt(endpoint: endpoint)
            } else {
                nil
            }
            let offerExpiresAt = [scopeExpiry, linkExpiry].compactMap(\.self).min()
            // Sample expiry and revision barriers before any grant/role facts used for shaping.
            let sessionLinkGrantSnapshot = await liveSessionLinkGrantSnapshot(connectionID: connectionID)
            let policy = await effectivePolicyState(for: connectionID)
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
            // The domain host owns canonical filtering; this app shell retains only
            // purpose-specific schema/description and client annotation projection.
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
            #if DEBUG
                var hiddenToolReasons: [String: Int] = [:]
                var hiddenToolSamples: [String] = []
                for (toolName, reason) in advertisement.hiddenReasonsByToolName.sorted(by: { $0.key < $1.key }) {
                    hiddenToolReasons[reason.rawValue, default: 0] += 1
                    guard hiddenToolSamples.count < 20 else { continue }
                    hiddenToolSamples.append("\(toolName):\(reason.rawValue)")
                }
            #endif

            var tools: [MCP.Tool] = []
            tools.reserveCapacity(advertisement.definitions.count)
            for definition in advertisement.definitions {
                let schemaValue = try await cachedSchema(
                    for: definition.name,
                    schema: definition.inputSchema,
                    purpose: policy.purpose,
                    agentSessionLinkSurface: sessionLinkGrantSnapshot?.toolSurface ?? .full, routeToolSupport: routeSupport
                )
                let description = advertisedToolDescription(
                    for: definition.name,
                    baseDescription: definition.description,
                    purpose: policy.purpose
                )

                tools.append(
                    .init(
                        name: definition.name,
                        description: description,
                        inputSchema: schemaValue,
                        annotations: CodexMCPToolAnnotationProjection.project(
                            definition.annotations.mcpAnnotations,
                            clientIdentifier: clientIdentifier
                        )
                    )
                )
            }

            #if DEBUG
                await debugPolicyDiagnostic("toolsList", connectionID: connectionID, policy: policy, extra: [
                    "advertisedToolCount": String(tools.count),
                    "hiddenReasons": hiddenToolReasons.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ","),
                    "hiddenSamples": hiddenToolSamples.joined(separator: ",")
                ])
            #endif
            #if DEBUG
                if let shape = await debugReturnedCatalogToolsForTesting {
                    tools = shape(tools, sessionLinkGrantSnapshot?.hasActiveOutboundLink == true)
                }
            #endif
            let returnedSessionLinkPresence = tools.contains { $0.name == MCPWindowToolName.agentSessionLink }
            try await completeRunCatalogObservation(
                connectionID: connectionID,
                initialRouteToken: sessionLinkGrantSnapshot?.routeToken,
                returnedSessionLinkPresence: returnedSessionLinkPresence,
                returnedSurface: AgentSessionLinkCatalogSurface.fingerprint(tools),
                returnedCatalog: Dictionary(grouping: tools, by: \.name),
                // Capture barriers and deadlines must belong to the exact route used for shaping.
                offerInputs: offerRoute == sessionLinkGrantSnapshot?.routeToken ? offerInputs : nil,
                offerExpiresAt: offerRoute == sessionLinkGrantSnapshot?.routeToken ? offerExpiresAt : nil,
                catalogStartRevision: catalogStartRevision
            )
            connectionLog("Returning \(tools.count) available tools for \(connectionID)")
            return ListTools.Result(tools: tools)
        }

        // ------------------------------------------------------------------
        //  tools/call  (UPDATED)
        // ------------------------------------------------------------------
        await server.withMethodHandler(CallTool.self) { [weak self] params in
            guard let self else {
                return CallTool.Result(
                    content: [MCP.Tool.Content.text(text: "Server unavailable", annotations: nil, _meta: nil)],
                    isError: true
                )
            }

            return await handleCallTool(params, connectionID: connectionID)
        }
    }

    /// Update the enabled state and notify clients
    func setEnabled(_ enabled: Bool) async {
        // Only do something if the state actually changes
        guard isEnabledState != enabled else { return }

        Self.catalogAdvertisementDidChange()
        isEnabledState = enabled
        if self === Self.shared { await MainActor.run { ToolAvailabilityStore.shared.objectWillChange.send() } }
        log.notice("RepoPrompt MCP enabled state changed to: \(enabled)")

        // Notify all connected clients that the tool list has changed
        for (_, connectionManager) in connections {
            Task {
                await connectionManager.notifyToolListChanged()
            }
        }
    }

    /// Notify every connected client that the advertised tool catalogue
    /// has changed (e.g. user enabled/disabled a tool in Settings).
    func broadcastToolListChanged() async {
        connectionLog("Broadcasting ToolListChanged notification to all clients")
        invalidateToolSchemaCache()
        for (connectionID, connectionManager) in connections where !connectionsBeingRemoved.contains(connectionID) {
            Task {
                await connectionManager.notifyToolListChanged()
            }
        }
    }
}
