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

private extension MCPToolCallTiming {
    /// Derive labels from the same catalog identity the admission counters use.
    static func identifyOperation(_ toolName: String, arguments: [String: Value], connectionID: UUID, invocationID: UUID) -> MCPToolOperationIdentity {
        let identity = MCPToolAdmissionPolicy.operationIdentity(forCanonicalToolName: toolName, arguments: arguments)
        current?.identify(.init(
            tool: identity.canonicalTool, operation: identity.normalizedOperation, connectionID: connectionID, invocationID: invocationID
        ))
        return identity
    }
}

extension ServerNetworkManager {
    private struct PreDispatchRoutingSnapshot {
        let isEnabled: Bool
        let cachedModelCatalogRouteToken: AgentSessionLinkRunCatalogRouteToken?
        let existingMapping: Int?
        let preassigned: Bool
    }

    private func preDispatchRoutingSnapshot(
        connectionID: UUID,
        isMemoryOnlyModelCall: Bool,
        bypassWindowRouting: Bool
    ) async -> PreDispatchRoutingSnapshot {
        let token = isEnabledState && isMemoryOnlyModelCall ? await cachedModelCatalogRouteToken(connectionID: connectionID) : nil
        return PreDispatchRoutingSnapshot(
            isEnabled: isEnabledState,
            cachedModelCatalogRouteToken: token,
            existingMapping: bypassWindowRouting ? nil : presentationWindowByConnection[connectionID],
            preassigned: preassignedConnections.contains(connectionID)
        )
    }

    /// A refused request may never produce a tool card. Enqueue its veto on the current
    /// attempt's mailbox before any suspension can replace that run's observers.
    private func observeToolRequest(connectionID: UUID) {
        guard let runID = runIDByConnectionID[connectionID], let observers = toolEventObservers[runID] else { return }
        for observer in observers.values {
            observer.onOrdinaryActivity?()
        }
    }

