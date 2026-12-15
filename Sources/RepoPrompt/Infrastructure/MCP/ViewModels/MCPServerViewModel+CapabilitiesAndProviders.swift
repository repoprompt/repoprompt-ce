import RepoPromptAgentRuntime
import RepoPromptFileSystem
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

//
//  MCPServerViewModel.swift
//  RepoPrompt
//
//  Created by Repo Prompt – MCP integration
//

import AppKit
import Combine
import Foundation
import JSONSchema
import Logging
import MCP
import Ontology
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptRegexCore
import RepoPromptShared
import RepoPromptWorkspaceCore

@MainActor
extension MCPServerViewModel {
    #if DEBUG
        @MainActor
        func setBeforeDomainReadContextResolutionForTesting(
            _ handler: (@MainActor @Sendable (ToolInvocationContext) async -> Void)?
        ) {
            debugBeforeDomainReadContextResolutionForTesting = handler
        }

        func setOracleChatSendOverrideForTesting(_ override: MCPPhysicalOracleToolService.SendChat?) {
            oracleChatSendOverrideForTesting = override
        }

        func setRequestMetadataOverrideForTesting(_ metadata: RequestMetadata?) {
            requestMetadataOverrideForTesting = metadata
        }

        func setAgentRunDispatchOverrideForTesting(
            _ override: AgentExternalMCPRunStarter.DispatchInstruction?
        ) {
            agentRunDispatchOverrideForTesting = override
        }

        func setBeforeAgentRunWaiterWakeForTesting(
            _ hook: (@MainActor @Sendable (UUID, UUID) async -> Void)?
        ) {
            toolExecutionRuntime.beforeAgentRunWaiterWakeForTesting = hook
        }

        /// Explicit DEBUG-only local compatibility entry; never used by network adapters.
        private func trustedLocalInvocationForTesting(toolName: String) async -> ToolInvocationContext {
            let metadata: MCPRequestMetadata
            if let override = requestMetadataOverrideForTesting {
                metadata = override
            } else if let invocation = MCPInvocationContextBridge.current {
                metadata = invocation.metadata
            } else {
                // Test fixtures intentionally establish legacy routing scopes. Capture their
                // evidence here, then label it local explicitly rather than trusting nil ingress.
                let connectionID = ServerNetworkManager.currentConnectionID
                let tabHint = ServerNetworkManager.currentTabContextHint
                let explicitHint = ServerNetworkManager.currentExplicitWindowRoutingHint
                let clientName = await ServerNetworkManager.shared.currentClientIdentifier()
                let selectedWindowID = await ServerNetworkManager.shared.currentConnectionWindowID()
                let purpose: MCPRunPurpose? = if let connectionID {
                    await ServerNetworkManager.shared.runPurpose(for: connectionID)
                } else { nil }
                metadata = MCPRequestMetadata(
                    connectionID: connectionID, clientName: clientName, windowID: selectedWindowID,
                    runPurpose: purpose, tabContextHint: tabHint, explicitWindowRoutingHint: explicitHint
                )
            }
            return ToolInvocationContext.trustedLocal(toolName: toolName, metadata: metadata)
        }

        func executeAgentRunForTesting(args: [String: Value]) async throws -> Value {
            let context = await trustedLocalInvocationForTesting(toolName: MCPWindowToolName.agentRun)
            return try await MCPInvocationContextBridge.withInvocation(context) {
                try await agentRunToolService(route: routeResources).execute(args: args)
            }
        }

        func executeAskOracleForTesting(args: [String: Value]) async throws -> Value {
            let context = await trustedLocalInvocationForTesting(toolName: MCPWindowToolName.askOracle)
            return try await MCPInvocationContextBridge.withInvocation(context) {
                try await oracleToolService(route: routeResources, invocation: context).executeAskOracle(args: args, invocationContext: context)
            }
        }

        func resolveAgentSessionLifecycleMutationTargetForTesting(
            connectionID: UUID?
        ) async throws -> AgentSessionLifecycleAuthority.MutationTarget {
            try await resolveAgentSessionLifecycleMutationTarget(
                route: routeResources,
                args: [:],
                connectionID: connectionID,
                intent: .setStatus
            )
        }

        func setOracleReviewPackagingTraceObserverForTesting(
            _ observer: OracleReviewPackagingTraceContext.Observer?
        ) {
            oracleVM.setOracleReviewPackagingTraceObserverForTesting(observer)
        }

        func setOraclePostPackagingTransportOverrideForTesting(
            _ override: OracleViewModel.OraclePostPackagingTransportOverride?
        ) {
            oracleVM.setOraclePostPackagingTransportOverrideForTesting(override)
        }

        func setContextBuilderFollowUpOverrideForTesting(
            _ override: MCPAppPhysicalCapabilityAdapters.RunMCPPlanOrQuestion?
        ) {
            contextBuilderFollowUpOverrideForTesting = override
        }

        func setContextBuilderFinalReviewAuthorizationHooksForTesting(
            before: MCPAppPhysicalCapabilityAdapters.BeforeContextBuilderFinalReviewAuthorization?,
            after: MCPAppPhysicalCapabilityAdapters.DidFinalizeContextBuilderReview?
        ) {
            contextBuilderBeforeFinalReviewAuthorizationForTesting = before
            contextBuilderDidFinalizeReviewForTesting = after
        }

        func setContextBuilderSelectionReplyObserverForTesting(
            _ observer: ((StoredSelection, WorkspaceLookupContext?, ToolResultDTOs.SelectionReply) -> Void)?
        ) {
            contextBuilderSelectionReplyObserverForTesting = observer
        }
    #endif

    private func oracleToolService(route routeResources: MCPHostRouteResources, invocation: ToolInvocationContext? = nil) -> MCPPhysicalOracleToolService {
        let workspaceID = oracleVM.workspaceManager.activeWorkspaceID
        let requireCaller: @MainActor @Sendable () async throws -> Void = { [weak self] in
            guard let invocation else { return }
            try Task.checkCancellation()
            guard let self,
                  await ServerNetworkManager.shared.validateToolInvocationContext(invocation, expectedWindowID: windowID, expectedServerViewModelIdentity: ObjectIdentifier(self)),
                  let window = try? requireTargetWindow(), !window.isClosing,
                  window.workspaceManager.activeWorkspaceID == workspaceID else { throw MCPFileToolAuthorityFailure.superseded }
        }
        return MCPPhysicalOracleToolService(
            askOracleToolName: MCPWindowToolName.askOracle,
            oracleSendToolName: MCPWindowToolName.oracleSend,
            oracleChatLogToolName: MCPWindowToolName.oracleChatLog,
            promptVM: promptVM,
            oracleVM: oracleVM,
            liveRunPurpose: { connectionID in await ServerNetworkManager.shared.runPurpose(for: connectionID) },
            resolveTabContextSnapshot: { [self] metadata in
                try resolveTabContextSnapshot(
                    route: routeResources,
                    from: metadata,
                    toolName: MCPWindowToolName.oracleSend
                )
            },
            requireCurrentTabContext: { [self] toolName in try await requireCurrentTabContext(route: routeResources, toolName: toolName) },
            stabilizedVirtualContext: { [self] context in
                await stabilizedVirtualContext(for: context)
            },
            resolveDelegatedReviewPackaging: { [self] tabID, workspaceID, sessionID, runID in
                let agentModeViewModel = try requireTargetWindow().agentModeViewModel
                guard let workspaceID, let sessionID, let runID else {
                    if agentModeViewModel.mcpHasAgentRunOracleReviewContextExpectation(tabID: tabID) {
                        throw AgentRunOracleReviewUnavailableReason.targetActivationMismatch
                    }
                    return nil
                }
                guard let context = try agentModeViewModel
                    .mcpDelegatedAgentRunOracleReviewContext(
                        tabID: tabID,
                        workspaceID: workspaceID,
                        sessionID: sessionID,
                        runID: runID
                    )
                else {
                    return nil
                }
                return try OracleSendPackagingContext(delegated: context)
            },
            rebindChatSessionIfNeeded: { [self] metadata, chatIDString in
                try rebindOracleChatSessionIfNeeded(route: routeResources, metadata: metadata, chatIDString: chatIDString)
            },
            resolveTabIDForAgentMode: { [self] args, connectionID in
                try await resolveTabIDForAgentMode(route: routeResources, args: args, connectionID: connectionID)
            },
            requireTargetWindow: { [self] in try requireTargetWindow() },
            rawExplicitTabID: { [self] args in rawExplicitTabID(args: args) },
            sendStageProgress: { [self] connectionID, tool, stage, message in
                await sendStageProgress(connectionID: connectionID, tool: tool, stage: stage, message: message)
            },
            withHeartbeat: { [self] connectionID, tool, stage, message, operation in
                try await withHeartbeat(
                    connectionID: connectionID,
                    tool: tool,
                    stage: stage,
                    message: message,
                    operation: operation
                )
            },
            sendChat: { [self] args, promptVM, tabContext in
                #if DEBUG
                    if let override = oracleChatSendOverrideForTesting {
                        return try await override(args, promptVM, tabContext)
                    }
                #endif
                if let context = tabContext, context.origin == .askOracle {
                    let window = try requireTargetWindow()
                    let execution = try oracleVM.agentOracleExecution(context: context) {
                        try await requireCaller()
                        try Task.checkCancellation()
                        guard !window.isClosing, window.workspaceManager.activeWorkspaceID == context.workspaceID else { throw MCPFileToolAuthorityFailure.superseded }
                    }
                    return try await execution.send(args, context: context)
                }
                return try await oracleVM.tool_chatSendWithConfiguredRoster(
                    args: args,
                    promptVM: promptVM,
                    tabContext: tabContext
                )
            },
            exportOracleResponse: { [self] request in
                try await GeneratedOracleExportFileWriter(store: promptVM.workspaceFileContextStore, requireCreateAuthority: requireCaller).exportOracleResponse(request)
            }, requireLiveReply: requireCaller
        )
    }

