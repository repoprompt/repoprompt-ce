import Combine
import Foundation
import MCP
import OSLog
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPToolOutput
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

extension AgentModeViewModel {
    // MARK: - MCP Control Plane

    // The methods below service the MCP agent control plane (agent_run / agent_manage tools).
    // They are grouped here to make the control-plane boundary explicit.
    //
    // Related:
    // - Tool service:  Services/MCP/Agent/AgentRunMCPToolService.swift
    // - Tool service:  Services/MCP/Agent/AgentManageMCPToolService.swift
    // - Session store: Services/MCP/Agent/AgentRunSessionStore.swift
    // - Snapshot:      Services/MCP/Agent/AgentRunMCPSnapshot.swift
    // - Shared helpers: Services/MCP/Agent/AgentMCPToolHelpers.swift

    func teardownMCPControl(
        for session: TabSession,
        cleanupSessionStore: Bool,
        publishChanges: Bool = true,
        deactivateLiveControlContext: Bool = true,
        publishDetachedControlChange: Bool = true
    ) async {
        codexCoordinator.handleMCPControlReset(
            for: session,
            reason: "Codex queued follow-up was cancelled because MCP control was torn down."
        )
        session.mcpControlActivationGeneration &+= 1
        let context = session.mcpControlContext
        // Detach observers and local cleanup before suspension; an activation installed while
        // exact external resources drain must not be cleared by the old teardown's continuation.
        // Defensive: ensure permission profile is reset even if deactivation
        // was skipped (e.g. context was already nil during tab close).
        session.permissionProfile = .userConfigured
        if publishChanges, session.tabID == currentTabID {
            updatePermissionBindingState(from: session)
        }
        session.mcpStateObservationCancellable?.cancel()
        session.mcpStateObservationCancellable = nil
        // The provider-permission listener belongs to the live target session, not MCP control.
        // Managed Codex logout tears MCP control down without removing the watched target.
        session.mcpControlCleanupTask?.cancel()
        session.mcpControlCleanupTask = nil
        session.mcpFollowUpRunPending = false
        if let context {
            if deactivateLiveControlContext {
                await mcpRuntime.deactivateControlContext(
                    session: session, expectedContext: context,
                    approvalStore: applyEditsApprovalStore, cleanupRegistration: cleanupSessionStore,
                    publishChanges: publishDetachedControlChange
                )
            } else if cleanupSessionStore {
                await AgentRunSessionStore.cleanup(registration: context.registration)
            }
        }
    }

    func publishMCPStateChange(for session: TabSession) {
        mcpRuntime.handleObservedMCPStateChange(for: session)
    }

    func wakeCurrentMCPWaitersForSteeringRequestFireAndForget(
        for session: TabSession,
        steeringMessage: String?,
        source: String,
        scope: AgentSessionRuntimeStore.Scope? = nil
    ) {
        let originalScope = scope ?? runtimeSessionStore
        guard let snapshot = originalScope.mcp.mcpSnapshot(for: session),
              let context = session.mcpControlContext
        else {
            Self.steeringDebugLog("[AgentRunSteeringWake] skip fire wake: missing snapshot/control context source=\(source) tab=\(session.tabID) runState=\(session.runState.rawValue)")
            return
        }
        let tabID = session.tabID
        let steeringOriginIdentity = activeRunSteeringOriginIdentity(for: session)
        Task { @MainActor [weak self, weak session] in
            guard let self,
                  let session,
                  originalScope.mcp.mcpControlContextMatches(
                      tabID: tabID,
                      sessionID: snapshot.sessionID,
                      activationID: context.activationID,
                      registration: context.registration
                  )
            else {
                Self.steeringDebugLog("[AgentRunSteeringWake] skip fire wake: control context mismatch source=\(source) sessionID=\(snapshot.sessionID) tab=\(tabID)")
                return
            }
            let originRunID = steeringOriginIdentity.flatMap {
                self.validatedSteeringOriginRunID($0, session: session, in: originalScope)
            }
            Self.steeringDebugLog("[AgentRunSteeringWake] fire wake current waiters source=\(source) sessionID=\(snapshot.sessionID) tab=\(tabID) status=\(snapshot.status.rawValue)")
            await AgentRunSessionStore.wakeCurrentWaiters(
                snapshot,
                cursor: .init(registration: context.registration, epoch: context.currentEpoch),
                reason: .steeringRequested,
                steeringMessage: steeringMessage,
                steeringOriginRunID: originRunID
            )
            await Task.yield()
            Self.steeringDebugLog("[AgentRunSteeringWake] fire wake yielded source=\(source) sessionID=\(snapshot.sessionID) tab=\(tabID)")
        }
    }

    private func wakeCurrentMCPWaitersForSteeringRequest(
        for session: TabSession,
        steeringMessage: String?,
        steeringOriginRunID: UUID?,
        mcp: AgentSessionMCPRuntime
    ) async {
        guard let (snapshot, context) = mcp.currentSteeringSnapshot(for: session, operation: "wake") else { return }
        Self.steeringDebugLog("[AgentRunSteeringWake] waking current agent_run waiters reason=steering_requested sessionID=\(snapshot.sessionID) tab=\(session.tabID) status=\(snapshot.status.rawValue) runState=\(session.runState.rawValue)")
        await AgentRunSessionStore.wakeCurrentWaiters(
            snapshot,
            cursor: .init(registration: context.registration, epoch: context.currentEpoch),
            reason: .steeringRequested,
            steeringMessage: steeringMessage,
            steeringOriginRunID: steeringOriginRunID
        )
    }

    /// Whether the given tab is currently MCP-controlled (reactive via `mcpControlledTabIDs`).
    func isMCPControlled(tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        return mcpControlledTabIDs.contains(tabID)
    }

    func withMCPRunEpochTransition<T>(
        sessionID: UUID,
        kind: AgentRunEpochTransitionKind,
        operation: () async throws -> T
    ) async throws -> T {
        guard let command = try runtimeCommand(sessionID: sessionID) else {
            throw MCPError.invalidParams("The requested agent run is no longer active.")
        }
        return try await command.writer.scope.mcp.withEpochTransition(command: command, kind: kind, operation: operation)
    }

    func mcpSnapshot(sessionID: UUID) -> AgentRunMCPSnapshot? {
        guard let session = mcpRuntime.controlRead(sessionID: sessionID).session else { return nil }
        return mcpRuntime.mcpReadSnapshot(for: session)
    }

    func mcpSnapshot(registration: AgentRunSessionStore.Registration) -> AgentRunMCPSnapshot? {
        guard let cursor = mcpRuntime.waitCursor(sessionID: registration.sessionID),
              cursor.registration == registration
        else {
            return nil
        }
        return mcpSnapshot(cursor: cursor)
    }

    func mcpSnapshot(cursor: AgentRunSessionStore.WaitCursor) -> AgentRunMCPSnapshot? {
        guard let session = mcpRuntime.controlRead(sessionID: cursor.registration.sessionID, registration: cursor.registration).session,
              let context = session.mcpControlContext,
              context.registration == cursor.registration,
              context.currentEpoch == cursor.epoch
        else {
            return nil
        }
        return mcpRuntime.mcpReadSnapshot(for: session)
    }