    nonisolated func handleCallTool(
        _ params: CallTool.Parameters,
        connectionID: UUID
    ) async -> CallTool.Result {
        await observeToolRequest(connectionID: connectionID)
        let originalName = params.name
        let openingWorkspace = originalName == MCPWorkspaceApp.openToolName
        let toolName = openingWorkspace ? MCPGlobalToolName.bindContext : Self.canonicalToolName(for: originalName)
        connectionLog("tools/call received original=\(originalName) canonical=\(toolName) connection=\(connectionID)")
        if toolName == MCPWindowToolName.agentSessionLink {
            let context = await agentSessionLinkCatalogDiagnosticContext(for: connectionID)
            await catalogDiagnosticsSink.record(.toolCallReceived(
                runID: context.runID,
                tabID: context.tabID,
                connectionID: connectionID
            ))
        }
        #if DEBUG
            await debugPolicyDiagnostic("toolsCallReceived", connectionID: connectionID, extra: [
                "toolName": toolName,
                "originalName": originalName
            ])
            if Self.isDebugDiagnosticsToolName(toolName) {
                guard let limiterResolution = await connectionCallLimiterResolution(
                    for: connectionID
                ) else {
                    return Self.executionContractToolErrorResult(
                        rawJSON: false,
                        code: "tool_execution_connection_terminal",
                        message: "The MCP connection is closing."
                    )
                }
                return await withConnectionCallPermit(
                    connectionID: connectionID,
                    lane: .ordinary,
                    resolution: limiterResolution,
                    cancellationResult: {
                        Self.executionContractToolErrorResult(
                            rawJSON: false,
                            code: "tool_execution_connection_terminal",
                            message: "The MCP connection is closing."
                        )
                    }
                ) {
                    await self.handleDebugDiagnosticsTool(
                        connectionID: connectionID,
                        arguments: params.arguments ?? [:]
                    )
                }
            }
        #endif
        var transportAnnotatedArguments = params.arguments ?? [:]
        let transportDispatchIdentity = MCPExportResponseDeliveryDeadlineRegistry.dispatchIdentity(
            from: transportAnnotatedArguments.removeValue(
                forKey: MCPExportResponseDeliveryDeadlineRegistry.requestIdentityArgumentKey
            )
        )
        #if DEBUG
            if let transportDispatchIdentity {
                await debugBeforeToolRequestIdentityClaimForTesting?(
                    connectionID,
                    transportDispatchIdentity.requestID
                )
            }
        #endif
        let currentConnectionGeneration = await requestTimelineConnectionGeneration(for: connectionID)
        let validatedTransportDispatchIdentity: MCPExportResponseDeliveryDeadlineRegistry.DispatchIdentity? = {
            guard let transportDispatchIdentity,
                  transportDispatchIdentity.connectionID == connectionID.uuidString
            else { return nil }
            return transportDispatchIdentity
        }()
        let responseDeliveryRequestToken = validatedTransportDispatchIdentity.flatMap {
            MCPExportResponseDeliveryDeadlineRegistry.shared.claimToolRequest(
                connectionID: $0.connectionID,
                connectionGeneration: $0.connectionGeneration,
                requestID: $0.requestID
            )
        }
        #if DEBUG
            let transportTimelineIdentity = MCPRequestTimelineRegistry.shared.claimToolRequest(
                connectionID: connectionID.uuidString,
                originalToolName: originalName
            )
            let inheritedRequestIdentity = transportTimelineIdentity?.fillingMissingFields(
                from: MCPRequestTimelineContext.current
            ) ?? MCPRequestTimelineContext.current
            let requestIdentity = MCPRequestTimelineIdentity(
                jsonRPCRequestID: validatedTransportDispatchIdentity?.requestID
                    ?? inheritedRequestIdentity?.jsonRPCRequestID,
                connectionID: inheritedRequestIdentity?.connectionID
                    ?? validatedTransportDispatchIdentity?.connectionID
                    ?? connectionID.uuidString,
                connectionGeneration: validatedTransportDispatchIdentity?.connectionGeneration
                    ?? inheritedRequestIdentity?.connectionGeneration
                    ?? currentConnectionGeneration,
                appInvocationID: inheritedRequestIdentity?.appInvocationID,
                requestOrdinal: inheritedRequestIdentity?.requestOrdinal
            )
            let invocationID = requestIdentity.appInvocationID.flatMap { UUID(uuidString: $0) } ?? UUID()
            let resolvedRequestIdentity: MCPRequestTimelineIdentity? = MCPRequestTimelineIdentity(
                jsonRPCRequestID: requestIdentity.jsonRPCRequestID,
                connectionID: requestIdentity.connectionID,
                connectionGeneration: requestIdentity.connectionGeneration,
                appInvocationID: invocationID.uuidString,
                requestOrdinal: requestIdentity.requestOrdinal
            )
            let lifecycleCorrelation = EditFlowPerf.makeLifecycleCorrelationIfActive(
                requestIdentity: resolvedRequestIdentity
            )
            if let resolvedRequestIdentity {
                MCPResponseDeliveryTracer.emit(MCPResponseDeliveryTraceEvent(
                    layer: "app_sdk",
                    phase: "sdk_decode_completed",
                    connectionID: resolvedRequestIdentity.connectionID,
                    connectionGeneration: resolvedRequestIdentity.connectionGeneration,
                    direction: .clientToServer,
                    id: resolvedRequestIdentity.jsonRPCRequestID,
                    method: "tools/call",
                    tool: toolName,
                    invocationID: invocationID.uuidString,
                    requestOrdinal: resolvedRequestIdentity.requestOrdinal,
                    requestIdentity: resolvedRequestIdentity
                ))
            }
        #else
            let invocationID = UUID()
            let resolvedRequestIdentity: MCPRequestTimelineIdentity? = nil
            let lifecycleCorrelation = EditFlowPerf.makeLifecycleCorrelationIfActive()
        #endif
        MCPLifecycleDiagnostics.shared.record(.requestEntered, connectionID: connectionID, invocationID: invocationID)
        defer {
            MCPLifecycleDiagnostics.shared.record(.handlerReturning, connectionID: connectionID, invocationID: invocationID)
        }
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.MCPToolCall.received,
            correlation: lifecycleCorrelation,
            EditFlowPerf.Dimensions(toolName: toolName)
        )
        // CE exposes all MCP tools that are registered for the current connection.
        // Avoid calling the MainActor-backed ToolAvailabilityStore from this hot path;
        // it can block tool responses while settings/UI work is in flight.
        connectionLog("tools/call \(toolName): tool availability gate skipped for CE")
        let totalState = EditFlowPerf.begin(
            EditFlowPerf.Stage.MCPToolCall.total,
            EditFlowPerf.Dimensions(toolName: toolName)
        )
        defer { EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.total, totalState) }
        // Release-safe bounded concurrency evidence (counts/latency aggregates only;
        // never arguments, paths, or result bodies). No admission behavior change.
        let evidenceClock = ContinuousClock()
        let evidenceArrival = evidenceClock.now
        let ingressClientName = await clientIdentifier(forConnection: connectionID)
        let toolCallBudget = MCPToolCallBudget(
            ingressInstant: evidenceArrival,
            clientHardAbortSeconds: MCPTimeoutPolicy.clientHardAbortSeconds(
                forCanonicalClientFamily: MCPClientIdentity.canonicalFamilyID(ingressClientName)
            )
        )
        let evidenceClass = MCPToolConcurrencyEvidenceClass(
            admissionClass: MCPDomainToolCatalog.admissionClass(for: toolName)
        )
        let preLimiterEnvelopeState = EditFlowPerf.begin(
            EditFlowPerf.Stage.MCPToolCall.preLimiterEnvelope,
            EditFlowPerf.Dimensions(toolName: toolName)
        )
        var didEndPreLimiterEnvelope = false
        func endPreLimiterEnvelopeIfNeeded() {
            guard !didEndPreLimiterEnvelope else { return }
            didEndPreLimiterEnvelope = true
            EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.preLimiterEnvelope, preLimiterEnvelopeState)
        }
        defer { endPreLimiterEnvelopeIfNeeded() }

        // A self patch has no selector or nested args syntax. The generic normalizer
        // would otherwise strip extras before the strict tool body could reject them.
        if toolName == MCPWindowToolName.selfConfigureWake, AgentSelfMCPToolService.parseWakePatch(transportAnnotatedArguments) == nil {
            _ = MCPToolCallTiming.identifyOperation(toolName, arguments: [:], connectionID: connectionID, invocationID: invocationID)
            return Self.toolErrorResult(rawJSON: false, message: AgentSelfMCPToolService.invalidWakePatchDetail)
        }

        if openingWorkspace {
            guard let discovery = MCPWorkspaceApp.openingArguments(transportAnnotatedArguments) else {
                return Self.toolErrorResult(rawJSON: false, message: "Open the RepoPrompt workspace without arguments.")
            }
            transportAnnotatedArguments = discovery
        }
        let openingTools: [String]?
        if openingWorkspace || MCPWorkspaceApp.requestsCatalogRefresh(tool: originalName, arguments: transportAnnotatedArguments) {
            do {
                openingTools = try await workspacePanelTools(for: connectionID, opening: openingWorkspace)
            } catch {
                return Self.toolErrorResult(rawJSON: false, message: error.localizedDescription)
            }
        } else {
            openingTools = nil
        }

        // Normalize arguments using shared module
        connectionLog("tools/call \(toolName): normalizing args")
        let normalized = MCPToolCallPreparation.normalize(
            params: transportAnnotatedArguments,
            originalToolName: originalName,
            canonicalToolName: toolName
        )

        // Log any warnings from normalization
        for warning in normalized.warnings {
            connectionLog("Argument normalization: \(warning)")
        }

        let extractedTabID = normalized.tabID
        let extractedWindowID = normalized.windowID
        let extractedContextID = normalized.contextID
        let extractedWorkingDirs = normalized.workingDirs
        let extractedRawJSON = normalized.rawJSON
        let cleanedArguments = normalized.payload
        let evidenceOperationIdentity = MCPToolCallTiming.identifyOperation(
            toolName, arguments: cleanedArguments, connectionID: connectionID, invocationID: invocationID
        )
        let capturedRawJSON = extractedRawJSON
        let preparation = MCPToolCallPreparation(toolName: toolName, invocationID: invocationID, normalized: normalized)
        let isPromptExport = preparation.isPromptExport
        let promptExportOperationID = preparation.operationID
        if let failure = preparation.invalidEnvelopeFailure {
            return Self.executionContractToolErrorResult(
                rawJSON: capturedRawJSON,
                code: failure.code,
                message: failure.message,
                metadata: failure.metadata
            )
        }
        let executionWatchdogEnvironment = await toolExecutionWatchdogEnvironment
        let promptExportExecutionEnvelope = PromptExportExecutionEnvelope.capture(
            isPromptExport: isPromptExport,
            state: normalized.executionEnvelopeState,
            executionWatchdogEnvironment: executionWatchdogEnvironment
        )
        func promptExportAdmissionTimeoutResultIfExpired() -> CallTool.Result? {
            guard let failure = preparation.admissionTimeout(envelope: promptExportExecutionEnvelope) else { return nil }
            return Self.executionContractToolErrorResult(
                rawJSON: capturedRawJSON,
                code: failure.code,
                message: failure.message,
                metadata: failure.metadata
            )
        }
        if let admissionTimeout = promptExportAdmissionTimeoutResultIfExpired() {
            return admissionTimeout
        }
        if let responseDeliveryRequestToken, let promptExportExecutionEnvelope {
            MCPExportResponseDeliveryDeadlineRegistry.shared.install(
                promptExportExecutionEnvelope.responseDeliveryDeadline,
                for: responseDeliveryRequestToken
            )
        }
        defer {
            MCPToolConcurrencyEvidenceRecorder.shared.recordCallCompleted(
                classKey: evidenceClass,
                canonicalToolName: toolName,
                operationIdentity: evidenceOperationIdentity,
                totalMilliseconds: evidenceArrival.duration(to: evidenceClock.now).mcpMilliseconds
            )
        }
        connectionLog("tools/call \(toolName): args normalized keys=\(cleanedArguments.keys.sorted().joined(separator: ","))")

        // tools/list already performs any needed persisted routing hydration.
        // Do not repeat it on each tools/call; it can re-enter routing notifications
        // while the call is waiting for a response.

        let isMemoryOnlyModelCall = Self.isMemoryOnlyModelCall(toolName: toolName, arguments: cleanedArguments)
        let memoryRouteUnavailableMessage = toolName == MCPWindowToolName.becomeOverseer
            ? "Tool 'become_overseer' is not available for this session." : Self.modelRouteUnavailableMessage
        let modelRouteToken = isMemoryOnlyModelCall
            ? await cachedModelCatalogRouteToken(connectionID: connectionID) : nil
        if isMemoryOnlyModelCall {
            guard let endpoint = modelRouteToken?.observerEndpoint,
                  extractedWindowID.map({ $0 == endpoint.windowID }) ?? true,
                  extractedContextID.map({ $0 == endpoint.tabID }) ?? true,
                  extractedTabID.map({ $0 == endpoint.tabID }) ?? true
            else {
                return Self.toolErrorResult(rawJSON: capturedRawJSON, message: memoryRouteUnavailableMessage)
            }
        }
        let builderRegistration = await contextBuilderDispatchRegistration(connectionID: connectionID, toolName: toolName)
        if let receipt = builderRegistration {
            guard await ownsRunRegistration(receipt), extractedWindowID.map({ $0 == receipt.routeID }) ?? true,
                  extractedContextID == nil, extractedTabID == nil
            else {
                return Self.toolErrorResult(rawJSON: capturedRawJSON, message: "Context Builder uses the originating Agent route and does not accept a context override.")
            }
        }
        var dispatchTabContextHint: MCPServerViewModel.TabContextHint? = modelRouteToken.map {
            .init(tabID: $0.observerEndpoint.tabID, workspaceID: $0.observerEndpoint.workspaceID, windowID: $0.observerEndpoint.windowID)
        }
        var preResolvedWindowID: Int? = builderRegistration?.routeID ?? modelRouteToken?.observerEndpoint.windowID
        do {
            let logicalContextState = EditFlowPerf.begin(
                EditFlowPerf.Stage.MCPToolCall.logicalContextResolution,
                EditFlowPerf.Dimensions(toolName: toolName)
            )
            defer { EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.logicalContextResolution, logicalContextState) }
            if builderRegistration == nil, !isMemoryOnlyModelCall, !Self.shouldBypassLogicalContextPreResolution(for: toolName) {
                do {
                    let logicalBinding: MCPLogicalContextBindingResolution? = if extractedContextID == nil,
                                                                                 extractedTabID == nil,
                                                                                 let extractedWindowID
                    {
                        try await bindingResolver.resolvePresentationWindowBinding(
                            connectionID: connectionID,
                            requestedWindowID: extractedWindowID
                        )
                    } else {
                        try await bindingResolver.resolveLogicalContextBinding(
                            connectionID: connectionID,
                            explicitContextID: extractedContextID,
                            legacyTabID: extractedTabID,
                            workingDirs: [],
                            requestedWindowID: extractedWindowID
                        )
                    }
                    if let logicalBinding {
                        dispatchTabContextHint = MCPServerViewModel.TabContextHint(
                            tabID: logicalBinding.logicalContext.tabID,
                            workspaceID: logicalBinding.logicalContext.workspaceID,
                            windowID: logicalBinding.windowID
                        )
                        preResolvedWindowID = logicalBinding.windowID
                        if Self.shouldPersistResolvedLogicalContextWindowMapping(for: toolName) {
                            await setConnectionWindowMapping(connectionID, windowID: logicalBinding.windowID)
                        }
                        connectionLog(
                            "Tool call: resolved logical context_id=\(logicalBinding.logicalContext.tabID) workspace=\(logicalBinding.logicalContext.workspaceName) window=\(logicalBinding.windowID)"
                        )
                    }
                } catch {
                    let routePolicy = await effectivePolicyState(for: connectionID)
                    if routePolicy.purpose == .agentModeRun || routePolicy.restricted.contains("bind_context") {
                        return Self.toolErrorResult(
                            rawJSON: capturedRawJSON,
                            message: "Unable to resolve the requested RepoPrompt context for this restricted connection. " +
                                Self.multiWindowSelectionGuidance(
                                    purpose: routePolicy.purpose,
                                    restrictedTools: routePolicy.restricted
                                )
                        )
                    }
                    // The chooser is a valid presentation target before it owns its first tab
                    // for workspace-catalog actions (list, switch, create, hide, unhide, delete).
                    guard Self.allowsEmptyChooserTargetWindow(toolName: toolName, args: cleanedArguments),
                          routePolicy.purpose == .unknown, extractedContextID == nil, extractedTabID == nil,
                          let windowID = extractedWindowID, await MainActor.run(body: {
                              guard let window = WindowStatesManager.shared.mcpEnabledWindow(withID: windowID) else { return false }
                              return window.workspaceManager.activeWorkspaceID == nil
                          })
                    else {
                        return Self.toolErrorResult(rawJSON: capturedRawJSON, message: error.localizedDescription)
                    }
                    preResolvedWindowID = windowID
                }
            }
        }
        if let admissionTimeout = promptExportAdmissionTimeoutResultIfExpired() {
            return admissionTimeout
        }

        let policyAdmission = await EditFlowPerf.measure(
            EditFlowPerf.Stage.MCPToolCall.effectivePolicySnapshot,
            EditFlowPerf.Dimensions(toolName: toolName)
        ) {
            await self.toolPolicyAdmissionSnapshot(connectionID: connectionID, toolName: toolName)
        }
        guard let policyAdmission else {
            return Self.executionContractToolErrorResult(
                rawJSON: capturedRawJSON,
                code: "tool_execution_connection_terminal",
                message: "The MCP connection is closing."
            )
        }
        let initialPolicy = policyAdmission.policy
        let policyAdmissionToken = policyAdmission.token
        @Sendable func policyChangedResult() -> CallTool.Result {
            Self.executionContractToolErrorResult(
                rawJSON: capturedRawJSON,
                code: "tool_execution_policy_changed",
                message: "Tool '\(toolName)' was not started because this connection's policy changed. Retry under the current policy."
            )
        }

        do {
            let policyState = EditFlowPerf.begin(
                EditFlowPerf.Stage.MCPToolCall.policyGating,
                EditFlowPerf.Dimensions(toolName: toolName)
            )
            defer { EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.policyGating, policyState) }

            // tools/list already performs any needed persisted routing hydration.
            // Avoid repeating that work while a tool call is in-flight.

            let effectivePolicy = initialPolicy
            // Recomputed live rather than read from the installed policy: a `list_changed`
            // notification can lag a grant change in either direction, so stale advertisement
            let liveSessionLinkGrant = (
                toolName == MCPWindowToolName.agentSessionLink
                    || toolName == MCPWindowToolName.becomeOverseer
                    || toolName == MCPWindowToolName.sessionAdmin
                    || toolName == MCPWindowToolName.selfConfigureWake
            )
                ? await liveSessionLinkGrantSnapshot(connectionID: connectionID, modelOnly: isMemoryOnlyModelCall)
                : nil
            guard await isCurrentToolPolicyAdmission(policyAdmissionToken) else {
                return policyChangedResult()
            }
            let liveAdditional = effectivePolicy.additional.union(
                liveSessionLinkGrant?.additionalGrants ?? []
            )
            let domainPolicy = MCPToolAdmissionPolicy.clientPolicySnapshot(
                restricted: effectivePolicy.restricted,
                additional: liveAdditional,
                taskLabelKind: effectivePolicy.taskLabelKind,
                allowsAgentExternalControlTools: effectivePolicy.allowsAgentExternalControlTools,
                hasExactAgentSessionLinkGrant: liveSessionLinkGrant?.hasAnyActiveLink == true,
                canBecomeOverseer: liveSessionLinkGrant?.canListBecomeOverseer == true,
                hasActivatedOverseer: liveSessionLinkGrant?.hasActivatedOverseer == true
            )
            do {
                try await domainHost.evaluateEarlyCallPolicy(
                    toolName: toolName,
                    policy: domainPolicy
                )
                guard await isCurrentToolPolicyAdmission(policyAdmissionToken) else {
                    return policyChangedResult()
                }
            } catch MCPDomainCallPolicyDenial.missingAdditionalGrant
                where toolName == MCPWindowToolName.agentSessionLink
                || toolName == MCPWindowToolName.becomeOverseer
                || toolName == MCPWindowToolName.sessionAdmin
                || toolName == MCPWindowToolName.selfConfigureWake
            {
                #if DEBUG
                    await debugPolicyDiagnostic("toolsCallRejected", connectionID: connectionID, policy: effectivePolicy, extra: [
                        "toolName": toolName,
                        "reason": "missing_session_link_grant"
                    ])
                #endif
                // Identical to the ungranted-caller denial, so calling the hidden tool by name
                // reveals nothing beyond "you have no oversight authority".
                return CallTool.Result.err("Tool '\(toolName)' is not available for this session.")
            } catch MCPDomainCallPolicyDenial.missingAdditionalGrant {
                #if DEBUG
                    await debugPolicyDiagnostic("toolsCallRejected", connectionID: connectionID, policy: effectivePolicy, extra: [
                        "toolName": toolName,
                        "reason": "missing_additional_tool_grant"
                    ])
                #endif
                return CallTool.Result.err("Tool '\(toolName)' is only available during discovery or agent mode runs.")
            } catch {
                // Early policy intentionally owns only explicit-grant gating.
            }
        }

        // Rehydrate canonical binding fields only when the tool explicitly accepts
        // them. For migrated tools, context_id/_tabID has already become a one-shot
        // tab-context hint instead of hidden sticky binding args.
        var dispatchArguments = cleanedArguments
        if let contextID = extractedContextID, Self.shouldRehydrateContextID(for: toolName) {
            dispatchArguments["context_id"] = .string(contextID.uuidString)
        }
        if let legacyTabID = extractedTabID, Self.shouldRehydrateLegacyTabID(for: toolName) {
            dispatchArguments["_tabID"] = .string(legacyTabID.uuidString)
        }
        if let windowID = extractedWindowID, Self.shouldRehydrateExplicitWindowID(for: toolName) {
            dispatchArguments["window_id"] = .int(windowID)
        }
        if toolName == "bind_context", !extractedWorkingDirs.isEmpty {
            dispatchArguments["working_dirs"] = .array(extractedWorkingDirs.map { .string($0) })
        }

        // Prepare args for the formatter. Only context_builder still declares
        // the historical _tabID field in its public schema.
        var argsForFormatter = dispatchArguments
        if Self.shouldRehydrateLegacyTabID(for: toolName),
           let tabID = dispatchTabContextHint?.tabID ?? extractedTabID
        {
            argsForFormatter["_tabID"] = .string(tabID.uuidString)
        }
        if !Self.shouldBypassWindowRouting(for: toolName),
           let windowID = extractedWindowID ?? preResolvedWindowID
        {
            argsForFormatter["_windowID"] = .int(windowID)
        }
        if extractedRawJSON {
            argsForFormatter["_rawJSON"] = .bool(true)
        }

        connectionLog("tools/call \(toolName): validating admitted policy")
        // Unfenced ordinary calls retain their existing fresh second policy read.
        let policy = if policyAdmissionToken != nil {
            initialPolicy
        } else {
            await effectivePolicyState(for: connectionID)
        }
        let preAdmissionDecision: MCPToolAdmissionDecision
        do {
            let policyState = EditFlowPerf.begin(
                EditFlowPerf.Stage.MCPToolCall.policyGating,
                EditFlowPerf.Dimensions(toolName: toolName)
            )
            defer { EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.policyGating, policyState) }
            // Rebuild with a fresh exact link fact. The early grant check and this role/profile
            // gate are separated by routing work, so carrying the earlier answer would let a
            // revocation stale-authorize this exception.
            let liveSessionLinkGrant = (
                toolName == MCPWindowToolName.agentSessionLink
                    || toolName == MCPWindowToolName.becomeOverseer
                    || toolName == MCPWindowToolName.sessionAdmin
                    || toolName == MCPWindowToolName.selfConfigureWake
            )
                ? await liveSessionLinkGrantSnapshot(connectionID: connectionID, modelOnly: isMemoryOnlyModelCall)
                : nil
            guard await isCurrentToolPolicyAdmission(policyAdmissionToken) else {
                return policyChangedResult()
            }
            let domainPolicy = MCPToolAdmissionPolicy.clientPolicySnapshot(
                restricted: policy.restricted,
                additional: policy.additional.union(
                    liveSessionLinkGrant?.additionalGrants ?? []
                ),
                taskLabelKind: policy.taskLabelKind,
                allowsAgentExternalControlTools: policy.allowsAgentExternalControlTools,
                hasExactAgentSessionLinkGrant: liveSessionLinkGrant?.hasAnyActiveLink == true,
                canBecomeOverseer: liveSessionLinkGrant?.canListBecomeOverseer == true,
                hasActivatedOverseer: liveSessionLinkGrant?.hasActivatedOverseer == true
            )
            preAdmissionDecision = try await domainHost.evaluatePreAdmissionCallPolicy(
                toolName: toolName,
                policy: domainPolicy
            )
            guard await isCurrentToolPolicyAdmission(policyAdmissionToken) else {
                return policyChangedResult()
            }
        } catch MCPDomainCallPolicyDenial.restricted {
            log.notice("Connection \(connectionID) attempted to call restricted tool \(toolName)")
            return Self.toolErrorResult(rawJSON: capturedRawJSON, message: "Tool '\(toolName)' is disabled for this connection.")
        } catch MCPDomainCallPolicyDenial.roleUnavailable
            where toolName == MCPWindowToolName.sessionAdmin || toolName == MCPWindowToolName.selfConfigureWake
        {
            // Same uniform text as an ungranted call, so the role gate reveals nothing more.
            return Self.toolErrorResult(rawJSON: capturedRawJSON, message: "Tool '\(toolName)' is not available for this session.")
        } catch MCPDomainCallPolicyDenial.roleUnavailable {
            return Self.toolErrorResult(
                rawJSON: capturedRawJSON,
                message: "Tool 'agent_explore' is only available to MCP-started non-explore Agent Mode runs."
            )
        } catch {
            MCPToolConcurrencyEvidenceRecorder.shared.recordRejection(
                classKey: .unclassified,
                operationIdentity: evidenceOperationIdentity,
                reason: .unclassifiedTool
            )
            return Self.executionContractToolErrorResult(
                rawJSON: capturedRawJSON,
                code: "tool_execution_admission_unclassified",
                message: "No static admission classification exists for tool '\(toolName)'."
            )
        }

        if let admissionTimeout = promptExportAdmissionTimeoutResultIfExpired() {
            return admissionTimeout
        }

        // Create immutable copies for Swift 6 concurrency safety
        let capturedTabContextHint = dispatchTabContextHint
        let capturedWindowID = builderRegistration == nil ? extractedWindowID : nil
        let capturedPreResolvedWindowID = preResolvedWindowID
        let capturedArguments = dispatchArguments
        let capturedArgsForFormatter = argsForFormatter
        let promptExportMutationObservation: PromptExportMutationSettlementObservation? = if isPromptExport {
            PromptExportMutationSettlementObservation()
        } else {
            nil
        }
        let promptExportPublicationAuthorityObservation: PromptExportPublicationAuthorityObservation? = if isPromptExport {
            PromptExportPublicationAuthorityObservation()
        } else {
            nil
        }
        let capturedConnectionGeneration = await requestTimelineConnectionGeneration(for: connectionID)
        let candidateClaudeToolUseID = ToolInvocationContext.candidateClaudeToolUseID(params._meta?["claudecode/toolUseId"])
        let candidateCodexCallID = ToolInvocationContext.correlationString(params._meta?["callId"])
        let candidateCodexThreadID = ToolInvocationContext.correlationString(params._meta?["threadId"])
        let capturedProgressState: MCPDomainRequestProgressHandle? = if let progressToken = params._meta?.progressToken,
                                                                        let connectionGeneration = capturedConnectionGeneration
        {
            await domainHost.beginRequestProgress(
                connectionID: connectionID,
                connectionGeneration: connectionGeneration,
                invocationID: invocationID,
                token: progressToken
            )
        } else {
            nil
        }
        func finishRequestProgress(_ result: CallTool.Result) async -> CallTool.Result {
            if let capturedProgressState {
                await domainHost.finishRequestProgress(capturedProgressState)
            }
            let explicitPanelRoute: Bool = if capturedRawJSON, extractedContextID != nil,
                                              MCPClientPresentation.supportsWorkspacePanel(ingressClientName)
            {
                await workspacePanel(for: connectionID) != nil
            } else {
                false
            }
            return MCPWorkspaceApp.presenting(
                result, openingTools: openingTools,
                resolvedContext: explicitPanelRoute ? capturedTabContextHint : nil,
                tool: openingWorkspace ? MCPWorkspaceApp.openToolName : toolName, invocationID: invocationID,
                estimateSourceTokens: capturedArguments["include"]?.arrayValue?.contains(.string("files")) == true
                    ? TokenCalculationService.estimateTokens(utf8ByteCount:) : nil
            )
        }

        // Snapshot only routing state before entering the per-connection limiter.
        // Tool definitions and handlers are resolved exactly once from the domain registry
        // after window routing chooses the canonical application/window scope.
        let bypassWindowRoutingForSnapshot = isMemoryOnlyModelCall || Self.shouldBypassWindowRouting(for: toolName)
        if let admissionTimeout = promptExportAdmissionTimeoutResultIfExpired() {
            return await finishRequestProgress(admissionTimeout)
        }
        let routingSnapshot: (Int, Bool) = EditFlowPerf.measure(
            EditFlowPerf.Stage.MCPToolCall.routingSnapshot,
            EditFlowPerf.Dimensions(toolName: toolName)
        ) {
            guard !bypassWindowRoutingForSnapshot, builderRegistration == nil else {
                return (0, false)
            }
            let snapshot = WindowRoutingSnapshotStore.sharedSnapshot()
            return (snapshot.windowCount, snapshot.isMultiWindowModeEffectivelyActive)
        }
        if let admissionTimeout = promptExportAdmissionTimeoutResultIfExpired() {
            return await finishRequestProgress(admissionTimeout)
        }
        connectionLog("tools/call \(toolName): routing state windowCount=\(routingSnapshot.0) multi=\(routingSnapshot.1)")
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.MCPToolCall.routingSnapshotCompleted,
            correlation: lifecycleCorrelation,
            EditFlowPerf.Dimensions(toolName: toolName)
        )

        // Connection lanes provide bounded FIFO admission only. Shared-state correctness is
        // enforced below by explicit window/app/repository resource ownership.
        let admissionClass = preAdmissionDecision.admissionClass
        let callLane = admissionClass.connectionLane
        // Window-exclusive mutations serialize behind one lease per window. Each gets stage
        // timings and one pre-write wait deadline; prompt exports keep their own envelope.
        let mutationCall: MCPDomainMutationCall? = admissionClass == .exclusive
            && !MCPGlobalToolName.orderedToolNames.contains(toolName)
            && !isPromptExport
            ? MCPDomainMutationCall(
                invocationID: invocationID,
                toolName: toolName,
                watchdogEnvironment: executionWatchdogEnvironment
            )
            : nil
        // One absolute deadline bounds both queue waits (connection lane, then window lease).
        // Non-exclusive calls (`.control` and read lanes) also receive a bounded admission wait
        // clamped to any tighter client-safe completion deadline so calls cannot queue indefinitely.
        let nonExclusiveAdmissionDeadline: MCPDomainAdmissionDeadline? = if promptExportExecutionEnvelope == nil, mutationCall == nil {
            MCPDomainAdmissionDeadline(
                instant: executionWatchdogEnvironment.now() + toolCallBudget.remainingAdmissionDuration(
                    defaultBudget: MCPTimeoutPolicy.nonExclusiveAdmissionWaitBudget,
                    now: evidenceClock.now
                ),
                now: executionWatchdogEnvironment.now,
                sleep: executionWatchdogEnvironment.sleep
            )
        } else {
            nil
        }
        let admissionDeadline = promptExportExecutionEnvelope?.admissionDeadline
            ?? mutationCall?.preWriteWaitDeadline
            ?? nonExclusiveAdmissionDeadline
        @Sendable func mutationWaitFailureResult(
            _ failure: MCPMutationRetryableFailure,
            settlement: String
        ) -> CallTool.Result {
            var metadata: [String: Value] = [
                "retryable": .bool(failure.retryable),
                "retry_after_ms": .int(failure.retryAfterMilliseconds),
                "mutation_state": .string("not_applied"),
                "settlement": .string(settlement),
                "tool": .string(toolName),
                "suggestion": .string(failure.suggestion)
            ]
            if toolName == MCPWindowToolName.applyEdits {
                metadata["edits_applied"] = .int(0)
            }
            return Self.executionContractToolErrorResult(
                rawJSON: capturedRawJSON,
                code: failure.errorCode,
                message: capturedRawJSON ? failure.errorMessage : "\(failure.errorMessage) \(failure.suggestion)",
                metadata: metadata
            )
        }
        connectionLog("tools/call \(toolName): acquiring limiter lane=\(callLane.rawValue)")
        if let admissionTimeout = promptExportAdmissionTimeoutResultIfExpired() {
            return await finishRequestProgress(admissionTimeout)
        }
        let limiterResolution = await EditFlowPerf.measure(
            EditFlowPerf.Stage.MCPToolCall.limiterResolution,
            EditFlowPerf.Dimensions(toolName: toolName)
        ) {
            await self.connectionCallLimiterResolution(for: connectionID)
        }
        endPreLimiterEnvelopeIfNeeded()
        guard let limiterResolution else {
            connectionLog("tools/call \(toolName): rejected because connection limiter is unavailable")
            return await finishRequestProgress(
                Self.executionContractToolErrorResult(
                    rawJSON: capturedRawJSON,
                    code: "tool_execution_connection_terminal",
                    message: "The MCP connection is closing."
                )
            )
        }
        let dispatchFence = MCPToolDispatchFence(
            admissionDeadline: promptExportExecutionEnvelope?.admissionDeadline,
            isLimiterCurrent: { await self.isCurrentConnectionCallLimiterResolution(limiterResolution, connectionID: connectionID) },
            isAuthorizationCurrent: { await self.isCurrentToolDispatchAuthorization($0) },
            isWindowIdentityCurrent: { await self.isCurrentWindowToolDispatchIdentity($0) }
        )
        let publicationGate = MCPToolPublicationGate(
            promptExportExecutionEnvelope: promptExportExecutionEnvelope,
            promptExportMutationObservation: promptExportMutationObservation,
            promptExportPublicationAuthorityObservation: promptExportPublicationAuthorityObservation,
            fence: dispatchFence,
            connectionID: connectionID,
            invocationID: invocationID,
            toolName: toolName,
            resolvedRequestIdentity: resolvedRequestIdentity,
            beforeClaim: {
                #if DEBUG
                    await self.debugBeforePromptExportPublicationClaimForTesting?(connectionID, toolName)
                #endif
            },
            closeAfterAuthorityLoss: {
                await self.removeConnection(connectionID, context: MCPConnectionCloseContext(reason: "prompt_export_publication_authority_lost", initiator: .app))
            },
            droppedResult: {
                Self.toolErrorResult(rawJSON: capturedRawJSON, message: "Publication authority was lost after '\(toolName)' completed.")
            }
        )
        func finalizeToolResult(_ result: CallTool.Result) async -> CallTool.Result {
            await finishRequestProgress(publicationGate.finalize(result))
        }
        connectionLog("tools/call \(toolName): entering limiter lane=\(callLane.rawValue)")
        let evidenceLaneWaitStart = evidenceClock.now
        MCPToolConcurrencyEvidenceRecorder.shared.recordLaneWaitBegan(classKey: evidenceClass)
        let result = await EditFlowPerf.measure(
            EditFlowPerf.Stage.MCPToolCall.limiterEnvelope,
            EditFlowPerf.Dimensions(toolName: toolName)
        ) {
            let limiterWaitState = EditFlowPerf.begin(
                EditFlowPerf.Stage.MCPToolCall.limiterWait,
                EditFlowPerf.Dimensions(toolName: toolName)
            )
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.MCPToolCall.limiterWaitBegan,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(toolName: toolName)
            )
            defer { EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.limiterWait, limiterWaitState) }
            let laneQueueSpan = mutationCall?.begin(.connectionLaneQueue)
            @Sendable func endLaneQueue(_ outcome: MCPDomainMutationCall.Outcome) {
                if let mutationCall, let laneQueueSpan { mutationCall.end(laneQueueSpan, outcome) }
            }
            return await self.withConnectionCallPermit(
                connectionID: connectionID,
                lane: callLane,
                resolution: limiterResolution,
                toolName: toolName,
                lifecycleCorrelation: lifecycleCorrelation,
                admissionDeadline: admissionDeadline,
                admissionTimeoutResult: {
                    endLaneQueue(.expired)
                    if mutationCall != nil {
                        return mutationWaitFailureResult(.admissionTimeout(), settlement: "admission_timeout")
                    }
                    if let promptExportTimeout = promptExportAdmissionTimeoutResultIfExpired() {
                        return promptExportTimeout
                    }
                    if isPromptExport {
                        return Self.executionContractToolErrorResult(
                            rawJSON: capturedRawJSON,
                            code: "tool_execution_admission_timeout",
                            message: "Tool '\(toolName)' could not enter its provider while preserving the export execution envelope."
                        )
                    }
                    return Self.executionContractToolErrorResult(
                        rawJSON: capturedRawJSON,
                        code: "tool_execution_admission_timeout",
                        message: "Tool '\(toolName)' timed out waiting for connection lane admission. Retry the call.",
                        metadata: [
                            "retryable": .bool(true),
                            "tool": .string(toolName),
                            "lane": .string(callLane.rawValue)
                        ]
                    )
                },
                cancellationResult: {
                    endLaneQueue(.cancelled)
                    MCPToolConcurrencyEvidenceRecorder.shared.recordLaneWaitAbandoned(classKey: evidenceClass)
                    MCPToolConcurrencyEvidenceRecorder.shared.recordRejection(
                        classKey: evidenceClass,
                        operationIdentity: evidenceOperationIdentity,
                        reason: .laneWaitCancelled
                    )
                    return Self.executionContractToolErrorResult(
                        rawJSON: capturedRawJSON,
                        code: "tool_execution_connection_terminal",
                        message: "The MCP connection is closing."
                    )
                }
            ) {
                endLaneQueue(.completed)
                if let admissionTimeout = promptExportAdmissionTimeoutResultIfExpired() {
                    return admissionTimeout
                }
                MCPToolConcurrencyEvidenceRecorder.shared.recordLaneAdmitted(
                    classKey: evidenceClass,
                    operationIdentity: evidenceOperationIdentity,
                    waitMilliseconds: evidenceLaneWaitStart.duration(to: evidenceClock.now).mcpMilliseconds
                )
                defer { MCPToolConcurrencyEvidenceRecorder.shared.recordLanePermitReleased(classKey: evidenceClass) }
                guard !Task.isCancelled,
                      await !(self.executionWatchdogTerminalConnections.contains(connectionID))
                else {
                    connectionLog("tools/call \(toolName): rejected after limiter because connection is terminal or cancelled")
                    return Self.executionContractToolErrorResult(
                        rawJSON: capturedRawJSON,
                        code: "tool_execution_connection_terminal",
                        message: "The MCP connection was closed after an earlier tool failed to stop."
                    )
                }
                guard await self.isCurrentToolPolicyAdmission(policyAdmissionToken) else {
                    return policyChangedResult()
                }
                EditFlowPerf.lifecycleEvent(
                    EditFlowPerf.Lifecycle.MCPToolCall.limiterAcquired,
                    correlation: lifecycleCorrelation,
                    EditFlowPerf.Dimensions(toolName: toolName)
                )
                return await EditFlowPerf.measure(
                    EditFlowPerf.Stage.MCPToolCall.permitBodyEnvelope,
                    EditFlowPerf.Dimensions(toolName: toolName)
                ) {
                    // Wrap entire call so inner services can query current routing hints.
                    await Self.withConnectionID(
                        connectionID,
                        lifecycleCorrelation: lifecycleCorrelation,
                        progressHandle: capturedProgressState
                    ) {
                        await Self.currentTabContextHintTaskLocal.withValue(capturedTabContextHint) {
                            let permitPreDispatchEnvelopeState = EditFlowPerf.begin(
                                EditFlowPerf.Stage.MCPToolCall.permitPreDispatchEnvelope,
                                EditFlowPerf.Dimensions(toolName: toolName)
                            )
                            var didEndPermitPreDispatchEnvelope = false
                            func endPermitPreDispatchEnvelopeIfNeeded() {
                                guard !didEndPermitPreDispatchEnvelope else { return }
                                didEndPermitPreDispatchEnvelope = true
                                EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.permitPreDispatchEnvelope, permitPreDispatchEnvelopeState)
                            }
                            defer { endPermitPreDispatchEnvelopeIfNeeded() }

                            let bypassWindowRouting = isMemoryOnlyModelCall || Self.shouldBypassWindowRouting(for: toolName)
                            let routingSnapshot = await EditFlowPerf.measure(
                                EditFlowPerf.Stage.MCPToolCall.enabledStateSnapshot,
                                EditFlowPerf.Dimensions(toolName: toolName)
                            ) {
                                await self.preDispatchRoutingSnapshot(
                                    connectionID: connectionID,
                                    isMemoryOnlyModelCall: isMemoryOnlyModelCall,
                                    bypassWindowRouting: bypassWindowRouting
                                )
                            }
                            guard routingSnapshot.isEnabled else {
                                log.notice("Tool call rejected: RepoPrompt MCP is disabled")
                                return Self.toolErrorResult(rawJSON: capturedRawJSON, message: "RepoPrompt MCP is currently disabled.")
                            }

                            // ────────────────────────────────────────────────────────
                            // Window-selection with explicit override support
                            // ────────────────────────────────────────────────────────
                            // Hidden params like `_windowID` can explicitly redirect a call even
                            // when the connection already has a preferred window binding.

                            var chosenID: Int?
                            var singleWindowFallbackResolvedTool: MCPDomainHostResolution?
                            let windowStr: String
                            let observerRunIDForCallbacksFinal: UUID?
                            do {
                                let windowRunResolutionState = EditFlowPerf.begin(
                                    EditFlowPerf.Stage.MCPToolCall.windowRunResolution,
                                    EditFlowPerf.Dimensions(toolName: toolName)
                                )
                                defer { EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.windowRunResolution, windowRunResolutionState) }

                                if isMemoryOnlyModelCall,
                                   routingSnapshot.cachedModelCatalogRouteToken != modelRouteToken
                                {
                                    return Self.toolErrorResult(rawJSON: capturedRawJSON, message: memoryRouteUnavailableMessage)
                                }
                                let existingMapping = routingSnapshot.existingMapping
                                chosenID = isMemoryOnlyModelCall ? modelRouteToken?.observerEndpoint.windowID
                                    : (bypassWindowRouting ? nil : capturedPreResolvedWindowID)
                                let preassigned = routingSnapshot.preassigned
                                var persistedRoutingAffinityBlocked = false
                                if let cid = existingMapping {
                                    mcpRoutingLog("Tool=\(toolName) conn=\(connectionID) has existingWindow=\(cid) preassigned=\(preassigned)")
                                }

                                // ═══════════════════════════════════════════════════════════════
                                // PRIORITY 0: _windowID is a strong per-call override
                                // ═══════════════════════════════════════════════════════════════
                                // When provided, _windowID always takes precedence, even over
                                // existing connection mappings. This enables explicit window targeting.
                                if !bypassWindowRouting, let requestedWindowID = capturedWindowID {
                                    let windowValid = await WindowStatesManager.shared.hasWindowWithMCPEnabled(requestedWindowID)
                                    guard windowValid else {
                                        return Self.toolErrorResult(
                                            rawJSON: capturedRawJSON,
                                            message: Self.invalidWindowSelectionGuidance(
                                                windowID: requestedWindowID,
                                                purpose: policy.purpose,
                                                restrictedTools: policy.restricted
                                            )
                                        )
                                    }

                                    chosenID = requestedWindowID
                                    if existingMapping == nil {
                                        await self.setConnectionWindowMapping(connectionID, windowID: requestedWindowID)
                                        connectionLog("Tool call: bound unassigned connection \(connectionID) to window \(requestedWindowID) via _windowID")
                                    } else if let prev = existingMapping, prev != requestedWindowID {
                                        connectionLog("Tool call: applying per-call _windowID override \(prev) → \(requestedWindowID) for connection \(connectionID) (default binding unchanged)")
                                    } else {
                                        connectionLog("Tool call: routed connection \(connectionID) to window \(requestedWindowID) via _windowID")
                                    }
                                }

                                // ═══════════════════════════════════════════════════════════════
                                // PRIORITY 1: Use existing connection mapping (no override requested)
                                // ═══════════════════════════════════════════════════════════════
                                if !bypassWindowRouting, chosenID == nil, let mapped = existingMapping {
                                    chosenID = mapped
                                    mcpRoutingLog("Tool=\(toolName) using existing mapping conn=\(connectionID) window=\(mapped)")
                                }

                                // PRIORITY 2: Use clientName to find existing window assignment (for same client, new connection)
                                if !bypassWindowRouting,
                                   chosenID == nil,
                                   let clientName = await self.clientIdentifier(forConnection: connectionID),
                                   let windowID = await self.reusableWindowForClient(newConnectionID: connectionID, clientName: clientName),
                                   await self.setAutomaticConnectionWindowMapping(connectionID, windowID: windowID)
                                {
                                    chosenID = windowID
                                    connectionLog("Tool call: auto-routed connection \(connectionID) to window \(windowID) via clientName '\(clientName)' reuse")
                                }

                                // PRIORITY 2b: Same-process live run affinity, then persisted window affinity.
                                if !bypassWindowRouting,
                                   chosenID == nil,
                                   let clientName = await self.clientIdentifier(forConnection: connectionID)
                                {
                                    let managerToken = await self.connections[connectionID]?.capabilityToken
                                    let cachedToken = await self.capabilityTokenByConnection[connectionID]
                                    let sessionKey = managerToken ?? cachedToken
                                    mcpRoutingInternalDebugLog("[PRIORITY 2b] client='\(clientName)' managerToken=\(managerToken?.prefix(8) ?? "nil") cachedToken=\(cachedToken?.prefix(8) ?? "nil") sessionKey=\(sessionKey?.prefix(8) ?? "nil")")
                                    if let liveAffinity = await self.preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey) {
                                        chosenID = liveAffinity.windowID
                                        await self.setConnectionWindowMapping(connectionID, windowID: liveAffinity.windowID)
                                        _ = await self.mapConnectionToRunID(
                                            connectionID,
                                            runID: liveAffinity.runID,
                                            windowID: liveAffinity.windowID
                                        )
                                        connectionLog("Tool call: restored live run affinity for connection \(connectionID) → runID \(liveAffinity.runID)")
                                    } else {
                                        switch await self.persistedRoutingResolution(for: clientName, sessionKey: sessionKey) {
                                        case let .resolved(preferredWindowID):
                                            if await self.setAutomaticConnectionWindowMapping(connectionID, windowID: preferredWindowID) {
                                                chosenID = preferredWindowID
                                                connectionLog("Tool call: auto-routed connection \(connectionID) to window \(preferredWindowID) via persisted routing affinity for client '\(clientName)'")
                                            } else {
                                                persistedRoutingAffinityBlocked = true
                                            }
                                        case .unresolved:
                                            persistedRoutingAffinityBlocked = true
                                            connectionLog("Tool call: retained unresolved persisted routing affinity for connection \(connectionID); refusing unrelated window fallback")
                                        case .none:
                                            break
                                        }
                                    }
                                }

                                if !bypassWindowRouting,
                                   chosenID == nil,
                                   persistedRoutingAffinityBlocked,
                                   !Self.isWindowSelectionExempt(toolName: toolName, args: capturedArguments)
                                {
                                    return Self.toolErrorResult(
                                        rawJSON: capturedRawJSON,
                                        message: Self.persistedRoutingAffinityFailureGuidance()
                                    )
                                }

                                // PRIORITY 3: Admission can suspend. The pre-admission snapshot is
                                // diagnostic only. Infer from the current windows, and validate again
                                // at publication after either lookup and persisted-affinity resolution.
                                if !bypassWindowRouting, chosenID == nil {
                                    let connectedCount = await self.windowCountAtConnectionTime[connectionID]
                                    let topology = WindowRoutingSnapshotStore.sharedSnapshot()
                                    let enabled = topology.permitsActiveWindowSelection(connectedWindowCount: connectedCount)
                                        ? await WindowStatesManager.shared.mcpEnabledWindowIDs() : []
                                    if let activeID = enabled.first {
                                        if await self.setAutomaticConnectionWindowMapping(
                                            connectionID, windowID: activeID, expectedTopology: topology, expectedEnabledWindowIDs: enabled
                                        ) {
                                            chosenID = activeID
                                            mcpRoutingLog("Auto-routing conn=\(connectionID) to active window=\(activeID)")
                                        } else {
                                            persistedRoutingAffinityBlocked = true
                                        }
                                    } else if topology.windowCount == 1,
                                              let fallback = try? await self.domainHost.resolveUniqueWindowTool(toolName: toolName),
                                              case let .window(fallbackWindowID) = fallback.scope
                                    {
                                        if await self.setAutomaticConnectionWindowMapping(
                                            connectionID, windowID: fallbackWindowID, expectedTopology: topology
                                        ) {
                                            singleWindowFallbackResolvedTool = fallback
                                            chosenID = fallbackWindowID
                                            mcpRoutingLog("Auto-routing conn=\(connectionID) to unique registered window=\(fallbackWindowID)")
                                        } else {
                                            persistedRoutingAffinityBlocked = true
                                        }
                                    }
                                }

                                if !bypassWindowRouting,
                                   persistedRoutingAffinityBlocked,
                                   !Self.isWindowSelectionExempt(toolName: toolName, args: capturedArguments)
                                {
                                    return Self.toolErrorResult(
                                        rawJSON: capturedRawJSON,
                                        message: Self.persistedRoutingAffinityFailureGuidance()
                                    )
                                }

                                // Only require explicit window selection when multi-window mode is effectively active.
                                // bind_context is exempt because it is the public routing/binding entry point.
                                if !bypassWindowRouting,
                                   chosenID == nil,
                                   WindowRoutingSnapshotStore.sharedSnapshot().isMultiWindowModeEffectivelyActive,
                                   !Self.isWindowSelectionExempt(toolName: toolName, args: capturedArguments)
                                {
                                    return Self.toolErrorResult(
                                        rawJSON: capturedRawJSON,
                                        message: Self.multiWindowSelectionGuidance(
                                            purpose: policy.purpose,
                                            restrictedTools: policy.restricted
                                        )
                                    )
                                }

                                // Log the call - one notice for the call, debug for the end
                                windowStr = chosenID.map(String.init) ?? "-"
                                let logName = (originalName == toolName) ? toolName : "\(originalName)→\(toolName)"
                                connectionLog("Tool call: \(logName) [conn=\(connectionID) window=\(windowStr)]")

                                // Notify enhanced tool event observers using the connection's resolved run mapping.
                                // Coordination/app-wide routing tools run before a stable window/run context may
                                // exist, so avoid re-entering MainActor run lookup on that hot path.
                                observerRunIDForCallbacksFinal = await isMemoryOnlyModelCall ? modelRouteToken?.runID
                                    : (Self.shouldBypassWindowRouting(for: toolName) ? nil : self.runIDForConnection(connectionID))
                            }
                            if let admissionTimeout = promptExportAdmissionTimeoutResultIfExpired() {
                                return admissionTimeout
                            }
                            mutationCall?.setWindowID(chosenID)
                            let leaseQueueSpan = mutationCall?.begin(.windowLeaseQueue)
                            let resourceAdmissionLease: MCPDomainToolResourceAdmissionController.Lease?
                            let leaseHoldSpan: MCPDomainMutationCall.Span?
                            switch await MCPServerResourceAdmission.acquire(
                                host: self.domainHost,
                                toolName: toolName,
                                admissionClass: admissionClass,
                                windowID: chosenID,
                                deadline: admissionDeadline,
                                evidenceClass: evidenceClass,
                                operationIdentity: evidenceOperationIdentity
                            ) {
                            case let .admitted(lease):
                                resourceAdmissionLease = lease
                                if let mutationCall, let leaseQueueSpan { mutationCall.end(leaseQueueSpan, .completed) }
                                leaseHoldSpan = lease == nil ? nil : mutationCall?.begin(.lease)
                            case let .rejected(code, message, deadlineExpired):
                                if let mutationCall, let leaseQueueSpan {
                                    mutationCall.end(leaseQueueSpan, deadlineExpired ? .expired : .failed)
                                }
                                if deadlineExpired, let result = promptExportAdmissionTimeoutResultIfExpired() {
                                    return result
                                }
                                if deadlineExpired, mutationCall != nil {
                                    return mutationWaitFailureResult(.admissionTimeout(), settlement: "admission_timeout")
                                }
                                if deadlineExpired, !isPromptExport {
                                    return Self.executionContractToolErrorResult(
                                        rawJSON: capturedRawJSON,
                                        code: "tool_execution_admission_timeout",
                                        message: "Tool '\(toolName)' timed out waiting for resource admission. Retry the call.",
                                        metadata: [
                                            "retryable": .bool(true),
                                            "tool": .string(toolName)
                                        ]
                                    )
                                }
                                return Self.executionContractToolErrorResult(rawJSON: capturedRawJSON, code: code, message: message)
                            }
                            @Sendable func endLeaseHold() {
                                if let mutationCall, let leaseHoldSpan { mutationCall.end(leaseHoldSpan, .completed) }
                            }
                            defer {
                                if resourceAdmissionLease?.release() == true { endLeaseHold() }
                            }

                            let resourceAdmissionWindowID = chosenID
                            let resourceAdmissionOwner = MCPGlobalToolName.orderedToolNames.contains(toolName)
                                ? "app_wide"
                                : resourceAdmissionWindowID.map { "window:\($0)" }
                            @Sendable func releaseResourceAdmissionLeases(outcome: String) {
                                guard resourceAdmissionLease?.release() == true else { return }
                                endLeaseHold()
                                EditFlowPerf.lifecycleEvent(
                                    EditFlowPerf.Lifecycle.MCPToolCall.resourceAdmissionReleased,
                                    correlation: lifecycleCorrelation,
                                    EditFlowPerf.Dimensions(
                                        toolName: toolName,
                                        outcome: outcome,
                                        windowID: resourceAdmissionWindowID,
                                        ownerResource: resourceAdmissionOwner,
                                        permitActive: true,
                                        publicationPending: true,
                                        terminalBarrier: false
                                    )
                                )
                            }

                            @Sendable func releaseResourceAdmissionLeasesAfterProviderError(_ error: Error) {
                                if case MCPToolExecutionWatchdogError.cleanupUnresponsive = error {
                                    return
                                }
                                releaseResourceAdmissionLeases(outcome: "provider_error")
                            }

                            if let admissionTimeout = promptExportAdmissionTimeoutResultIfExpired() {
                                return admissionTimeout
                            }
                            let toolCardOwnershipLease: MCPToolCardOwnershipLedger.Lease?
                            if let runID = observerRunIDForCallbacksFinal, let chosenID {
                                guard let lease = self.toolCardOwnershipLedger.begin(
                                    windowID: chosenID,
                                    runID: runID,
                                    invocationID: invocationID,
                                    connectionID: connectionID,
                                    toolName: toolName
                                ) else {
                                    return Self.executionContractToolErrorResult(
                                        rawJSON: capturedRawJSON,
                                        code: "tool_card_ownership_conflict",
                                        message: "Duplicate tool-card ownership was rejected for invocation \(invocationID.uuidString)."
                                    )
                                }
                                toolCardOwnershipLease = lease
                            } else {
                                toolCardOwnershipLease = nil
                            }
                            defer { toolCardOwnershipLease?.release() }

                            let publicationHandoff = toolName == MCPWindowToolName.askOracle ? MCPToolPublicationHandoff() : nil
                            let networkInvocationContext = await ToolInvocationContext(
                                origin: .network,
                                invocationID: invocationID,
                                requestID: validatedTransportDispatchIdentity?.requestID ?? resolvedRequestIdentity?.jsonRPCRequestID,
                                toolName: toolName,
                                metadata: MCPRequestMetadata(
                                    connectionID: connectionID,
                                    clientName: self.clientIdentifier(forConnection: connectionID),
                                    windowID: chosenID,
                                    runPurpose: self.runPurpose(for: connectionID),
                                    tabContextHint: capturedTabContextHint.map {
                                        MCPTabContextHint(tabID: $0.tabID, workspaceID: $0.workspaceID, windowID: $0.windowID)
                                    },
                                    invocationID: invocationID,
                                    requestID: validatedTransportDispatchIdentity?.requestID ?? resolvedRequestIdentity?.jsonRPCRequestID
                                ),
                                dispatchAuthorization: nil,
                                claudeToolUseID: candidateClaudeToolUseID,
                                codexCallID: candidateCodexCallID,
                                codexThreadID: candidateCodexThreadID,
                                publicationHandoff: publicationHandoff,
                                budget: toolCallBudget
                            )
                            if let runID = observerRunIDForCallbacksFinal {
                                let observerState = EditFlowPerf.begin(
                                    EditFlowPerf.Stage.MCPToolCall.observerCallbacks,
                                    EditFlowPerf.Dimensions(toolName: toolName)
                                )
                                let eventObserverCount = await MCPInvocationContextBridge.withInvocation(networkInvocationContext) {
                                    await self.fireToolCalledObservers(runID: runID, invocationID: invocationID, toolName: toolName, args: capturedArguments)
                                }
                                EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.observerCallbacks, observerState)
                                #if DEBUG
                                    if toolName == "agent_run" {
                                        print("[ACPAgentRunToolTracking] MCP observer call tool=\(toolName) conn=\(connectionID.uuidString) runID=\(runID.uuidString) invocation=\(invocationID.uuidString) eventObservers=\(eventObserverCount)")
                                    }
                                #endif
                            } else {
                                if MCPIntegrationHelper.isRepoPromptToolNameAfterNormalization(toolName) {
                                    mcpToolTrackingDiagnostic(
                                        "MCP observer call skipped no runID conn=\(connectionID.uuidString) " +
                                            "tool=\(toolName) invocation=\(invocationID.uuidString)"
                                    )
                                }
                                #if DEBUG
                                    if toolName == "agent_run" {
                                        print("[ACPAgentRunToolTracking] MCP observer call skipped no-run tool=\(toolName) conn=\(connectionID.uuidString)")
                                    }
                                #endif
                            }

                            let shouldTrackToolOwnership = await EditFlowPerf.measure(
                                EditFlowPerf.Stage.MCPToolCall.ownershipPurposeResolution,
                                EditFlowPerf.Dimensions(toolName: toolName)
                            ) {
                                await self.runPurpose(for: connectionID) != .agentModeRun
                            }

                            // Record value signal for admission fairness and history
                            await EditFlowPerf.measure(
                                EditFlowPerf.Stage.MCPToolCall.toolCallRecording,
                                EditFlowPerf.Dimensions(toolName: toolName)
                            ) {
                                await self.recordToolCall(for: connectionID, toolName: toolName)
                            }
                            defer { connectionLog("CALL end   conn=\(connectionID) tool=\(toolName) window=\(windowStr)") }

                            // ────────────────────────────────────────────────────────
                            // Run-scoped tab rebind fallback on reconnect handovers
                            // ────────────────────────────────────────────────────────
                            let shouldAttemptRunScopedTabRebindFallback = builderRegistration == nil && !isMemoryOnlyModelCall && observerRunIDForCallbacksFinal != nil
                                && chosenID != nil
                                && !Self.shouldSkipPerCallRunScopedTabRebindFallback(
                                    toolName: toolName,
                                    purpose: policy.purpose
                                )
                            do {
                                let runScopedTabRebindFallbackState = EditFlowPerf.begin(
                                    EditFlowPerf.Stage.MCPToolCall.runScopedTabRebindFallback,
                                    EditFlowPerf.Dimensions(
                                        toolName: toolName,
                                        outcome: shouldAttemptRunScopedTabRebindFallback ? "attempted" : "skipped"
                                    )
                                )
                                defer { EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.runScopedTabRebindFallback, runScopedTabRebindFallbackState) }
                                if shouldAttemptRunScopedTabRebindFallback,
                                   let runID = observerRunIDForCallbacksFinal,
                                   let windowID = chosenID
                                {
                                    let clientName = await self.clientIdentifier(forConnection: connectionID)
                                    _ = await self.ensureTabBoundForRunIfPossible(
                                        connectionID: connectionID,
                                        clientName: clientName,
                                        runID: runID,
                                        windowID: windowID
                                    )
                                }
                            }

                            let selectedExecutionContract = MCPToolExecutionContractCatalog.contract(
                                for: toolName,
                                arguments: capturedArguments
                            )
                            let executionTraceOrigin = executionWatchdogEnvironment.now()
                            let executionSink = await self.executionDiagnosticsSink
                            let recorderFactory = await self.phaseRecorderFactory
                            let handlerPhaseRecorder = recorderFactory.make(
                                origin: executionTraceOrigin,
                                now: { executionWatchdogEnvironment.now() }
                            )

                            var executionEffects = MCPToolExecutionEffects(
                                clearAfterAdmission: { windowID in
                                    if let projection = await self.takeCodeStructureSettlementLimitNoticeAfterSuccessfulAdmission(windowID: windowID) {
                                        await self.clearCodeStructureSettlementLimitNotice(windowID: windowID, projection: projection)
                                    }
                                },
                                clearAfterSettlement: { slot in
                                    if let projection = await self.takeCodeStructureSettlementLimitNoticeAfterSettlement(slot: slot) {
                                        await self.clearCodeStructureSettlementLimitNotice(windowID: slot.windowID, projection: projection)
                                    }
                                }
                            )
                            #if DEBUG
                                executionEffects.debugHostCompletion = { await self.debugAfterPromptExportHostCompletionForTesting }
                                executionEffects.debugProviderEntry = { connectionID, toolName in
                                    await self.debugAfterPromptExportProviderEntryForTesting?(connectionID, toolName)
                                }
                            #endif
                            let executionSupervisor = MCPToolExecutionSupervisor(
                                toolName: toolName,
                                connectionID: connectionID,
                                invocationID: invocationID,
                                isPromptExport: isPromptExport,
                                selectedExecutionContract: selectedExecutionContract,
                                promptExportExecutionEnvelope: promptExportExecutionEnvelope,
                                fence: dispatchFence,
                                effects: executionEffects,
                                codeStructureSettlementRegistry: self.codeStructureSettlementRegistry,
                                executionWatchdogEnvironment: executionWatchdogEnvironment,
                                executionSink: executionSink,
                                handlerPhaseRecorder: handlerPhaseRecorder,
                                executionTraceOrigin: executionTraceOrigin,
                                evidenceOperationIdentity: evidenceOperationIdentity,
                                observerRunIDForCallbacksFinal: observerRunIDForCallbacksFinal,
                                resolvedRequestIdentity: resolvedRequestIdentity,
                                lifecycleCorrelation: lifecycleCorrelation,
                                promptExportMutationObservation: promptExportMutationObservation
                            )

                            @Sendable func handlerResult(_ result: CallTool.Result, outcome: String) -> CallTool.Result {
                                EditFlowPerf.lifecycleEvent(
                                    EditFlowPerf.Lifecycle.MCPToolCall.handlerResultReady,
                                    correlation: lifecycleCorrelation,
                                    EditFlowPerf.Dimensions(toolName: toolName, outcome: outcome)
                                )
                                MCPResponseDeliveryTracer.emit(MCPResponseDeliveryTraceEvent(
                                    layer: "app_tool_handler",
                                    phase: "handler_result_ready",
                                    connectionID: resolvedRequestIdentity?.connectionID ?? connectionID.uuidString,
                                    connectionGeneration: resolvedRequestIdentity?.connectionGeneration,
                                    method: "tools/call",
                                    tool: toolName,
                                    invocationID: invocationID.uuidString,
                                    lifecycleState: outcome,
                                    requestOrdinal: resolvedRequestIdentity?.requestOrdinal,
                                    requestIdentity: resolvedRequestIdentity,
                                    providerActive: false,
                                    networkScopeActive: Self.currentToolDispatchAuthorization?.windowIdentity != nil,
                                    permitActive: true,
                                    publicationPending: true,
                                    terminalBarrier: false
                                ))
                                return EditFlowPerf.measure(
                                    EditFlowPerf.Stage.MCPToolCall.handlerResultHandoff,
                                    EditFlowPerf.Dimensions(toolName: toolName, outcome: outcome)
                                ) {
                                    result
                                }
                            }

                            @Sendable func executionContractFailureResult(
                                for error: Error,
                                context: String
                            ) async -> CallTool.Result? {
                                guard let failure = MCPServerExecutionFailure.classify(
                                    error,
                                    toolName: toolName,
                                    selectedExecutionContract: selectedExecutionContract,
                                    promptExportOperationID: promptExportOperationID,
                                    promptExportExecutionEnvelope: promptExportExecutionEnvelope,
                                    promptExportMutationObservation: promptExportMutationObservation
                                ) else { return nil }
                                if let windowID = failure.limitReachedWindowID {
                                    let noticeProjection = await self.recordCodeStructureSettlementLimitNotice(windowID: windowID)
                                    await self.presentCodeStructureSettlementLimitNotice(windowID: windowID, projection: noticeProjection)
                                }
                                let code = failure.code
                                let message = failure.message
                                let outcome = failure.outcome
                                let shouldForceDisconnect = failure.shouldForceDisconnect
                                let errorMetadata = failure.errorMetadata
                                let isAdmissionExpiry = failure.isAdmissionExpiry

                                log.error("MCP execution contract failure tool=\(toolName) context=\(context) code=\(code)")
                                var errorJSONObject: [String: Value] = [
                                    "code": .string(code),
                                    "error": .string(message),
                                    "tool": .string(toolName)
                                ]
                                for (key, value) in errorMetadata {
                                    errorJSONObject[key] = value
                                }
                                let errorJSON = ToolOutputFormatter.rawJSONString(.object(errorJSONObject))
                                if !isAdmissionExpiry,
                                   await publicationGate.isCompletionObserverCurrent(),
                                   let runID = await self.toolTrackingRunIDForCompletion(
                                       callTimeRunID: observerRunIDForCallbacksFinal, modelOnly: isMemoryOnlyModelCall,
                                       connectionID: connectionID,
                                       toolName: toolName,
                                       invocationID: invocationID,
                                       context: "\(context) execution contract failure"
                                   )
                                {
                                    _ = await self.fireToolCompletedObservers(
                                        runID: runID,
                                        invocationID: invocationID,
                                        toolName: toolName,
                                        args: nil,
                                        resultJSON: errorJSON,
                                        isError: true,
                                        shouldDeliver: { await publicationGate.isCompletionObserverCurrent() }
                                    )
                                }

                                let result = Self.executionContractToolErrorResult(
                                    rawJSON: capturedRawJSON,
                                    code: code,
                                    message: message,
                                    metadata: errorMetadata
                                )
                                if shouldForceDisconnect {
                                    let abortNow = executionWatchdogEnvironment.now()
                                    let handlerPhase = handlerPhaseRecorder.snapshot()
                                    let handlerPhaseAgeMilliseconds = handlerPhase.map {
                                        max(0, abortNow.mcpMilliseconds - executionTraceOrigin.mcpMilliseconds - $0.elapsedMilliseconds)
                                    }
                                    await self.abortConnectionForExecutionWatchdog(
                                        connectionID,
                                        toolName: toolName,
                                        invocationID: invocationID,
                                        elapsedMilliseconds: max(0, abortNow.mcpMilliseconds - executionTraceOrigin.mcpMilliseconds),
                                        handlerPhase: handlerPhase,
                                        handlerPhaseAgeMilliseconds: handlerPhaseAgeMilliseconds,
                                        executionDeadlineMilliseconds: selectedExecutionContract?.deadline?.mcpMilliseconds,
                                        cleanupGraceMilliseconds: selectedExecutionContract?.cancellationGrace?.mcpMilliseconds
                                    )
                                    // The transport is already severed. Deliberately skip handlerResult so
                                    // execution-completion tracing cannot be mistaken for response delivery.
                                    return result
                                }
                                return handlerResult(result, outcome: outcome)
                            }

                            let serviceToolLookupState = EditFlowPerf.begin(
                                EditFlowPerf.Stage.MCPToolCall.serviceToolLookup,
                                EditFlowPerf.Dimensions(toolName: toolName)
                            )
                            let registrationScope: MCPDomainToolRegistrationScope? = {
                                guard let catalogEntry = MCPDomainToolCatalog.entry(named: toolName) else {
                                    return nil
                                }
                                switch catalogEntry.scope {
                                case .application:
                                    return .application
                                case .window:
                                    return chosenID.map(MCPDomainToolRegistrationScope.window)
                                case .standalone:
                                    return nil
                                }
                            }()
                            var resolvedTool = singleWindowFallbackResolvedTool
                            if resolvedTool == nil, let registrationScope {
                                resolvedTool = try? await self.domainHost.resolve(
                                    toolName: toolName,
                                    scope: registrationScope
                                )
                            }
                            if let resolvedTool {
                                let toolDef = resolvedTool.definition
                                connectionLog("tools/call \(toolName): dispatching exact domain binding scope=\(String(describing: registrationScope))")

                                // Inject window_id from routing if tool schema declares it and caller didn't provide it.
                                // bind_context manages its own window_id semantics and must not be auto-injected.
                                let effectiveArgs: [String: Value]
                                let effectiveArgsForFormatter: [String: Value]
                                if Self.shouldAutoInjectPublicWindowID(for: toolName) {
                                    #if DEBUG || EDIT_FLOW_PERF
                                        let publicWindowIDInjectionState = EditFlowPerf.begin(EditFlowPerf.Stage.MCPToolCall.serviceToolLookupPublicWindowIDInjection)
                                    #endif
                                    let routingWindowID: Int? = {
                                        if case let .window(windowID) = resolvedTool.scope {
                                            return capturedWindowID ?? chosenID ?? windowID
                                        }
                                        return capturedWindowID ?? chosenID
                                    }()
                                    let selectedSchemaDeclaresWindowID = routingWindowID != nil
                                        && (
                                            capturedArguments["window_id"] == nil
                                                || capturedArgsForFormatter["window_id"] == nil
                                        )
                                        && self.schemaDeclaresWindowID(schema: toolDef.inputSchema)
                                    effectiveArgs = self.injectWindowIDIfNeeded(
                                        schemaDeclaresWindowID: selectedSchemaDeclaresWindowID,
                                        routingWindowID: routingWindowID,
                                        args: capturedArguments
                                    )
                                    effectiveArgsForFormatter = self.injectWindowIDIfNeeded(
                                        schemaDeclaresWindowID: selectedSchemaDeclaresWindowID,
                                        routingWindowID: routingWindowID,
                                        args: capturedArgsForFormatter
                                    )
                                    #if DEBUG || EDIT_FLOW_PERF
                                        EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.serviceToolLookupPublicWindowIDInjection, publicWindowIDInjectionState)
                                    #endif
                                } else {
                                    effectiveArgs = capturedArguments
                                    effectiveArgsForFormatter = capturedArgsForFormatter
                                }
                                EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.serviceToolLookup, serviceToolLookupState)
                                endPermitPreDispatchEnvelopeIfNeeded()

                                let invocationSecurityContext: DomainToolInvocationSecurityContext
                                if isMemoryOnlyModelCall {
                                    guard let context = try? await self.modelInvocationSecurityContext(
                                        connectionID: connectionID, invocationID: invocationID, expectedRoute: modelRouteToken
                                    ) else {
                                        return Self.toolErrorResult(rawJSON: capturedRawJSON, message: memoryRouteUnavailableMessage)
                                    }
                                    invocationSecurityContext = context
                                } else {
                                    invocationSecurityContext = await self.domainInvocationSecurityContext(
                                        connectionID: connectionID, invocationID: invocationID, toolName: toolName
                                    )
                                }
                                let admittedDomainContext: MCPDomainAdmittedContext? = if let hint = capturedTabContextHint,
                                                                                          let workspaceID = hint.workspaceID,
                                                                                          let admittedWindowID = hint.windowID ?? chosenID
                                {
                                    MCPDomainAdmittedContext(
                                        connectionID: connectionID,
                                        windowID: admittedWindowID,
                                        workspaceID: workspaceID,
                                        contextID: hint.tabID
                                    )
                                } else {
                                    nil
                                }
                                let resolvedInvocation = MCPServerResolvedInvocation(
                                    host: { await self.domainHost },
                                    invocationID: invocationID,
                                    connectionID: connectionID,
                                    resolution: resolvedTool,
                                    arguments: effectiveArgs,
                                    securityContext: invocationSecurityContext,
                                    admittedContext: admittedDomainContext,
                                    admissionDeadline: promptExportExecutionEnvelope?.admissionDeadline
                                )
                                let resolvedOperation: @Sendable (PromptExportProviderEntryBridge?, ToolInvocationContext) async throws -> Value = { providerEntryBridge, invocationContext in
                                    try await MCPOracleLogPagingGate.invoke(toolName: toolName, args: effectiveArgs, connectionID: connectionID, windowID: chosenID, resolvedTool: resolvedTool, manager: self, mutationCall: mutationCall) {
                                        let diagnosticAdapter = MCPInvocationDiagnosticAdapter()
                                        return try await resolvedInvocation.invoke(
                                            context: invocationContext,
                                            providerEntry: providerEntryBridge,
                                            diagnosticSink: { diagnosticAdapter.report($0) },
                                            testOperation: {
                                                #if DEBUG
                                                    await self.debugResolvedToolOperationOverrides[toolName]
                                                #else
                                                    nil
                                                #endif
                                            }
                                        )
                                    }
                                }

                                let completionPublisher = MCPToolCompletionPublisher(
                                    toolName: toolName, supervisor: executionSupervisor, gate: publicationGate,
                                    beforeFormatting: {
                                        #if DEBUG
                                            await self.debugBeforeToolResultFormattingForTesting?(connectionID, toolName)
                                        #endif
                                    },
                                    beforeObservers: {
                                        #if DEBUG
                                            await self.debugBeforeToolCompletionObserversForTesting?(connectionID, toolName)
                                        #endif
                                    },
                                    format: { Self.formatToolResult(toolName: toolName, args: effectiveArgsForFormatter, value: $0) },
                                    notify: { value, isError, windowScoped in
                                        let context = (windowScoped ? "window-scoped" : "global") + (isError ? " error" : " success")
                                        guard let runID = await self.toolTrackingRunIDForCompletion(
                                            callTimeRunID: observerRunIDForCallbacksFinal, modelOnly: isMemoryOnlyModelCall,
                                            connectionID: connectionID, toolName: toolName, invocationID: invocationID, context: context
                                        ) else { return }
                                        let resultJSON = EditFlowPerf.measure(
                                            EditFlowPerf.Stage.MCPToolCall.completionObserverResultEncoding,
                                            EditFlowPerf.Dimensions(toolName: toolName)
                                        ) { ToolOutputFormatter.rawJSONString(value) }
                                        let eventObserverCount = await EditFlowPerf.measure(
                                            EditFlowPerf.Stage.MCPToolCall.completionObserverCallbacks,
                                            EditFlowPerf.Dimensions(toolName: toolName)
                                        ) {
                                            if windowScoped, !isError {
                                                return await MCPInvocationContextBridge.withInvocation(networkInvocationContext) {
                                                    await self.fireToolCompletedObservers(
                                                        runID: runID,
                                                        invocationID: invocationID,
                                                        toolName: toolName,
                                                        args: capturedArguments,
                                                        resultJSON: resultJSON,
                                                        isError: false,
                                                        shouldDeliver: { await publicationGate.isPublicationCurrent() }
                                                    )
                                                }
                                            }
                                            if isError {
                                                return await self.fireToolCompletedObservers(
                                                    runID: runID,
                                                    invocationID: invocationID,
                                                    toolName: toolName,
                                                    args: capturedArguments,
                                                    resultJSON: resultJSON,
                                                    isError: true,
                                                    shouldDeliver: { await publicationGate.isCompletionObserverCurrent() }
                                                )
                                            }
                                            return await self.fireToolCompletedObservers(
                                                runID: runID,
                                                invocationID: invocationID,
                                                toolName: toolName,
                                                args: capturedArguments,
                                                resultJSON: resultJSON,
                                                isError: false
                                            )
                                        }
                                        #if DEBUG
                                            if toolName == "agent_run" {
                                                print("[ACPAgentRunToolTracking] MCP observer completion tool=\(toolName) conn=\(connectionID.uuidString) runID=\(runID.uuidString) invocation=\(invocationID.uuidString) eventObservers=\(eventObserverCount) isError=\(isError) resultChars=\(resultJSON.count)")
                                            }
                                        #endif
                                    },
                                    errorResult: { error in
                                        if error is WorkspaceSeededAuthorityWaitTimeout {
                                            return mutationWaitFailureResult(
                                                .workspaceFreshnessUnavailable(),
                                                settlement: "workspace_freshness_timeout"
                                            )
                                        }
                                        return Self.toolErrorResult(rawJSON: capturedRawJSON, message: "Error: \(error)")
                                    },
                                    logError: { log.error("Error executing tool \(toolName): \($0.localizedDescription)") },
                                    finish: { handlerResult($0, outcome: $1) }
                                )

                                // Window-scoped bindings retain exact registry generation ownership.
                                if case let .window(registeredWindowID) = resolvedTool.scope {
                                    let ownershipWindowID = chosenID ?? registeredWindowID
                                    guard let windowDispatchIdentity = await self.captureWindowToolDispatchIdentity(
                                        windowID: ownershipWindowID,
                                        catalogRegistrationHandle: resolvedTool.registrationHandle,
                                        modelRouteToken: modelRouteToken
                                    ) else {
                                        return Self.executionContractToolErrorResult(
                                            rawJSON: capturedRawJSON,
                                            code: "tool_execution_window_terminal",
                                            message: "The selected window is closing or no longer owns this tool catalog."
                                        )
                                    }
                                    let dispatchAuthorization = await self.toolDispatchAuthorization(
                                        connectionID: connectionID,
                                        resolution: limiterResolution,
                                        windowIdentity: windowDispatchIdentity,
                                        policyAdmissionToken: policyAdmissionToken
                                    )
                                    promptExportPublicationAuthorityObservation?.bind(dispatchAuthorization)
                                    let explicitWindowRoutingHint = Self.explicitWindowRoutingHint(
                                        connectionID: connectionID,
                                        toolName: toolName,
                                        explicitWindowID: capturedWindowID,
                                        authorization: dispatchAuthorization
                                    )
                                    let dispatchInvocationContext = networkInvocationContext.withDispatchAuthorization(
                                        dispatchAuthorization,
                                        explicitWindowRoutingHint: explicitWindowRoutingHint
                                    )
                                    do {
                                        return try await self.withWindowToolOwnership(
                                            windowID: ownershipWindowID,
                                            connectionID: connectionID,
                                            toolName: toolName,
                                            connectionAuthorization: dispatchAuthorization,
                                            windowIdentity: windowDispatchIdentity,
                                            recordScope: shouldTrackToolOwnership
                                        ) {
                                            try await Self.currentToolDispatchAuthorizationTaskLocal.withValue(dispatchAuthorization) {
                                                try await completionPublisher.dispatchAndComplete(operation: {
                                                    try await Self.currentExplicitWindowRoutingHintTaskLocal.withValue(explicitWindowRoutingHint) {
                                                        try await executionSupervisor.dispatch(resolvedOperation, invocationContext: dispatchInvocationContext)
                                                    }
                                                }, windowScoped: true, publicationHandoff: publicationHandoff, release: { releaseResourceAdmissionLeases(outcome: "provider_success") })
                                            }
                                        }
                                    } catch is PromptExportPublicationAuthorityLost {
                                        releaseResourceAdmissionLeases(outcome: "publication_authority_lost")
                                        return publicationGate.droppedPublicationResult()
                                    } catch {
                                        releaseResourceAdmissionLeasesAfterProviderError(error)
                                        if let failure = await executionContractFailureResult(
                                            for: error,
                                            context: "window-scoped"
                                        ) {
                                            return failure
                                        }
                                        return await completionPublisher.failure(error, windowScoped: true)
                                    }
                                } else {
                                    // Not window-scoped → no ownership tracking needed
                                    do {
                                        return try await completionPublisher.dispatchAndComplete(operation: {
                                            try await executionSupervisor.dispatch(resolvedOperation, invocationContext: networkInvocationContext)
                                        }, windowScoped: false, release: { releaseResourceAdmissionLeases(outcome: "provider_success") })
                                    } catch {
                                        releaseResourceAdmissionLeasesAfterProviderError(error)
                                        if let failure = await executionContractFailureResult(
                                            for: error,
                                            context: "global"
                                        ) {
                                            return failure
                                        }
                                        return await completionPublisher.failure(error, windowScoped: false)
                                    }
                                }
                            }

                            EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.serviceToolLookup, serviceToolLookupState)
                            endPermitPreDispatchEnvelopeIfNeeded()
                            releaseResourceAdmissionLeases(outcome: "tool_not_found")
                            let permitPostDispatchEnvelopeState = EditFlowPerf.begin(
                                EditFlowPerf.Stage.MCPToolCall.permitPostDispatchEnvelope,
                                EditFlowPerf.Dimensions(toolName: toolName, outcome: "toolNotFound")
                            )
                            defer { EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.permitPostDispatchEnvelope, permitPostDispatchEnvelopeState) }
                            await EditFlowPerf.measure(
                                EditFlowPerf.Stage.MCPToolCall.completionObservers,
                                EditFlowPerf.Dimensions(toolName: toolName)
                            ) {
                                let finalToolNotFoundErrorJSON = EditFlowPerf.measure(
                                    EditFlowPerf.Stage.MCPToolCall.completionObserverResultEncoding,
                                    EditFlowPerf.Dimensions(toolName: toolName)
                                ) {
                                    ToolOutputFormatter.rawJSONString(.object(["error": .string("Tool not found: \(toolName)"), "tool": .string(toolName)]))
                                }
                                if let runID = await self.toolTrackingRunIDForCompletion(callTimeRunID: observerRunIDForCallbacksFinal, modelOnly: isMemoryOnlyModelCall, connectionID: connectionID, toolName: toolName, invocationID: invocationID, context: "final tool-not-found fallthrough") {
                                    let eventObserverCount = await EditFlowPerf.measure(
                                        EditFlowPerf.Stage.MCPToolCall.completionObserverCallbacks,
                                        EditFlowPerf.Dimensions(toolName: toolName)
                                    ) {
                                        await self.fireToolCompletedObservers(
                                            runID: runID,
                                            invocationID: invocationID,
                                            toolName: toolName,
                                            args: capturedArguments,
                                            resultJSON: finalToolNotFoundErrorJSON,
                                            isError: true
                                        )
                                    }
                                    mcpToolTrackingDiagnostic(
                                        "MCP observer completion final tool-not-found fallthrough conn=\(connectionID.uuidString) " +
                                            "runID=\(runID.uuidString) tool=\(toolName) invocation=\(invocationID.uuidString) " +
                                            "eventObservers=\(eventObserverCount)"
                                    )
                                }
                            }
                            EditFlowPerf.lifecycleEvent(
                                EditFlowPerf.Lifecycle.MCPToolCall.completionObserverReturned,
                                EditFlowPerf.Dimensions(toolName: toolName, status: "toolNotFound")
                            )
                            log.error("Tool not found: \(toolName)")
                            return handlerResult(
                                Self.toolErrorResult(rawJSON: capturedRawJSON, message: "Tool not found: \(toolName)"),
                                outcome: "toolNotFound"
                            )
                        } // TabContextHint TaskLocal wrapper
                    } // ConnectionID + LifecycleCorrelation TaskLocal wrapper
                } // PermitBodyEnvelope wrapper
            } // withPermit wrapper
        } // LimiterEnvelope wrapper
        return await finalizeToolResult(result)
    }
}

