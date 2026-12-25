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
    // -----------------------------------------------------------------

    // MARK: Window tool catalog access

    /// -----------------------------------------------------------------
    var windowMCPTools: [Tool] {
        get async {
            // Remote Context Builder can request these tools before the window enables MCP.
            await MCPCanonicalToolSchemaCache.prepareForUse()
            return await windowToolCatalogService.tools
        }
    }

    @MainActor
    var windowMCPToolCatalogService: MCPAppToolCatalogRegistration {
        windowToolCatalogService
    }

    func rebindOracleChatSessionIfNeeded(
        route routeResources: MCPHostRouteResources,
        metadata: RequestMetadata,
        chatIDString: String
    ) throws {
        guard let connectionID = metadata.connectionID,
              let windowID = metadata.windowID,
              let session = oracleVM.resolveSession(id: chatIDString),
              let sessionTabID = session.composeTabID,
              let sessionWorkspaceID = session.workspaceID
        else {
            return
        }
        try rebindToTabIfNeeded(
            route: routeResources,
            connectionID: connectionID,
            clientName: metadata.clientName,
            windowID: windowID,
            targetTabID: sessionTabID,
            targetWorkspaceID: sessionWorkspaceID
        )
    }

    /// Resolve the tab ID for agent mode MCP tool calls.
    /// Uses explicit _tabID arg, then MCP tab context binding, then falls back to active compose tab.
    func resolveTabIDForAgentMode(
        route routeResources: MCPHostRouteResources,
        args: [String: Value],
        connectionID: UUID?
    ) async throws -> UUID {
        // Oracle tools use this only to anchor context packaging to a compose tab;
        // they do not mutate or start the tab's Agent session identity.
        let explicitRaw = rawExplicitTabID(args: args)
        let workspaceTabIDs = Set(workspaceManager?.activeWorkspace?.composeTabs.map(\.id) ?? [])
        let availableTabIDs = workspaceTabIDs.isEmpty
            ? Set(promptVM.currentComposeTabs.map(\.id))
            : workspaceTabIDs
        if let explicitUUID = try Self.resolveExplicitTabIDForAgentMode(
            rawTabID: explicitRaw,
            availableTabIDs: availableTabIDs
        ) {
            return explicitUUID
        }

        let resolvedConnectionID: UUID? = if let connectionID {
            connectionID
        } else {
            await service.currentRequestConnectionID()
        }
        if let resolvedConnectionID,
           let boundTab = boundTabID(route: routeResources, forConnection: resolvedConnectionID),
           composeTabExists(boundTab)
        {
            return boundTab
        }

        if let activeTab = promptVM.activeComposeTabID,
           composeTabExists(activeTab)
        {
            return activeTab
        }

        if let newTab = await promptVM.ensureActiveComposeTab(
            nil,
            creationStrategy: .blank,
            name: nil
        ) {
            return newTab.id
        }

        throw MCPError.invalidParams("No active compose tab available; open or create a tab first.")
    }

    func resolveAgentSessionLifecycleMutationTarget(
        route routeResources: MCPHostRouteResources,
        args: [String: Value],
        connectionID: UUID?,
        intent: AgentSessionLifecycleAuthority.Intent
    ) async throws -> AgentSessionLifecycleAuthority.MutationTarget {
        // 1) Explicit _tabID override (hidden param), validated against real tabs.
        let explicitRaw = rawExplicitTabID(args: args)
        let workspaceTabIDs = Set(workspaceManager?.activeWorkspace?.composeTabs.map(\.id) ?? [])
        let availableTabIDs = workspaceTabIDs.isEmpty
            ? Set(promptVM.currentComposeTabs.map(\.id))
            : workspaceTabIDs
        if let explicitUUID = try Self.resolveExplicitTabIDForAgentMode(
            rawTabID: explicitRaw,
            availableTabIDs: availableTabIDs
        ) {
            let expectedSessionID = if intent == .setStatus {
                workspaceManager?.activeWorkspace?.composeTabs.first(where: { $0.id == explicitUUID })?.activeAgentSessionID
            } else {
                workspaceManager?.composeTab(with: explicitUUID)?.activeAgentSessionID
            }
            return try requireTargetWindow().agentModeViewModel
                .resolveAgentSessionLifecycleMutationTarget(
                    tabID: explicitUUID,
                    expectedSessionID: expectedSessionID,
                    intent: intent
                )
        }

        // 2) Try to get tab from MCP connection context (bound tab)
        let resolvedConnectionID: UUID? = if let connectionID {
            connectionID
        } else {
            await service.currentRequestConnectionID()
        }
        let requiresBoundAgentSessionContext = switch intent {
        case .setStatus, .shareThoughts, .waitForInstruction, .askUser:
            true
        case .createOrContinue, .applyProjection, .providerStart:
            false
        }
        if requiresBoundAgentSessionContext,
           let resolvedConnectionID
        {
            guard let boundContext = routeResources.runRouteBindings.tabContextByConnectionID[resolvedConnectionID],
                  boundContext.windowID == windowID
            else {
                throw MCPError.invalidParams(
                    "The Agent session connection no longer has its bound tab; the operation was not retargeted. Bind the current context again."
                )
            }
            guard composeTabExists(boundContext.tabID) else {
                throw MCPError.invalidParams(
                    "The Agent session's bound tab no longer exists; the operation was not retargeted. Bind the current context again."
                )
            }
            let target = try requireTargetWindow().agentModeViewModel
                .resolveAgentSessionLifecycleMutationTarget(
                    tabID: boundContext.tabID,
                    expectedSessionID: boundContext.activeAgentSessionID,
                    intent: intent
                )
            if intent == .setStatus {
                guard let workspaceID = boundContext.workspaceID, target.workspaceID == workspaceID,
                      target.identity?.sessionID == boundContext.activeAgentSessionID
                else { throw MCPError.invalidParams("The bound session changed before its title could be updated.") }
            }
            return target
        }
        if let resolvedConnectionID,
           let boundContext = routeResources.runRouteBindings.tabContextByConnectionID[resolvedConnectionID],
           boundContext.windowID == windowID
        {
            guard composeTabExists(boundContext.tabID) else {
                throw MCPError.invalidParams(
                    "The Agent session's bound tab no longer exists; the operation was not retargeted. Bind the current context again."
                )
            }
            return try requireTargetWindow().agentModeViewModel
                .resolveAgentSessionLifecycleMutationTarget(
                    tabID: boundContext.tabID,
                    expectedSessionID: boundContext.activeAgentSessionID,
                    intent: intent
                )
        }

        // 3) Fallback to active compose tab in the window
        if let activeTab = promptVM.activeComposeTabID,
           composeTabExists(activeTab)
        {
            return try requireTargetWindow().agentModeViewModel
                .resolveAgentSessionLifecycleMutationTarget(
                    tabID: activeTab,
                    expectedSessionID: nil,
                    intent: intent
                )
        }

        // 4) Create a blank tab as a last resort
        if let newTab = await promptVM.ensureActiveComposeTab(
            nil,
            creationStrategy: .blank,
            name: nil
        ) {
            return try requireTargetWindow().agentModeViewModel
                .resolveAgentSessionLifecycleMutationTarget(
                    tabID: newTab.id,
                    expectedSessionID: newTab.activeAgentSessionID,
                    intent: intent
                )
        }

        throw MCPError.invalidParams("No active compose tab available; open or create a tab first.")
    }

    /// Resolves an explicit `_tabID` from the args, returning nil when not provided.
    /// This does not fall back to the connection-bound or active tab. Run-starting
    /// operations therefore create a fresh session by default.
    func resolveRequestedTabIDForAgentControl(
        args: [String: Value]
    ) throws -> UUID? {
        let workspaceTabIDs = Set(workspaceManager?.activeWorkspace?.composeTabs.map(\.id) ?? [])
        let availableTabIDs = workspaceTabIDs.isEmpty
            ? Set(promptVM.currentComposeTabs.map(\.id))
            : workspaceTabIDs
        return try Self.resolveExplicitTabIDForAgentMode(
            rawTabID: rawExplicitTabID(args: args),
            availableTabIDs: availableTabIDs
        )
    }

    func bindCurrentRequestToTabIfPossible(
        route routeResources: MCPHostRouteResources,
        tabID: UUID,
        metadata: RequestMetadata,
        startExpiry: AgentRunStartExpiry? = nil
    ) async throws {
        guard let connectionID = metadata.connectionID,
              let workspaceID = workspaceManager?.activeWorkspace?.id
        else {
            return
        }
        let preserve = await shouldPreserveAgentRunSourceBinding(route: routeResources, connectionID: connectionID, metadata: metadata)
        if startExpiry?.hasExpired == true {
            return
        }
        if preserve {
            mcpServerViewModelDebugLog("bindCurrentRequestToTabIfPossible preserved agent-run source binding connectionID=\(connectionID) targetTab=\(tabID)")
            return
        }
        try bindTabForConnection(
            route: routeResources,
            connectionID: connectionID,
            clientName: metadata.clientName,
            tabID: tabID,
            workspaceID: workspaceID,
            windowID: windowID
        )
    }

    private func shouldPreserveAgentRunSourceBinding(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        metadata: RequestMetadata
    ) async -> Bool {
        #if DEBUG
            if let hook = test_shouldPreserveAgentRunSourceBinding {
                return await hook(connectionID, metadata)
            }
        #endif
        guard await ServerNetworkManager.shared.runPurpose(for: connectionID) == .agentModeRun else {
            return false
        }
        if (try? resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: "agent_run_source_binding"
        )) != nil {
            return true
        }
        return false
    }

    func requireTargetWindow() throws -> WindowState {
        guard let targetWindow = WindowStatesManager.shared.window(withID: windowID) else {
            throw MCPError.invalidParams("No valid target window found")
        }
        return targetWindow
    }

    func rawExplicitTabID(args: [String: Value]) -> String? {
        guard let rawValue = args["_tabID"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.isEmpty
        else {
            return nil
        }
        return rawValue
    }

    private func rawExplicitContextID(args: [String: Value]) -> String? {
        guard let rawValue = args["context_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.isEmpty
        else {
            return nil
        }
        return rawValue
    }

    private func parseExplicitTabID(args: [String: Value]) -> UUID? {
        guard let rawValue = rawExplicitTabID(args: args) else {
            return nil
        }
        return UUID(uuidString: rawValue)
    }

    private func parseExplicitContextID(args: [String: Value]) -> UUID? {
        guard let rawValue = rawExplicitContextID(args: args) else {
            return nil
        }
        return UUID(uuidString: rawValue)
    }

    private func explicitContextBuilderHint(args: [String: Value], targetWindow: WindowState) throws -> TabContextHint? {
        let rawTabID = rawExplicitTabID(args: args)
        let rawContextID = rawExplicitContextID(args: args)
        let tabID = parseExplicitTabID(args: args)
        let contextID = parseExplicitContextID(args: args)

        if let rawTabID, tabID == nil {
            throw MCPError.invalidParams("Invalid _tabID '\(rawTabID)'. Expected a UUID. Prefer context_id from bind_context op=list for tab-context routing.")
        }
        if let rawContextID, contextID == nil {
            throw MCPError.invalidParams("Invalid context_id '\(rawContextID)'. Expected a UUID from bind_context op=list.")
        }
        if let tabID, let contextID, tabID != contextID {
            throw MCPError.invalidParams("Conflicting context_builder tab hints: context_id '\(contextID.uuidString)' does not match legacy _tabID '\(tabID.uuidString)'. Pass only one, or make them match.")
        }

        guard let resolvedTabID = contextID ?? tabID else {
            return nil
        }
        return TabContextHint(tabID: resolvedTabID, workspaceID: nil, windowID: targetWindow.windowID)
    }

    private func composeTabExists(_ tabID: UUID, in targetWindow: WindowState) -> Bool {
        targetWindow.workspaceManager.composeTab(with: tabID) != nil
    }

    private func composeTabExists(_ tabID: UUID) -> Bool {
        workspaceManager?.composeTab(with: tabID) != nil
    }

    private func existingTabContextBindingAcrossWindows(for connectionID: UUID) -> ConnectionBindingSnapshot? {
        let snapshots = WindowStatesManager.shared.allWindows.map {
            $0.mcpServer.connectionBindingSnapshot(route: $0.mcpServer.routeResources, forConnection: connectionID)
        }
        if let explicit = snapshots.first(where: { $0.bindingKind == .tabContext && $0.explicitlyBound && $0.runID == nil }) {
            return explicit
        }
        if let runScoped = snapshots.first(where: { $0.bindingKind == .tabContext && $0.runID != nil }) {
            return runScoped
        }
        return snapshots.first(where: { $0.bindingKind == .tabContext })
    }

    func resolveContextBuilderTab(
        route routeResources: MCPHostRouteResources,
        args: [String: Value],
        targetWindow: WindowState,
        connectionID: UUID?
    ) async throws -> (
        identity: WorkspaceSelectionIdentity,
        nestedTabContext: TabContextSnapshot,
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?,
        bindCaller: Bool,
        lookupContext: WorkspaceLookupContext,
        workspaceContext: ContextBuilderWorkspaceContext?,
        reviewGitContext: FrozenPromptGitReviewContext
    ) {
        let purpose: MCPRunPurpose = if let connectionID {
            await ServerNetworkManager.shared.runPurpose(for: connectionID)
        } else {
            .unknown
        }

        let explicitHint = try explicitContextBuilderHint(args: args, targetWindow: targetWindow)
        let existingBinding = connectionID.flatMap { existingTabContextBindingAcrossWindows(for: $0) }
        if let existingBinding,
           existingBinding.windowID != targetWindow.windowID
        {
            throw MCPError.invalidParams("context_builder is already bound to tab context \(existingBinding.tabID?.uuidString ?? "unknown") in window \(existingBinding.windowID.map(String.init) ?? "unknown"). Clear or intentionally rebind the connection before targeting a different window.")
        }
        if let existingBinding,
           let explicitHint,
           existingBinding.tabID != explicitHint.tabID
        {
            throw MCPError.invalidParams("Explicit tab context hint for context_builder targets tab \(explicitHint.tabID), but this connection is already bound to tab \(existingBinding.tabID?.uuidString ?? "unknown"). Clear or intentionally rebind the connection before targeting a different tab context.")
        }
        if purpose == .agentModeRun, explicitHint != nil {
            throw MCPError.invalidParams("Agent Mode context_builder cannot replace the invoking run-scoped tab context with an explicit context_id. Retry without an explicit context override.")
        }

        let clientName: String? = if let connectionID {
            await ServerNetworkManager.shared.clientIdentifier(forConnection: connectionID)
        } else {
            await service.currentRequestClientName()
        }

        do {
            let resolution = try targetWindow.mcpServer.resolveTabContext(
                route: targetWindow.mcpServer.routeResources,
                connectionID: connectionID,
                clientName: clientName,
                providedWindowID: targetWindow.windowID,
                explicitHint: explicitHint,
                toolName: MCPWindowToolName.contextBuilder,
                runPurpose: purpose
            )
            guard case let .tabContextSnapshot(resolvedContext, source) = resolution else {
                throw MCPError.invalidParams("context_builder requires a tab context snapshot.")
            }
            let context = await targetWindow.mcpServer.stabilizedVirtualContext(
                for: resolvedContext
            )
            guard composeTabExists(context.tabID, in: targetWindow) else {
                throw MCPError.invalidParams("Tab context '\(context.tabID.uuidString)' is not available in window \(targetWindow.windowID).")
            }
            let shouldBindCaller = source == .explicitHint && purpose != .agentModeRun && connectionID != nil
            let workspaceContext: ContextBuilderWorkspaceContext?
            if purpose == .agentModeRun {
                guard let workspaceID = context.workspaceID,
                      let workspace = targetWindow.workspaceManager.workspaces.first(where: { $0.id == workspaceID })
                else {
                    throw MCPError.invalidParams(ContextBuilderWorkspaceContextError.readiness(
                        WorkspaceRootReadinessFailure(reason: .workspaceUnavailable, expectedCount: 0, loadedCount: 0, missingCount: 0)
                    ).localizedDescription)
                }
                do {
                    workspaceContext = try await ContextBuilderWorkspaceContext.resolve(
                        from: context,
                        workspaceRepoPaths: workspace.repoPaths,
                        workspaceDirectoryPath: targetWindow.workspaceManager.workspaceDirectory(for: workspace).path,
                        workspaceManager: targetWindow.workspaceManager
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw MCPError.invalidParams(error.localizedDescription)
                }
            } else {
                workspaceContext = nil
            }

            let lookupContext: WorkspaceLookupContext
            if let workspaceContext {
                lookupContext = workspaceContext.lookupContext
            } else if let workspaceID = context.workspaceID,
                      workspaceID != targetWindow.workspaceManager.activeWorkspaceID
            {
                guard let workspace = targetWindow.workspaceManager.workspaces.first(where: { $0.id == workspaceID }) else {
                    throw MCPError.invalidParams("The inactive Context Builder workspace is no longer available.")
                }
                let canonicalPaths = Set(StandardizedPath.canonicalWorkspaceRootPaths(
                    workspace.isSystemWorkspace ? [] : workspace.repoPaths
                ))
                let loadedPaths = await Set(
                    targetWindow.promptManager.workspaceFileContextStore.rootRefs(scope: .allLoaded)
                        .compactMap { StandardizedPath.canonicalWorkspaceRootPath($0.fullPath) }
                )
                guard !canonicalPaths.isEmpty, canonicalPaths.isSubset(of: loadedPaths) else {
                    throw MCPError.invalidParams(
                        "The resolved Context Builder workspace projection is unavailable. Reload the target workspace before retrying."
                    )
                }
                lookupContext = WorkspaceLookupContext(
                    rootScope: .sessionBoundWorkspace(
                        canonicalRootPaths: canonicalPaths,
                        physicalRootPaths: []
                    ),
                    bindingProjection: nil
                )
            } else {
                lookupContext = try await targetWindow.mcpServer.resolveFileToolLookupContext(
                    route: targetWindow.mcpServer.routeResources,
                    tabID: context.tabID,
                    workspaceID: context.workspaceID
                )
            }
            let reviewGitContext = if let workspaceContext {
                workspaceContext.reviewGitContext
            } else {
                await targetWindow.promptManager.freezePromptGitReviewContext(
                    workspaceID: context.workspaceID,
                    tabID: context.tabID,
                    sessionID: context.activeAgentSessionID,
                    bindings: context.worktreeBindings,
                    base: "HEAD"
                )
            }
            let agentModeSessionID = purpose == .agentModeRun ? context.activeAgentSessionID : nil
            let agentModeRunID = purpose == .agentModeRun ? context.runID : nil
            guard let workspaceID = context.workspaceID else {
                throw MCPError.invalidParams("context_builder resolved a tab without workspace authority.")
            }
            var nestedTabContext = context
            nestedTabContext.frozenLookupContext = lookupContext
            return (
                WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: context.tabID),
                nestedTabContext,
                agentModeSessionID,
                agentModeRunID,
                shouldBindCaller,
                lookupContext,
                workspaceContext,
                reviewGitContext
            )
        } catch {
            if explicitHint != nil || existingBinding != nil || purpose == .agentModeRun {
                throw error
            }
        }

        // Context Builder fresh-tab fallback: non-Agent MCP calls with no explicit,
        // bound, or exact run-scoped invoking tab context get an isolated background tab.
        guard let createdTab = await targetWindow.promptManager.createBackgroundComposeTab(
            strategy: .blank,
            name: nil
        ) else {
            throw MCPError.internalError("Failed to create compose tab.")
        }
        let reviewGitContext = await targetWindow.promptManager.freezePromptGitReviewContext(
            workspaceID: targetWindow.workspaceManager.activeWorkspace?.id,
            tabID: createdTab.id,
            base: "HEAD"
        )
        guard let activeWorkspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace is available for a fresh Context Builder tab.")
        }
        var nestedTabContext = TabContextSnapshot(
            tabID: createdTab.id,
            windowID: targetWindow.windowID,
            workspaceID: activeWorkspace.id,
            promptText: createdTab.promptText,
            selection: createdTab.selection,
            selectedMetaPromptIDs: createdTab.selectedMetaPromptIDs,
            selectedContextBuilderPromptIDs: createdTab.contextBuilder.selectedContextBuilderPromptIDs,
            tabName: createdTab.name,
            runID: nil,
            activeAgentSessionID: createdTab.activeAgentSessionID,
            explicitlyBound: true
        )
        nestedTabContext.frozenLookupContext = .visibleWorkspace
        return (
            WorkspaceSelectionIdentity(workspaceID: activeWorkspace.id, tabID: createdTab.id),
            nestedTabContext,
            nil,
            nil,
            true,
            .visibleWorkspace,
            nil,
            reviewGitContext
        )
    }

    /// Runs an async operation with periodic heartbeat emissions to prevent agent timeouts.
    func withHeartbeat<T: Sendable>(
        connectionID: UUID?,
        tool: String,
        stage: String,
        message: String,
        interval: Duration = .seconds(30),
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await MCPToolHeartbeat.runProgress(
            connectionID: connectionID, tool: tool, stage: stage, message: message,
            invocation: service.captureInvocationContext(toolName: tool), interval: interval,
            operation: operation
        )
    }

    #if DEBUG
        func installStageProgressSinkForTesting(
            _ sink: MCPAppPhysicalCapabilityAdapters.SendStageProgress?
        ) {
            stageProgressSinkForTesting = sink
        }
    #endif

    /// Sends a stage progress notification for the current connection.
    func sendStageProgress(connectionID: UUID?, tool: String, stage: String, message: String) async {
        #if DEBUG
            await stageProgressSinkForTesting?(connectionID, tool, stage, message)
        #endif
        guard let connectionID else { return }
        await ServerNetworkManager.shared.sendProgress(
            for: connectionID,
            tool: tool,
            kind: .stage,
            stage: stage,
            message: message
        )
    }

    // ----------  Helper routines used by the above tool handlers ----------

    /// Implementation of chat_list tool - delegated to OracleViewModel
    @MainActor
    private func tool_chatList(args: [String: Value]) async throws -> [String: Value] {
        try await oracleVM.tool_chatList(args: args)
    }

    @MainActor
    func refreshSelectionMetrics() async {
        _ = promptVM.tokenCountingViewModel.latestPublishedTokenSnapshot(for: nil)
    }

    private func resolveSelectionPathsForChatSend(_ rawPaths: [String]) async -> (paths: [String], invalid: [String]) {
        let store = promptVM.workspaceFileContextStore
        var resolved: [String] = []
        var invalid: [String] = []
        var seen = Set<String>()

        for raw in rawPaths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let file = await store.lookupFiles(atPaths: [trimmed], profile: .mcpSelection, rootScope: .visibleWorkspace)[trimmed] {
                if seen.insert(file.standardizedFullPath).inserted { resolved.append(file.standardizedFullPath) }
                continue
            }
            let folderResolution = await store.expandFolderInputToFiles(trimmed, rootScope: .visibleWorkspace, profile: .mcpSelection)
            if folderResolution.handled {
                for file in folderResolution.files where seen.insert(file.standardizedFullPath).inserted {
                    resolved.append(file.standardizedFullPath)
                }
            } else {
                invalid.append(raw)
            }
        }

        return (resolved, invalid)
    }

    private func applyAutoSelectedFullFiles(route routeResources: MCPHostRouteResources, _ paths: [String]) async {
        let normalizedPaths = paths
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !normalizedPaths.isEmpty else { return }
        #if DEBUG || EDIT_FLOW_PERF
            let fullFlowTotal = EditFlowPerf.begin(EditFlowPerf.Stage.ReadFile.AutoSelect.fullFlowTotal)
            var fullFlowOutcome = "error"
            defer {
                EditFlowPerf.end(
                    EditFlowPerf.Stage.ReadFile.AutoSelect.fullFlowTotal,
                    fullFlowTotal,
                    EditFlowPerf.Dimensions(outcome: fullFlowOutcome)
                )
            }
        #endif

        do {
            let metadata = await EditFlowPerf.measure(EditFlowPerf.Stage.ReadFile.AutoSelect.fullRequestMetadata) {
                await captureRequestMetadata()
            }
            let lookupContext = await EditFlowPerf.measure(EditFlowPerf.Stage.ReadFile.AutoSelect.fullLookupContext) {
                await resolveFileToolLookupContext(route: routeResources, from: metadata)
            }
            let lookupRootScope = lookupContext.rootScope
            var resolvedContext = try EditFlowPerf.measure(EditFlowPerf.Stage.ReadFile.AutoSelect.fullSnapshotResolution) {
                try resolveTabContextSnapshot(
                    route: routeResources,
                    from: metadata,
                    toolName: "autoSelectReadFile"
                )
            }
            let ctx = resolvedContext.snapshot
            let addResult = await EditFlowPerf.measure(EditFlowPerf.Stage.ReadFile.AutoSelect.structuralAddTotal) {
                await addStoredSelectionPaths(
                    existing: ctx.selection,
                    paths: normalizedPaths,
                    rawPaths: normalizedPaths,
                    mode: "full",
                    lookupRootScope: lookupRootScope
                )
            }
            let sliceRemovalInputs = normalizedPaths.map {
                WorkspaceSelectionSliceInput(path: $0, ranges: [])
            }
            let clearedSelection: StoredSelection = await EditFlowPerf.measure(EditFlowPerf.Stage.ReadFile.AutoSelect.fullSliceClearing) {
                if sliceRemovalInputs.isEmpty {
                    addResult.selection
                } else {
                    await computeSelectionSlicesVirtual(
                        base: addResult.selection,
                        entries: sliceRemovalInputs,
                        mode: .remove,
                        lookupRootScope: lookupRootScope
                    ).selection
                }
            }
            let finalSelectionEquality = EditFlowPerf.begin(EditFlowPerf.Stage.ReadFile.AutoSelect.finalSelectionEquality)
            let shouldPersist = clearedSelection != ctx.selection
            EditFlowPerf.end(
                EditFlowPerf.Stage.ReadFile.AutoSelect.finalSelectionEquality,
                finalSelectionEquality,
                EditFlowPerf.Dimensions(outcome: shouldPersist ? "changed" : "unchanged")
            )
            guard shouldPersist else {
                #if DEBUG || EDIT_FLOW_PERF
                    EditFlowPerf.measure(
                        EditFlowPerf.Stage.ReadFile.AutoSelect.persistence,
                        EditFlowPerf.Dimensions(outcome: "skipped")
                    ) {}
                    fullFlowOutcome = "unchanged"
                #endif
                return
            }
            resolvedContext.snapshot.selection = clearedSelection
            let verification = await EditFlowPerf.measure(
                EditFlowPerf.Stage.ReadFile.AutoSelect.persistence,
                EditFlowPerf.Dimensions(outcome: "attempted")
            ) {
                await persistResolvedTabContextSnapshot(route: routeResources, resolvedContext, metadata: metadata, mutated: true)
            }
            _ = try MCPSelectionToolProvider.requireCanonicalSelection(
                verification,
                requested: clearedSelection,
                tabID: resolvedContext.snapshot.tabID,
                operation: "read_file auto-selection",
                recovery: "Retry the read or manage_selection for the same context_id before relying on the selection."
            )
            #if DEBUG || EDIT_FLOW_PERF
                fullFlowOutcome = "changed"
            #endif
        } catch {
            mcpServerViewModelDebugLog("Auto full-file selection skipped due to selection apply error: \(error.localizedDescription)")
        }
    }

    func enqueueReadFileAutoSelection(
        route routeResources: MCPHostRouteResources,
        reply: ToolResultDTOs.ReadFileReply,
        requestedPath: String,
        absolutePhysicalPath: String,
        metadata: RequestMetadata,
        authority: FrozenFileToolAuthority
    ) async throws -> Bool {
        #if DEBUG || EDIT_FLOW_PERF
            let autoSelectTotal = EditFlowPerf.begin(EditFlowPerf.Stage.ReadFile.AutoSelect.total)
            defer { EditFlowPerf.end(EditFlowPerf.Stage.ReadFile.AutoSelect.total, autoSelectTotal) }
        #endif
        let eligibilityResolution = EditFlowPerf.begin(EditFlowPerf.Stage.ReadFile.AutoSelect.eligibilityResolution)
        guard let connectionID = metadata.connectionID else {
            EditFlowPerf.end(
                EditFlowPerf.Stage.ReadFile.AutoSelect.eligibilityResolution,
                eligibilityResolution,
                EditFlowPerf.Dimensions(outcome: "missingConnection")
            )
            throw MCPError.invalidParams("read_file auto-selection requires an admitted MCP connection")
        }
        let purpose: MCPRunPurpose = if let capturedPurpose = metadata.runPurpose {
            capturedPurpose
        } else {
            await ServerNetworkManager.shared.runPurpose(for: connectionID)
        }
        let resolvedContext: ResolvedTabContextSnapshot
        do {
            resolvedContext = try resolveTabContextSnapshot(
                route: routeResources,
                from: metadata,
                toolName: "enqueueReadFileAutoSelection"
            )
        } catch {
            EditFlowPerf.end(
                EditFlowPerf.Stage.ReadFile.AutoSelect.eligibilityResolution,
                eligibilityResolution,
                EditFlowPerf.Dimensions(outcome: "invalidContext")
            )
            throw error
        }
        if resolvedContext.isRunlessOneShotHint {
            EditFlowPerf.end(
                EditFlowPerf.Stage.ReadFile.AutoSelect.eligibilityResolution,
                eligibilityResolution,
                EditFlowPerf.Dimensions(outcome: "oneShotHint")
            )
            return false
        }
        let hasVirtualContext = true
        let shouldApply = AutoSliceSelection.shouldApply(
            purpose: purpose,
            hasVirtualContext: hasVirtualContext
        ) || (purpose == .unknown && hasVirtualContext)
        EditFlowPerf.end(
            EditFlowPerf.Stage.ReadFile.AutoSelect.eligibilityResolution,
            eligibilityResolution,
            EditFlowPerf.Dimensions(outcome: shouldApply ? "eligible" : "ineligible")
        )
        guard shouldApply else { return false }

        let selectionProjection = EditFlowPerf.begin(EditFlowPerf.Stage.ReadFile.AutoSelect.selectionProjection)
        guard let selection = AutoSliceSelection.readFileSelection(from: reply, fallbackPath: requestedPath) else {
            EditFlowPerf.end(
                EditFlowPerf.Stage.ReadFile.AutoSelect.selectionProjection,
                selectionProjection,
                EditFlowPerf.Dimensions(outcome: "missing")
            )
            return false
        }
        let intent: MCPReadFileAutoSelectionCoordinator.Intent = switch selection {
        case .full:
            .full(
                paths: [absolutePhysicalPath],
                automaticCodemapDisposition: .disableAutomaticPreservingManual
            )
        case let .slice(entry):
            .slices(
                entries: [WorkspaceSelectionSliceInput(path: absolutePhysicalPath, ranges: entry.ranges)],
                automaticCodemapDisposition: .disableAutomaticPreservingManual
            )
        }
        EditFlowPerf.end(
            EditFlowPerf.Stage.ReadFile.AutoSelect.selectionProjection,
            selectionProjection,
            EditFlowPerf.Dimensions(outcome: {
                switch selection {
                case .full: "full"
                case .slice: "slice"
                }
            }())
        )
        let coverageIdentity = MCPReadFileAutoSelectionCoordinator.CoverageIdentity(
            intent: intent,
            resolvedPaths: [absolutePhysicalPath]
        )
        let currentResolvedContext = try resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: "enqueueReadFileAutoSelection"
        )
        let key = try readFileAutoSelectionContextKey(resolvedContext: currentResolvedContext, metadata: metadata)
        guard readFileAutoSelectionCoordinator(route: routeResources).enqueue(
            intent: intent,
            authority: authority,
            coverageIdentity: coverageIdentity,
            for: key
        ) else {
            throw FileToolAuthorityFailure.superseded
        }
        if purpose == .unknown {
            // Interactive CLI requests have no run policy and commonly disconnect after one call.
            // Make the successful read response their selection durability boundary while preserving
            // Agent Mode's asynchronous response path.
            _ = await readFileAutoSelectionCoordinator(route: routeResources).drain(.mirroredSelectionAndMetrics, for: key)
        }
        return true
    }

    @MainActor
    func drainReadFileAutoSelection(
        route routeResources: MCPHostRouteResources,
        metadata: RequestMetadata,
        requirement: MCPReadFileAutoSelectionCoordinator.DrainRequirement
    ) async throws -> MCPReadFileAutoSelectionCoordinator.DrainResult {
        let resolvedContext = try resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: "drainReadFileAutoSelection"
        )
        if resolvedContext.isRunlessOneShotHint { return .completed }
        let key = try readFileAutoSelectionContextKey(resolvedContext: resolvedContext, metadata: metadata)
        for predecessorKey in readFileAutoSelectionPredecessorContextKeys(
            route: routeResources,
            metadata: metadata,
            successorKey: key
        ) {
            let predecessorResult = await readFileAutoSelectionCoordinator(route: routeResources).drain(
                requirement,
                for: predecessorKey,
                onCanonicalWaiterRegistered: readFileAutoSelectionPredecessorDrainWaiterRegisteredHandlerForTesting
            )
            guard predecessorResult == .completed else { return predecessorResult }
        }
        return await readFileAutoSelectionCoordinator(route: routeResources).drain(requirement, for: key)
    }

    /// Runs one read-file auto-selection drain, which also covers eligible `file_search` selections,
    /// and throws unless its prerequisite completed.
    /// Callers keep their own drain requirement and skip conditions. Two cases keep cancellation
    /// classification (`CancellationError`): a task cancellation observed after the drain, whatever
    /// the drain returned, and a `.cancelled` drain result, which can also come from a replayed
    /// mirror settlement rather than this task. A deferred or invalidated prerequisite throws
    /// `MCPSelectionPrerequisiteError`. Nothing is rolled back.
    @MainActor
    static func requireReadFileAutoSelectionPrerequisite(
        _ drain: @MainActor () async throws -> MCPReadFileAutoSelectionCoordinator.DrainResult
    ) async throws {
        let prerequisite = try await drain()
        try Task.checkCancellation()
        switch prerequisite {
        case .completed:
            return
        case .cancelled:
            throw CancellationError()
        case .deferred:
            throw MCPSelectionPrerequisiteError.deferred
        case .invalidated:
            throw MCPSelectionPrerequisiteError.invalidated
        }
    }

    @MainActor
    private func readFileAutoSelectionPredecessorContextKeys(
        route routeResources: MCPHostRouteResources,
        metadata: RequestMetadata,
        successorKey: MCPReadFileAutoSelectionCoordinator.ContextKey
    ) -> [MCPReadFileAutoSelectionCoordinator.ContextKey] {
        guard let connectionID = metadata.connectionID,
              let lineage = routeResources.runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID[connectionID],
              lineage.successorKey == successorKey,
              case let .bound(successorConnectionID, successorRunID) = successorKey.route,
              successorConnectionID == connectionID,
              let successorRunID,
              routeResources.runRouteBindings.connectionIDByRunID[successorRunID] == connectionID,
              routeResources.runRouteBindings.connectionIDToRunID[connectionID] == successorRunID
        else { return [] }
        return lineage.predecessorKeys
    }

    @MainActor
    private var readFileAutoSelectionPredecessorDrainWaiterRegisteredHandlerForTesting: (() -> Void)? {
        #if DEBUG
            readFileAutoSelectionPredecessorDrainWaiterRegisteredHandlerStorageForTesting
        #else
            nil
        #endif
    }

    #if DEBUG
        @MainActor
        func setReadFileAutoSelectionPredecessorDrainWaiterRegisteredHandlerForTesting(
            _ handler: (() -> Void)?
        ) {
            readFileAutoSelectionPredecessorDrainWaiterRegisteredHandlerStorageForTesting = handler
        }

        @MainActor
        func setReadFileAutoSelectionCanonicalApplyGateForTesting(_ gate: (() async -> Void)?) {
            readFileAutoSelectionCoordinator(route: routeResources).setCanonicalApplyGateForTesting(gate)
        }

        func fileSearchAutoSelectionTraceForTesting() -> DebugFileSearchAutoSelectionTrace? {
            debugFileSearchAutoSelectionTrace
        }

        @MainActor
        func setReadFileAutoSelectionMirrorGateForTesting(_ gate: (() async -> Void)?) {
            readFileAutoSelectionMirrorGateForTesting = gate
        }

        @MainActor
        func setReadFileAutoSelectionPersistenceGateForTesting(_ gate: (() async -> Void)?) {
            readFileAutoSelectionPersistenceWillResolveHandlerForTesting = gate
        }

        @MainActor
        func setReadFileAutoSelectionFinalRevalidationHandlerForTesting(_ handler: (() async -> Void)?) {
            readFileAutoSelectionFinalRevalidationHandlerForTesting = handler
        }

        struct DebugReadFileAutoSelectionTarget: @unchecked Sendable {
            let connectionID: UUID
            let runID: UUID?
            let agentSessionID: UUID?
            let workspaceID: UUID?
            let tabID: UUID
            let route: String
            let bindingGeneration: UInt64
            let contextKey: MCPReadFileAutoSelectionCoordinator.ContextKey
        }

        @MainActor
        func debugResolveReadFileAutoSelectionTargets(
            targetConnectionID: UUID?,
            agentSessionID: UUID?,
            tabID: UUID?,
            expectedRunID: UUID?
        ) -> [DebugReadFileAutoSelectionTarget] {
            routeResources.runRouteBindings.tabContextByConnectionID.snapshot.compactMap { connectionID, context in
                guard context.windowID == windowID else { return nil }
                if let targetConnectionID, connectionID != targetConnectionID { return nil }
                if targetConnectionID == nil {
                    guard let agentSessionID, let tabID,
                          context.activeAgentSessionID == agentSessionID,
                          context.tabID == tabID
                    else { return nil }
                }
                if let expectedRunID, context.runID != expectedRunID { return nil }
                if let runID = context.runID,
                   routeResources.runRouteBindings.connectionIDByRunID[runID] != connectionID || routeResources.runRouteBindings.connectionIDToRunID[connectionID] != runID
                {
                    return nil
                }
                let key = MCPReadFileAutoSelectionCoordinator.ContextKey(
                    windowID: context.windowID,
                    workspaceID: context.workspaceID,
                    tabID: context.tabID,
                    route: .bound(connectionID: connectionID, runID: context.runID),
                    bindingGeneration: context.readFileAutoSelectionGeneration
                )
                guard isReadFileAutoSelectionContextCurrent(route: routeResources, key) else { return nil }
                return DebugReadFileAutoSelectionTarget(
                    connectionID: connectionID,
                    runID: context.runID,
                    agentSessionID: context.activeAgentSessionID,
                    workspaceID: context.workspaceID,
                    tabID: context.tabID,
                    route: key.route.diagnosticScope,
                    bindingGeneration: key.bindingGeneration,
                    contextKey: key
                )
            }.sorted { $0.connectionID.uuidString < $1.connectionID.uuidString }
        }

        @MainActor
        func debugReadFileAutoSelectionContextSnapshot(
            for target: DebugReadFileAutoSelectionTarget
        ) -> MCPReadFileAutoSelectionCoordinator.DebugContextSnapshot? {
            guard isReadFileAutoSelectionContextCurrent(route: routeResources, target.contextKey) else { return nil }
            return readFileAutoSelectionCoordinator(route: routeResources).debugContextSnapshot(for: target.contextKey)
        }

        @MainActor
        func debugApplyEditsRebaseProbeLookupContext(
            for target: DebugReadFileAutoSelectionTarget
        ) async -> WorkspaceLookupContext? {
            guard isReadFileAutoSelectionContextCurrent(route: routeResources, target.contextKey),
                  let context = readFileAutoSelectionContext(route: routeResources, for: target.contextKey),
                  context.activeAgentSessionID == target.agentSessionID
            else { return nil }
            return await resolveFileToolLookupContext(route: routeResources, from: RequestMetadata(
                connectionID: target.connectionID,
                clientName: nil,
                windowID: target.contextKey.windowID,
                runPurpose: .agentModeRun
            ))
        }

        @MainActor
        func debugBeginReadFileAutoSelectionProbe(
            probeID: UUID,
            forceAuthoritative: Bool,
            for target: DebugReadFileAutoSelectionTarget
        ) -> MCPReadFileAutoSelectionCoordinator.DebugContextSnapshot? {
            guard isReadFileAutoSelectionContextCurrent(route: routeResources, target.contextKey),
                  target.contextKey.workspaceID == target.workspaceID,
                  target.contextKey.tabID == target.tabID,
                  target.contextKey.bindingGeneration == target.bindingGeneration,
                  let context = readFileAutoSelectionContext(route: routeResources, for: target.contextKey),
                  context.activeAgentSessionID == target.agentSessionID,
                  let baseline = readFileAutoSelectionCoordinator(route: routeResources).debugContextSnapshot(for: target.contextKey)
            else { return nil }
            if forceAuthoritative {
                readFileAutoSelectionForcedAuthoritativeProbeIDsByContext[target.contextKey, default: []].insert(probeID)
                readFileAutoSelectionForcedAuthoritativeProbeInstallCount += 1
            }
            return baseline
        }

        @MainActor
        func debugInstallReadFileAutoSelectionForcedAuthoritativeProbe(
            probeID: UUID,
            for target: DebugReadFileAutoSelectionTarget
        ) -> Bool {
            debugBeginReadFileAutoSelectionProbe(
                probeID: probeID,
                forceAuthoritative: true,
                for: target
            ) != nil
        }

        @MainActor
        func debugReleaseReadFileAutoSelectionForcedAuthoritativeProbe(
            probeID: UUID,
            for target: DebugReadFileAutoSelectionTarget
        ) {
            guard var probeIDs = readFileAutoSelectionForcedAuthoritativeProbeIDsByContext[target.contextKey] else {
                return
            }
            probeIDs.remove(probeID)
            if probeIDs.isEmpty {
                readFileAutoSelectionForcedAuthoritativeProbeIDsByContext.removeValue(forKey: target.contextKey)
            } else {
                readFileAutoSelectionForcedAuthoritativeProbeIDsByContext[target.contextKey] = probeIDs
            }
        }

        @MainActor
        func debugReadFileAutoSelectionForcedAuthoritativeProbeCount(
            for target: DebugReadFileAutoSelectionTarget
        ) -> Int {
            readFileAutoSelectionForcedAuthoritativeProbeIDsByContext[target.contextKey]?.count ?? 0
        }

        @MainActor
        func debugReadFileAutoSelectionForcedAuthoritativeProbeInstallCount() -> Int {
            readFileAutoSelectionForcedAuthoritativeProbeInstallCount
        }

        @MainActor
        func debugReadFileAutoSelectionCoverageCertificate(
            for target: DebugReadFileAutoSelectionTarget
        ) -> ReadFileAutoSelectionCoverageCertificate? {
            readFileAutoSelectionCoverageCertificates[target.contextKey]
        }

        @MainActor
        func debugDrainReadFileAutoSelection(
            for target: DebugReadFileAutoSelectionTarget
        ) async -> MCPReadFileAutoSelectionCoordinator.DebugDrainResult? {
            guard isReadFileAutoSelectionContextCurrent(route: routeResources, target.contextKey) else { return nil }
            return await readFileAutoSelectionCoordinator(route: routeResources).debugDrainCanonical(for: target.contextKey)
        }

        @MainActor
        func readFileAutoSelectionDiagnosticsSnapshot() -> MCPReadFileAutoSelectionCoordinator.DebugSnapshot {
            readFileAutoSelectionCoordinator(route: routeResources).debugSnapshot()
        }
    #endif

    @MainActor
    func readFileAutoSelectionContextKey(
        resolvedContext: ResolvedTabContextSnapshot,
        metadata: RequestMetadata
    ) throws -> MCPReadFileAutoSelectionCoordinator.ContextKey {
        guard let connectionID = metadata.connectionID else {
            throw MCPError.invalidParams("Read-file auto-selection requires an authoritative MCP connection context")
        }
        let route = MCPReadFileAutoSelectionCoordinator.Route.bound(
            connectionID: connectionID,
            runID: resolvedContext.snapshot.runID
        )
        return MCPReadFileAutoSelectionCoordinator.ContextKey(
            windowID: resolvedContext.snapshot.windowID,
            workspaceID: resolvedContext.snapshot.workspaceID,
            tabID: resolvedContext.snapshot.tabID,
            route: route,
            bindingGeneration: resolvedContext.snapshot.readFileAutoSelectionGeneration,
            routeOwnerIdentity: resolvedContext.snapshot.routeOwnerIdentity
        )
    }

    @MainActor
    func isReadFileAutoSelectionContextCurrent(route routeResources: MCPHostRouteResources, _ key: MCPReadFileAutoSelectionCoordinator.ContextKey) -> Bool {
        guard case let .bound(connectionID, runID) = key.route,
              let context = routeResources.runRouteBindings.tabContextByConnectionID[connectionID]
        else { return false }
        return context.windowID == key.windowID
            && context.workspaceID == key.workspaceID
            && context.tabID == key.tabID
            && context.runID == runID
            && context.readFileAutoSelectionGeneration == key.bindingGeneration
            && context.routeOwnerIdentity == key.routeOwnerIdentity
    }

    @MainActor
    func evictReadFileAutoSelectionCoverageCertificate(
        for key: MCPReadFileAutoSelectionCoordinator.ContextKey
    ) {
        readFileAutoSelectionCoverageCertificates.removeValue(forKey: key)
    }

    @MainActor
    private func readFileAutoSelectionCoverageCertificateMiss(
        _ reason: ReadFileAutoSelectionCoverageCertificateMissReason,
        for key: MCPReadFileAutoSelectionCoordinator.ContextKey
    ) -> ReadFileAutoSelectionCoverageCertificateLookup {
        evictReadFileAutoSelectionCoverageCertificate(for: key)
        return .miss(reason)
    }

    @MainActor
    func lookupReadFileAutoSelectionCoverageCertificate(
        route routeResources: MCPHostRouteResources,
        batch: MCPReadFileAutoSelectionCoordinator.CanonicalBatch,
        for key: MCPReadFileAutoSelectionCoordinator.ContextKey
    ) async -> ReadFileAutoSelectionCoverageCertificateLookup {
        guard !Task.isCancelled else {
            return readFileAutoSelectionCoverageCertificateMiss(.cancelled, for: key)
        }
        guard let batchIdentity = batch.coverageIdentity else {
            return readFileAutoSelectionCoverageCertificateMiss(.uncertifiableBatch, for: key)
        }
        #if DEBUG
            if readFileAutoSelectionForcedAuthoritativeProbeIDsByContext[key]?.isEmpty == false {
                return readFileAutoSelectionCoverageCertificateMiss(.forcedAuthoritative, for: key)
            }
        #endif
        guard let certificate = readFileAutoSelectionCoverageCertificates[key] else {
            return .miss(.noCertificate)
        }
        guard certificate.batchIdentity == batchIdentity else {
            return readFileAutoSelectionCoverageCertificateMiss(.batchMismatch, for: key)
        }
        guard isReadFileAutoSelectionContextCurrent(route: routeResources, key),
              let context = readFileAutoSelectionContext(route: routeResources, for: key)
        else {
            return readFileAutoSelectionCoverageCertificateMiss(.staleContext, for: key)
        }
        guard context.activeAgentSessionID == certificate.agentSessionID else {
            return readFileAutoSelectionCoverageCertificateMiss(.sessionMismatch, for: key)
        }
        guard case let .hydrated(bindings) = context.worktreeBindingState,
              !bindings.isEmpty
        else {
            return readFileAutoSelectionCoverageCertificateMiss(.bindingStateUnavailable, for: key)
        }
        let bindingFingerprint = AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(bindings)
        guard bindingFingerprint == certificate.bindingFingerprint else {
            return readFileAutoSelectionCoverageCertificateMiss(.bindingFingerprintMismatch, for: key)
        }
        guard let workspaceID = key.workspaceID,
              workspaceManager?.selectionRevisionForMCP(workspaceID: workspaceID, tabID: key.tabID)
              == certificate.selectionRevision
        else {
            return readFileAutoSelectionCoverageCertificateMiss(.selectionRevisionMismatch, for: key)
        }
        do {
            try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(bindings)
        } catch {
            return readFileAutoSelectionCoverageCertificateMiss(.bindingUnavailable, for: key)
        }

        let catalog = await promptVM.workspaceFileContextStore.readFileAutoSelectionCatalogValidationSnapshot(
            rootScope: certificate.rootScope
        )
        guard !Task.isCancelled, isReadFileAutoSelectionContextCurrent(route: routeResources, key) else {
            return readFileAutoSelectionCoverageCertificateMiss(
                Task.isCancelled ? .cancelled : .staleContext,
                for: key
            )
        }
        guard catalog.rootScopeAvailability == .available else {
            return readFileAutoSelectionCoverageCertificateMiss(.rootUnavailable, for: key)
        }
        guard catalog.visibleCatalogGeneration == certificate.visibleCatalogGeneration else {
            return readFileAutoSelectionCoverageCertificateMiss(.visibleCatalogGenerationMismatch, for: key)
        }
        guard catalog.rootScopeCatalogGeneration == certificate.rootScopeCatalogGeneration else {
            return readFileAutoSelectionCoverageCertificateMiss(.rootScopeCatalogGenerationMismatch, for: key)
        }
        guard let finalContext = readFileAutoSelectionContext(route: routeResources, for: key),
              finalContext.activeAgentSessionID == certificate.agentSessionID,
              case let .hydrated(finalBindings) = finalContext.worktreeBindingState,
              !finalBindings.isEmpty,
              AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(finalBindings)
              == certificate.bindingFingerprint,
              workspaceManager?.selectionRevisionForMCP(workspaceID: workspaceID, tabID: key.tabID)
              == certificate.selectionRevision
        else {
            return readFileAutoSelectionCoverageCertificateMiss(.staleContext, for: key)
        }
        do {
            try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(finalBindings)
        } catch {
            return readFileAutoSelectionCoverageCertificateMiss(.bindingUnavailable, for: key)
        }
        return .hit
    }

    @MainActor
    @discardableResult
    func mintReadFileAutoSelectionCoverageCertificate(
        route routeResources: MCPHostRouteResources,
        batch: MCPReadFileAutoSelectionCoordinator.CanonicalBatch,
        authoritativeResult: ReadFileAutoSelectionAuthoritativeResult,
        authoritativeLookupContext: WorkspaceLookupContext,
        sliceRebaseFence: WorkspaceSliceRebaseFence,
        for key: MCPReadFileAutoSelectionCoordinator.ContextKey
    ) async -> Bool {
        guard !Task.isCancelled,
              isReadFileAutoSelectionContextCurrent(route: routeResources, key),
              authoritativeResult.coordinatorVerified,
              let batchIdentity = batch.coverageIdentity,
              let context = readFileAutoSelectionContext(route: routeResources, for: key),
              let agentSessionID = context.activeAgentSessionID,
              case let .hydrated(bindings) = context.worktreeBindingState,
              !bindings.isEmpty,
              let authoritativeProjection = authoritativeLookupContext.bindingProjection,
              authoritativeProjection.sessionID == agentSessionID,
              AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(
                  authoritativeProjection.boundRootsForMetadata.map(\.binding)
              ) == AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(bindings),
              batchIdentity.isCovered(
                  by: authoritativeLookupContext.physicalizeSelection(authoritativeResult.persistedSelection)
              ),
              workspaceManager?.fileManager.isSliceRebaseFenceCurrent(sliceRebaseFence) == true,
              let workspaceID = key.workspaceID
        else {
            evictReadFileAutoSelectionCoverageCertificate(for: key)
            return false
        }

        do {
            try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(bindings)
        } catch {
            evictReadFileAutoSelectionCoverageCertificate(for: key)
            return false
        }
        let bindingFingerprint = AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(bindings)
        #if DEBUG
            if let handler = readFileAutoSelectionFinalRevalidationHandlerForTesting {
                await handler()
            }
        #endif
        let catalog = await promptVM.workspaceFileContextStore.readFileAutoSelectionCatalogValidationSnapshot(
            rootScope: authoritativeLookupContext.rootScope
        )
        guard !Task.isCancelled,
              catalog.rootScopeAvailability == .available,
              isReadFileAutoSelectionContextCurrent(route: routeResources, key),
              let finalContext = readFileAutoSelectionContext(route: routeResources, for: key),
              finalContext.activeAgentSessionID == agentSessionID,
              case let .hydrated(finalBindings) = finalContext.worktreeBindingState,
              !finalBindings.isEmpty,
              AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(finalBindings) == bindingFingerprint,
              AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(
                  authoritativeProjection.boundRootsForMetadata.map(\.binding)
              ) == bindingFingerprint,
              let finalSelectionRevision = workspaceManager?.selectionRevisionForMCP(
                  workspaceID: workspaceID,
                  tabID: key.tabID
              ),
              let finalSelection = workspaceManager?.composeTab(
                  for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: key.tabID)
              )?.selection,
              finalSelectionRevision >= authoritativeResult.selectionRevision,
              MCPReadFileAutoSelectionCoordinator.authoritativeSelection(
                  authoritativeResult.persistedSelection,
                  isPreservedBy: finalSelection
              ),
              batchIdentity.isCovered(by: authoritativeLookupContext.physicalizeSelection(finalSelection)),
              workspaceManager?.fileManager.isSliceRebaseFenceCurrent(sliceRebaseFence) == true
        else {
            evictReadFileAutoSelectionCoverageCertificate(for: key)
            return false
        }
        do {
            try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(finalBindings)
        } catch {
            evictReadFileAutoSelectionCoverageCertificate(for: key)
            return false
        }

        readFileAutoSelectionCoverageCertificates[key] = ReadFileAutoSelectionCoverageCertificate(
            batchIdentity: batchIdentity,
            agentSessionID: agentSessionID,
            bindingFingerprint: bindingFingerprint,
            selectionRevision: finalSelectionRevision,
            rootScope: authoritativeLookupContext.rootScope,
            visibleCatalogGeneration: catalog.visibleCatalogGeneration,
            rootScopeCatalogGeneration: catalog.rootScopeCatalogGeneration
        )
        return true
    }

    @MainActor
    func authoritativeReadFileAutoSelectionResult(
        changed: Bool,
        key: MCPReadFileAutoSelectionCoordinator.ContextKey,
        missReason: ReadFileAutoSelectionCoverageCertificateMissReason
    ) -> MCPReadFileAutoSelectionCoordinator.CanonicalApplyResult {
        MCPReadFileAutoSelectionCoordinator.CanonicalApplyResult(
            mirrorKey: changed ? key.mirrorKey : nil,
            disposition: changed ? .changed : .semanticNoOp,
            coverageCertificateOutcome: .authoritativeFallback(missReason)
        )
    }

    @MainActor
    func readFileAutoSelectionCandidate(
        route routeResources: MCPHostRouteResources,
        batch: MCPReadFileAutoSelectionCoordinator.CanonicalBatch,
        base: StoredSelection,
        lookupRootScope: WorkspaceLookupRootScope
    ) async -> StoredSelection {
        // The bound tab context is a routable working snapshot, not canonical selection authority.
        // Handoffs and delayed mirrors can leave it behind the stored compose-tab selection, so
        // every additive read/search batch must rebase on the latest canonical value.
        var selection = switch batch.automaticCodemapDisposition {
        case .preserve:
            base
        case .disableAutomaticPreservingManual:
            StoredSelection(
                selectedPaths: base.selectedPaths,
                manualCodemapPaths: base.manualCodemapPaths,
                slices: base.slices,
                codemapAutoEnabled: false
            )
        }

        if !batch.fullPaths.isEmpty {
            let addResult = await addStoredSelectionPaths(
                existing: selection,
                paths: batch.fullPaths,
                rawPaths: batch.fullPaths,
                mode: "full",
                lookupRootScope: lookupRootScope
            )
            selection = addResult.selection
            let removals = batch.fullPaths.map { WorkspaceSelectionSliceInput(path: $0, ranges: []) }
            selection = await computeSelectionSlicesVirtual(
                base: selection,
                entries: removals,
                mode: .remove,
                lookupRootScope: lookupRootScope
            ).selection
        }

        if !batch.sliceEntries.isEmpty {
            #if DEBUG || EDIT_FLOW_PERF
                let sliceFlowTotal = EditFlowPerf.begin(EditFlowPerf.Stage.ReadFile.AutoSelect.sliceFlowTotal)
                var sliceFlowOutcome = "unchanged"
                defer {
                    EditFlowPerf.end(
                        EditFlowPerf.Stage.ReadFile.AutoSelect.sliceFlowTotal,
                        sliceFlowTotal,
                        EditFlowPerf.Dimensions(outcome: sliceFlowOutcome)
                    )
                }
            #endif
            let existingFullPaths = await autoSelectedFullFilePaths(
                route: routeResources,
                selection: selection,
                lookupRootScope: lookupRootScope
            )
            let slices = batch.sliceEntries.compactMap { entry -> WorkspaceSelectionSliceInput? in
                let projected = AutoSliceSelection.preserveExistingFullFileSelection(
                    .slice(AutoSliceSelection.SliceEntry(path: entry.path, ranges: entry.ranges)),
                    existingFullPaths: existingFullPaths
                )
                guard case let .slice(sliceEntry) = projected else { return nil }
                return WorkspaceSelectionSliceInput(path: sliceEntry.path, ranges: sliceEntry.ranges)
            }
            if !slices.isEmpty {
                selection = await computeSelectionSlicesVirtual(
                    base: selection,
                    entries: slices,
                    mode: .add,
                    lookupRootScope: lookupRootScope
                ).selection
                #if DEBUG || EDIT_FLOW_PERF
                    sliceFlowOutcome = "attempted"
                #endif
            }
        }
        return selection
    }
}