    /// Resolves a session reference (UUID string only) against live sessions first,
    /// then falls back to persisted lookup. Returns nil if not found.
    func mcpResolveSessionID(
        reference: String,
        workspace: WorkspaceModel
    ) async throws -> UUID? {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let parsedUUID = UUID(uuidString: trimmed) else { return nil }

        // Check live sessions
        if let liveSession = sessions.values.first(where: { $0.activeAgentSessionID == parsedUUID }) {
            if liveSession.mcpControlContext?.sessionID == parsedUUID
                || workspace.composeTabs.contains(where: {
                    $0.id == liveSession.tabID && $0.activeAgentSessionID == parsedUUID
                })
            {
                return parsedUUID
            }
        }
        // Check workspace compose tabs
        if workspace.composeTabs.contains(where: { $0.activeAgentSessionID == parsedUUID }) {
            return parsedUUID
        }
        // Check session index
        if ownerValidatedSessionIndex[parsedUUID] != nil,
           sessionIndexStore.sessionIndexOwner?.workspaceID == workspace.id
        {
            return parsedUUID
        }
        // Fall back to persisted
        let resolved = try await AgentSessionDataService.shared.resolveAgentSessionID(
            reference: trimmed,
            for: workspace
        )
        #if DEBUG
            await test_afterMCPPersistedSessionResolution?(workspace.id)
        #endif
        guard workspaceManager?.activeWorkspaceID == workspace.id else {
            throw MCPError.invalidParams(
                "The active workspace changed while the Agent session reference was resolved."
            )
        }
        return resolved
    }

    func requireCurrentMCPWorkspaceTarget(
        _ target: MCPSessionTarget,
        expectedWorkspaceID: UUID,
        allowMatchingControlledSession: Bool = false
    ) throws {
        guard workspaceManager?.activeWorkspaceID == expectedWorkspaceID,
              let sessionID = target.sessionID,
              let session = sessions[target.tabID],
              session.activeAgentSessionID == sessionID
        else {
            throw MCPError.invalidParams(
                "The active workspace or Agent session target changed before the operation completed."
            )
        }
        if let handle = target.creationHandle {
            guard handle.session === session, freshSessionCreationIsCurrent(handle) else {
                throw PersistentBindingMutationError.staleTransition
            }
        } else if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        if allowMatchingControlledSession,
           session.mcpControlContext?.sessionID == sessionID
        {
            return
        }
        guard workspaceManager?.workspaces.first(where: {
            $0.id == expectedWorkspaceID
        })?.composeTabs.contains(where: {
            $0.id == target.tabID && $0.activeAgentSessionID == sessionID
        }) == true else {
            throw MCPError.invalidParams(
                "The Agent session target is no longer owned by the expected workspace."
            )
        }
        try requireCurrentAgentSessionLifecycleAdmission(target)
    }

    struct MCPWorkspaceTargetAuthority {
        let target: MCPSessionTarget
        let expectedWorkspaceID: UUID
        let allowMatchingControlledSession: Bool
    }

    func mcpValidateAgentRunSpawnAllowed(
        sourceTabID: UUID?,
        isExploreOnly: Bool = false
    ) throws {
        guard let sourceTabID, let sourceSession = sessions[sourceTabID] else { return }
        if let message = sourceSession.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        guard let controlContext = sourceSession.mcpControlContext else { return }
        if isExploreOnly, controlContext.taskLabelKind == .explore {
            throw MCPError.invalidParams("Explore agents cannot start additional explore agents.")
        }
        // Top-level MCP sessions (no parent) may spawn sub-agents.
        guard sourceSession.parentSessionID != nil else {
            return
        }
        if isExploreOnly {
            return
        }
        throw MCPError.invalidParams(
            "Sub-agents cannot start additional agent runs. Only top-level MCP-started agent sessions may spawn sub-agents; sub-agents with an engineer, pair, or design task role may start read-only explore children with agent_explore."
        )
    }

    func mcpSpawnParentSessionID(sourceTabID: UUID?) -> UUID? {
        guard let sourceTabID, let sourceSession = sessions[sourceTabID],
              sourceSession.qualifiedRestorationReadiness.isAuthoritative,
              sourceSession.operationAdmissionFailureMessage == nil else { return nil }
        return sourceSession.activeAgentSessionID
    }

    func mcpReconcileRoutedSpawnWorktreeBindings(
        sourceTabID: UUID,
        expectedParentSessionID: UUID,
        target: MCPSessionTarget
    ) throws -> [AgentSessionWorktreeBinding] {
        guard let sourceSession = sessions[sourceTabID] else {
            throw MCPError.invalidParams(
                "agent_run.start could not find the routed source Agent session for worktree inheritance."
            )
        }
        guard sourceSession.activeAgentSessionID == expectedParentSessionID else {
            throw MCPError.invalidParams(
                "agent_run.start routed source Agent session identity changed before worktree inheritance."
            )
        }
        let expectedBindings = sourceSession.worktreeBindings
        if !expectedBindings.isEmpty,
           let controlContext = sourceSession.mcpControlContext
        {
            guard controlContext.sessionID == expectedParentSessionID else {
                throw MCPError.invalidParams(
                    "agent_run.start routed source MCP control context changed before worktree inheritance."
                )
            }
        }
        guard sourceSession.hasLoadedPersistedState else {
            throw MCPError.invalidParams(
                "agent_run.start cannot inherit worktree bindings before the routed source Agent session is hydrated."
            )
        }
        guard let targetSessionID = target.sessionID,
              let targetSession = sessions[target.tabID],
              targetSession.activeAgentSessionID == targetSessionID,
              targetSession.parentSessionID == expectedParentSessionID
        else {
            throw MCPError.invalidParams(
                "agent_run.start could not validate the routed child Agent session for worktree inheritance."
            )
        }

        if targetSession.worktreeBindings.isEmpty {
            _ = commitWorktreeBindings(expectedBindings, to: targetSession)
        } else if targetSession.worktreeBindings != expectedBindings {
            throw MCPError.invalidParams(
                "agent_run.start child worktree bindings conflict with the routed source session."
            )
        }
        return expectedBindings
    }

    func mcpRequireRoutedSpawnWorktreeBindings(
        _ expectedBindings: [AgentSessionWorktreeBinding],
        expectedParentSessionID: UUID,
        target: MCPSessionTarget
    ) throws {
        guard let targetSessionID = target.sessionID,
              let targetSession = sessions[target.tabID],
              targetSession.activeAgentSessionID == targetSessionID,
              targetSession.parentSessionID == expectedParentSessionID,
              targetSession.worktreeBindings == expectedBindings
        else {
            throw MCPError.invalidParams(
                "agent_run.start child worktree bindings changed before provider startup."
            )
        }
    }