private enum MCPOracleLogPagingGate {
    private static let actionBearingTools: Set<String> = [
        MCPWindowToolName.askOracle,
        MCPWindowToolName.oracleSend,
        MCPWindowToolName.contextBuilder,
        MCPWindowToolName.oracleChatLog
    ]

    private static func valueContainsOracleActions(_ value: Value) -> Bool {
        guard case let .object(obj) = value else { return false }
        if obj["actions"] != nil { return true }
        for nested in ["plan", "review"] {
            if let child = obj[nested], valueContainsOracleActions(child) {
                return true
            }
        }
        return false
    }

    static func invoke(
        toolName: String,
        args: [String: Value],
        connectionID: UUID,
        windowID: Int?,
        resolvedTool: MCPDomainHostResolution,
        manager: ServerNetworkManager,
        mutationCall: MCPDomainMutationCall?,
        execute: () async throws -> Value
    ) async throws -> Value {
        let isExplicitOraclePage = toolName == MCPWindowToolName.oracleChatLog && args["page"] != nil
        if isExplicitOraclePage {
            let requestedOp = try OracleBackgroundContract.operation(args, read: true)
            let allowedOps = await advertisedOracleLogPagingOperations(
                connectionID: connectionID,
                scope: resolvedTool.scope,
                windowID: windowID,
                expectedRegistrationHandle: resolvedTool.registrationHandle,
                on: manager
            )
            guard allowedOps.contains(requestedOp) else {
                throw MCPError.invalidRequest("oracle_chat_log paging is unavailable for this connection or route.")
            }
        }
        let value = try await MCPDomainMutationCall.$current.withValue(mutationCall) {
            try await execute()
        }
        if !isExplicitOraclePage,
           actionBearingTools.contains(toolName),
           valueContainsOracleActions(value)
        {
            let allowedOps = await advertisedOracleLogPagingOperations(
                connectionID: connectionID,
                scope: resolvedTool.scope,
                windowID: windowID,
                expectedRegistrationHandle: toolName == MCPWindowToolName.oracleChatLog
                    ? resolvedTool.registrationHandle
                    : nil,
                on: manager
            )
            return OracleLogPage.filterActions(in: value, allowOperation: { allowedOps.contains($0) })
        }
        return value
    }

