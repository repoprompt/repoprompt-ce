import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptMCPToolOutput
import RepoPromptSettingsCore

extension AgentManageMCPToolService {
    func executeCreateSession(args: [String: Value]) async throws -> Value {
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.create_session.")
        }
        let agentModeVM = targetWindow.agentModeViewModel
        let sourceTabID = await resolveSpawnSourceTabID(metadata)
        try agentModeVM.mcpValidateAgentRunSpawnAllowed(sourceTabID: sourceTabID)
        let spawnParentSessionID = await resolveSpawnParentSessionID(metadata, targetWindow)
        if sourceTabID != nil, spawnParentSessionID == nil {
            throw MCPError.invalidParams(
                "agent_manage.create_session was routed from an Agent Mode run, but its source Agent session is unavailable. Reconnect the agent MCP client or retry after the source session finishes loading."
            )
        }
        // create_session always creates a new session — default to the effective engineer role when model_id is omitted.
        // Validate selection before creating a target to avoid phantom sessions on bad model_id.
        let selection = try AgentMCPSelectionResolver.resolve(
            modelID: normalizedString(args["model_id"]),
            defaultTaskLabel: .engineer,
            availability: targetWindow.apiSettingsViewModel.agentModeAvailabilityContext,
            workspaceID: workspace.id
        )
        let resolved = resolvedModelAndEffort(agentRaw: selection.agentRaw, modelRaw: selection.modelRaw, args: args)
        // Scope-only: guardrails of every scope the creator belongs to, and auto-join stamping.
        let spawnAdmission = try DelegationSpawnAdmission.admitOrThrow(creatorSessionID: spawnParentSessionID)
        defer { DelegationSpawnAdmission.finish(spawnAdmission) }
        let target = try await agentModeVM.mcpResolveOrCreateSessionTarget(
            tabID: nil,
            sessionID: nil,
            createIfNeeded: true,
            sessionName: normalizedString(args["session_name"]),
            parentSessionID: spawnParentSessionID,
            inheritWorktreeBindings: false,
            expectedWorkspaceID: workspace.id
        )
        if target.origin == .createdNewTab, let createdSessionID = target.sessionID {
            await DelegationSpawnAdmission.stamp(
                spawnAdmission, newSessionID: createdSessionID, viewModel: agentModeVM,
                creationHandle: target.creationHandle
            )
        }
        // The new member is visible to the projector now; the reservation is not held any longer.
        DelegationSpawnAdmission.finish(spawnAdmission)
        do {
            #if DEBUG
                await testAfterTargetResolution?(target)
            #endif
            // Validate explicit model parameters inside the discard-on-failure scope. A throw
            // during parsing/acquisition/validation/cancellation must not leak the allocated
            // target; for the Cursor path the parameters are parsed after target allocation and
            // rejected before configuration is applied. The effective workspace is resolved
            // from the same source the composer uses (`effectiveWorkspacePath(for:)`), so a
            // worktree-bound session validates against its real OpenCode config. A genuine
            // resolution failure (worktree unavailable/mismatched) or cancellation propagates
            // rather than silently acquiring from the repo root; only an explicitly absent
            // binding falls back.
            let createParameterWorkspacePath: String?
            do {
                createParameterWorkspacePath = try agentModeVM.session(for: target.tabID, createIfNeeded: false)
                    .flatMap { try agentModeVM.effectiveWorkspacePath(for: $0) }
                    ?? workspace.repoPaths.first
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw MCPError.invalidParams(
                    "Failed to resolve the session workspace for model parameter validation: \(error.localizedDescription)"
                )
            }
            let explicitModelParameterSelections = try await AgentMCPModelParameterSupport.resolve(
                value: args["model_parameters"],
                agent: resolved.agent.flatMap { AgentProviderKind(rawValue: $0) },
                modelRaw: resolved.model,
                workspacePath: createParameterWorkspacePath,
                oneShot: openCodeOneShotObservationProvider,
                cursorParameterSet: ACPModelParameterResolver.cursorParameterSet
            )
            // A role-label create inherits the role's stored pin as a baseline, captured with
            // the role resolution above. Explicit request parameters override matching
            // identities; a compound
            // model_id inherits nothing, because the resolver hands back no baseline for one — which
            // is why the merge needs no role check here.
            let modelParameterSelections = AgentMCPModelParameterSupport.merged(
                inherited: selection.modelParameterSelections,
                explicit: explicitModelParameterSelections
            )
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id
            )
            try await agentModeVM.mcpConfigureSession(
                tabID: target.tabID,
                agentRaw: resolved.agent,
                modelRaw: resolved.model,
                reasoningEffortRaw: resolved.effort,
                workspaceAuthority: .init(
                    target: target,
                    expectedWorkspaceID: workspace.id,
                    allowMatchingControlledSession: false
                ),
                creationHandle: target.creationHandle
            )
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id
            )
            try agentModeVM.mcpApplyModelParameterSelections(
                tabID: target.tabID,
                selections: modelParameterSelections,
                creationHandle: target.creationHandle
            )
            try await bindCurrentRequestToTab(target.tabID, metadata)
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id
            )
            guard let sessionID = target.sessionID else {
                throw MCPError.internalError("Failed to resolve created agent session ID.")
            }
            try await agentModeVM.mcpActivateControlContext(
                forTabID: target.tabID,
                sessionID: sessionID,
                originatingConnectionID: metadata.connectionID,
                taskLabelKind: selection.taskLabelKind,
                startPending: false,
                creationHandle: target.creationHandle
            )
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id
            )
            try Task.checkCancellation()
            guard await agentModeVM.commitConfiguredSessionCreation(target: target) else {
                throw MCPError.internalError("Failed to persist the configured agent session.")
            }
            try Task.checkCancellation()
        } catch {
            agentModeVM.failSessionCreation(
                target.creationHandle,
                message: "This session did not finish its initial configuration. Create a new session."
            )
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw error
        }
        guard let session = agentModeVM.session(for: target.tabID, createIfNeeded: false) else {
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw MCPError.internalError("Failed to create agent session state.")
        }
        agentModeVM.mcpAcceptSessionTarget(target)
        let sessionName = targetWindow.workspaceManager.composeTab(with: target.tabID)?.name ?? "Agent Session"
        return .object(AgentManageSessionSummary.object(
            sessionID: session.activeAgentSessionID,
            name: sessionName,
            lastModified: session.lastActivityAt,
            itemCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: session.selectedModelRaw,
            stateRaw: session.runState.rawValue,
            isLive: true,
            parentSessionID: session.parentSessionID,
            isMCPOriginated: session.isMCPOriginated,
            modelParameterSelections: session.acpModelParameterSelections
        ))
    }

    func executeResumeSession(args: [String: Value]) async throws -> Value {
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.resume_session.")
        }
        let sessionReference = try requireNonEmptyString(args["session_id"], name: "session_id")
        let agentModeVM = targetWindow.agentModeViewModel
        let sourceTabID = await resolveSpawnSourceTabID(metadata)
        try agentModeVM.mcpValidateAgentRunSpawnAllowed(sourceTabID: sourceTabID)
        let spawnParentSessionID = await resolveSpawnParentSessionID(metadata, targetWindow)
        if sourceTabID != nil, spawnParentSessionID == nil {
            throw MCPError.invalidParams(
                "agent_manage.resume_session was routed from an Agent Mode run, but its source Agent session is unavailable. Reconnect the agent MCP client or retry after the source session finishes loading."
            )
        }
        guard let sessionID = try await agentModeVM.mcpResolveSessionID(reference: sessionReference, workspace: workspace) else {
            throw MCPError.invalidParams("Session '\(sessionReference)' was not found in the active workspace.")
        }
        try await AgentSessionTargetOperationGuard.require(
            operation: .manageResume,
            caller: operationCaller(metadata: metadata, targetWindow: targetWindow),
            sessionID: sessionID,
            reference: sessionReference,
            agentModeVM: agentModeVM,
            workspace: workspace
        )
        _ = try await agentModeVM.mcpPreflightResidentActivation(sessionID: sessionID)
        let selection = try AgentMCPSelectionResolver.resolve(
            modelID: normalizedString(args["model_id"]),
            availability: targetWindow.apiSettingsViewModel.agentModeAvailabilityContext,
            workspaceID: workspace.id
        )
        let resolved = resolvedModelAndEffort(agentRaw: selection.agentRaw, modelRaw: selection.modelRaw, args: args)
        let target = try await agentModeVM.mcpResolveOrCreateSessionTarget(
            tabID: nil,
            sessionID: sessionID,
            createIfNeeded: true,
            sessionName: nil,
            parentSessionID: spawnParentSessionID,
            inheritWorktreeBindings: false,
            expectedWorkspaceID: workspace.id
        )
        let hadMatchingMCPControl = agentModeVM.session(for: target.tabID, createIfNeeded: false)?.mcpControlContext?.sessionID == sessionID
        let expectedConfigurationTarget = agentModeVM.session(for: target.tabID, createIfNeeded: false)?.persistentBindingTransitionToken()
        var ownedActivation: AgentModeViewModel.AgentMCPControlContext?
        do {
            #if DEBUG
                await testAfterTargetResolution?(target)
            #endif
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id,
                allowMatchingControlledSession: hadMatchingMCPControl
            )
            let hydratedSession = await agentModeVM.ensureSessionReady(tabID: target.tabID)
            let hasExplicitConfigurationChange = normalizedString(args["model_id"]) != nil
                || normalizedString(args["reasoning_effort"]) != nil
                || args["model_parameters"] != nil
            if hydratedSession.runState.isActive, hasExplicitConfigurationChange {
                throw MCPError.invalidParams(
                    "Cannot change model settings while this session is actively running. Retry resume_session after the current run completes."
                )
            }
            let parameterAgentRaw = resolved.agent ?? hydratedSession.selectedAgent.rawValue
            let parameterModelRaw = resolved.model ?? hydratedSession.selectedModelRaw
            // Acquire metadata for the session's effective workspace (the composer's source),
            // not the repo root — a worktree-bound session may resolve a different OpenCode
            // config. A genuine resolution failure or cancellation propagates: silently falling
            // back to the repo root reintroduces the original mis-scope. Only an explicitly
            // absent binding falls back.
            let parameterWorkspacePath: String?
            do {
                parameterWorkspacePath = try agentModeVM.effectiveWorkspacePath(for: hydratedSession)
                    ?? workspace.repoPaths.first
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw MCPError.invalidParams(
                    "Failed to resolve the session workspace for model parameter validation: \(error.localizedDescription)"
                )
            }
            let explicitModelParameterSelections = try await AgentMCPModelParameterSupport.resolve(
                value: args["model_parameters"],
                agent: AgentProviderKind(rawValue: parameterAgentRaw),
                modelRaw: parameterModelRaw,
                workspacePath: parameterWorkspacePath,
                oneShot: openCodeOneShotObservationProvider,
                cursorParameterSet: ACPModelParameterResolver.cursorParameterSet
            )
            // A role-label resume inherits the role's stored pin as a baseline. Explicit request
            // parameters override matching identities; a compound
            // model_id inherits nothing, because the resolver hands back no baseline for one — which
            // is why the merge needs no role check here.
            let modelParameterSelections = AgentMCPModelParameterSupport.merged(
                inherited: selection.modelParameterSelections,
                explicit: explicitModelParameterSelections
            )
            // Resume adopts the live session's existing control registration. Re-registering the
            // same persistent session expires in-flight waiters and splits poll state from the UI.
            #if DEBUG
                await test_resumeSetupBoundary?(false)
            #endif
            if !hadMatchingMCPControl {
                ownedActivation = try await agentModeVM.mcpActivateControlContext(
                    forTabID: target.tabID,
                    sessionID: sessionID,
                    originatingConnectionID: metadata.connectionID,
                    taskLabelKind: selection.taskLabelKind,
                    startPending: false,
                    requireInactiveRunState: hasExplicitConfigurationChange
                )
                try agentModeVM.requireCurrentMCPWorkspaceTarget(
                    target,
                    expectedWorkspaceID: workspace.id
                )
            }
            #if DEBUG
                await test_resumeSetupBoundary?(true)
            #endif
            try await agentModeVM.mcpConfigureSession(
                tabID: target.tabID,
                agentRaw: resolved.agent,
                modelRaw: resolved.model,
                reasoningEffortRaw: resolved.effort,
                modelParameterSelections: modelParameterSelections,
                requireInactiveRunState: hasExplicitConfigurationChange,
                expectedTarget: hasExplicitConfigurationChange ? expectedConfigurationTarget : nil,
                workspaceAuthority: .init(
                    target: target,
                    expectedWorkspaceID: workspace.id,
                    allowMatchingControlledSession: hadMatchingMCPControl
                )
            )
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id,
                allowMatchingControlledSession: hadMatchingMCPControl
            )
            try await bindCurrentRequestToTab(target.tabID, metadata)
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id,
                allowMatchingControlledSession: hadMatchingMCPControl
            )
        } catch {
            // A run admitted during awaited setup owns its live context and tab.
            // Settle this request's captured target without tearing down that newer owner.
            if let current = agentModeVM.session(for: target.tabID, createIfNeeded: false),
               current.runState.isActive || current.persistentBindingTransitionToken() != expectedConfigurationTarget
            {
                if target.recoveryClaim != nil {
                    do {
                        try agentModeVM.requireCurrentAgentSessionLifecycleAdmission(target)
                        agentModeVM.mcpAcceptSessionTarget(target)
                    } catch {
                        _ = await agentModeVM.mcpDiscardSessionTarget(target)
                    }
                } else {
                    _ = await agentModeVM.mcpDiscardSessionTarget(target)
                }
                throw error
            }
            if !hadMatchingMCPControl {
                if let ownedActivation {
                    guard await agentModeVM.mcpDeactivateOwnedControlContext(
                        sessionID: sessionID,
                        expectedContext: ownedActivation
                    ) else { throw error }
                } else if agentModeVM.session(for: target.tabID, createIfNeeded: false)?.mcpControlContext != nil {
                    // Failed activation cleaned its own registration. A current
                    // context belongs to another attempt and must survive.
                    throw error
                }
            }
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw error
        }
        guard let session = agentModeVM.session(for: target.tabID, createIfNeeded: false) else {
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw MCPError.internalError("Failed to hydrate resumed session.")
        }
        agentModeVM.mcpAcceptSessionTarget(target)
        let sessionName = targetWindow.workspaceManager.composeTab(with: target.tabID)?.name ?? "Agent Session"
        return .object(AgentManageSessionSummary.object(
            sessionID: sessionID,
            name: sessionName,
            lastModified: session.lastActivityAt,
            itemCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: session.selectedModelRaw,
            stateRaw: session.runState.rawValue,
            isLive: true,
            parentSessionID: session.parentSessionID,
            isMCPOriginated: session.isMCPOriginated,
            modelParameterSelections: session.acpModelParameterSelections
        ))
    }

    func executeStopSession(args: [String: Value]) async throws -> Value {
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        let sessionReference = try requireNonEmptyString(args["session_id"], name: "session_id")
        let agentModeVM = targetWindow.agentModeViewModel
        let trimmedReference = sessionReference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rawUUID = UUID(uuidString: trimmedReference),
           let (writer, host) = AgentMCPCanonicalSessionResolver.detachedCanonicalWriter(
               sessionID: rawUUID, agentModeVM: agentModeVM
           )
        {
            try await AgentSessionTargetOperationGuard.require(
                operation: .manageStop,
                caller: operationCaller(metadata: metadata, targetWindow: targetWindow),
                sessionID: rawUUID,
                reference: sessionReference,
                agentModeVM: agentModeVM,
                workspace: targetWindow.workspaceManager.activeWorkspace
            )
            guard AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer),
                  writer.scope.executableHost === host,
                  let command = try? writer.admitCommand().get(),
                  let session = writer.scope.mcp.settledSession(for: command.writer)
            else {
                throw MCPError.invalidParams("Session '\(sessionReference)' is not currently live and cannot be stopped.")
            }
            let wasActive = session.runState.isActive
            if wasActive {
                await writer.scope.execution?.cancelRun(
                    tabID: session.tabID,
                    session: session,
                    completion: .terminalPublished,
                    origin: .explicitStop
                )
                await Task.yield()
            }
            var summary = AgentManageSessionSummary.object(
                sessionID: rawUUID,
                name: AgentMCPCanonicalSessionResolver.displayName(for: writer),
                lastModified: session.lastActivityAt,
                itemCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
                agentRaw: session.selectedAgent.rawValue,
                modelRaw: session.selectedModelRaw,
                stateRaw: session.runState.rawValue,
                isLive: true,
                modelParameterSelections: session.acpModelParameterSelections
            )
            summary["stop_requested"] = .bool(wasActive)
            return .object(summary)
        }
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.stop_session.")
        }
        guard let sessionID = try await agentModeVM.mcpResolveSessionID(reference: sessionReference, workspace: workspace) else {
            throw MCPError.invalidParams("Session '\(sessionReference)' was not found in the active workspace.")
        }
        try await AgentSessionTargetOperationGuard.require(
            operation: .manageStop,
            caller: operationCaller(metadata: metadata, targetWindow: targetWindow),
            sessionID: sessionID,
            reference: sessionReference,
            agentModeVM: agentModeVM,
            workspace: workspace
        )

        guard let session = try agentModeVM.mcpSettledLiveSessionForStop(sessionID: sessionID) else {
            throw MCPError.invalidParams("Session '\(sessionReference)' is not currently live and cannot be stopped.")
        }
        let wasActive = session.runState.isActive
        if wasActive {
            await agentModeVM.cancelAgentRun(tabID: session.tabID, completion: .terminalPublished)
            await Task.yield()
        }

        let tabName = targetWindow.workspaceManager.composeTab(with: session.tabID)?.name ?? "Agent Session"
        var summary = AgentManageSessionSummary.object(
            sessionID: sessionID,
            name: tabName,
            lastModified: session.lastActivityAt,
            itemCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: session.selectedModelRaw,
            stateRaw: session.runState.rawValue,
            isLive: true,
            modelParameterSelections: session.acpModelParameterSelections
        )
        summary["stop_requested"] = .bool(wasActive)
        return .object(summary)
    }

    func executeCleanupSessions(args: [String: Value]) async throws -> Value {
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.cleanup_sessions.")
        }
        let agentModeVM = targetWindow.agentModeViewModel

        // Require explicit session IDs
        guard let sessionIDValues = args["session_ids"]?.arrayValue, !sessionIDValues.isEmpty else {
            throw MCPError.invalidParams("cleanup_sessions requires a non-empty `session_ids` array of session UUIDs to delete.")
        }
        guard sessionIDValues.count <= Self.maxCleanupSessionIDs else {
            throw MCPError.invalidParams(
                "cleanup_sessions accepts at most \(Self.maxCleanupSessionIDs) session_ids per call; received \(sessionIDValues.count). Split the request into bounded batches."
            )
        }
        var firstIndexBySessionID: [UUID: Int] = [:]
        var requestedIDs: [UUID] = []
        requestedIDs.reserveCapacity(sessionIDValues.count)
        for (index, value) in sessionIDValues.enumerated() {
            guard let raw = value.stringValue else {
                throw MCPError.invalidParams(
                    "cleanup_sessions session_ids[\(index)] must be a UUID string; received a non-string value."
                )
            }
            guard let sessionID = UUID(uuidString: raw) else {
                let preview = String(raw.prefix(64)).debugDescription + (raw.count > 64 ? "…" : "")
                throw MCPError.invalidParams(
                    "cleanup_sessions session_ids[\(index)] has invalid UUID value \(preview)."
                )
            }
            if let firstIndex = firstIndexBySessionID[sessionID] {
                throw MCPError.invalidParams(
                    "cleanup_sessions session_ids[\(index)] duplicates UUID \(sessionID.uuidString) from index \(firstIndex)."
                )
            }
            firstIndexBySessionID[sessionID] = index
            requestedIDs.append(sessionID)
        }

        // Collection operations authorize every target before any mutation or data return, so a
        // partially applied cleanup can never leak that one of the requested UUIDs exists.
        let cleanupCaller = await operationCaller(metadata: metadata, targetWindow: targetWindow)
        let deletionOrigin: AgentSessionDeletionOrigin = if case let .agentSession(callerID) = cleanupCaller {
            .agentCleanup(callerID)
        } else {
            .mcpClient()
        }
        /// Deletion is human-only unless the user explicitly enabled full access. Neither spawn
        /// provenance nor an ordinary scope/link can supply this exception. Check before lookup.
        func requireCurrentCleanupAuthority(for sessionID: UUID) async throws {
            let currentMetadata = await captureRequestMetadata()
            let currentCaller = await operationCaller(metadata: currentMetadata, targetWindow: targetWindow)
            try cleanupDependencies.checkCancellation()
            guard currentCaller == cleanupCaller,
                  currentMetadata.connectionID == metadata.connectionID,
                  targetWindow.workspaceManager.activeWorkspace?.id == workspace.id
            else { throw CleanupAuthorityFailure(subreason: "caller_or_workspace_changed") }
            switch currentCaller {
            case .administrativePrincipal: return
            case .unresolvedAgentRun:
                throw CleanupAuthorityFailure(subreason: "caller_routing_unresolved")
            case let .agentSession(callerID):
                guard sessionID != callerID else { throw CleanupAuthorityFailure(subreason: "self_target") }
                guard OverseerAuthorizationEngine.current.authorizesAgentCleanup(
                    caller: currentCaller, targetSessionID: sessionID
                ) else {
                    throw CleanupAuthorityFailure(subreason: "human_only_operation")
                }
                guard metadata.connectionID != nil else {
                    throw CleanupAuthorityFailure(subreason: "caller_routing_unresolved")
                }
            }
        }
        /// Re-prove agent authority at disk commit, after admission/writer draining can suspend.
        func destructiveCommitFence(for sessionID: UUID) -> (@Sendable () async -> Bool)? {
            guard case .agentSession = cleanupCaller else { return nil }
            return { @MainActor in
                do {
                    try await requireCurrentCleanupAuthority(for: sessionID)
                    return true
                } catch {
                    return false
                }
            }
        }
        /// Synchronous target fence AFTER the final authority hop. In particular, the tab named
        /// before that hop must not have rebound to another session (possibly the caller itself).
        func requireInactiveCleanupTarget(_ sessionID: UUID, openTabID: UUID? = nil) throws {
            if let openTabID {
                guard targetWindow.workspaceManager.modelRoutingTab(workspaceID: workspace.id, tabID: openTabID)?.activeAgentSessionID == sessionID,
                      agentModeVM.sessions[openTabID].map({ $0.activeAgentSessionID == sessionID }) ?? true
                else { throw CleanupAuthorityFailure(subreason: "target_binding_changed") }
            }
            let canonicalWriter: AgentSessionRuntimeStore.Writer?
            do { canonicalWriter = try Self.cleanupWriter(sessionID, workspaceID: workspace.id) }
            catch { throw CleanupAuthorityFailure(subreason: "target_state_unresolved") }
            if let canonicalWriter {
                if canonicalWriter.scope !== agentModeVM.runtimeSessionStore {
                    let active = Self.writerBlocksCleanup(canonicalWriter)
                        || canonicalWriter.scope.mcp.mcpSnapshot(for: canonicalWriter.session).map { !$0.status.isTerminal } == true
                        || canonicalWriter.session.runState.isActive
                        || canonicalWriter.session.mcpFollowUpRunPending
                        || canonicalWriter.session.pendingSupersedingTurnCompletions > 0
                    throw CleanupAuthorityFailure(subreason: active ? "skipped_active" : "target_state_unresolved")
                }
                if Self.writerBlocksCleanup(canonicalWriter) {
                    throw CleanupAuthorityFailure(subreason: "skipped_active")
                }
            }
            let live: AgentModeViewModel.TabSession?
            do { live = try agentModeVM.authoritativeLiveSession(for: sessionID) }
            catch { throw CleanupAuthorityFailure(subreason: "target_state_unresolved") }
            if let live {
                let active = agentModeVM.mcpRuntime.mcpSnapshot(for: live).map { !$0.status.isTerminal }
                    ?? (live.runState.isActive || live.mcpFollowUpRunPending || live.pendingSupersedingTurnCompletions > 0)
                guard !active else { throw CleanupAuthorityFailure(subreason: "skipped_active") }
            }
        }
        var cancelledBeforeLookup = false
        do {
            for sessionID in requestedIDs {
                try await requireCurrentCleanupAuthority(for: sessionID)
            }
        } catch let failure as CleanupAuthorityFailure {
            let callerID: UUID? = if case let .agentSession(id) = cleanupCaller { id } else { nil }
            return AgentManageCleanupDiagnostics.preflightRefused(
                reason: failure.subreason, requestedIDs: requestedIDs, callerID: callerID
            )
        } catch is CancellationError {
            cancelledBeforeLookup = true
        }

        #if DEBUG
            let cleanupStartMS = perfRecorder.timestampMSIfEnabled()
            var debugOpenDeletedCount = 0
            var debugPersistedDeletedCount = 0
        #endif
        var deletedSessions: [[String: Value]] = []
        var skippedSessions: [[String: Value]] = []
        var unprocessedSessions: [[String: Value]] = []
        var wasCancelled = false

        for (index, sessionID) in requestedIDs.enumerated() {
            do {
                if cancelledBeforeLookup { throw CancellationError() }
                try cleanupDependencies.checkCancellation()
            } catch is CancellationError {
                wasCancelled = true
                let remainingIDs = requestedIDs[index...]
                unprocessedSessions = remainingIDs.map { remainingID in
                    [
                        "session_id": .string(remainingID.uuidString),
                        "reason": .string("cancelled_before_processing")
                    ]
                }

                break
            }

            let candidate: CleanupSessionCandidate?
            do {
                if let liveSession = try agentModeVM.authoritativeLiveSession(for: sessionID) {
                    let snapshotStatus = agentModeVM.mcpRuntime.mcpSnapshot(for: liveSession)?.status
                    let isEffectivelyActive = snapshotStatus.map { !$0.isTerminal }
                        ?? (
                            liveSession.runState.isActive
                                || liveSession.mcpFollowUpRunPending
                                || liveSession.pendingSupersedingTurnCompletions > 0
                        )
                    candidate = CleanupSessionCandidate(
                        sessionID: sessionID,
                        name: targetWindow.workspaceManager.composeTab(with: liveSession.tabID)?.name ?? "Agent Session",
                        tabID: liveSession.tabID,
                        isLive: true,
                        isMCPOriginated: liveSession.isMCPOriginated,
                        runStateRaw: liveSession.runState.rawValue,
                        isEffectivelyActive: isEffectivelyActive
                    )
                } else if let canonicalWriter = try Self.cleanupWriter(sessionID, workspaceID: workspace.id) {
                    let liveSession = canonicalWriter.session
                    let snapshotStatus = canonicalWriter.scope.mcp.mcpSnapshot(for: liveSession)?.status
                    let runActive = await Self.cleanupRunIsActive(sessionID: sessionID)
                    let isEffectivelyActive = runActive
                        || Self.writerBlocksCleanup(canonicalWriter)
                        || (
                            snapshotStatus.map { !$0.isTerminal }
                                ?? (
                                    liveSession.runState.isActive
                                        || liveSession.mcpFollowUpRunPending
                                        || liveSession.pendingSupersedingTurnCompletions > 0
                                )
                        )
                    candidate = CleanupSessionCandidate(
                        sessionID: sessionID,
                        name: AgentMCPCanonicalSessionResolver.displayName(for: canonicalWriter),
                        tabID: nil,
                        isLive: true,
                        isMCPOriginated: liveSession.isMCPOriginated,
                        runStateRaw: liveSession.runState.rawValue,
                        isEffectivelyActive: isEffectivelyActive
                    )
                } else {
                    #if DEBUG
                        let persistedLoadStartMS = perfRecorder.timestampMSIfEnabled()
                    #endif
                    let meta = try await cleanupDependencies.loadPersistedMetadata(sessionID, workspace)
                    #if DEBUG
                        perfRecorder.durationEvent(
                            "cleanup.sessions.loadPersistedMeta",
                            startMS: persistedLoadStartMS,
                            fields: [
                                "workspaceID": workspace.id.uuidString,
                                "sessionID": sessionID.uuidString,
                                "found": String(meta != nil)
                            ]
                        )
                    #endif
                    if let meta {
                        let runState = meta.lastRunState.flatMap(AgentSessionRunState.init(rawValue:))
                        let runActive = await Self.cleanupRunIsActive(sessionID: sessionID)
                        candidate = CleanupSessionCandidate(
                            sessionID: sessionID,
                            name: meta.name,
                            tabID: meta.composeTabID,
                            isLive: false,
                            isMCPOriginated: meta.isMCPOriginated,
                            runStateRaw: meta.lastRunState,
                            isEffectivelyActive: runActive || runState?.isActive == true
                        )
                    } else {
                        candidate = nil
                    }
                }
            } catch is CancellationError {
                wasCancelled = true
                let remainingIDs = requestedIDs[index...]
                unprocessedSessions = remainingIDs.map { remainingID in
                    [
                        "session_id": .string(remainingID.uuidString),
                        "reason": .string("cancelled_before_mutation")
                    ]
                }

                break
            } catch {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string("Unknown"),
                    "reason": .string("resolution_failed"),
                    "message": .string(error.localizedDescription)
                ])

                continue
            }

            do {
                try cleanupDependencies.checkCancellation()
            } catch is CancellationError {
                wasCancelled = true
                let remainingIDs = requestedIDs[index...]
                unprocessedSessions = remainingIDs.map { remainingID in
                    [
                        "session_id": .string(remainingID.uuidString),
                        "reason": .string("cancelled_before_mutation")
                    ]
                }

                break
            }

            do {
                try await requireCurrentCleanupAuthority(for: sessionID)
            } catch let failure as CleanupAuthorityFailure {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString), "reason": .string(failure.subreason)
                ])
                continue
            } catch is CancellationError {
                wasCancelled = true
                unprocessedSessions = requestedIDs[index...].map {
                    ["session_id": .string($0.uuidString), "reason": .string("cancelled_before_mutation")]
                }
                break
            }

            guard let candidate else {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string("Unknown"),
                    "reason": .string("already_absent")
                ])
                continue
            }

            guard candidate.isMCPOriginated || OverseerAuthorizationEngine.current.permitsAgentDeletingUnoriginatedSessions(caller: cleanupCaller) else {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string(candidate.name),
                    "reason": .string("not_mcp_originated")
                ])
                continue
            }

            if candidate.isEffectivelyActive {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string(candidate.name),
                    "reason": .string("skipped_active")
                ])
                continue
            }

            var usedOpenTabAuthority = false
            var mutationStarted = false
            var durableDeletionCommitted = false
            var providerCleanupOutcome: ProviderConversationCleanupOutcome?
            // Bracket injectable deletion dependencies too; duplicate commit cannot reopen a tombstone.
            var deletionAttempt: AgentSessionDeletionRegistry.AttemptToken?
            do {
                let attempt = try await AgentSessionDurableDeletionReporter
                    .beginDurableDeletion(sessionID: sessionID, origin: deletionOrigin)
                deletionAttempt = attempt
                let openTabID = candidate.tabID.flatMap { tabID -> UUID? in
                    guard targetWindow.workspaceManager.activeWorkspace?.id == workspace.id,
                          workspace.composeTabs.contains(where: { $0.id == tabID })
                    else { return nil }
                    let liveSessionID = agentModeVM.sessions[tabID]?.activeAgentSessionID
                    let liveBindingMatches = liveSessionID == sessionID
                    let hasDifferentLiveBinding = liveSessionID != nil && liveSessionID != sessionID
                    let workspaceBindingMatches = targetWindow.workspaceManager.activeAgentSessionID(
                        forTabID: tabID,
                        inWorkspaceID: workspace.id
                    ) == sessionID
                    return !hasDifferentLiveBinding && (liveBindingMatches || workspaceBindingMatches) ? tabID : nil
                }
                if let openTabID {
                    usedOpenTabAuthority = true
                    #if DEBUG
                        let deleteOpenStartMS = perfRecorder.timestampMSIfEnabled()
                    #endif
                    try await requireCurrentCleanupAuthority(for: sessionID)
                    try requireInactiveCleanupTarget(sessionID, openTabID: openTabID)
                    mutationStarted = true
                    providerCleanupOutcome = try await AgentSessionDataService.destructiveCommitFence.withValue(destructiveCommitFence(for: sessionID)) {
                        try await AgentSessionDeletionOrigin.currentTaskLocal.withValue(deletionOrigin) {
                            try await cleanupDependencies.deleteOpenSession(agentModeVM, openTabID, workspace)
                        }
                    }
                    durableDeletionCommitted = true
                    await AgentSessionDurableDeletionReporter.didCommitDurableDeletion(attempt)
                    #if DEBUG
                        perfRecorder.durationEvent(
                            "cleanup.sessions.deleteOpen",
                            startMS: deleteOpenStartMS,
                            tabID: openTabID,
                            fields: [
                                "sessionID": sessionID.uuidString,
                                "tabID": openTabID.uuidString
                            ]
                        )
                    #endif
                    #if DEBUG
                        debugOpenDeletedCount += 1
                    #endif
                } else {
                    let persistedSession = try await cleanupDependencies.loadPersistedSession(sessionID, workspace)
                    try cleanupDependencies.checkCancellation()
                    #if DEBUG
                        let deletePersistedStartMS = perfRecorder.timestampMSIfEnabled()
                    #endif
                    try await requireCurrentCleanupAuthority(for: sessionID)
                    try requireInactiveCleanupTarget(sessionID)
                    if await Self.cleanupRunIsActive(sessionID: sessionID) {
                        throw CleanupAuthorityFailure(subreason: "skipped_active")
                    }
                    mutationStarted = true
                    try await AgentSessionDataService.destructiveCommitFence.withValue(destructiveCommitFence(for: sessionID)) {
                        try await AgentSessionDeletionOrigin.currentTaskLocal.withValue(deletionOrigin) {
                            try await cleanupDependencies.deletePersistedSession(sessionID, workspace)
                        }
                    }
                    durableDeletionCommitted = true
                    await AgentSessionDurableDeletionReporter.didCommitDurableDeletion(attempt)
                    #if DEBUG
                        perfRecorder.durationEvent(
                            "cleanup.sessions.deletePersisted",
                            startMS: deletePersistedStartMS,
                            fields: ["sessionID": sessionID.uuidString]
                        )
                        debugPersistedDeletedCount += 1
                    #endif
                    #if DEBUG
                        let finalizeStartMS = perfRecorder.timestampMSIfEnabled()
                    #endif
                    let affectedTabCount = await cleanupDependencies.finalizePersistedReferences(
                        agentModeVM,
                        sessionID,
                        workspace.id
                    )
                    #if DEBUG
                        perfRecorder.durationEvent(
                            "cleanup.sessions.finalize",
                            startMS: finalizeStartMS,
                            fields: [
                                "sessionID": sessionID.uuidString,
                                "knownTabCount": "0",
                                "affectedTabCount": String(affectedTabCount)
                            ]
                        )
                    #endif
                    if let persistedSession {
                        providerCleanupOutcome = await agentModeVM.cleanupProviderConversationForPersistedAgentSession(persistedSession)
                    }
                }
                var cancelledAfterCommittedDeletion = providerCleanupOutcome?.isCancelled == true
                if !cancelledAfterCommittedDeletion {
                    do {
                        try cleanupDependencies.checkCancellation()
                    } catch is CancellationError {
                        cancelledAfterCommittedDeletion = true
                    }
                }
                var deletedSession: [String: Value] = [
                    "session_id": .string(sessionID.uuidString),
                    "name": .string(candidate.name),
                    "durable": .bool(true)
                ]
                if let providerCleanupOutcome {
                    var cleanupObject: [String: Value] = [
                        "status": .string(providerCleanupOutcome.status)
                    ]
                    if let message = providerCleanupOutcome.message {
                        cleanupObject["message"] = .string(message)
                    }
                    deletedSession["provider_cleanup"] = .object(cleanupObject)
                }
                deletedSessions.append(deletedSession)
                if cancelledAfterCommittedDeletion {
                    wasCancelled = true
                    let remainingIDs = requestedIDs.dropFirst(index + 1)
                    unprocessedSessions = remainingIDs.map { remainingID in
                        [
                            "session_id": .string(remainingID.uuidString),
                            "reason": .string("cancelled_after_committed_deletion")
                        ]
                    }

                    break
                }
            } catch let failure as CleanupAuthorityFailure {
                if let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString), "reason": .string(failure.subreason)
                ])
            } catch is AgentSessionDestructiveCommitRefused {
                if !durableDeletionCommitted, let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                skippedSessions.append(AgentManageCleanupDiagnostics.commitRefusedItem(sessionID: sessionID, name: candidate.name))
            } catch let error as AgentSessionDeletionRegistry.AdmissionError {
                if !durableDeletionCommitted, let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string(candidate.name),
                    "reason": .string("scope_persistence_unavailable"),
                    "message": .string(error.localizedDescription),
                    "durable": .bool(false)
                ])

            } catch is CancellationError {
                wasCancelled = true
                if !durableDeletionCommitted, let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                let remainingIDs = requestedIDs.dropFirst(index + 1)
                if durableDeletionCommitted {
                    var deletedSession: [String: Value] = [
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "durable": .bool(true)
                    ]
                    if let providerCleanupOutcome {
                        var cleanupObject: [String: Value] = [
                            "status": .string(providerCleanupOutcome.status)
                        ]
                        if let message = providerCleanupOutcome.message {
                            cleanupObject["message"] = .string(message)
                        }
                        deletedSession["provider_cleanup"] = .object(cleanupObject)
                    }
                    deletedSessions.append(deletedSession)
                    unprocessedSessions = remainingIDs.map { remainingID in
                        [
                            "session_id": .string(remainingID.uuidString),
                            "reason": .string("cancelled_after_committed_deletion")
                        ]
                    }
                } else if mutationStarted {
                    skippedSessions.append([
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "reason": .string("mutation_cancelled"),
                        "durable": .bool(false),
                        "mutation_started": .bool(true)
                    ])

                    unprocessedSessions = remainingIDs.map { remainingID in
                        [
                            "session_id": .string(remainingID.uuidString),
                            "reason": .string("cancelled_after_mutation_started")
                        ]
                    }
                } else {
                    let unprocessedIDs = [sessionID] + remainingIDs
                    unprocessedSessions = unprocessedIDs.map { remainingID in
                        [
                            "session_id": .string(remainingID.uuidString),
                            "reason": .string("cancelled_before_mutation")
                        ]
                    }
                }

                break
            } catch {
                if !durableDeletionCommitted, let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                if durableDeletionCommitted {
                    deletedSessions.append([
                        "session_id": .string(sessionID.uuidString), "name": .string(candidate.name),
                        "durable": .bool(true), "reason": .string("local_cleanup_failed"),
                        "message": .string(error.localizedDescription)
                    ])
                } else if usedOpenTabAuthority {
                    skippedSessions.append([
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "reason": .string("delete_failed"),
                        "message": .string(error.localizedDescription),
                        "durable": .bool(false),
                        "local_cleanup_completed": .bool(false)
                    ])
                } else if mutationStarted {
                    skippedSessions.append([
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "reason": .string("delete_failed"),
                        "message": .string(error.localizedDescription)
                    ])
                } else {
                    skippedSessions.append([
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "reason": .string("resolution_failed"),
                        "message": .string(error.localizedDescription)
                    ])
                }
            }
        }

        #if DEBUG
            perfRecorder.durationEvent(
                "cleanup.sessions.execute",
                startMS: cleanupStartMS,
                fields: [
                    "requested": String(sessionIDValues.count),
                    "validRequested": String(requestedIDs.count),
                    "deleted": String(deletedSessions.count),
                    "skipped": String(skippedSessions.count),
                    "unprocessed": String(unprocessedSessions.count),
                    "cancelled": String(wasCancelled),
                    "openDeleted": String(debugOpenDeletedCount),
                    "persistedDeleted": String(debugPersistedDeletedCount)
                ]
            )
        #endif
        return AgentManageCleanupDiagnostics.response(
            deletedSessions: deletedSessions, skippedSessions: skippedSessions,
            unprocessedSessions: unprocessedSessions, requestedIDs: requestedIDs, wasCancelled: wasCancelled
        )
    }

    struct CleanupAuthorityFailure: Error {
        let subreason: String
    }

    static func listWorkflows(
        _ catalog: [AgentWorkflowDefinition],
        routeToolSupport: MCPRouteToolSupport = MCPIndependentHostCapabilities.independentRouteToolSupport,
        sessionPolicy: AgentWorkflowAvailability.SessionPolicy = .init(),
        disabledToolNames: Set<String>
    ) -> Value {
        let enabled = ServerNetworkManager.shared.toolsGloballyEnabled
        let workflows = catalog.filter {
            AgentWorkflowAvailability.evaluate(
                $0.builtInWorkflow,
                routeToolSupport: routeToolSupport, sessionPolicy: sessionPolicy,
                disabledToolNames: disabledToolNames,
                isMCPEnabled: enabled
            ) == .available
        }.map { workflow in
            Value.object([
                "id": .string(workflow.id),
                "name": .string(workflow.displayName),
                "source": .string(workflow.isBuiltIn ? "built_in" : "custom"),
                "icon": .string(workflow.iconName),
                "description": workflow.descriptionText.map(Value.string) ?? .null,
                "tooltip": workflow.tooltipText.map(Value.string) ?? .null
            ])
        }
        return .object([
            "workflows": .array(workflows)
        ])
    }

    /// Shared by get_log and extract_handoff, after authorization. An ended load task
    /// can also mean missing, interrupted or failed. Only the original ready writer can export.
    func resolveTranscript(
        reference: String,
        workspace: WorkspaceModel,
        targetWindow: WindowState,
        agentModeVM: AgentModeViewModel,
        expectedWorkspace: Value? = nil
    ) async throws -> HandoffSessionInfo {
        let normalizedReference = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let referenceUUID = UUID(uuidString: normalizedReference) else {
            throw MCPError.invalidParams("Session '\(reference)' was not found in the active workspace.")
        }
        let manager = targetWindow.workspaceManager
        func currentWriter() throws -> AgentSessionRuntimeStore.Writer? {
            guard manager.activeWorkspaceID == workspace.id else {
                throw MCPError.invalidParams("The active workspace changed while resolving the session.")
            }
            let local = try agentModeVM.authoritativeLiveSession(for: referenceUUID)
            let writer: AgentSessionRuntimeStore.Writer?
            switch AgentMCPCanonicalSessionResolver.resolveLiveTarget(sessionID: referenceUUID, agentModeVM: agentModeVM) {
            case let .local(current):
                guard current.session === local, current.identity.workspaceID == workspace.id else {
                    throw agentModeVM.ambiguousAgentSessionError()
                }
                writer = current
            case let .detachedCanonical(current, _):
                // A retained host owns its original workspace even after the window switches.
                guard local == nil else { throw agentModeVM.ambiguousAgentSessionError() }
                writer = current
            case .unavailable(.absent):
                guard local == nil else { throw agentModeVM.ambiguousAgentSessionError() }
                writer = nil
            case .otherWindowPresented, .conflicting, .unavailable:
                throw MCPError.invalidParams("The session has no available writer in this window.")
            }

            try AgentMCPCanonicalSessionResolver.checkWorkspace(
                expectedWorkspace, active: workspace.id, owner: writer?.identity.workspaceID ?? workspace.id
            )

            // The local binding census collapses equal IDs. Count physical claims as well,
            // including duplicate copies of the same tab/session pair and stashed tabs.
            let claims = manager.sessionCarriers(sessionIDs: [referenceUUID])
            if let owner = claims.first {
                guard claims.count == 1, owner.workspaceID == (writer?.identity.workspaceID ?? workspace.id),
                      manager.composeTabCarrierWorkspace(workspaceID: owner.workspaceID) != nil,
                      manager.uniqueSessionCarrier(tabID: owner.tab.id) != nil,
                      writer == nil || writer?.session.tabID == owner.tab.id
                else { throw agentModeVM.ambiguousAgentSessionError() }
            } else if local != nil {
                throw MCPError.invalidParams("The session no longer owns its tab.")
            }
            return writer
        }

        if let writer = try currentWriter() {
            let session = writer.session
            let isLocal = writer.scope === agentModeVM.runtimeSessionStore
            let liveName: String
            if isLocal {
                let hydrated = await agentModeVM.ensureSessionReady(tabID: session.tabID, expectedWorkspaceID: workspace.id)
                guard hydrated === session, writer.scope === agentModeVM.runtimeSessionStore,
                      try currentWriter()?.identity == writer.identity
                else {
                    throw MCPError.invalidParams("The session changed while loading its transcript.")
                }
                liveName = manager.modelRoutingTab(workspaceID: workspace.id, tabID: session.tabID)?.name
                    ?? agentModeVM.sessionIndex[referenceUUID]?.name
                    ?? "Agent Session"
            } else {
                liveName = AgentMCPCanonicalSessionResolver.displayName(for: writer)
            }
            let sourceProviderID = session.selectedAgent.rawValue
            let sourceModelRaw = session.selectedModelRaw
            guard session.permitsBoundOperationAndSave else {
                throw MCPError.invalidParams(session.restorationAdmissionFailureMessage ?? "The session transcript is unavailable.")
            }
            let parentSessionID = session.parentSessionID
            let agent = session.selectedAgent
            let modelName = agentModeVM.modelDisplayName(rawModel: session.selectedModelRaw, agentKind: agent)
            let host = agentModeVM.runtimeHost
            // A clear or rehydration resets the sequence on the same writer. New streaming
            // tokens in the captured conversation can safely arrive during an export.
            let generation = session.hostMarkerSequenceGeneration
            let transcript = await AgentSessionTranscriptRefreshRuntime.transcriptForExport(for: session)
            try Task.checkCancellation()
            // The window's adoption gates its own sessions. A detached writer belongs to
            // another host, whose readiness is rechecked by admitCommand below.
            guard !agentModeVM.hasPreparedForWindowClose, !agentModeVM.hasDetachedClosingPresentation,
                  agentModeVM.runtimeHost === host, !isLocal || !agentModeVM.isAwaitingWorkspaceAdoption,
                  session.hostMarkerSequenceGeneration == generation,
                  try currentWriter()?.identity == writer.identity,
                  case .success = writer.admitCommand()
            else {
                throw MCPError.invalidParams("The session changed while preparing its transcript.")
            }
            return HandoffSessionInfo(
                sessionID: referenceUUID,
                parentSessionID: parentSessionID,
                name: liveName,
                transcript: transcript,
                sourceTabID: isLocal ? session.tabID : nil,
                sourceWorkspaceID: writer.identity.workspaceID,
                sourceProviderID: sourceProviderID,
                sourceModelRaw: sourceModelRaw,
                sourceTabName: liveName,
                sourceAgentName: agent.displayName,
                sourceModelName: modelName,
                isLive: true
            )
        }

        guard let persisted = try await AgentSessionDataService.shared.readSavedConversationProjection(id: referenceUUID, for: workspace) else {
            throw MCPError.invalidParams("Session '\(reference)' was not found in the active workspace.")
        }
        guard try currentWriter() == nil else {
            throw MCPError.invalidParams("The session became live while loading its saved transcript.")
        }
        let agentKind = persisted.agentKind.flatMap { AgentProviderKind(rawValue: $0) }
        let agentName = agentKind?.displayName
            ?? persisted.agentKind?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "Agent"
        let modelRaw = persisted.agentModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModelRaw = modelRaw?.isEmpty == false ? modelRaw! : AgentModel.defaultModel.rawValue
        let modelName: String = {
            guard let agentKind else { return modelRaw?.isEmpty == false ? modelRaw! : "unknown model" }
            return agentModeVM.modelDisplayName(
                rawModel: effectiveModelRaw,
                agentKind: agentKind
            )
        }()
        let sourceTabName = persisted.composeTabID.flatMap { manager.modelRoutingTab(workspaceID: workspace.id, tabID: $0)?.name }
            ?? persisted.name
        return HandoffSessionInfo(
            sessionID: persisted.id,
            parentSessionID: persisted.parentSessionID,
            name: persisted.name,
            transcript: persisted.transcript ?? .empty,
            sourceTabID: nil,
            sourceWorkspaceID: workspace.id,
            sourceProviderID: persisted.agentKind,
            sourceModelRaw: persisted.agentModel,
            sourceTabName: sourceTabName,
            sourceAgentName: agentName,
            sourceModelName: modelName,
            isLive: false
        )
    }

    func parseBool(_ value: Value?, name: String, defaultValue: Bool) throws -> Bool {
        guard let value else { return defaultValue }
        guard let parsed = AgentMCPToolHelpers.parseBool(value) else {
            throw MCPError.invalidParams("\(name) must be a boolean value.")
        }
        return parsed
    }

    static func clampedInt(
        _ value: Value?,
        name: String,
        defaultValue: Int,
        minValue: Int,
        maxValue: Int
    ) throws -> Int {
        guard let value else { return defaultValue }
        let parsed: Int? = switch value {
        case let .int(intValue):
            intValue
        case let .double(doubleValue):
            // Reached before target authorization, so a bad literal from any caller must clamp
            // rather than trap: out-of-`Int`-range JSON numerals decode as `.double`.
            AgentMCPToolHelpers.saturatingInt(fromDouble: doubleValue)
        case let .string(stringValue):
            Int(stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            nil
        }
        guard let parsed else {
            throw MCPError.invalidParams("\(name) must be an integer.")
        }
        return min(max(parsed, minValue), maxValue)
    }

    /// Resolves agent, model, and reasoning effort from pre-resolved selection + raw args.
    func resolvedModelAndEffort(
        agentRaw: String?,
        modelRaw: String?,
        args: [String: Value]
    ) -> (agent: String?, model: String?, effort: String?) {
        let explicitEffort = normalizedString(args["reasoning_effort"])
        if let explicitEffort {
            return (agentRaw, modelRaw, explicitEffort)
        }
        let extracted = AgentExternalMCPRunStarter.extractReasoningEffort(from: modelRaw)
        return (agentRaw, extracted.model, extracted.effort)
    }

    // MARK: - Delegated helpers (via AgentMCPToolHelpers)

    func requireNonEmptyString(_ value: Value?, name: String) throws -> String {
        try AgentMCPToolHelpers.requireNonEmptyString(value, name: name)
    }

    func normalizedString(_ value: Value?) -> String? {
        AgentMCPToolHelpers.normalizedString(value)
    }
}