    func mcpReconcileExplicitTabSpawnWorktreeBindings(
        sourceTabID: UUID,
        expectedSourceSessionID: UUID,
        expectedBindings: [AgentSessionWorktreeBinding],
        target: MCPSessionTarget
    ) throws {
        guard let sourceSession = sessions[sourceTabID],
              sourceSession.activeAgentSessionID == expectedSourceSessionID
        else {
            throw MCPError.invalidParams(
                "agent_run.start could not validate the explicit-tab source Agent session for worktree inheritance."
            )
        }
        guard sourceSession.hasLoadedPersistedState else {
            throw MCPError.invalidParams(
                "agent_run.start cannot inherit worktree bindings before the explicit-tab source Agent session is hydrated."
            )
        }
        guard sourceSession.worktreeBindings == expectedBindings else {
            throw MCPError.invalidParams(
                "agent_run.start explicit-tab source worktree bindings changed after launch capture."
            )
        }
        guard let targetSessionID = target.sessionID,
              let targetSession = sessions[target.tabID],
              targetSession.activeAgentSessionID == targetSessionID,
              targetSession.parentSessionID == nil
        else {
            throw MCPError.invalidParams(
                "agent_run.start could not validate the top-level target Agent session for explicit-tab worktree inheritance."
            )
        }

        if targetSession.worktreeBindings.isEmpty {
            _ = commitWorktreeBindings(expectedBindings, to: targetSession)
        } else if targetSession.worktreeBindings != expectedBindings {
            throw MCPError.invalidParams(
                "agent_run.start target worktree bindings conflict with the explicit-tab source session."
            )
        }
    }

    func mcpRequireExplicitTabSpawnWorktreeBindings(
        sourceTabID: UUID,
        expectedSourceSessionID: UUID,
        expectedBindings: [AgentSessionWorktreeBinding],
        target: MCPSessionTarget
    ) throws {
        guard let sourceSession = sessions[sourceTabID],
              sourceSession.activeAgentSessionID == expectedSourceSessionID,
              sourceSession.hasLoadedPersistedState,
              sourceSession.worktreeBindings == expectedBindings
        else {
            throw MCPError.invalidParams(
                "agent_run.start explicit-tab source Agent session or worktree bindings changed before provider startup."
            )
        }
        guard let targetSessionID = target.sessionID,
              let targetSession = sessions[target.tabID],
              targetSession.activeAgentSessionID == targetSessionID,
              targetSession.parentSessionID == nil,
              targetSession.worktreeBindings == expectedBindings
        else {
            throw MCPError.invalidParams(
                "agent_run.start top-level target worktree bindings changed before provider startup."
            )
        }
    }

    func applySpawnParentSessionID(
        _ parentSessionID: UUID?,
        to session: TabSession,
        inheritWorktreeBindings: Bool = true,
        creationHandle: AgentSessionCreationHandle? = nil
    ) {
        guard (try? requireSessionConfigurationAdmission(session, creationHandle: creationHandle)) != nil,
              let parentSessionID,
              let sessionID = session.activeAgentSessionID
        else {
            return
        }
        let assignedParent: Bool
        let effectiveParentSessionID: UUID
        if let existingParentSessionID = session.parentSessionID {
            effectiveParentSessionID = existingParentSessionID
            assignedParent = false
        } else {
            guard sessionID != parentSessionID else { return }
            session.parentSessionID = parentSessionID
            effectiveParentSessionID = parentSessionID
            assignedParent = true
        }
        guard sessionID != effectiveParentSessionID else { return }
        repairSpawnParentSessionIndex(
            for: session,
            sessionID: sessionID,
            parentSessionID: effectiveParentSessionID
        )
        rebuildAgentSessionLinkSubagentCensus()
        let didCopyParentWorktreeBindings = assignedParent
            && inheritWorktreeBindings
            && copyParentWorktreeBindingsIfNeeded(parentSessionID: effectiveParentSessionID, to: session)
        let didRefreshMCPPermissionProfile = assignedParent
            && refreshMCPPermissionProfileIfNeeded(for: session)
        #if DEBUG
            perfRecorder.event("mcp.routing.applySpawnParentSessionID", tabID: session.tabID, fields: [
                "sessionID": sessionID.uuidString,
                "parentSessionID": effectiveParentSessionID.uuidString,
                "assignedParent": String(assignedParent),
                "inheritWorktreeBindings": String(inheritWorktreeBindings),
                "copiedWorktreeBindings": String(didCopyParentWorktreeBindings),
                "refreshedPermissionProfile": String(didRefreshMCPPermissionProfile),
                "taskLabel": session.mcpControlContext?.taskLabelKind?.rawValue ?? "nil",
                "originatingConnectionID": session.mcpControlContext?.originatingConnectionID?.uuidString ?? "nil"
            ])
        #endif
        if session.tabID == currentTabID {
            updatePermissionBindingState(from: session)
        }
        if didCopyParentWorktreeBindings {
            syncComposerUIState(tabID: session.tabID)
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
        syncSidebarUIState(refresh: true, reason: .parentRepair)
        if assignedParent || didCopyParentWorktreeBindings || didRefreshMCPPermissionProfile {
            persistenceRuntime.scheduleSave(for: session.tabID)
        }
    }

    @discardableResult
    private func copyParentWorktreeBindingsIfNeeded(parentSessionID: UUID, to session: TabSession) -> Bool {
        guard session.worktreeBindings.isEmpty,
              let parentSession = try? authoritativeLiveSession(for: parentSessionID),
              !parentSession.worktreeBindings.isEmpty
        else {
            return false
        }
        session.worktreeBindings = parentSession.worktreeBindings
        session.isDirty = true
        updateWorktreeBindingSummariesInIndex(for: session)
        return true
    }

    private func repairSpawnParentSessionIndex(
        for session: TabSession,
        sessionID: UUID,
        parentSessionID: UUID
    ) {
        if let existingEntry = ownerValidatedSessionIndex[sessionID] {
            let repairedEntry = AgentSessionIndexEntry(
                id: existingEntry.id,
                tabID: session.tabID,
                name: existingEntry.name,
                lastUserMessageAt: existingEntry.lastUserMessageAt,
                savedAt: existingEntry.savedAt,
                lastRunStateRaw: existingEntry.lastRunStateRaw,
                itemCount: existingEntry.itemCount,
                agentKindRaw: existingEntry.agentKindRaw,
                agentModelRaw: existingEntry.agentModelRaw,
                agentReasoningEffortRaw: existingEntry.agentReasoningEffortRaw,
                acpModelParameterSelections: existingEntry.acpModelParameterSelections,
                autoEditEnabled: existingEntry.autoEditEnabled,
                autoWakeOnOversightUpdates: existingEntry.autoWakeOnOversightUpdates,
                agentSessionLinkAutoWakeTargetSessionIDs: existingEntry.agentSessionLinkAutoWakeTargetSessionIDs,
                routineWakeIntervalEnabled: existingEntry.routineWakeIntervalEnabled,
                routineWakeIntervalSeconds: existingEntry.routineWakeIntervalSeconds,
                periodicIdleWakeEnabled: existingEntry.periodicIdleWakeEnabled,
                periodicIdleWakeIntervalSeconds: existingEntry.periodicIdleWakeIntervalSeconds,
                parentSessionID: parentSessionID,
                createdByOverseerSessionID: existingEntry.createdByOverseerSessionID,
                organizationalParentID: existingEntry.organizationalParentID,
                delegationScopeID: existingEntry.delegationScopeID,
                hasUnknownConversationContent: existingEntry.hasUnknownConversationContent,
                isMCPOriginated: existingEntry.isMCPOriginated || session.isMCPOriginated,
                worktreeBindingSummaries: existingEntry.worktreeBindingSummaries,
                activeWorktreeMergeSummaries: existingEntry.activeWorktreeMergeSummaries,
                originWorkflowID: existingEntry.originWorkflowID,
                originWorkflowDisplayName: existingEntry.originWorkflowDisplayName,
                lastRunStartedAt: existingEntry.lastRunStartedAt
            )
            guard repairedEntry != existingEntry else { return }
            applyLocalSessionIndexUpsert(repairedEntry)
            return
        }
        upsertSessionIndex(
            sessionID: sessionID,
            tabID: session.tabID,
            name: resolvedSessionDisplayName(for: session.tabID),
            lastUserMessageAt: session.lastUserMessageAt,
            savedAt: session.lastActivityAt,
            lastRunStateRaw: session.runState.rawValue,
            itemCount: max(session.transcriptCanonicalVisibleRowCount, session.items.count),
            agentKindRaw: session.selectedAgent.rawValue,
            agentModelRaw: session.selectedModelRaw,
            agentReasoningEffortRaw: session.persistedReasoningEffortRaw,
            autoEditEnabled: session.autoEditEnabled,
            autoWakeOnOversightUpdates: session.oversight.autoWakeOnUpdates,
            agentSessionLinkAutoWakeTargetSessionIDs: session.oversight.autoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: session.oversight.routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: session.oversight.routineWakeIntervalSeconds,
            periodicIdleWakeEnabled: session.oversight.periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: session.oversight.periodicIdleWakeIntervalSeconds,
            parentSessionID: parentSessionID,
            isMCPOriginated: session.isMCPOriginated
        )
    }

    func mcpConfigureSession(
        tabID: UUID,
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String?,
        modelParameterSelections: [ACPModelParameterSelection] = [],
        requireInactiveRunState: Bool = false,
        expectedTarget: PersistentBindingTransitionToken? = nil,
        validateDispatch: (@MainActor () throws -> Void)? = nil,
        workspaceAuthority: MCPWorkspaceTargetAuthority? = nil,
        creationHandle: AgentSessionCreationHandle? = nil
    ) async throws {
        if let expectedTarget, !persistentBindingTransitionIsCurrent(expectedTarget) {
            throw MCPError.invalidParams("The agent session binding changed before model configuration.")
        }
        let session = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: creationHandle == nil)
        let expectedSessionID = session.activeAgentSessionID
        let configurationBindingToken = session.currentRestorationBindingToken
        func requireConfigurationAdmission() throws {
            try validateDispatch?()
            try requireSessionConfigurationAdmission(session, creationHandle: creationHandle)
            guard sessions[tabID] === session,
                  session.currentRestorationBindingToken == configurationBindingToken
            else {
                throw MCPError.invalidParams("The Agent session changed during model configuration.")
            }
            guard requireInactiveRunState || !modelParameterSelections.isEmpty else { return }
            guard sessions[tabID] === session,
                  session.activeAgentSessionID == expectedSessionID,
                  !session.bindingTransitionInProgress,
                  expectedTarget.map(persistentBindingTransitionIsCurrent) ?? true
            else {
                throw MCPError.invalidParams("The agent session binding changed before model configuration.")
            }
            guard !session.runState.isActive else {
                throw MCPError.invalidParams("Cannot change model settings while this session is actively running.")
            }
        }
        func requireConfigurationAuthority() throws {
            try requireConfigurationAdmission()
            if let workspaceAuthority {
                try requireCurrentMCPWorkspaceTarget(
                    workspaceAuthority.target,
                    expectedWorkspaceID: workspaceAuthority.expectedWorkspaceID,
                    allowMatchingControlledSession: workspaceAuthority.allowMatchingControlledSession
                )
            }
        }
        try requireConfigurationAuthority()
        let normalized = normalizedSelection(
            agentRaw: agentRaw ?? session.selectedAgent.rawValue,
            modelRaw: modelRaw ?? session.selectedModelRaw,
            preserveUnavailableAgent: true
        )
        let beforeCommit: (() async -> Void)?
        #if DEBUG
            beforeCommit = test_beforeMCPSelectionCommit
        #else
            beforeCommit = nil
        #endif
        let previousPermissionProfile = session.permissionProfile
        let previousParameters = session.acpModelParameterSelections
        try await runtimeHost.configureMCPModel(
            for: session, selection: normalized, reasoningEffortRaw: reasoningEffortRaw,
            parameters: modelParameterSelections, beforeCommit: beforeCommit,
            requireAdmission: requireConfigurationAuthority
        )
        if tabID == currentTabID {
            if session.permissionProfile != previousPermissionProfile {
                updatePermissionBindingState(from: session)
            }
            if session.acpModelParameterSelections != previousParameters {
                syncComposerUIState()
                syncRunInteractionUIState()
            }
        }
        if tabID == currentTabID {
            applySessionToBindings(session)
        }
        if session.activeAgentSessionID != nil {
            persistenceRuntime.scheduleSave(for: tabID)
        }
        mcpRuntime.handleObservedMCPStateChange(for: session)
    }