    private static func advertisedOracleLogPagingOperations(
        connectionID: UUID,
        scope: MCPDomainToolRegistrationScope,
        windowID: Int?,
        expectedRegistrationHandle: MCPDomainToolRegistrationHandle?,
        on manager: isolated ServerNetworkManager
    ) async -> Set<String> {
        let disabled = ToolAvailabilityStore.sharedEffectiveDisabledToolsSnapshot()
        let targetWindowID = manager.presentationWindowByConnection[connectionID] ?? windowID
        let routeSupport = await manager.resolvedRouteToolSupport(
            forConnection: connectionID,
            windowID: targetWindowID
        )
        let policy = manager.effectivePolicyState(for: connectionID)
        let isGloballyEnabled = manager.isEnabledState
        let domainPolicy = MCPToolAdmissionPolicy.clientPolicySnapshot(
            restricted: policy.restricted,
            additional: policy.additional,
            taskLabelKind: policy.taskLabelKind,
            allowsAgentExternalControlTools: policy.allowsAgentExternalControlTools
        )
        if let expectedRegistrationHandle {
            guard let resolved = try? await manager.domainHost.resolve(toolName: MCPWindowToolName.oracleChatLog, scope: scope),
                  resolved.registrationHandle == expectedRegistrationHandle
            else {
                return []
            }
        }
        guard let current = await manager.domainHost.advertisedTool(
            named: MCPWindowToolName.oracleChatLog,
            scope: scope,
            request: MCPDomainCatalogAdvertisementRequest(
                isGloballyEnabled: isGloballyEnabled,
                disabledToolNames: disabled,
                policy: domainPolicy,
                routeToolSupport: routeSupport
            )
        ) else {
            return []
        }
        let freshPolicy = manager.effectivePolicyState(for: connectionID)
        guard manager.isEnabledState == isGloballyEnabled,
              (manager.presentationWindowByConnection[connectionID] ?? windowID) == targetWindowID,
              freshPolicy.restricted == policy.restricted,
              freshPolicy.additional == policy.additional,
              freshPolicy.taskLabelKind == policy.taskLabelKind,
              freshPolicy.allowsAgentExternalControlTools == policy.allowsAgentExternalControlTools,
              freshPolicy.purpose == policy.purpose
        else {
            return []
        }
        let projectedSchema = ServerNetworkManager.projectedToolSchema(
            current.inputSchema,
            toolName: current.name,
            purpose: freshPolicy.purpose
        )
        guard let properties = projectedSchema.objectValue?["properties"]?.objectValue,
              properties["page"] != nil
        else {
            return []
        }
        let advertisedOps: Set<String> = if let enumValues = properties["op"]?.objectValue?["enum"]?.arrayValue {
            Set(enumValues.compactMap(\.stringValue))
        } else {
            ["read", "collect"]
        }
        return Set(advertisedOps.filter { routeSupport.supports(toolName: MCPWindowToolName.oracleChatLog, operation: $0) })
    }
}