    private func agentRunToolService(route routeResources: MCPHostRouteResources) -> AgentRunMCPToolService {
        var toolService = AgentRunMCPToolService(
            toolName: MCPWindowToolName.agentRun,
            captureRequestMetadata: { [self] in await captureRequestMetadata() },
            requireTargetWindow: { [self] in try requireTargetWindow() },
            resolveRequestedTabID: { [self] args in
                try resolveRequestedTabIDForAgentControl(args: args)
            },
            resolveSpawnParentSourceTabID: { [self] metadata in
                await resolveSpawnParentSourceTabIDForAgentSessionCreation(route: routeResources, metadata: metadata)
            },
            resolveOracleReviewLaunchSource: { [self] metadata, targetWindow in
                try await resolveAgentRunOracleReviewLaunchSource(
                    route: routeResources,
                    metadata: metadata,
                    targetWindow: targetWindow
                )
            },
            validateSpawnRouting: { [self] metadata, sourceTabID in
                try await validateAgentRunStartRouting(metadata: metadata, resolvedSourceTabID: sourceTabID)
            },
            resolveSpawnParentSessionID: { [self] metadata, targetWindow in
                await resolveSpawnParentSessionID(route: routeResources, metadata: metadata, targetWindow: targetWindow)
            },
            resolveSpawnParentSessionIDFromSourceTabID: { sourceTabID, targetWindow in
                targetWindow.agentModeViewModel.mcpSpawnParentSessionID(sourceTabID: sourceTabID)
            },
            withHeartbeat: { [self] connectionID, tool, stage, message, operation in
                try await withHeartbeat(
                    connectionID: connectionID,
                    tool: tool,
                    stage: stage,
                    message: message,
                    operation: operation
                )
            },
            beginAgentRunWait: { [self] metadata, sessionIDs, timeoutSeconds in
                await beginAgentRunWaitScope(route: routeResources, metadata: metadata, sessionIDs: sessionIDs, timeoutSeconds: timeoutSeconds)
            },
            endAgentRunWait: { [self] token, completion in
                endAgentRunWaitScope(token, completion: completion)
            },
            startRun: { [self] target, message, metadata, agentModeVM, agentRaw, modelRaw, reasoningEffortRaw, taskLabelKind, workflow, expectedParentSessionID, oracleReviewSource, preserveRoutedInitialEffort, startExpiry in
                try await AgentExternalMCPRunStarter.startPreservingCallerBinding(
                    target: target,
                    message: message,
                    metadata: metadata,
                    agentModeVM: agentModeVM,
                    agentRaw: agentRaw,
                    modelRaw: modelRaw,
                    reasoningEffortRaw: reasoningEffortRaw,
                    taskLabelKind: taskLabelKind,
                    workflow: workflow,
                    expectedParentSessionID: expectedParentSessionID,
                    oracleReviewSource: oracleReviewSource,
                    preserveRoutedInitialEffort: preserveRoutedInitialEffort,
                    dispatchInstruction: {
                        #if DEBUG
                            self.agentRunDispatchOverrideForTesting
                        #else
                            nil
                        #endif
                    }(),
                    startExpiry: startExpiry
                )
            }
        )
        toolService.perfRecorder = perfRecorder
        toolService.forwardOversightSteer = { [self] args, metadata in
            // AgentRunMCPToolService applies the exact argument allowlist before entering this forwarder.
            guard ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.agentSessionLink) else {
                throw MCPError.invalidParams("Oversight steering is disabled. Enable agent_session_link in tool settings, then use its steer operation under a Manage link.")
            }
            var forwarded: [String: Value] = [
                "op": .string("steer"),
                "idempotency_key": args["idempotency_key"] ?? .string(UUID().uuidString)
            ]
            forwarded["session_id"] = args["session_id"]
            forwarded["message"] = args["message"]
            return try await makeAgentSessionLinkToolService(route: routeResources, metadata: metadata).execute(args: forwarded)
        }
        return toolService
    }

    private func resolveAgentRunOracleReviewLaunchSource(
        route routeResources: MCPHostRouteResources,
        metadata: RequestMetadata,
        targetWindow: WindowState
    ) async throws -> ResolvedAgentRunOracleReviewLaunchSource {
        let snapshot = try await resolveAgentRunOracleReviewLaunchSnapshot(
            route: routeResources,
            metadata: metadata,
            targetWindow: targetWindow
        )
        let source = await captureAgentRunOracleReviewSource(
            snapshot: snapshot,
            targetWindow: targetWindow
        )
        return ResolvedAgentRunOracleReviewLaunchSource(snapshot: snapshot, source: source)
    }

    private func agentRunOracleReviewLaunchSelectionStillMatches(
        snapshot: AgentRunOracleReviewLaunchSnapshot,
        liveSelection: StoredSelection,
        liveRevision: UInt64
    ) -> Bool {
        liveRevision == snapshot.selectionRevision
            || AgentRunOracleReviewSelectionIdentity.normalizedSourceSelectionIdentities(liveSelection)
            == snapshot.normalizedSourceSelectionIdentities
    }

    private func captureAgentRunOracleReviewSource(
        snapshot: AgentRunOracleReviewLaunchSnapshot,
        targetWindow: WindowState
    ) async -> AgentRunOracleReviewSource {
        let manager = targetWindow.workspaceManager
        let sourceTabID = snapshot.tabID
        let unavailable: (
            _ message: String,
            _ sourceRunID: UUID?
        ) -> AgentRunOracleReviewSource = { message, sourceRunID in
            .unavailable(.init(
                delegationID: UUID(),
                sourceTabID: sourceTabID,
                workspaceID: snapshot.workspaceID,
                sourceAgentSessionID: snapshot.sourceAgentSessionID,
                sourceAgentRunID: sourceRunID,
                reason: .sourceCaptureFailed(message)
            ))
        }

        guard let initial = manager.collectMCPTabContextComposeSnapshot(
            tabID: sourceTabID,
            workspaceID: snapshot.workspaceID,
            captureActiveUIState: false,
            flushPendingUISelection: false
        ) else {
            return unavailable(
                "The launching tab disappeared after its immutable review snapshot was resolved.",
                snapshot.routedRunID
            )
        }

        let sourceSessionID = snapshot.sourceAgentSessionID
        let sourceSession: AgentModeViewModel.TabSession?
        let bindingState: AgentSessionWorktreeBindingState
        if let sourceSessionID {
            let hydrated = await targetWindow.agentModeViewModel.ensureSessionReady(tabID: sourceTabID)
            guard hydrated.activeAgentSessionID == sourceSessionID,
                  snapshot.routedRunID == nil || hydrated.runID == snapshot.routedRunID
            else {
                return unavailable(
                    "The launching Agent session changed while its review context was being captured.",
                    hydrated.runID
                )
            }
            sourceSession = hydrated
            bindingState = targetWindow.agentModeViewModel.worktreeBindingState(
                forAgentSessionID: sourceSessionID,
                tabID: sourceTabID
            )
        } else {
            sourceSession = nil
            bindingState = .notApplicable
        }

        guard bindingState != .unhydrated, bindingState != .unavailable else {
            return unavailable(
                "The launching Agent session's worktree bindings were unavailable.",
                sourceSession?.runID
            )
        }
        let bindings = bindingState.bindings ?? []
        let sourceRunID = sourceSession?.runID
        guard initial.snapshot.activeAgentSessionID == sourceSessionID else {
            return unavailable(
                "The launching tab changed after its review selection was frozen.",
                sourceRunID
            )
        }
        let initialSelectionRevision = manager.selectionRevisionForMCP(
            workspaceID: snapshot.workspaceID,
            tabID: sourceTabID
        )
        guard agentRunOracleReviewLaunchSelectionStillMatches(
            snapshot: snapshot,
            liveSelection: initial.snapshot.selection,
            liveRevision: initialSelectionRevision
        ) else {
            return unavailable(
                "The launching tab changed after its review selection was frozen.",
                sourceRunID
            )
        }

        do {
            let lookupContext = try await AgentWorkspaceLookupContextResolver.requiredLookupContext(
                source: AgentWorkspaceLookupContextSource(
                    activeAgentSessionID: sourceSessionID,
                    worktreeBindingState: bindingState
                ),
                store: targetWindow.promptManager.workspaceFileContextStore
            )
            let reviewGitContext = await targetWindow.promptManager.freezePromptGitReviewContext(
                workspaceID: snapshot.workspaceID,
                tabID: sourceTabID,
                sessionID: sourceSessionID,
                bindings: bindings,
                base: "HEAD"
            )
            let currentBindingState: AgentSessionWorktreeBindingState = if let sourceSessionID {
                targetWindow.agentModeViewModel.worktreeBindingState(
                    forAgentSessionID: sourceSessionID,
                    tabID: sourceTabID
                )
            } else {
                .notApplicable
            }
            guard let latest = manager.collectMCPTabContextComposeSnapshot(
                tabID: sourceTabID,
                workspaceID: snapshot.workspaceID,
                captureActiveUIState: false,
                flushPendingUISelection: false
            ) else {
                return unavailable(
                    "The launching tab disappeared while its frozen review capability was being created.",
                    sourceRunID
                )
            }
            guard latest.snapshot.activeAgentSessionID == sourceSessionID else {
                return unavailable(
                    "The launching Agent session changed while its frozen review capability was being created.",
                    sourceRunID
                )
            }
            guard sourceSession?.runID == sourceRunID else {
                return unavailable(
                    "The launching Agent run changed while its frozen review capability was being created.",
                    sourceRunID
                )
            }
            guard currentBindingState == bindingState else {
                return unavailable(
                    "The launching Agent worktree binding changed while its frozen review capability was being created.",
                    sourceRunID
                )
            }
            let latestSelectionRevision = manager.selectionRevisionForMCP(
                workspaceID: snapshot.workspaceID,
                tabID: sourceTabID
            )
            guard agentRunOracleReviewLaunchSelectionStillMatches(
                snapshot: snapshot,
                liveSelection: latest.snapshot.selection,
                liveRevision: latestSelectionRevision
            ) else {
                return unavailable(
                    "The launching selection changed while its frozen review capability was being created.",
                    sourceRunID
                )
            }
            return .captured(.init(
                sourceTabID: sourceTabID,
                workspaceID: snapshot.workspaceID,
                sourceSelectionRevision: snapshot.selectionRevision,
                promptText: snapshot.promptText,
                selection: snapshot.selection,
                lookupContext: lookupContext,
                reviewGitContext: reviewGitContext,
                sourceAgentSessionID: sourceSessionID,
                sourceAgentRunID: sourceRunID,
                sourceWorktreeBindings: bindings
            ))
        } catch {
            return unavailable(error.localizedDescription, sourceRunID)
        }
    }

    #if DEBUG
        func testCaptureAgentRunOracleReviewSource(
            snapshot: AgentRunOracleReviewLaunchSnapshot,
            targetWindow: WindowState
        ) async -> AgentRunOracleReviewSource {
            await captureAgentRunOracleReviewSource(
                snapshot: snapshot,
                targetWindow: targetWindow
            )
        }
    #endif

    private func agentExploreToolService(route routeResources: MCPHostRouteResources) -> AgentExploreMCPToolService {
        var toolService = AgentExploreMCPToolService(
            toolName: MCPWindowToolName.agentExplore,
            captureRequestMetadata: { [self] in await captureRequestMetadata() },
            requireTargetWindow: { [self] in try requireTargetWindow() },
            resolveSpawnSourceTabID: { [self] metadata in
                await resolveSpawnSourceTabIDForAgentSessionCreation(route: routeResources, metadata: metadata)
            },
            resolveSpawnParentSessionID: { [self] metadata, targetWindow in
                await resolveSpawnParentSessionID(route: routeResources, metadata: metadata, targetWindow: targetWindow)
            },
            withHeartbeat: { [self] connectionID, tool, stage, message, operation in
                try await withHeartbeat(
                    connectionID: connectionID,
                    tool: tool,
                    stage: stage,
                    message: message,
                    operation: operation
                )
            },
            beginAgentRunWait: { [self] metadata, sessionIDs, timeoutSeconds in
                await beginAgentRunWaitScope(route: routeResources, metadata: metadata, sessionIDs: sessionIDs, timeoutSeconds: timeoutSeconds)
            },
            endAgentRunWait: { [self] token, completion in
                endAgentRunWaitScope(token, completion: completion)
            },
            startRun: { [self] target, message, metadata, agentModeVM, agentRaw, modelRaw, reasoningEffortRaw, taskLabelKind, workflow, _, _, preserveRoutedInitialEffort, startExpiry in
                try await AgentExternalMCPRunStarter.startApplyingRequestBindingPolicy(
                    target: target,
                    message: message,
                    metadata: metadata,
                    bindCurrentRequestToTab: { tabID, requestMetadata, startExpiry in
                        try await bindCurrentRequestToTabIfPossible(route: routeResources, tabID: tabID, metadata: requestMetadata, startExpiry: startExpiry)
                    },
                    agentModeVM: agentModeVM,
                    agentRaw: agentRaw,
                    modelRaw: modelRaw,
                    reasoningEffortRaw: reasoningEffortRaw,
                    taskLabelKind: taskLabelKind,
                    workflow: workflow,
                    preserveRoutedInitialEffort: preserveRoutedInitialEffort,
                    startExpiry: startExpiry
                )
            }
        )
        toolService.perfRecorder = perfRecorder
        return toolService
    }

    private func agentManageToolService(route routeResources: MCPHostRouteResources) -> AgentManageMCPToolService {
        AgentManageMCPToolService(
            toolName: MCPWindowToolName.agentManage,
            perfRecorder: perfRecorder,
            captureRequestMetadata: { [self] in await captureRequestMetadata() },
            requireTargetWindow: { [self] in try requireTargetWindow() },
            resolveSpawnSourceTabID: { [self] metadata in
                await resolveSpawnSourceTabIDForAgentSessionCreation(route: routeResources, metadata: metadata)
            },
            resolveSpawnParentSessionID: { [self] metadata, targetWindow in
                await resolveSpawnParentSessionID(route: routeResources, metadata: metadata, targetWindow: targetWindow)
            },
            bindCurrentRequestToTab: { [self] tabID, metadata in
                try await bindCurrentRequestToTabIfPossible(route: routeResources, tabID: tabID, metadata: metadata)
            }
        )
    }

    static func wakeRoutingWindow(withID windowID: Int, route: MCPHostRouteResources) -> WindowState? {
        guard let window = WindowStatesManager.shared.modelRoutingWindow(withID: windowID),
              window.mcpServer.routeResources === route else { return nil }
        return window
    }

    func agentSelfToolService(route routeResources: MCPHostRouteResources) -> AgentSelfMCPToolService {
        AgentSelfMCPToolService(
            captureRequestMetadata: { [self] in await captureRequestMetadata() },
            requireTargetWindow: { [self] in try requireTargetWindow() },
            resolveObserverEndpoint: { [self] metadata, targetWindow in
                await resolveAgentSessionLinkObserverEndpoint(route: routeResources, metadata: metadata, targetWindow: targetWindow)
            },
            captureCallOrigin: { AgentSelfMCPCallOrigin.current },
            enterNoop: { window, origin, invocationID, argumentsAreEmpty in
                window.agentModeViewModel.enterSelfNoopBody(
                    origin: origin, invocationID: invocationID, argumentsAreEmpty: argumentsAreEmpty
                )
            },
            acceptNoop: { window, origin, endpoint, invocationID in
                window.agentModeViewModel.acceptSelfNoopBody(origin: origin, endpoint: endpoint, invocationID: invocationID)
            },
            readSelf: { window, endpoint, origin in
                window.agentModeViewModel.linkExecutionRuntime.agentSelfContextSnapshot(endpoint: endpoint, origin: origin)
            },
            scheduleCompact: { window, endpoint, origin, note, key in
                await window.agentModeViewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
                    endpoint: endpoint, origin: origin, note: note, idempotencyKey: key
                )
            },
            resolveWakeRoute: { metadata, origin in
                let endpoint = origin.endpoint
                guard !routeResources.isClosing, let connectionID = metadata.connectionID,
                      let token = await ServerNetworkManager.shared.authoritativeRunCatalogRouteToken(
                          runID: origin.runID, windowID: endpoint.windowID, tabID: endpoint.tabID
                      ), token.connectionID == connectionID, token.observerEndpoint == endpoint
                else { return nil }
                guard let window = Self.wakeRoutingWindow(withID: endpoint.windowID, route: routeResources) else { return nil }
                let links = window.agentModeViewModel.linkExecutionRuntime
                return .init { patch, settings, outbound in
                    await links.agentSelfConfigureWakeMCPAdmission(
                        patch: patch, origin: origin, settings: settings, outbound: outbound
                    ) {
                        !routeResources.isClosing && !window.isClosing
                            && routeResources.runRouteBindings.hasCurrentCatalogRouteToken(token, expectedTabID: endpoint.tabID)
                    }
                }
            },
            resolveLinkAuthority: { AgentSessionLinkExecutionRuntime.selfWakeLinkAuthority }
        )
    }

    private func becomeOverseerToolService(route routeResources: MCPHostRouteResources) -> BecomeOverseerMCPToolService {
        BecomeOverseerMCPToolService(
            captureRequestMetadata: { [self] in await captureRequestMetadata() },
            resolveObserverEndpoint: { [self] metadata in
                guard let invocation = try? service.captureInvocationContext(
                    toolName: MCPWindowToolName.becomeOverseer, expectedWindowID: windowID
                ), let connectionID = metadata.connectionID,
                let endpoint = await resolveAgentSessionLinkModelObserverEndpoint(
                    route: routeResources,
                    metadata: metadata,
                    modelRouteToken: invocation.dispatchAuthorization?.windowIdentity?.modelRouteToken
                ), await ServerNetworkManager.shared.isBecomeOverseerAvailable(connectionID: connectionID, endpoint: endpoint)
                else { return nil }
                return endpoint
            },
            resolveRoutedEndpointForRefusal: { [self] metadata in
                guard let invocation = try? service.captureInvocationContext(
                    toolName: MCPWindowToolName.becomeOverseer, expectedWindowID: windowID
                ) else { return nil }
                return await resolveAgentSessionLinkModelObserverEndpoint(
                    route: routeResources,
                    metadata: metadata,
                    modelRouteToken: invocation.dispatchAuthorization?.windowIdentity?.modelRouteToken
                )
            }
        )
    }

    private func agentSessionLinkToolService(route routeResources: MCPHostRouteResources) -> AgentSessionLinkMCPToolService {
        makeAgentSessionLinkToolService(route: routeResources)
    }

    private func makeAgentSessionLinkToolService(route routeResources: MCPHostRouteResources, metadata: RequestMetadata? = nil) -> AgentSessionLinkMCPToolService {
        AgentSessionLinkMCPToolService(
            toolName: MCPWindowToolName.agentSessionLink,
            captureRequestMetadata: { [self] in
                if let metadata { return metadata }
                return await captureRequestMetadata()
            },
            requireTargetWindow: { [self] in try requireTargetWindow() },
            // Exact run-installed/handover/pending-run routing only: the observing endpoint can never
            // be supplied, hinted, or explicitly bound by the caller.
            resolveObserverEndpoint: { [self] metadata, targetWindow in
                await resolveAgentSessionLinkObserverEndpoint(
                    route: routeResources,
                    metadata: metadata,
                    targetWindow: targetWindow
                )
            },
            withHeartbeat: { [self] connectionID, tool, stage, message, operation in
                try await withHeartbeat(
                    connectionID: connectionID,
                    tool: tool,
                    stage: stage,
                    message: message,
                    operation: operation
                )
            },
            resolveModelObserverEndpoint: { [self] metadata in
                guard let invocationContext = try? service.captureInvocationContext(
                    toolName: MCPWindowToolName.agentSessionLink, expectedWindowID: windowID
                ) else { return nil }
                return await resolveAgentSessionLinkModelObserverEndpoint(
                    route: routeResources,
                    metadata: metadata,
                    modelRouteToken: invocationContext.dispatchAuthorization?.windowIdentity?.modelRouteToken
                )
            },
            captureMessageOrigin: { [self] in
                guard let invocation = try? service.captureInvocationContext(
                    toolName: MCPWindowToolName.agentSessionLink, expectedWindowID: windowID
                ) else { return nil }
                return routeResources.captureOverseerMessageOrigin(
                    invocation, windowRuntime: try? requireTargetWindow().agentModeViewModel.linkExecutionRuntime
                )
            }
        )
    }

    @MainActor
    func makeWindowToolExecutionCapabilities(route routeResources: MCPHostRouteResources) -> MCPAppPhysicalCapabilityAdapters.Execution {
        MCPAppPhysicalCapabilityAdapters.Execution(
            executeOracleUtils: { [weak self] args in
                guard let self else { throw MCPError.internalError("Window deallocated while executing oracle_utils") }
                return try await oracleToolService(route: routeResources).executeOracleUtils(args: args)
            },
            executeAskOracle: { [weak self, service = self.service, windowID = routeResources.identity.routeID] args in
                guard let self else { throw MCPError.internalError("Window deallocated while executing ask_oracle") }
                let invocationContext = try service.captureInvocationContext(toolName: MCPWindowToolName.askOracle, expectedWindowID: windowID)
                let (oracle, admission) = try await MainActor.run {
                    let oracle = self.oracleToolService(route: routeResources, invocation: invocationContext)
                    return try (oracle, oracle.captureHistoryAdmission(args))
                }
                let metadata = invocationContext.metadata
                try await MCPServerViewModel.requireReadFileAutoSelectionPrerequisite {
                    try await self.drainReadFileAutoSelection(
                        route: routeResources,
                        metadata: metadata,
                        requirement: .mirroredSelectionAndMetrics
                    )
                }
                return try await oracle.executeAskOracle(args: args, invocationContext: invocationContext, historyTicket: admission)
            },
            executeOracleSend: { [weak self, service = self.service, windowID = routeResources.identity.routeID] args in
                guard let self else { throw MCPError.internalError("Window deallocated while executing oracle_send") }
                let invocationContext = try service.captureInvocationContext(toolName: MCPWindowToolName.oracleSend, expectedWindowID: windowID)
                let metadata = invocationContext.metadata
                try await MCPServerViewModel.requireReadFileAutoSelectionPrerequisite {
                    try await self.drainReadFileAutoSelection(
                        route: routeResources,
                        metadata: metadata,
                        requirement: .mirroredSelectionAndMetrics
                    )
                }
                return try await oracleToolService(route: routeResources).executeOracleSend(args: args, invocationContext: invocationContext)
            },
            executeOracleChatLog: { [weak self, service = self.service, windowID = routeResources.identity.routeID] args in
                guard let self else { throw MCPError.internalError("Window deallocated while executing oracle_chat_log") }
                let invocationContext = try service.captureInvocationContext(toolName: MCPWindowToolName.oracleChatLog, expectedWindowID: windowID)
                return try await oracleToolService(route: routeResources).executeOracleChatLog(args: args, invocationContext: invocationContext)
            },
            executeAgentExplore: { [weak self] args in
                guard let self else { throw MCPError.internalError("Window deallocated while executing agent_explore") }
                return try await agentExploreToolService(route: routeResources).execute(args: args)
            },
            executeAgentRun: { [weak self] args in
                guard let self else { throw MCPError.internalError("Window deallocated while executing agent_run") }
                return try await agentRunToolService(route: routeResources).execute(args: args)
            },
            executeAgentManage: { [weak self] args in
                guard let self else { throw MCPError.internalError("Window deallocated while executing agent_manage") }
                return try await agentManageToolService(route: routeResources).execute(args: args)
            },
            executeAgentSessionLink: { [weak self] args in
                guard let self else {
                    throw MCPError.internalError("Window deallocated while executing agent_session_link")
                }
                return try await agentSessionLinkToolService(route: routeResources).execute(args: args)
            },
            executeBecomeOverseer: { [weak self] args in
                guard let self else { throw MCPError.internalError("Window deallocated while executing become_overseer") }
                return try await becomeOverseerToolService(route: routeResources).execute(args: args)
            },
            executeAgentSelf: { [weak self] args in
                guard let self else {
                    if MCPInvocationContextBridge.current?.toolName == MCPWindowToolName.selfNoop {
                        throw ServerNetworkManager.ToolDispatchAdmissionError.windowTerminal
                    }
                    throw MCPError.internalError("Window deallocated while executing self_compact")
                }
                if MCPInvocationContextBridge.current?.toolName == MCPWindowToolName.selfNoop {
                    return try await agentSelfToolService(route: routeResources).executeNoop(args: args)
                }
                if MCPInvocationContextBridge.current?.toolName == MCPWindowToolName.selfConfigureWake {
                    return try await agentSelfToolService(route: routeResources).configureWake(args: args)
                }
                return try await agentSelfToolService(route: routeResources).execute(args: args)
            },
            executeSessionAdmin: { [weak self] args in
                guard let self else { throw MCPError.internalError("Window deallocated while executing session_admin") }
                return try await sessionAdminToolService(route: routeResources, requireTargetWindow: { [weak self] in
                    guard let self else { throw MCPError.internalError("Window deallocated while resolving target window") }
                    return try requireTargetWindow()
                })
                .execute(args: args)
            },
            requireTargetWindow: { [weak self] in
                guard let self else { throw MCPError.internalError("Window deallocated while resolving target window") }
                return try requireTargetWindow()
            },
            requireCurrentTabContext: { [weak self] toolName in
                guard let self else { throw MCPError.internalError("Window deallocated while resolving tab context") }
                return try await requireCurrentTabContext(route: routeResources, toolName: toolName)
            },
            requireAgentModeConnection: { invocationContext, toolName in
                guard let connectionID = invocationContext.connectionID else {
                    throw MCPError.invalidParams("\(toolName) requires an active MCP connection")
                }
                let purpose = await ServerNetworkManager.shared.runPurpose(for: connectionID)
                guard purpose == .agentModeRun else {
                    throw MCPError.invalidParams("\(toolName) is only available during agent mode runs")
                }
                return connectionID
            },
            liveRunPurpose: { connectionID in
                await ServerNetworkManager.shared.runPurpose(for: connectionID)
            },
            supportsProgressNotifications: { connectionID in
                await ServerNetworkManager.shared.supportsProgressNotifications(connectionID: connectionID)
            },
            sendHeartbeatProgress: { connectionID, tool, stage, message in
                await ServerNetworkManager.shared.sendProgress(
                    for: connectionID, tool: tool, kind: .heartbeat, stage: stage, message: message
                )
            },
            resolveAgentModeTabID: { [weak self] args, connectionID, intent in
                guard let self else { throw MCPError.internalError("Window deallocated while resolving agent mode tab") }
                return try await resolveAgentSessionLifecycleMutationTarget(
                    route: routeResources,
                    args: args,
                    connectionID: connectionID,
                    intent: intent
                )
            },
            resolveContextBuilderTab: { [weak self] args, targetWindow, connectionID in
                guard let self else { throw MCPError.internalError("Window deallocated while resolving context_builder tab") }
                let resolution = try await resolveContextBuilderTab(
                    route: routeResources,
                    args: args,
                    targetWindow: targetWindow,
                    connectionID: connectionID
                )
                return MCPAppPhysicalCapabilityAdapters.ContextBuilderTabResolution(
                    identity: resolution.identity,
                    nestedTabContext: resolution.nestedTabContext,
                    agentModeSessionID: resolution.agentModeSessionID,
                    agentModeRunID: resolution.agentModeRunID,
                    bindCaller: resolution.bindCaller,
                    lookupContext: resolution.lookupContext,
                    workspaceContext: resolution.workspaceContext,
                    reviewGitContext: resolution.reviewGitContext
                )
            },
            bindTabForConnection: { [weak self] connectionID, clientName, tabID, workspaceID, windowID in
                guard let self else { throw MCPError.internalError("Window deallocated while binding tab context") }
                try bindTabForConnection(
                    route: routeResources,
                    connectionID: connectionID,
                    clientName: clientName,
                    tabID: tabID,
                    workspaceID: workspaceID,
                    windowID: windowID
                )
            },
            buildTabSelectionReply: { [weak self] resultTab, resultWorkspaceID, includeBlocks, display, codeMapUsageOverride, lookupContextOverride, reviewGitContextOverride in
                guard let self else { throw MCPError.internalError("Window deallocated while building context_builder selection reply") }
                // The window token counter describes only the active compose tab. Any other result tab is
                // accounted from its own prompt, stored prompts, and selection. Lookup and review-git
                // overrides are always supplied here, so this context selects only the token accounting.
                let resultTabIsActive = workspaceManager?.activeWorkspaceID == resultWorkspaceID
                    && promptVM.activeComposeTabID == resultTab.id
                let accountingContext: MCPTabContextSnapshot? = resultTabIsActive ? nil : MCPTabContextSnapshot(
                    tabID: resultTab.id,
                    windowID: windowID,
                    workspaceID: resultWorkspaceID,
                    promptText: resultTab.promptText,
                    selection: resultTab.selection,
                    selectedMetaPromptIDs: resultTab.selectedMetaPromptIDs,
                    tabName: resultTab.name,
                    runID: nil,
                    explicitlyBound: false
                )
                let reply = await buildTabSelectionReply(
                    from: resultTab.selection,
                    includeBlocks: includeBlocks,
                    display: display,
                    codeMapUsageOverride: codeMapUsageOverride,
                    virtualContext: accountingContext,
                    lookupContextOverride: lookupContextOverride,
                    // Context Builder owns the selection authority before rendering: a completed run has
                    // already validated the exact committed snapshot revision, while a cancelled or failed
                    // pre-commit run deliberately reports its immutable captured initial snapshot as
                    // informational context. Joining later filesystem ingress cannot improve either
                    // snapshot's authority. Codemap/token freshness remains explicit in the reply metadata.
                    ingressPolicy: .alreadyAwaited,
                    reviewGitContextOverride: reviewGitContextOverride
                )
                #if DEBUG
                    contextBuilderSelectionReplyObserverForTesting?(resultTab.selection, lookupContextOverride, reply)
                #endif
                return reply
            },
            sendStageProgress: { [weak self] connectionID, tool, stage, message in
                guard let self else { return }
                await sendStageProgress(connectionID: connectionID, tool: tool, stage: stage, message: message)
            },
            makeOracleExportDestination: { workspace, windowID, tabID, lookupContext in
                try MCPServerViewModel.makeOracleExportDestination(
                    workspace: workspace,
                    windowID: windowID,
                    tabID: tabID,
                    lookupContext: lookupContext
                )
            },
            resolveDefaultOracleExportPath: { [weak self] mode, chatID, destination in
                guard let self else { throw MCPError.internalError("Window deallocated while resolving Oracle export path") }
                return try resolvedDefaultOracleExportPath(mode: mode, chatID: chatID, destination: destination)
            },
            writeGeneratedOracleExportFile: { [weak self] path, content, destination in
                guard let self else { throw MCPError.internalError("Window deallocated while writing Oracle export") }
                return try await writeGeneratedOracleExportFile(path: path, content: content, destination: destination)
            },
            beforeContextBuilderFinalReviewAuthorization: { [weak self] in
                #if DEBUG
                    await self?.contextBuilderBeforeFinalReviewAuthorizationForTesting?()
                #endif
            },
            didFinalizeContextBuilderReview: { [weak self] authorization in
                #if DEBUG
                    await self?.contextBuilderDidFinalizeReviewForTesting?(authorization)
                #else
                    _ = authorization
                #endif
            },
            runMCPPlanOrQuestion: { [weak self] contextBuilderVM, identity, agentModeSessionID, agentModeRunID, mode, execution, prompt, selection, lookupContext, reviewGitContext, finalReviewAuthorization, progressReporter, activityReporter in
                guard let self else { throw MCPError.internalError("Window deallocated while generating context_builder response") }
                #if DEBUG
                    if let override = contextBuilderFollowUpOverrideForTesting {
                        return try await override(
                            contextBuilderVM,
                            identity,
                            agentModeSessionID,
                            agentModeRunID,
                            mode,
                            execution,
                            prompt,
                            selection,
                            lookupContext,
                            reviewGitContext,
                            finalReviewAuthorization,
                            progressReporter,
                            activityReporter
                        )
                    }
                #endif
                return try await contextBuilderVM.runMCPPlanOrQuestion(
                    for: identity,
                    oracleViewModel: oracleVM,
                    agentModeSessionID: agentModeSessionID,
                    agentModeRunID: agentModeRunID,
                    mode: mode,
                    execution: execution,
                    prompt: prompt,
                    selection: selection,
                    lookupContext: lookupContext,
                    reviewGitContext: reviewGitContext,
                    finalReviewAuthorization: finalReviewAuthorization,
                    progressReporter: progressReporter,
                    activityReporter: activityReporter
                )
            }
        )
    }

    @MainActor
    func makeWindowToolContextCapabilities(route routeResources: MCPHostRouteResources) -> MCPAppPhysicalCapabilityAdapters.Context {
        MCPAppPhysicalCapabilityAdapters.Context(
            windowID: routeResources.identity.routeID,
            promptVM: promptVM,
            workspaceManager: workspaceManager,
            selectionCoordinator: selectionCoordinator,
            applyEditsApprovalStore: applyEditsApprovalStore,
            captureRequestMetadata: { [weak self] in
                guard let self else { return MCPServerViewModel.RequestMetadata(connectionID: nil, clientName: nil, windowID: nil) }
                return await captureRequestMetadata()
            },
            resolveImplicitContextBuilderGitTarget: { [weak self] metadata in
                guard let self else {
                    throw MCPError.internalError("Window deallocated while resolving the Context Builder Git target")
                }
                return try await resolveImplicitContextBuilderGitTarget(route: routeResources, metadata: metadata)
            },
            validateContextBuilderGitArtifactSelection: { [weak self] metadata, target in
                guard let self else {
                    throw MCPError.internalError("Window deallocated while validating Context Builder Git publication")
                }
                try await validateContextBuilderGitArtifactSelection(route: routeResources, metadata: metadata, target: target)
            },
            resolveTabContextSnapshot: { [weak self] metadata, toolName in
                guard let self else { throw MCPError.internalError("Window deallocated while resolving tab context") }
                return try resolveTabContextSnapshot(
                    route: routeResources,
                    from: metadata,
                    toolName: toolName
                )
            },
            updateCurrentTabPrompt: { [weak self] toolName, mutation in
                guard let self else { throw MCPError.internalError("Window deallocated while updating tab prompt") }
                return try await updateCurrentTabPrompt(route: routeResources, toolName: toolName, mutation: mutation)
            },
            selectedRecordsForCurrentTabContext: { [weak self] metadata, lookupContextOverride in
                guard let self else { throw MCPError.internalError("Window deallocated while resolving selected files") }
                return try await selectedRecordsForCurrentTabContext(
                    route: routeResources,
                    metadataOverride: metadata,
                    lookupContextOverride: lookupContextOverride
                )
            },
            physicalSelectionForCurrentTabContext: { [weak self] metadata, lookupContextOverride in
                guard let self else { throw MCPError.internalError("Window deallocated while resolving selected files") }
                return try await physicalSelectionForCurrentTabContext(
                    route: routeResources,
                    metadataOverride: metadata,
                    lookupContextOverride: lookupContextOverride
                )
            },
            resolveSelectedFilesForCodeStructure: { [weak self] metadata, lookupContext, maximumSeedCount in
                guard let self else { throw MCPError.internalError("Window deallocated while resolving selected code structure files") }
                return try await resolveSelectedFilesForCodeStructure(
                    route: routeResources,
                    metadata: metadata,
                    lookupContext: lookupContext,
                    maximumSeedCount: maximumSeedCount
                )
            },
            boundTabID: { [weak self] connectionID in
                guard let self, let connectionID else { return nil }
                return boundTabID(route: routeResources, forConnection: connectionID)
            },
            mapFileManagerErrorToMCP: { [weak self] error, action, path in
                guard let self else { return MCPError.internalError("Window deallocated while mapping file manager error") }
                return await mapFileManagerErrorToMCP(error, action: action, path: path)
            },
            ensureGitDataRootLoaded: { [weak self] workspace, workspaceManager in
                guard let self else {
                    throw MCPError.internalError("Window deallocated while loading the Git-data root")
                }
                return try await ensureGitDataRootLoaded(workspace, workspaceManager)
            },
            logDebug: { message in
                mcpServerViewModelDebugLog(message)
            },
            commitPrimaryGitDiffArtifactsToCurrentTab: { [weak self] toolName, candidates, sourceSelection, capturedContext in
                guard let self else {
                    throw MCPError.internalError("Window deallocated while committing Git artifacts")
                }
                return try await commitPrimaryGitArtifactsToCurrentTab(
                    route: routeResources,
                    toolName: toolName,
                    candidates: candidates,
                    sourceSelection: sourceSelection,
                    capturedContext: capturedContext
                )
            },
            replaceAdvertisedGitArtifactsForCurrentTab: { [weak self] toolName, artifacts, expectedSelectionRevision, capturedContext in
                guard let self else {
                    throw MCPError.internalError("Window deallocated while registering Git artifact aliases")
                }
                return try await replaceAdvertisedGitArtifactsForCurrentTab(
                    route: routeResources,
                    toolName: toolName,
                    artifacts: artifacts,
                    expectedSelectionRevision: expectedSelectionRevision,
                    capturedContext: capturedContext
                )
            },
            invalidateAdvertisedGitArtifactsForCurrentTab: { [weak self] toolName, capturedContext in
                guard let self else { return }
                await invalidateAdvertisedGitArtifactsForCurrentTab(
                    route: routeResources,
                    toolName: toolName,
                    capturedContext: capturedContext
                )
            }
        )
    }

    @MainActor
    func makeWindowToolSelectionCapabilities(route routeResources: MCPHostRouteResources) -> MCPAppPhysicalCapabilityAdapters.Selection {
        MCPAppPhysicalCapabilityAdapters.Selection(
            workspaceSearch: workspaceSearch,
            parseManageSelectionInputs: { [weak self] rawPaths, slicesValue in
                guard self != nil else {
                    return MCPSelectionArguments.Inputs(paths: [], sliceInputs: [], sliceErrors: [], hadExplicitSliceSpec: false)
                }
                return MCPSelectionArguments.parse(rawPaths: rawPaths, slicesValue: slicesValue)
            },
            resolveFileToolLookupContext: { [weak self] metadata in
                guard let self else { return .visibleWorkspace }
                return await resolveFileToolLookupContext(route: routeResources, from: metadata)
            },
            requiredFileToolLookupContext: { [weak self] metadata in
                guard let self else {
                    throw MCPError.internalError("Window deallocated while resolving file-tool authority")
                }
                return try await requiredFileToolLookupContext(route: routeResources, from: metadata)
            },
            resolveMutationFileToolContext: { [weak self] metadata, toolName in
                guard let self else {
                    throw MCPError.internalError("Window deallocated while resolving mutation worktree scope")
                }
                return try await resolveMutationFileToolContext(route: routeResources, from: metadata, toolName: toolName)
            },
            stabilizedVirtualSelection: { [weak self] context in
                guard let self else { return context.selection }
                return await stabilizedVirtualSelection(for: context)
            },
            freezePromptGitReviewContext: { [weak self] context in
                guard let self else { return .automaticOnly(base: "HEAD") }
                return await promptVM.freezePromptGitReviewContext(
                    workspaceID: context.workspaceID,
                    tabID: context.tabID,
                    sessionID: context.activeAgentSessionID,
                    bindings: context.worktreeBindings,
                    base: "HEAD"
                )
            },
            buildCurrentSelectionReply: { [weak self] includeBlocks, display, extraInvalid, viewMode, resolvedContext, lookupContext in
                guard let self else { throw MCPError.internalError("Window deallocated while building selection reply") }
                return await buildCurrentSelectionReply(
                    includeBlocks: includeBlocks,
                    display: display,
                    extraInvalid: extraInvalid,
                    viewMode: viewMode,
                    resolvedContext: resolvedContext,
                    lookupContext: lookupContext
                )
            },
            buildSelectionPreviewReply: { [weak self] selection, includeBlocks, display, extraInvalid, viewMode, codeMapUsageOverride, lookupContext, virtualContext, reviewGitContext in
                guard let self else { throw MCPError.internalError("Window deallocated while building selection preview") }
                return await buildSelectionPreviewReply(
                    selection: selection,
                    includeBlocks: includeBlocks,
                    display: display,
                    extraInvalid: extraInvalid,
                    viewMode: viewMode,
                    codeMapUsageOverride: codeMapUsageOverride,
                    lookupContext: lookupContext,
                    virtualContext: virtualContext,
                    reviewGitContext: reviewGitContext
                )
            },
            buildSelectionMutationReply: { [weak self] selection, includeBlocks, display, extraInvalid, viewMode, codeMapUsageOverride, virtualContext, lookupContext, reviewGitContext in
                guard let self else { throw MCPError.internalError("Window deallocated while building selection mutation reply") }
                return await buildSelectionMutationReply(
                    from: selection,
                    includeBlocks: includeBlocks,
                    display: display,
                    extraInvalid: extraInvalid,
                    viewMode: viewMode,
                    codeMapUsageOverride: codeMapUsageOverride,
                    virtualContext: virtualContext,
                    lookupContext: lookupContext,
                    reviewGitContext: reviewGitContext
                )
            },
            resolveManageSelectionArtifactInputs: { [weak self] request in
                guard let self else {
                    return MCPManageSelectionArtifactResolution(
                        ordinaryPaths: request.paths,
                        ordinarySliceInputs: request.sliceInputs,
                        artifacts: [],
                        invalidDiagnostics: [],
                        fence: nil
                    )
                }
                return await MCPManageSelectionArtifactResolver(
                    store: promptVM.workspaceFileContextStore,
                    registry: gitArtifactAdvertisementRegistry
                ).resolve(request)
            },
            validateManageSelectionArtifactFence: { [weak self] fence in
                guard let self else { return false }
                return await validateManageSelectionArtifactFence(fence)
            },
            commitManageSelectionArtifactMutation: { [weak self] resolvedContext, metadata, expectedPhysicalSelection, requestedPhysicalSelection, lookupContext, fence in
                guard let self else {
                    return .unavailable(reason: "window deallocated during selection commit")
                }
                return await commitManageSelectionArtifactMutation(
                    route: routeResources,
                    resolvedContext: resolvedContext,
                    metadata: metadata,
                    expectedPhysicalSelection: expectedPhysicalSelection,
                    requestedPhysicalSelection: requestedPhysicalSelection,
                    lookupContext: lookupContext,
                    fence: fence
                )
            },
            persistResolvedTabContextSnapshot: { [weak self] resolvedContext, metadata, mutated in
                guard let self else { return nil }
                return await persistResolvedTabContextSnapshot(route: routeResources, resolvedContext, metadata: metadata, mutated: mutated)
            },
            selectCreatedFile: { [weak self] file, resolvedContext, metadata, lookupContext in
                guard let self else { return "The file was created, but its selection was not confirmed because the window closed." }
                return await selectCreatedFile(
                    route: routeResources,
                    file,
                    resolvedContext: resolvedContext,
                    metadata: metadata,
                    lookupContext: lookupContext
                )
            },
            makeSelectionHintError: { [weak self] paths, operation, lookupContext in
                guard let self else { return "Window deallocated while resolving selection inputs." }
                return await makeSelectionHintError(paths: paths, operation: operation, lookupContext: lookupContext)
            }
        )
    }

    @MainActor
    func makeWindowToolFileCapabilities(route routeResources: MCPHostRouteResources) -> MCPAppPhysicalCapabilityAdapters.Files {
        MCPAppPhysicalCapabilityAdapters.Files(
            performFileAction: { [weak self] action, path, content, newPath, ifExists, operationID in
                guard let self else { throw MCPError.internalError("Window deallocated while performing file action") }
                return try await performFileAction(route: routeResources, action: action, path: path, content: content, newPath: newPath, ifExists: ifExists, operationID: operationID)
            },
            buildCodeStructureDTO: { [weak self] files, request, includePathNotFoundIssue, requestedPaths, lookupContext in
                guard let self else { throw MCPError.internalError("Window deallocated while building code structure") }
                return try await buildCodeStructureDTO(
                    fromRecords: files,
                    request: request,
                    includePathNotFoundIssue: includePathNotFoundIssue,
                    requestedPaths: requestedPaths,
                    lookupContext: lookupContext
                )
            },
            resolveFilesForCodeStructure: { [weak self] paths, lookupRootScope, maximumSeedCount in
                guard let self else { throw MCPError.internalError("Window deallocated while resolving code structure files") }
                return try await resolveFilesForCodeStructure(
                    paths: paths,
                    lookupRootScope: lookupRootScope,
                    maximumSeedCount: maximumSeedCount
                )
            },
            buildStoreBackedFileTreeResult: { [weak self] mode, maxDepth, startPath, lookupContext in
                guard let self else { throw MCPError.internalError("Window deallocated while building file tree") }
                return try await buildStoreBackedFileTreeResult(route: routeResources, mode: mode, maxDepth: maxDepth, startPath: startPath, lookupContext: lookupContext)
            },
            readSelectedAuthorizedGitArtifact: { [weak self] requestedPath, translatedLookupPath, startLine1Based, lineCount, metadata, lookupContext, worktreeScope in
                guard let self else { throw MCPError.internalError("Window deallocated while reading selected Git artifact") }
                return try await readSelectedAuthorizedGitArtifact(
                    route: routeResources,
                    requestedPath: requestedPath,
                    translatedLookupPath: translatedLookupPath,
                    startLine1Based: startLine1Based,
                    lineCount: lineCount,
                    metadata: metadata,
                    lookupContext: lookupContext,
                    worktreeScope: worktreeScope
                )
            },
            readFile: { [weak self] input, startLine1Based, lineCount, lookupContext, worktreeScope in
                guard let self else { throw MCPError.internalError("Window deallocated while reading file") }
                return try await readFile(
                    input: input,
                    startLine1Based: startLine1Based,
                    lineCount: lineCount,
                    lookupContext: lookupContext,
                    worktreeScope: worktreeScope
                )
            },
            enqueueReadFileAutoSelection: { [weak self] reply, requestedPath, absolutePhysicalPath, metadata, authority in
                guard let self else { throw MCPError.internalError("Window deallocated while enqueuing read_file auto-selection") }
                return try await enqueueReadFileAutoSelection(
                    route: routeResources,
                    reply: reply,
                    requestedPath: requestedPath,
                    absolutePhysicalPath: absolutePhysicalPath,
                    metadata: metadata,
                    authority: authority
                )
            },
            drainReadFileAutoSelection: { [weak self] metadata, requirement in
                guard let self else { throw MCPError.internalError("Window deallocated while draining read_file auto-selection") }
                return try await drainReadFileAutoSelection(route: routeResources, metadata: metadata, requirement: requirement)
            },
            enqueueFileSearchAutoSelection: { [weak self] mode, contextLines, reply, resolvedPhysicalPaths, metadata, authority in
                guard let self else { throw MCPError.internalError("Window deallocated while enqueuing file_search auto-selection") }
                return try await enqueueFileSearchAutoSelection(
                    route: routeResources,
                    mode: mode,
                    contextLines: contextLines,
                    reply: reply,
                    resolvedPhysicalPaths: resolvedPhysicalPaths,
                    metadata: metadata,
                    authority: authority
                )
            },
            workspaceContextMessage: { [weak self] operation, path in
                guard let self else { return "Window deallocated while resolving workspace context." }
                return await workspaceContextMessage(forOperation: operation, path: path)
            }
        )
    }

    @MainActor
    func makeWindowToolPromptCapabilities(route routeResources: MCPHostRouteResources) -> MCPAppPhysicalCapabilityAdapters.Prompt {
        MCPAppPhysicalCapabilityAdapters.Prompt(
            parseCopyPresetSelector: { [weak self] value in
                guard let self else { return nil }
                return parseCopyPresetSelector(from: value)
            },
            resolveCopyPreset: { [weak self] selector in
                guard let self else { return nil }
                return resolveCopyPreset(from: selector)
            },
            buildTabWorkspaceContext: { [weak self] context, include, display, copyPresetOverride, presentationActiveContext in
                guard let self else { throw MCPError.internalError("Window deallocated while building workspace context") }
                return try await buildTabWorkspaceContext(
                    context: context,
                    include: include,
                    display: display,
                    copyPresetOverride: copyPresetOverride,
                    presentationActiveContext: presentationActiveContext
                )
            },
            selectedFilesWithStats: { [weak self] resolvedContext in
                guard let self else { throw MCPError.internalError("Window deallocated while resolving selected files") }
                return await selectedFilesWithStats(resolvedContext: resolvedContext)
            },
            selectionCollectionsForCurrentTabContext: { [weak self] in
                guard let self else { throw MCPError.internalError("Window deallocated while resolving selection collections") }
                return try await selectionCollectionsForCurrentTabContext(route: routeResources)
            },
            buildCopyPresetContextDTO: { [weak self] active, effective in
                guard let self else {
                    return ToolResultDTOs.CopyPresetContextDTO(active: ToolResultDTOs.CopyPresetDescriptorDTO(id: active.id.uuidString, name: active.name, kind: active.builtInKind?.rawValue, isBuiltIn: active.isBuiltIn), effective: ToolResultDTOs.CopyPresetDescriptorDTO(id: effective.id.uuidString, name: effective.name, kind: effective.builtInKind?.rawValue, isBuiltIn: effective.isBuiltIn), isOverridden: active.id != effective.id)
                }
                return buildCopyPresetContextDTO(active: active, effective: effective)
            },
            buildCopyPresetsListDTO: { [weak self] in
                guard let self else { return [] }
                return buildCopyPresetsListDTO()
            },
            copyPresetDescriptorDTO: { [weak self] preset in
                guard let self else { return ToolResultDTOs.CopyPresetDescriptorDTO(id: preset.id.uuidString, name: preset.name, kind: preset.builtInKind?.rawValue, isBuiltIn: preset.isBuiltIn) }
                return toDescriptorDTO(preset)
            },
            buildExportSelectedFileInfos: { [weak self] resolvedContext, cfg, selectionOverride, display, lookupContextOverride in
                guard let self else { throw MCPError.internalError("Window deallocated while building export file info") }
                return try await buildExportSelectedFileInfos(
                    route: routeResources,
                    resolvedContext: resolvedContext,
                    cfg: cfg,
                    selectionOverride: selectionOverride,
                    display: display,
                    lookupContextOverride: lookupContextOverride
                )
            },
            buildTabClipboardContent: { [weak self] cfg, context, lookupContextOverride in
                guard let self else {
                    throw MCPError.internalError("Window deallocated while assembling prompt export content")
                }
                return try await buildTabClipboardContent(
                    cfg: cfg,
                    context: context,
                    lookupContextOverride: lookupContextOverride
                )
            },
            writePromptExportFile: { [weak self] path, content, lookupRootScope, mutationRootMappings in
                guard let self else { throw MCPError.internalError("Window deallocated while exporting prompt") }
                return try await writePromptExportFile(
                    path: path,
                    content: content,
                    lookupRootScope: lookupRootScope,
                    mutationRootMappings: mutationRootMappings
                )
            },
            latestTokenBreakdown: { [weak self] in
                guard let self else { return TokenCountingViewModel.TokenBreakdown(total: 0, files: 0, prompt: 0, meta: 0, fileTree: 0, git: 0, other: 0) }
                return latestTokenBreakdown()
            }
        )
    }

    @MainActor
    func domainReadFileToolDependencies() -> MCPFileToolProvider.Dependencies {
        (
            context: windowToolContextCapabilities,
            selection: windowToolSelectionCapabilities,
            files: windowToolFileCapabilities
        )
    }

    @MainActor
    private func makeDomainReadToolProvider(route routeResources: MCPHostRouteResources) -> MCPDomainReadToolProvider {
        // The existing history backend owns only its scanner/workspace-store authority. Retain
        // that capability directly, not the server or its prompt/workspace presentation graph.
        #if DEBUG
            let scannerFactory = historyScannerFactoryForTesting
        #else
            let scannerFactory: (@Sendable () -> any HistorySessionScanning)? = nil
        #endif
        let independentHistory = routeResources.identity.kind == .independent ? MCPHistoryToolProvider(
            workspaceLocations: routeResources.historyWorkspaceLocations, scannerFactory: scannerFactory
        ) : nil
        return MCPDomainReadToolProvider(
            resolveContext: { [weak self, independentHistory] toolName, requirement in
                if toolName == MCPWindowToolName.history, independentHistory != nil,
                   requirement == .workspaceIndependent
                {
                    _ = try MCPInvocationContextBridge.require(toolName: toolName, expectedWindowID: routeResources.identity.routeID)
                    return DomainReadInvocationContext(handle: nil, connectionID: nil)
                }
                guard let self else {
                    throw MCPError.internalError("Window deallocated while resolving \(toolName) context")
                }
                let invocationContext = try MCPInvocationContextBridge.require(toolName: toolName)
                #if DEBUG
                    if let hook = await debugBeforeDomainReadContextResolutionForTesting {
                        await hook(invocationContext)
                    }
                #endif
                return try await resolveDomainReadContext(
                    route: routeResources,
                    toolName: toolName,
                    requirement: requirement,
                    invocationContext: invocationContext
                )
            },
            refreshContext: { [domainRoutingCoordinator] handle in
                guard let domainRoutingCoordinator else { return handle }
                return try await domainRoutingCoordinator.refreshReadContext(handle)
            },
            releaseContext: { [weak self] context in
                await self?.releaseDomainReadAppExecutionContext(for: context)
            },
            resolveFailure: { toolName, arguments, error in
                guard let failure = error as? FileToolAuthorityFailure
                else { return nil }
                return try MCPFileToolProvider.authorityFailureValue(
                    toolName: toolName,
                    args: arguments,
                    failure: failure
                )
            },
            backend: MCPDomainReadToolBackend { [weak self, independentHistory] toolName, context, args, sideEffects in
                if toolName == MCPWindowToolName.history, let independentHistory {
                    return try await independentHistory.executeDomainRead(context: context, args: args)
                }
                guard let self else {
                    throw MCPError.internalError("Window deallocated while executing \(toolName)")
                }
                // Capture before the app-context/MainActor lookup. Read-context IDs and host
                // invocation IDs are distinct; retain both rather than substituting one for the other.
                let invocationContext = try MCPInvocationContextBridge.require(toolName: toolName)
                let appContext = await domainReadAppExecutionContext(for: context)
                let executionServer: MCPServerViewModel
                if let appContext {
                    guard let targetServer = await MainActor.run(body: {
                        WindowStatesManager.shared.window(withID: appContext.targetWindowID)?.mcpServer
                    }) else {
                        throw MCPError.internalError("Domain read target window changed before execution")
                    }
                    executionServer = targetServer
                } else {
                    executionServer = self
                }
                switch toolName {
                case "get_code_structure", "get_file_tree", "read_file", "file_search":
                    return try await executionServer.fileToolProvider.executeDomainRead(
                        toolName: toolName,
                        context: context,
                        appContext: appContext,
                        args: args,
                        sideEffects: sideEffects
                    )
                case "workspace_context", "prompt":
                    return try await executionServer.promptContextToolProvider.executeDomainRead(
                        toolName: toolName,
                        context: context,
                        appContext: appContext,
                        args: args
                    )
                case "oracle_chat_log":
                    let oracleExecutionServer: MCPServerViewModel
                    if let targetWindowID = invocationContext.dispatchAuthorization?
                        .windowIdentity?.windowID
                    {
                        guard let targetServer = await MainActor.run(body: {
                            WindowStatesManager.shared.window(withID: targetWindowID)?.mcpServer
                        }) else {
                            throw MCPError.internalError("Oracle log target window changed before execution")
                        }
                        oracleExecutionServer = targetServer
                    } else {
                        oracleExecutionServer = self
                    }
                    return try await oracleExecutionServer.oracleToolProvider.executeDomainOracleChatLog(
                        context: context,
                        args: args
                    )
                case "history":
                    return try await historyToolProvider.executeDomainRead(
                        context: context,
                        args: args
                    )
                case "git":
                    return try await executionServer.gitToolProvider.executeDomainRead(
                        context: context,
                        appContext: appContext,
                        args: args,
                        sideEffects: sideEffects
                    )
                default:
                    throw MCPError.internalError("Unsupported domain read tool: \(toolName)")
                }
            },
            sideEffects: domainReadSideEffectCoordinator
        )
    }

    /// The physical route and executable hosts use the same complete catalog factory.
    /// Capabilities capture the supplied route; the physical window only supplies their operations.
    @MainActor
    func makeToolCatalog(route routeResources: MCPHostRouteResources, fileReads: MCPFileReadResources? = nil) -> MCPAppToolCatalogRegistration {
        precondition(fileReads == nil || routeResources.identity.kind == .independent)
        let runtime = makeWindowToolRuntime(route: routeResources, independentFileReads: fileReads?.boundToolNames ?? [])
        let context = makeWindowToolContextCapabilities(route: routeResources)
        let selection = makeWindowToolSelectionCapabilities(route: routeResources)
        let files = makeWindowToolFileCapabilities(route: routeResources)
        let execution = makeWindowToolExecutionCapabilities(route: routeResources)
        let sharedBindings = makeDomainReadToolProvider(route: routeResources).bindings.map { binding in
            fileReads?.binding(named: binding.definition.name, route: routeResources) ?? binding
        }
        return MCPAppToolCatalogRegistration(
            windowID: routeResources.identity.routeID,
            routeToolSupport: routeResources.identity.kind == .independent
                ? .restricted(supportedToolNames: (fileReads?.boundToolNames ?? []).union([MCPWindowToolName.history])) : .unrestricted,
            runtime: runtime,
            context: context,
            selection: selection,
            files: files,
            execution: execution,
            fileProvider: MCPFileToolProvider(runtime: runtime, context: context, selection: selection, files: files),
            oracleProvider: MCPOracleToolProvider(runtime: runtime, execution: execution),
            contextBuilderProvider: MCPContextBuilderToolProvider(runtime: runtime, execute: MCPPhysicalContextBuilderToolService.handler((execution, context, files))),
            sharedBindings: sharedBindings,
            resolveSpawnParentSessionID: { [weak self] metadata, targetWindow in
                guard let self else { return nil }
                return await resolveSpawnParentSessionID(route: routeResources, metadata: metadata, targetWindow: targetWindow)
            },
            resolveObserverEndpoint: { [weak self] metadata, targetWindow in
                guard let self else { return nil }
                return await resolveAgentSessionLinkObserverEndpoint(route: routeResources, metadata: metadata, targetWindow: targetWindow)
            },
            runRouting: makeRunRouting(route: routeResources)
        )
    }

    @MainActor
    func readFileAutoSelectionCoordinator(route routeResources: MCPHostRouteResources) -> MCPReadFileAutoSelectionCoordinator {
        if let coordinator = routeResources.readFileAutoSelectionCoordinator { return coordinator }
        let coordinator = MCPReadFileAutoSelectionCoordinator(
            isContextCurrent: { [weak self, weak routeResources] key in
                guard let self, let routeResources else { return false }
                return isReadFileAutoSelectionContextCurrent(route: routeResources, key)
            },
            applyCanonical: { [weak self, weak routeResources] key, batch in
                guard let self, let routeResources else { return .unchanged }
                return await applyReadFileAutoSelectionBatch(route: routeResources, batch, for: key)
            },
            applyMirror: { [weak self] key in
                guard let self else { return .invalidated }
                return await applyReadFileAutoSelectionMirror(for: key)
            }
        )
        routeResources.readFileAutoSelectionCoordinator = coordinator
        return coordinator
    }

    @MainActor
    private func applyReadFileAutoSelectionMirror(
        for key: MCPReadFileAutoSelectionCoordinator.TabMirrorKey
    ) async -> WorkspaceSelectionCoordinator.SelectionMirrorOutcome {
        #if DEBUG
            await readFileAutoSelectionMirrorGateForTesting?()
        #endif
        if let workspaceID = key.workspaceID,
           let sessionID = workspaceManager?.activeAgentSessionID(
               forTabID: key.tabID,
               inWorkspaceID: workspaceID
           ),
           agentWorktreeBindingStateProvider?(sessionID, key.tabID).bindings?.isEmpty == false
        {
            // Worktree-only paths cannot be represented by the logical base file tree. Refresh
            // only the header presentation from canonical storage; do not route through file UI.
            if let selection = workspaceManager?.composeTab(
                for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: key.tabID)
            )?.selection {
                workspaceManager?.updateComposeTabSelectionPresentation(selection, forTabID: key.tabID)
            }
            return .converged
        }
        guard let workspaceManager, let workspaceID = key.workspaceID else { return .invalidated }
        return await workspaceManager.applyStoredSelectionMirror(
            for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: key.tabID)
        )
    }

    @MainActor
    var runRouteBindings: MCPRunRouteBindings {
        routeResources.runRouteBindings
    }

    var domainWindowDescriptor: DomainWindowDescriptor? {
        get { routeResources.descriptor }
        set { routeResources.descriptor = newValue }
    }

    var domainRoutingWindowIsClosing: Bool {
        routeResources.isClosing
    }

    var isMultiWindowModeEffectivelyActive: Bool {
        WindowStatesManager.shared.isMultiWindowModeEffectivelyActive
    }

    @MainActor
    func refreshDashboardCloseSafetyProjection() {
        dashboardLiveWindowConnections = 0
        dashboardLiveUnboundConnections = 0
        dashboardWindowExecutionCount = 0
        var newest: ConnectionDashboardActiveToolScope?
        for connection in dashboard?.connections ?? [] {
            if connection.state == .ready || connection.state == .waiting {
                if connection.windowID == windowID { dashboardLiveWindowConnections += 1 }
                if connection.windowID == nil { dashboardLiveUnboundConnections += 1 }
            }
            for scope in connection.activeToolScopes where scope.windowID == windowID {
                dashboardWindowExecutionCount += 1
                if newest.map({ scope.sequence > $0.sequence }) ?? true { newest = scope }
            }
        }
        dashboardWindowToolName = newest?.toolName
    }
}