    func usesSubagentPermissionPolicy(_ session: TabSession) -> Bool {
        session.parentSessionID != nil || session.mcpControlContext != nil || session.isMCPOriginated
    }

    private func permissionProfileForMCPActivation(session: TabSession) -> AgentPermissionProfile {
        providerBindingService.permissionProfileForMCPActivation(
            isSubagent: usesSubagentPermissionPolicy(session),
            provider: session.selectedAgent.providerBindingID
        )
    }

    @discardableResult
    private func refreshMCPPermissionProfileIfNeeded(for session: TabSession) -> Bool {
        guard session.mcpControlContext != nil else { return false }
        let nextProfile = permissionProfileForMCPActivation(session: session)
        guard session.permissionProfile != nextProfile else { return false }
        session.permissionProfile = nextProfile
        if session.tabID == currentTabID {
            updatePermissionBindingState(from: session)
        }
        return true
    }

    /// Stages a launching tab's immutable review snapshot for the exact current child activation.
    /// Source/target provenance failures are retained on the context so non-review Agent work may
    /// continue, but a later delegated review cannot silently package the child tab instead.
    func mcpStageAgentRunOracleReviewSource(
        _ source: AgentRunOracleReviewSource,
        targetTabID: UUID,
        targetSessionID: UUID,
        expectedParentSessionID: UUID?
    ) throws {
        guard let session = sessions[targetTabID],
              session.activeAgentSessionID == targetSessionID,
              session.mcpControlContext?.sessionID == targetSessionID
        else {
            throw AgentRunOracleReviewUnavailableReason.targetActivationMismatch
        }
        guard let targetWorkspaceID = workspaceManager?.activeWorkspace?.id else {
            throw AgentRunOracleReviewUnavailableReason.targetWorkspaceMismatch
        }

        try mcpRuntime.stageAgentRunOracleReviewSource(
            source, session: session, sessionID: targetSessionID,
            workspaceID: targetWorkspaceID, expectedParentSessionID: expectedParentSessionID
        )
    }

    func mcpDelegatedAgentRunOracleReviewContext(
        tabID: UUID, workspaceID: UUID, sessionID: UUID, runID: UUID
    ) throws -> DelegatedAgentRunOracleReviewContext? {
        try mcpRuntime.mcpDelegatedAgentRunOracleReviewContext(tabID: tabID, workspaceID: workspaceID, sessionID: sessionID, runID: runID)
    }

    func mcpHasAgentRunOracleReviewContextExpectation(tabID: UUID) -> Bool {
        mcpRuntime.mcpHasAgentRunOracleReviewContextExpectation(tabID: tabID)
    }

    @discardableResult
    func mcpActivateControlContext(
        forTabID tabID: UUID,
        sessionID: UUID,
        originatingConnectionID: UUID?,
        taskLabelKind: AgentModelCatalog.TaskLabelKind? = nil,
        startPending: Bool = false,
        markSessionAsMCPOriginated: Bool = true,
        requireInactiveRunState: Bool = false,
        creationHandle: AgentSessionCreationHandle? = nil
    ) async throws -> AgentMCPControlContext {
        let admittedWindow = WindowStatesManager.shared.window(withID: windowID)
        var residentActivationTarget: MCPResidentTarget? = nil
        if creationHandle == nil {
            residentActivationTarget = try await mcpPreflightResidentActivation(sessionID: sessionID, admittedWindow: admittedWindow)
        }
        let session = await ensureSessionReady(tabID: tabID)
        guard sessions[tabID] === session,
              session.activeAgentSessionID == sessionID,
              !session.bindingTransitionInProgress
        else {
            throw MCPError.invalidParams("The requested agent session binding changed before MCP control activation.")
        }
        try requireSessionConfigurationAdmission(session, creationHandle: creationHandle)
        guard let activationCommand = try runtimeCommand(
            sessionID: sessionID, requirement: creationHandle.map { .creation($0) } ?? .restored
        ), activationCommand.writer.session === session else {
            throw PersistentBindingMutationError.staleTransition
        }
        let activationWriter = activationCommand.writer
        if requireInactiveRunState, session.runState.isActive {
            throw MCPError.invalidParams(
                "The requested agent session is already running and cannot be reactivated for inactive MCP control."
            )
        }
        if let residentActivationTarget {
            try mcpRequireResidentActivationFence(residentActivationTarget)
        }
        if creationHandle == nil, residentActivationTarget == nil, Self.isMCPResidentAppOwned(session) {
            residentActivationTarget = try await mcpPreflightResidentActivation(sessionID: sessionID, admittedWindow: admittedWindow)
            guard residentActivationTarget?.session === session else {
                throw MCPError.invalidParams(Self.mcpResidentTargetError)
            }
        }
        let activationBindingToken = session.currentRestorationBindingToken
        func requireActivationOwner() throws {
            guard activationCommand.isCurrent else {
                throw MCPError.invalidParams("The requested agent session writer changed during MCP control activation.")
            }
            guard sessions[tabID] === session,
                  session.currentRestorationBindingToken == activationBindingToken
            else {
                throw MCPError.invalidParams(Self.mcpResidentTargetError)
            }
            try requireSessionConfigurationAdmission(session, creationHandle: creationHandle)
            if creationHandle == nil {
                try mcpRequireActivationOwnerFence(
                    residentActivationTarget, session: session, ownership: .resident
                )
            }
        }
        try requireActivationOwner()
        // A new control activation owns a new launch lifecycle. Never retain review state from a
        // prior activation, including direct/source-equals-target starts that do not stage anew.
        mcpRuntime.mcpRemoveAgentRunOracleReviewContexts(sessionID: sessionID)
        let existingContext = session.mcpControlContext
        let activationID = UUID()
        if existingContext != nil {
            codexCoordinator.handleMCPControlReset(
                for: session,
                reason: "Codex queued follow-up was cancelled because MCP control was replaced."
            )
        }
        if let existingSessionID = existingContext?.sessionID,
           existingSessionID != sessionID
        {
            await mcpDeactivateControlContext(
                sessionID: existingSessionID,
                cleanupSessionStore: true
            )
        }
        try requireActivationOwner()
        let controlGenerationBeforeRetirement = session.mcpControlActivationGeneration
        await codexCoordinator.awaitCodexComputerUseRetirement(for: session.tabID)
        guard sessions[tabID] === session,
              session.activeAgentSessionID == sessionID,
              !session.bindingTransitionInProgress,
              session.mcpControlActivationGeneration == controlGenerationBeforeRetirement
        else {
            throw MCPError.invalidParams("The requested agent session binding changed before MCP control activation.")
        }
        if requireInactiveRunState, session.runState.isActive {
            throw MCPError.invalidParams(
                "The requested agent session became active before MCP control activation."
            )
        }
        try requireActivationOwner()
        return try await activationWriter.scope.mcp.activateControlContext(
            command: activationCommand, activationID: activationID,
            originatingConnectionID: originatingConnectionID, taskLabelKind: taskLabelKind,
            startPending: startPending, markSessionAsMCPOriginated: markSessionAsMCPOriginated,
            requireInactiveRunState: requireInactiveRunState,
            resources: .init(
                approvalStore: applyEditsApprovalStore,
                approvalScope: applyEditsScope(for: tabID),
                providerBindings: providerBindingService,
                perfRecorder: perfRecorder
            ),
            revalidateAdmission: { ownership in
                try self.requireSessionConfigurationAdmission(session, creationHandle: creationHandle)
                if creationHandle == nil {
                    try self.mcpRequireActivationOwnerFence(residentActivationTarget, session: session, ownership: ownership)
                }
            }
        )
    }

    func mcpDeactivateControlContext(
        sessionID: UUID,
        cleanupSessionStore: Bool = false
    ) async {
        mcpRuntime.mcpRemoveAgentRunOracleReviewContexts(sessionID: sessionID)
        guard let session = mcpRuntime.controlSessionForTeardown(sessionID: sessionID),
              let context = session.mcpControlContext,
              context.sessionID == sessionID
        else {
            return
        }

        await mcpRuntime.deactivateControlContext(
            session: session, expectedContext: context,
            approvalStore: applyEditsApprovalStore, cleanupRegistration: cleanupSessionStore
        )
    }

    /// Failed resume attempts may release only the activation they created.
    /// Detach local ownership before suspension; later cleanup names the exact
    /// registration, so it cannot clear a successor installed while awaiting.
    func mcpDeactivateOwnedControlContext(
        sessionID: UUID,
        expectedContext: AgentMCPControlContext
    ) async -> Bool {
        guard let session = mcpRuntime.controlSessionForTeardown(sessionID: sessionID),
              let context = session.mcpControlContext,
              context.writerIdentity == expectedContext.writerIdentity,
              context.activationID == expectedContext.activationID,
              context.registration == expectedContext.registration,
              !session.runState.isActive
        else { return false }
        return await mcpRuntime.deactivateControlContext(
            session: session, expectedContext: context,
            approvalStore: applyEditsApprovalStore, cleanupRegistration: true, requireInactive: true
        )
    }

    @discardableResult
    func mcpCleanupReactivatedControlContextIfCurrent(
        sessionID: UUID,
        activationID: UUID,
        registration: AgentRunSessionStore.Registration,
        reactivatedTarget: MCPSessionTarget?
    ) async -> Bool {
        guard let session = mcpRuntime.controlSessionForTeardown(sessionID: sessionID),
              let context = session.mcpControlContext,
              context.sessionID == sessionID,
              context.activationID == activationID,
              context.registration == registration
        else {
            return false
        }
        await mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
        if let reactivatedTarget {
            await mcpDiscardSessionTarget(reactivatedTarget)
        }
        return true
    }

    private func withMCPWorkflowOverride<T>(
        session: TabSession,
        workflow: AgentWorkflowDefinition?,
        operation: () throws -> T
    ) rethrows -> T {
        let previousWorkflow = session.selectedWorkflow
        let previousSelectedWorkflow = selectedWorkflow
        session.selectedWorkflow = workflow
        if session.tabID == currentTabID {
            selectedWorkflow = workflow
        }
        defer {
            session.selectedWorkflow = previousWorkflow
            if session.tabID == currentTabID {
                selectedWorkflow = previousSelectedWorkflow
            }
        }
        return try operation()
    }

    /// Awaits the Codex send acknowledgement and either returns the resolved delivery type
    /// or throws an MCP error if the send was dropped, stale, cancelled, or timed out.
    private func awaitCodexSteerAck(
        session: TabSession,
        attemptID: UUID
    ) async throws -> MCPInstructionDispatch {
        let state = await session.codexSteerAckTracker.awaitTerminalState(attemptID: attemptID)
        switch state {
        case .durablyQueued:
            return .queuedFollowUp
        case .steerAccepted, .startAccepted, .controlAccepted:
            return .dispatchedCodexTurn
        case .cancelled:
            if Task.isCancelled {
                throw CancellationError()
            }
            throw MCPError.invalidParams(
                state.failureDescriptionForMCP ?? "Codex steer was cancelled before it reached the active run."
            )
        case .failed, .stale, .timedOut:
            throw MCPError.internalError(
                state.failureDescriptionForMCP ?? "Codex steer was not confirmed by the provider."
            )
        }
    }

    struct ActiveRunSteeringOriginIdentity: Equatable {
        let tabID: UUID
        let runID: UUID
        let runAttemptID: UUID?
    }

    func activeRunSteeringOriginIdentity(
        for session: TabSession
    ) -> ActiveRunSteeringOriginIdentity? {
        guard let runID = session.runID else { return nil }
        return ActiveRunSteeringOriginIdentity(
            tabID: session.tabID,
            runID: runID,
            runAttemptID: session.activeRunAttemptID
        )
    }

    func validatedSteeringOriginRunID(
        _ identity: ActiveRunSteeringOriginIdentity,
        session: TabSession,
        in scope: AgentSessionRuntimeStore.Scope? = nil
    ) -> UUID? {
        let targetScope = scope ?? runtimeSessionStore
        guard targetScope.sessions[identity.tabID] === session,
              session.runState.isActive,
              session.runID == identity.runID,
              session.activeRunAttemptID == identity.runAttemptID
        else { return nil }
        return identity.runID
    }

    private struct MCPActiveDispatchWakeIdentity: Equatable {
        let tabID: UUID
        let sessionID: UUID
        let activationID: UUID
        let registration: AgentRunSessionStore.Registration
        let runID: UUID?
        let runAttemptID: UUID?
        let codexControllerInstanceID: ObjectIdentifier?
        let codexControllerGeneration: UUID?
        let claudeControllerInstanceID: ObjectIdentifier?
        let acpControllerInstanceID: ObjectIdentifier?
    }

    private func mcpActiveDispatchWakeIdentity(
        for session: TabSession,
        sessionID: UUID
    ) -> MCPActiveDispatchWakeIdentity? {
        guard let context = session.mcpControlContext,
              context.sessionID == sessionID
        else { return nil }
        return MCPActiveDispatchWakeIdentity(
            tabID: session.tabID,
            sessionID: sessionID,
            activationID: context.activationID,
            registration: context.registration,
            runID: session.runID,
            runAttemptID: session.activeRunAttemptID,
            codexControllerInstanceID: session.codexController.map(ObjectIdentifier.init),
            codexControllerGeneration: session.codexControllerGeneration,
            claudeControllerInstanceID: session.claudeController.map(ObjectIdentifier.init),
            acpControllerInstanceID: session.acpController.map(ObjectIdentifier.init)
        )
    }

    private func mcpActiveDispatchWakeIdentityMatches(
        _ identity: MCPActiveDispatchWakeIdentity,
        session: TabSession,
        in scope: AgentSessionRuntimeStore.Scope
    ) -> Bool {
        guard scope.sessions[identity.tabID] === session,
              session.runState.isActive,
              let context = session.mcpControlContext
        else { return false }
        return context.sessionID == identity.sessionID
            && context.activationID == identity.activationID
            && context.registration == identity.registration
            && session.runID == identity.runID
            && session.activeRunAttemptID == identity.runAttemptID
            && session.codexController.map(ObjectIdentifier.init) == identity.codexControllerInstanceID
            && session.codexControllerGeneration == identity.codexControllerGeneration
            && session.claudeController.map(ObjectIdentifier.init) == identity.claudeControllerInstanceID
            && session.acpController.map(ObjectIdentifier.init) == identity.acpControllerInstanceID
    }

    private func mcpActiveInstructionDispatchPlan(for session: TabSession) -> MCPActiveInstructionDispatchPlan {
        switch activeProviderSteeringRoute(for: session) {
        case .claudeNativeInterrupt:
            return MCPActiveInstructionDispatchPlan(
                delivery: .queuedClaudeInterrupt,
                codexAttemptID: nil,
                signalsDeliveryAfterDispatch: false
            )
        case .acpPrompt:
            return MCPActiveInstructionDispatchPlan(
                delivery: .queuedACPInterrupt,
                codexAttemptID: nil,
                signalsDeliveryAfterDispatch: false
            )
        case nil:
            break
        }
        if session.selectedAgent == .codexExec {
            return MCPActiveInstructionDispatchPlan(
                delivery: .dispatchedCodexTurn,
                codexAttemptID: session.codexSteerAckTracker.beginAttempt(),
                signalsDeliveryAfterDispatch: true
            )
        }
        return MCPActiveInstructionDispatchPlan(
            delivery: .queuedFollowUp,
            codexAttemptID: nil,
            signalsDeliveryAfterDispatch: true
        )
    }

    private func wakeMCPWaitersForActiveDispatch(
        delivery: MCPInstructionDispatch,
        session: TabSession,
        sessionID: UUID,
        steeringMessage: String,
        expectedIdentity: MCPActiveDispatchWakeIdentity? = nil,
        scope: AgentSessionRuntimeStore.Scope
    ) async -> Bool {
        guard delivery.isActiveRunDispatch else { return false }
        let runIDToWake = expectedIdentity?.runID ?? session.runID
        if let runID = runIDToWake,
           let mcpServer
        {
            await mcpServer.wakeAgentRunWaitersOwnedByActiveRun(
                runID: runID,
                source: "mcp-dispatch-parent-run",
                steeringMessage: steeringMessage,
                steeringOriginRunID: { [weak self, weak session] in
                    guard let self,
                          let session,
                          let expectedIdentity,
                          mcpActiveDispatchWakeIdentityMatches(expectedIdentity, session: session, in: scope)
                    else { return nil }
                    return expectedIdentity.runID
                },
                publicationForSessionID: { [publication = scope.mcp] childSessionID in
                    publication.waitPublication(sessionID: childSessionID)
                }
            )
        }
        if let expectedIdentity,
           !mcpActiveDispatchWakeIdentityMatches(expectedIdentity, session: session, in: scope)
        {
            Self.steeringDebugLog("[AgentRunSteeringWake] skip current wake: active dispatch identity changed after parent wake sessionID=\(sessionID)")
            return false
        }
        await wakeCurrentMCPWaitersForSteeringRequest(
            for: session,
            steeringMessage: steeringMessage,
            steeringOriginRunID: expectedIdentity?.runID,
            mcp: scope.mcp
        )
        await Task.yield()
        Self.steeringDebugLog("[AgentRunSteeringWake] mcpDispatch yielded after steering wake sessionID=\(sessionID)")
        return true
    }

    private func signalMCPInstructionDeliveredIfIdentityMatches(
        for session: TabSession,
        expectedIdentity: MCPActiveDispatchWakeIdentity?,
        scope: AgentSessionRuntimeStore.Scope
    ) async -> Bool {
        if let expectedIdentity,
           !mcpActiveDispatchWakeIdentityMatches(expectedIdentity, session: session, in: scope)
        {
            Self.steeringDebugLog("[AgentRunSteeringWake] skip instruction-delivered signal: active dispatch identity changed sessionID=\(expectedIdentity.sessionID)")
            return false
        }
        await scope.mcp.signalMCPInstructionDelivered(for: session)
        return true
    }

    private func startQueuedProviderSteeringForMCPDispatch(
        delivery: MCPInstructionDispatch,
        session: TabSession,
        scope: AgentSessionRuntimeStore.Scope
    ) async throws {
        var execution: AgentModeRunService? {
            scope.execution ?? (scope === runtimeSessionStore ? runService : nil)
        }
        switch delivery {
        case .queuedClaudeInterrupt:
            guard let execution,
                  await execution.submitQueuedClaudeSteeringIfSupported(session: session)
            else {
                throw MCPError.internalError(
                    "Claude steer could not be queued because the run is no longer ready for interruption."
                )
            }
        case .queuedACPInterrupt:
            guard let execution,
                  await execution.submitQueuedACPSteeringIfSupported(session: session)
            else {
                throw MCPError.internalError(
                    "ACP steer could not be queued because the run is no longer ready for interruption."
                )
            }
        default:
            break
        }
    }

    func mcpDispatchInstruction(
        sessionID: UUID,
        text: String,
        allowStartingRun: Bool,
        workflow: AgentWorkflowDefinition? = nil,
        nativePreparedTurn: NativeSlashPreparedUserTurn? = nil,
        preserveRoutedInitialEffort: Bool = false,
        preserveRequestedReasoningEffort: Bool = false,
        remoteAttachments: [AgentFileAttachment]? = nil,
        remoteInterviewFirst: Bool? = nil,
        validateInitialStart: (@MainActor () throws -> Void)? = nil
    ) async throws -> MCPInstructionDispatch {
        guard let originalWriter = mcpRuntime.controlledWriter(sessionID: sessionID),
              originalWriter.ownsPersistentClaim, !originalWriter.scope.isRetiring
        else {
            throw MCPError.invalidParams("The requested agent run is no longer active.")
        }
        let originalScope = originalWriter.scope
        let session = originalWriter.session
        func isOriginalDispatchWriterCurrent() -> Bool {
            // Control registration may outlive a restoration retry on the same claim.
            // Pre-dispatch submission still resolves input and the tab through this presenter.
            runtimeSessionStore === originalScope && originalScope.sessions[session.tabID] === session
                && originalWriter.ownsPersistentClaim && !originalScope.isRetiring
                && originalScope.mcp.controlledWriter(sessionID: sessionID)?.identity == originalWriter.identity
        }
        func requireOriginalDispatchWriter() throws {
            guard isOriginalDispatchWriterCurrent() else {
                throw MCPError.invalidParams("The session changed while choosing effort. Retry the turn.")
            }
        }
        if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        try validateInitialStart?()
        try requireOriginalDispatchWriter()
        let dispatchBindingToken = session.currentRestorationBindingToken
        guard session.autoEffortJudgmentID == nil else {
            throw MCPError.invalidParams("Auto effort is already choosing effort for this session. Retry after that turn starts.")
        }
        try Task.checkCancellation()
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty || remoteAttachments?.isEmpty == false else {
            throw MCPError.invalidParams("message is required.")
        }
        if let interaction = originalScope.mcp.mcpPendingInteraction(for: session),
           interaction.kind != .instruction
        {
            throw MCPError.invalidParams(
                "The run is waiting on \(interaction.kind.rawValue). Use agent_run.respond instead."
            )
        }

        // Preserve Model Router's effort on a router-owned first start. Auto effort may
        // judge other first starts and settled follow-ups; active steering keeps its effort.
        let judgesUserTurn = AutoEffortModelPolicy.shouldJudgeMCPUserTurn(
            isEnabled: !preserveRequestedReasoningEffort && modelRouterSettingsStore.autoEffortEnabled(),
            startsNewRun: allowStartingRun && !session.runState.isActive
                && !(session.runState == .waitingForUser && session.instructionContinuation != nil),
            hasPriorUserTurn: session.hasSentFirstMessage,
            isNativePreparedTurn: nativePreparedTurn != nil,
            preserveRoutedInitialEffort: preserveRoutedInitialEffort
        )
        let autoEffortChoice = judgesUserTurn
            ? await chooseAutoEffortForUserTurn(text: trimmedText, session: session, workflow: workflow, isCurrent: {
                isOriginalDispatchWriterCurrent() && session.currentRestorationBindingToken == dispatchBindingToken
            })
            : nil
        let autoEffortSelection = autoEffortChoice?.selection
        try Task.checkCancellation()
        try requireOriginalDispatchWriter()
        guard session.currentRestorationBindingToken == dispatchBindingToken
        else {
            throw MCPError.invalidParams("The session changed while choosing effort. Retry the turn.")
        }
        if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        try validateInitialStart?()
        try requireOriginalDispatchWriter()

        // Classify after the async judgment: a composer turn may have started the run
        // while Jev was deciding. In that case this MCP message is steering, not a
        // second start, and the now-stale effort choice is not applied.
        var delivery: MCPInstructionDispatch
        let codexAttemptID: UUID?
        let signalsDeliveryAfterDispatch: Bool
        if session.runState == .waitingForUser, session.instructionContinuation != nil {
            delivery = .deliveredIntoWaitingContinuation
            codexAttemptID = nil
            signalsDeliveryAfterDispatch = false
        } else if session.runState.isActive {
            let plan = mcpActiveInstructionDispatchPlan(for: session)
            delivery = plan.delivery
            codexAttemptID = plan.codexAttemptID
            signalsDeliveryAfterDispatch = plan.signalsDeliveryAfterDispatch
        } else {
            guard allowStartingRun else {
                throw MCPError.invalidParams("The run is not active. Use agent_run.start to begin a new run.")
            }
            delivery = .startedRun
            codexAttemptID = nil
            signalsDeliveryAfterDispatch = false
        }
        if remoteAttachments?.isEmpty == false, delivery != .startedRun {
            throw MCPError.invalidParams("Wait for the current run to finish before sending attachments.")
        }
        if remoteInterviewFirst == true, delivery != .startedRun {
            throw MCPError.invalidParams("Interview first is only available when starting a new chat.")
        }
        let submittedAutoEffortSelection = delivery == .startedRun ? autoEffortSelection : nil
        let submittedAutoEffortAudit = delivery == .startedRun
            ? autoEffortChoice?.audit
            : autoEffortChoice?.audit.discardedAfterMCPReclassification()

        let activeDispatchWakeIdentity = delivery.isActiveRunDispatch
            ? mcpActiveDispatchWakeIdentity(for: session, sessionID: sessionID)
            : nil
        let ackCancellationTarget = codexAttemptID.map {
            (tracker: session.codexSteerAckTracker, attemptID: $0)
        }
        return try await withTaskCancellationHandler {
            defer {
                if Task.isCancelled, let codexAttemptID {
                    session.codexSteerAckTracker.cancel(attemptID: codexAttemptID)
                }
            }

            try Task.checkCancellation()
            guard isOriginalDispatchWriterCurrent(), session.currentRestorationBindingToken == dispatchBindingToken else {
                if let codexAttemptID {
                    session.codexSteerAckTracker.cancel(attemptID: codexAttemptID)
                }
                throw MCPError.invalidParams("The session changed while choosing effort. Retry the turn.")
            }
            var submission: UserTurnSubmissionResult
            var pendingSwitchSubmission: Task<UserTurnSubmissionResult, Never>?
            session.isMCPInstructionDispatchInProgress = true
            defer {
                session.isMCPInstructionDispatchInProgress = false
            }
            submission = withMCPWorkflowOverride(session: session, workflow: workflow) {
                if let nativePreparedTurn {
                    return submitPreparedUserTurn(
                        tabID: session.tabID,
                        session: session,
                        trimmedText: trimmedText,
                        attachmentsToSend: [],
                        taggedFilesToSend: [],
                        activeWorkflow: nativePreparedTurn.bubbleWorkflow,
                        nativePreparedTurn: nativePreparedTurn,
                        codexAttemptID: codexAttemptID,
                        autoEffortAudit: submittedAutoEffortAudit,
                        isLocalComposerInput: false,
                        remoteInterviewFirst: remoteInterviewFirst,
                        scheduledProviderSwitchSubmission: { pendingSwitchSubmission = $0 }
                    )
                }
                return submitUserTurn(
                    text: trimmedText,
                    tabID: session.tabID,
                    codexAttemptID: codexAttemptID,
                    autoEffortSelection: submittedAutoEffortSelection,
                    autoEffortAudit: submittedAutoEffortAudit,
                    isLocalComposerInput: false,
                    remoteAttachments: remoteAttachments,
                    remoteInterviewFirst: remoteInterviewFirst,
                    scheduledProviderSwitchSubmission: { pendingSwitchSubmission = $0 }
                )
            }
            if let pendingSwitchSubmission {
                submission = await withTaskCancellationHandler { await pendingSwitchSubmission.value } onCancel: { pendingSwitchSubmission.cancel() }
            }
            switch submission {
            case .submitted:
                if let submittedAutoEffortSelection {
                    recordSubmittedAutoEffort(submittedAutoEffortSelection, for: session)
                }
                Self.steeringDebugLog("[AgentRunSteeringWake] mcpDispatch submitted sessionID=\(sessionID) delivery=\(delivery.rawValue) runState=\(session.runState.rawValue) isActiveDispatch=\(delivery.isActiveRunDispatch) runID=\(String(describing: session.runID))")
                if let codexAttemptID {
                    try await startQueuedProviderSteeringForMCPDispatch(delivery: delivery, session: session, scope: originalScope)
                    session.codexSteerAckTracker.authorizeDispatch(attemptID: codexAttemptID)
                    delivery = try await awaitCodexSteerAck(session: session, attemptID: codexAttemptID)
                    let didWake: Bool
                    if let activeDispatchWakeIdentity {
                        didWake = await wakeMCPWaitersForActiveDispatch(
                            delivery: delivery,
                            session: session,
                            sessionID: sessionID,
                            steeringMessage: trimmedText,
                            expectedIdentity: activeDispatchWakeIdentity,
                            scope: originalScope
                        )
                    } else {
                        Self.steeringDebugLog("[AgentRunSteeringWake] skip wake: active Codex dispatch had no captured identity sessionID=\(sessionID)")
                        didWake = false
                    }
                    if didWake, delivery.signalsMCPDeliveryAfterDispatch {
                        _ = await signalMCPInstructionDeliveredIfIdentityMatches(
                            for: session,
                            expectedIdentity: activeDispatchWakeIdentity,
                            scope: originalScope
                        )
                    }
                } else {
                    if delivery == .queuedClaudeInterrupt {
                        _ = await wakeMCPWaitersForActiveDispatch(
                            delivery: delivery,
                            session: session,
                            sessionID: sessionID,
                            steeringMessage: trimmedText,
                            expectedIdentity: activeDispatchWakeIdentity,
                            scope: originalScope
                        )
                    }
                    try await startQueuedProviderSteeringForMCPDispatch(delivery: delivery, session: session, scope: originalScope)
                    if delivery.isActiveRunDispatch, delivery != .queuedClaudeInterrupt {
                        _ = await wakeMCPWaitersForActiveDispatch(
                            delivery: delivery,
                            session: session,
                            sessionID: sessionID,
                            steeringMessage: trimmedText,
                            expectedIdentity: activeDispatchWakeIdentity,
                            scope: originalScope
                        )
                    }
                    if signalsDeliveryAfterDispatch {
                        await originalScope.mcp.signalMCPInstructionDelivered(for: session)
                    }
                }
                originalScope.mcp.handleObservedMCPStateChange(for: session)
                return delivery
            case let .blocked(message):
                if let codexAttemptID {
                    session.codexSteerAckTracker.cancel(attemptID: codexAttemptID)
                }
                throw MCPError.invalidParams(message.isEmpty ? "Unable to deliver the instruction." : message)
            }
        } onCancel: {
            guard let ackCancellationTarget else { return }
            ackCancellationTarget.tracker.cancel(attemptID: ackCancellationTarget.attemptID)
        }
    }

    func applyBoundInteractionResponse(
        kind: AgentRunMCPSnapshot.Interaction.Kind,
        interactionID: UUID,
        payload: MCPInteractionResponsePayload,
        command: AgentSessionRuntimeStore.Command,
        validateResolution: ((AgentPendingInteractionResolution) throws -> Void)? = nil
    ) throws {
        let session = command.writer.session
        let resolution = try interactionRuntime.mcpPendingInteractionResolution(
            for: session, kind: kind, interactionID: interactionID, payload: payload
        )
        try validateResolution?(resolution)
        try interactionRuntime.applyPendingInteractionResolution(resolution, command: command)
        mcpRuntime.handleObservedMCPStateChange(for: session)
    }

    func mcpResolvePendingInteraction(
        sessionID: UUID,
        interactionID: UUID,
        payload: MCPInteractionResponsePayload,
        workflow: AgentWorkflowDefinition? = nil
    ) async throws -> MCPInstructionDispatch? {
        guard let session = mcpRuntime.controlledWriter(sessionID: sessionID)?.session,
              let command = try runtimeCommand(sessionID: sessionID), command.writer.session === session
        else {
            throw MCPError.invalidParams("The requested agent run is no longer active.")
        }

        return try await interactionRuntime.resolveMCPResponse(command: command, interactionID: interactionID, payload: payload) { text in
            guard session.autoEffortJudgmentID == nil else {
                throw MCPError.invalidParams("Auto effort is already choosing effort for this session. Retry after that turn starts.")
            }
            let host = runtimeHost
            let environment = host.workspaceActivation == nil ? managedInputEnvironment() : host.canonicalInputEnvironment(for: session)
            return try await AgentMCPActiveInput.submit(
                command: command, text: text, workflow: workflow, expectedInstructionID: interactionID,
                origin: environment, isTargetCurrent: { !host.route.isClosing && command.isCurrent }
            )
        }
    }
}
