import Combine
import Foundation
import MCP
import OSLog
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension AgentModeViewModel {
    /// Clear the chat transcript for the current tab
    func clearChat() {
        guard let tabID = currentTabID else { return }
        clearChat(tabID: tabID)
    }

    /// Clear the chat transcript for a specific tab
    func clearChat(tabID: UUID) {
        guard let session = sessions[tabID] else { return }
        runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).closeOracleBackground(for: session)

        ui.transcript.clearDisclosureChoices(for: tabID)
        session.setItemsSilently([], reason: .clearedChat)
        session.clearDerivedTranscriptCaches()
        session.pendingFileAttachments.removeAll()
        session.pendingTaggedFileAttachments.removeAll()
        session.attachmentsPendingProviderConsumptionCleanup.removeAll()
        session.nextSequenceIndex = 0
        session.lastActivityAt = Date()
        session.lastUserMessageAt = nil
        session.isDirty = true
        sessionIndexStore.removeSortDate(forTabID: tabID)

        // Detach before clearing the provider session ID so async cleanup cannot
        // restore the old conversation or affect a replacement controller.
        claudeCoordinator.prepareForConversationResetSync(session)
        // The cap described the process just torn down; the next process's runtime init reports its own.
        session.claudeAutoCompactWindowTokens = nil
        session.providerSessionID = nil
        if let hold = session.oversight.claudeContextAutoWakeHold {
            session.clearClaudeContextAutoWakeHold(matching: hold)
        }
        session.providerCleanupHandle = nil
        session.providerTokenUsageByTurn.removeAll()
        session.automationTurnAudit.removeAll()
        session.pendingNonCodexUserInputTokenQueue.removeAll()
        session.activeNonCodexTurnTokenAccumulator = nil
        session.contextUsageSnapshot = nil
        session.contextCompactedAt = nil
        session.activeReasoningItemID = nil
        session.reasoningItemIDsByGroupID.removeAll()
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        session.codexReasoningSegmentsByKey.removeAll()
        session.pendingTurnRuntimeAnchors.removeAll()
        session.agentMessageRuntimeFootersByItemID.removeAll()
        session.deferredActiveAgentRunTimerRollback = nil

        // Clear Codex-native identifiers and usage
        codexCoordinator.clearCodexSessionState(session)

        applyTranscriptViewportBindingState(
            to: session,
            viewportState: .liveBottom,
            armingState: .armed
        )
        if tabID == currentTabID {
            updateBindingsFromSession(session)
        }
        persistenceRuntime.scheduleSave(for: tabID)
    }

    /// Rename the visible agent session for a tab.
    ///
    /// Agent-mode sidebar rows are session-first, but the user-facing title is also
    /// mirrored through the compose tab so window/tab UI and persisted workspace
    /// state stay in sync.
    func renameSession(
        target: AgentSessionLifecycleAuthority.MutationTarget,
        to newName: String
    ) throws {
        let validatedName = AgentSession.validatedName(newName)
        guard !validatedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let session = try requireCurrentAgentSessionLifecycleTarget(target, intent: .setStatus)
        if session?.subscriptionAccountBinding.blocksProviderOperations == true {
            throw MCPError.invalidParams(AgentSessionSubscriptionBinding.notRunnableMessage)
        }
        guard let identitySessionID = target.identity?.sessionID else {
            promptManager?.renameComposeTab(target.tabID, to: validatedName)
            return
        }
        guard let session, session.activeAgentSessionID == identitySessionID else {
            throw MCPError.invalidParams(
                "The Agent session identity changed before its title could be persisted."
            )
        }
        if var entry = ownerValidatedSessionIndex[identitySessionID] {
            entry.name = validatedName
            applyLocalSessionIndexUpsert(entry)
        }
        session.isDirty = true
        persistenceRuntime.scheduleSave(for: target.tabID)
        mcpRuntime.handleObservedMCPStateChange(for: session)
        codexCoordinator.scheduleCodexThreadNameSyncIfPossible(
            for: session,
            name: validatedName,
            explicitThreadID: session.codexConversationID,
            source: "renameSession.lifecycleAuthority"
        )
        promptManager?.renameComposeTab(target.tabID, to: validatedName)
    }

    func renameSession(tabID: UUID, to newName: String) {
        guard sessions[tabID]?.subscriptionAccountBinding.blocksProviderOperations != true else { return }
        let validatedName = AgentSession.validatedName(newName)
        guard !validatedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        promptManager?.renameComposeTab(tabID, to: validatedName)

        guard let sessionID = boundSessionID(for: tabID) else { return }
        if var entry = ownerValidatedSessionIndex[sessionID] {
            entry.name = validatedName
            applyLocalSessionIndexUpsert(entry)
        }

        if let session = sessions[tabID] {
            if session.activeAgentSessionID == nil {
                _ = installPersistentSessionBindingUpdatingInferredWorkspace(
                    sessionID: sessionID,
                    on: session,
                    invalidateAsyncWork: true
                )
            }
            session.isDirty = true
            persistenceRuntime.scheduleSave(for: tabID)
            mcpRuntime.handleObservedMCPStateChange(for: session)
            codexCoordinator.scheduleCodexThreadNameSyncIfPossible(
                for: session,
                name: validatedName,
                explicitThreadID: session.codexConversationID,
                source: "renameSession"
            )
        } else if let workspace = workspaceManager?.activeWorkspace ?? lastKnownWorkspaceSnapshot {
            Task { [dataService] in
                try? await dataService.renameAgentSession(
                    id: sessionID,
                    to: validatedName,
                    for: workspace
                )
            }
        }
    }

    func cleanupACPStateForDeletedSession(_ session: TabSession) async {
        await session.teardownACPControllerIfPresent()
    }

    typealias DeletedAgentSessionCleanupResult = AgentModeDeletedSessionCleanupResult

    @discardableResult
    private func cleanUpDeletedSessionRuntime(
        _ session: TabSession, localOnlyWhileCurrent: (() -> Bool)? = nil
    ) async -> ProviderConversationCleanupOutcome? {
        guard localOnlyWhileCurrent?() != false else { return nil }
        cancelPersistedLoad(for: session)
        session.cancelEphemeralRuntimeState()
        interactionRuntime.cancelPendingQuestion(for: session)
        interactionRuntime.cancelPendingApproval(for: session)
        interactionRuntime.cancelPendingApplyEditsReview(for: session, reason: "Session deleted")
        await teardownApplyEditsApprovalSessionSync(for: session, cleanupScope: true)
        guard localOnlyWhileCurrent?() != false else { return nil }
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
        if localOnlyWhileCurrent != nil {
            await teardownMCPControl(
                for: session, cleanupSessionStore: true, publishChanges: false, publishDetachedControlChange: false
            )
            return nil
        }
        await cleanupACPStateForDeletedSession(session)
        await teardownMCPControl(for: session, cleanupSessionStore: true)
        let outcome = await cleanupProviderConversationForDeletedAgentSession(session)
        await session.disposeProviderIfPresent()
        await codexCoordinator.shutdownCodexSession(session)
        await claudeCoordinator.shutdownClaudeSession(session)
        return outcome
    }

    @discardableResult
    func cleanupProviderConversationForDeletedAgentSession(_ session: TabSession) async -> ProviderConversationCleanupOutcome? {
        guard !session.subscriptionAccountBinding.blocksProviderOperations else { return nil }
        let action = GlobalSettingsStore.shared.providerConversationCleanupAction()
        let handle = providerCleanupHandle(
            provider: session.selectedAgent.rawValue,
            explicit: session.providerCleanupHandle,
            providerSessionID: session.providerSessionID,
            codexConversationID: session.codexConversationID,
            codexRolloutPath: session.codexRolloutPath
        )
        guard let handle else { return nil }

        let outcome: ProviderConversationCleanupOutcome = if let controller = session.codexController {
            await controller.cleanupConversation(handle, action: action)
        } else if let controller = session.claudeController {
            await controller.cleanupConversation(handle, action: action)
        } else if let provider = session.provider {
            await provider.cleanupConversation(handle, action: action)
        } else {
            await providerConversationCleanupRegistry.cleanup(handle, action: action)
        }
        logProviderConversationCleanupOutcome(outcome, action: action, handle: handle)
        return outcome
    }

    @discardableResult
    func cleanupProviderConversationForPersistedAgentSession(_ agentSession: AgentSession) async -> ProviderConversationCleanupOutcome? {
        let action = GlobalSettingsStore.shared.providerConversationCleanupAction()
        let handle = agentSession.resolvedProviderCleanupHandle
        guard let handle else { return nil }
        let outcome = await providerConversationCleanupRegistry.cleanup(handle, action: action)
        logProviderConversationCleanupOutcome(outcome, action: action, handle: handle)
        return outcome
    }

    private func providerCleanupHandle(
        provider: String,
        explicit: ProviderConversationCleanupHandle?,
        providerSessionID: String?,
        codexConversationID: String?,
        codexRolloutPath: String?
    ) -> ProviderConversationCleanupHandle? {
        ProviderConversationCleanupHandle.resolved(
            provider: provider,
            explicit: explicit,
            providerSessionID: providerSessionID,
            codexConversationID: codexConversationID,
            codexRolloutPath: codexRolloutPath
        )
    }

    private func logProviderConversationCleanupOutcome(
        _ outcome: ProviderConversationCleanupOutcome,
        action: ProviderConversationCleanupAction,
        handle: ProviderConversationCleanupHandle
    ) {
        #if DEBUG
            print("[AgentModeVM] provider conversation cleanup action=\(action.rawValue) provider=\(handle.provider) status=\(outcome.status) message=\(outcome.message ?? "")")
        #endif
    }

    /// Settle a committed local deletion without hydrating a missing runtime or contacting a
    /// provider's conversation store. A successor binding owns all tab-local state.
    func finalizeOwnedSubagentDeletions(
        _ sessionIDs: Set<UUID>, workspaceID: UUID, workspaceReferenceIDs: Set<UUID>,
        expectedTabIDs: [UUID: UUID]
    ) async -> (runtime: Set<UUID>, references: Set<UUID>) {
        guard !sessionIDs.isEmpty else { return ([], []) }
        let bindings = sessions.values.compactMap { session -> (TabSession, UUID, PersistentBindingTransitionToken)? in
            guard let id = session.activeAgentSessionID, sessionIDs.contains(id),
                  session.persistentSessionBindingIdentity?.workspaceID == workspaceID,
                  expectedTabIDs[id].map({ $0 == session.tabID }) ?? true
            else { return nil }
            return (session, id, session.persistentBindingTransitionToken())
        }
        // Clear the departed bindings' tab flags before teardown can yield to a successor.
        let departingTabs = Set(bindings.map(\.0.tabID))
        let runFlagsChanged = !tabsWithActiveAgentRun.isDisjoint(with: departingTabs)
        let controlFlagsChanged = !mcpControlledTabIDs.isDisjoint(with: departingTabs)
        batchingOwnedSubagentSidebarFlags = true
        if runFlagsChanged { tabsWithActiveAgentRun.subtract(departingTabs) }
        if controlFlagsChanged { mcpControlledTabIDs.subtract(departingTabs) }
        batchingOwnedSubagentSidebarFlags = false

        var failures = Set<UUID>()
        var removedTabs = Set<UUID>()
        var retireProviders: [@MainActor () async -> Void] = []
        let retiringHost = runtimeHost
        for (session, id, binding) in bindings {
            let tabID = session.tabID
            let isCurrent = {
                self.sessions[tabID] === session && session.activeAgentSessionID == id && binding.matches(session)
            }
            guard isCurrent() else { failures.insert(id)
                continue
            }
            await cleanUpDeletedSessionRuntime(session, localOnlyWhileCurrent: isCurrent)
            guard isCurrent() else { failures.insert(id)
                continue
            }
            let runID = session.runID
            retireProviders.append(retiringHost.detachProviderResourcesForRetirement(session, retirementOverride: ownedSubagentRetirementOverride))
            if let runID, retiringHost.route.identity.kind == .legacyWindow {
                await retiringHost.cleanupRunRouting(.legacyWindow(runID: runID), reason: "agent_manage.cleanup_subagents")
            }
            guard isCurrent() else { failures.insert(id)
                continue
            }
            removePendingUIRefresh(for: tabID)
            if activeSessionLoadInProgressTabID == tabID { activeSessionLoadInProgressTabID = nil }
            removeRuntimeSession(tabID: tabID)
            removedTabs.insert(tabID)
        }
        if workspaceManager?.activeWorkspaceID == workspaceID || lastKnownWorkspaceSnapshot?.id == workspaceID {
            for id in sessionIDs {
                await releaseSessionWorktreeOwnership(sessionID: id)
            }
        }
        // Each closure owns detached instances, not the current tab binding. Do not add one
        // controller shutdown interval per deleted session to the receipt latency.
        await withTaskGroup(of: Void.self) { group in
            for retire in retireProviders {
                group.addTask { await retire() }
            }
        }
        let workspaceReferences = workspaceReferenceIDs.subtracting(failures)
        let referenceFailures = await workspaceManager?.settleDeletedAgentSessionReferences(
            workspaceReferences, workspaceID: workspaceID, expectedTabIDs: expectedTabIDs
        ) ?? workspaceReferences
        if var snapshot = lastKnownWorkspaceSnapshot, snapshot.id == workspaceID {
            let settled = sessionIDs.subtracting(failures).subtracting(referenceFailures)
            for index in snapshot.composeTabs.indices where snapshot.composeTabs[index].activeAgentSessionID.map(settled.contains) == true {
                snapshot.composeTabs[index].activeAgentSessionID = nil
            }
            for index in snapshot.stashedTabs.indices where snapshot.stashedTabs[index].tab.activeAgentSessionID.map(settled.contains) == true {
                snapshot.stashedTabs[index].tab.activeAgentSessionID = nil
            }
            lastKnownWorkspaceSnapshot = snapshot
        }
        let runtimeChanged = !removedTabs.isEmpty || runFlagsChanged || controlFlagsChanged
        if sessionIndexStore.sessionIndexOwner?.workspaceID == workspaceID,
           sessionIndexStore.applyLocalRemovals(sessionIDs: sessionIDs)
        {
            // The index delegate publishes the already settled flag and index state.
        } else if runtimeChanged {
            syncSidebarUIState(refresh: true, reason: .sessionIndex)
        }
        if runtimeChanged { syncComposerUIState() }
        if let manager = workspaceManager {
            for id in workspaceReferences.subtracting(referenceFailures) {
                guard manager.activeWorkspaceID == workspaceID, let tabID = expectedTabIDs[id],
                      let workspace = manager.composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace,
                      let tab = workspace.composeTabs.first(where: { $0.id == tabID })
                      ?? workspace.stashedTabs.first(where: { $0.tab.id == tabID })?.tab,
                      tab.activeAgentSessionID == nil, sessions[tabID] == nil
                else { continue }
                if currentTabID == tabID { onTabChanged(tabID) }
                postAgentSessionBindingDidChange(tabID: tabID, previousSessionID: id, sessionID: nil)
            }
        }
        return (failures, referenceFailures.union(workspaceReferenceIDs.intersection(failures)))
    }

    @discardableResult
    func finalizeDeletedAgentSessionReferences(
        sessionID: UUID,
        workspaceID: UUID?,
        knownTabIDs: Set<UUID> = [],
        reason: String
    ) async -> DeletedAgentSessionCleanupResult {
        #if DEBUG
            let finalizeStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let cleanupRegistration = await AgentRunSessionStore.currentRegistration(for: sessionID)
        var affectedTabIDs = knownTabIDs
        if let indexedTabID = ownerValidatedSessionIndex[sessionID]?.tabID {
            affectedTabIDs.insert(indexedTabID)
        }

        let liveTabIDs = Set(sessions.values.compactMap { session -> UUID? in
            session.activeAgentSessionID == sessionID ? session.tabID : nil
        })
        let stateCleanupTabIDs = knownTabIDs.union(liveTabIDs)
        affectedTabIDs.formUnion(liveTabIDs)

        var clearedComposeTabIDs = Set<UUID>()
        var clearedStashedTabIDs = Set<UUID>()
        if let workspaceManager {
            for carrier in workspaceManager.sessionCarriers(sessionIDs: [sessionID])
                where workspaceID == nil || carrier.workspaceID == workspaceID
            {
                let tabID = carrier.tab.id
                guard workspaceManager.compareAndSetActiveAgentSessionID(
                    expected: sessionID, replacement: nil, forTabID: tabID, inWorkspaceID: carrier.workspaceID
                ) else { continue }
                if carrier.stashedTabID == nil {
                    clearedComposeTabIDs.insert(tabID)
                } else {
                    clearedStashedTabIDs.insert(tabID)
                }
                affectedTabIDs.insert(tabID)
            }
        }
        if var snapshot = lastKnownWorkspaceSnapshot,
           workspaceID == nil || snapshot.id == workspaceID
        {
            var didChangeSnapshot = false
            for tabIndex in snapshot.composeTabs.indices where snapshot.composeTabs[tabIndex].activeAgentSessionID == sessionID {
                affectedTabIDs.insert(snapshot.composeTabs[tabIndex].id)
                snapshot.composeTabs[tabIndex].activeAgentSessionID = nil
                didChangeSnapshot = true
            }
            for stashedIndex in snapshot.stashedTabs.indices where snapshot.stashedTabs[stashedIndex].tab.activeAgentSessionID == sessionID {
                affectedTabIDs.insert(snapshot.stashedTabs[stashedIndex].tab.id)
                snapshot.stashedTabs[stashedIndex].tab.activeAgentSessionID = nil
                didChangeSnapshot = true
            }
            if didChangeSnapshot {
                lastKnownWorkspaceSnapshot = snapshot
            }
        }

        for tabID in stateCleanupTabIDs {
            removePendingUIRefresh(for: tabID)
            if activeSessionLoadInProgressTabID == tabID {
                activeSessionLoadInProgressTabID = nil
            }
            sessionIndexStore.removeSortDate(forTabID: tabID)
            tabsWithActiveAgentRun.remove(tabID)
            mcpControlledTabIDs.remove(tabID)

            guard let session = sessions[tabID], session.activeAgentSessionID == sessionID else { continue }
            await cleanUpDeletedSessionRuntime(session)
            await cleanupLegacyMCPRunRoutingIfPresent(
                boundSessionID: sessionID,
                liveSession: session,
                reason: reason
            )
            removeRuntimeSession(tabID: tabID)
        }

        await releaseSessionWorktreeOwnership(sessionID: sessionID)
        removeSessionIndex(sessionID: sessionID)
        if let cleanupRegistration {
            await AgentRunSessionStore.cleanup(registration: cleanupRegistration)
        }

        for tabID in clearedComposeTabIDs.union(clearedStashedTabIDs) {
            postAgentSessionBindingDidChange(
                tabID: tabID,
                previousSessionID: sessionID,
                sessionID: nil
            )
        }

        let activeTabID = currentTabID
        if activeTabID.map(affectedTabIDs.contains) == true {
            onTabChanged(activeTabID)
        } else if activeTabID == nil, !affectedTabIDs.isEmpty {
            onTabChanged(nil)
        }
        syncSidebarUIState(refresh: true, reason: .sessionIndex)

        let result = DeletedAgentSessionCleanupResult(
            affectedTabIDs: affectedTabIDs,
            clearedComposeTabIDs: clearedComposeTabIDs,
            clearedStashedTabIDs: clearedStashedTabIDs
        )
        #if DEBUG
            perfRecorder.durationEvent(
                "cleanup.vm.finalizeDeletedReferences",
                startMS: finalizeStartMS,
                fields: [
                    "sessionID": sessionID.uuidString,
                    "affectedTabCount": String(result.affectedTabIDs.count),
                    "clearedComposeCount": String(result.clearedComposeTabIDs.count),
                    "clearedStashedCount": String(result.clearedStashedTabIDs.count)
                ]
            )
        #endif
        return result
    }

    /// Delete a session completely (clear chat and close tab)
    @discardableResult
    func deleteSession(
        tabID: UUID,
        workspace: WorkspaceModel
    ) async throws -> ProviderConversationCleanupOutcome? {
        #if DEBUG
            let deleteSessionStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let sessionID = boundSessionID(for: tabID)
        let liveSession = sessions[tabID]
        if let liveSession {
            guard await runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).awaitOracleBackgroundDrain(for: liveSession) else { throw CancellationError() }
            guard sessions[tabID] === liveSession, liveSession.activeAgentSessionID == sessionID else { throw CancellationError() }
        }
        if let sessionID {
            liveSession?.saveDebounceTask?.cancel()
            liveSession?.saveDebounceTask = nil
            liveSession?.saveRequestGeneration &+= 1
            runtimeSessionStore.saveQueue.discardFollowUp(sessionID: sessionID)
            do {
                try await dataService.deleteAgentSession(id: sessionID, for: workspace)
            } catch {
                if let liveSession {
                    liveSession.isDirty = true
                    persistenceRuntime.scheduleSave(for: tabID)
                }
                throw error
            }
        }

        var providerCleanupOutcome: ProviderConversationCleanupOutcome?
        if let session = liveSession {
            removePendingUIRefresh(for: tabID)
            providerCleanupOutcome = await cleanUpDeletedSessionRuntime(session)
        }
        await cleanupLegacyMCPRunRoutingIfPresent(
            boundSessionID: sessionID,
            liveSession: liveSession,
            reason: "session_delete"
        )
        let workspaceID = workspace.id
        if let sessionID {
            removeSessionIndex(sessionID: sessionID)
        } else {
            removeSessionIndex(forTabID: tabID)
        }
        tabDraftText.removeValue(forKey: tabID)
        draftRestorationLedger.remove(tabID: tabID)
        removeRuntimeSession(tabID: tabID)
        tabsWithActiveAgentRun.remove(tabID)
        mcpControlledTabIDs.remove(tabID)
        sessionIndexStore.removeSortDate(forTabID: tabID)
        removePendingUIRefresh(for: tabID)
        await promptManager?.closeComposeTab(tabID)
        if let sessionID {
            await finalizeDeletedAgentSessionReferences(
                sessionID: sessionID,
                workspaceID: workspaceID,
                knownTabIDs: [tabID],
                reason: "session_delete"
            )
        } else {
            syncSidebarUIState(refresh: true, reason: .sessionIndex)
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "cleanup.vm.deleteSession",
                startMS: deleteSessionStartMS,
                tabID: tabID,
                fields: [
                    "tabID": tabID.uuidString,
                    "sessionID": sessionID?.uuidString ?? "nil"
                ]
            )
        #endif
        return providerCleanupOutcome
    }

    /// Last activity timestamp for sorting tabs in the UI
    func lastActivityDate(for tabID: UUID) -> Date {
        if let session = sessions[tabID] {
            return session.lastActivityAt
        }
        if let tab = promptManager?.currentComposeTabs.first(where: { $0.id == tabID }) {
            return tab.lastModified
        }
        return .distantPast
    }

    /// Last user message timestamp for sorting tabs (user messages and question responses count)
    func lastUserMessageDate(for tabID: UUID) -> Date? {
        if let session = sessions[tabID] {
            if let cached = session.lastUserMessageAt {
                return cached
            }
            if let computed = AgentTranscriptIO.lastUserInteractionDate(in: session.items) {
                return computed
            }
            return sessionListSortDate(for: tabID)
        }
        return sessionListSortDate(for: tabID)
    }

    /// Check if a tab has an agent session (in memory or persisted on disk)
    func hasAgentSession(for tabID: UUID) -> Bool {
        // Check in-memory sessions first (O(1) dictionary lookup)
        if sessions[tabID] != nil {
            return true
        }
        // Check cached metadata from disk (includes sessions without user messages)
        if ownerValidatedSessionIndex.values.contains(where: { $0.tabID == tabID }) {
            return true
        }
        // Check if tab has a persisted agent session ID via workspaceManager
        if let tabState = workspaceManager?.composeTab(with: tabID),
           tabState.activeAgentSessionID != nil
        {
            return true
        }
        return false
    }

    func hasLinkedAgentSession(for tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        return explicitActiveSessionID(for: tabID) != nil
    }

    /// Returns true when a new-session click should be ignored because the current tab is still untouched.
    /// This prevents creating multiple consecutive empty sessions.
    func shouldSwallowNewSessionClick(for tabID: UUID?) -> Bool {
        guard let tabID, let session = sessions[tabID],
              session.isUnsentForegroundComposer || hasLinkedAgentSession(for: tabID)
        else {
            return false
        }

        // If this tab points at a persisted session that has not finished loading,
        // treat it as unknown instead of empty to avoid false positives.
        if session.operationAdmissionFailureMessage != nil {
            return false
        }
        if session.activeAgentSessionID != nil && !session.hasLoadedPersistedState {
            return false
        }

        let hasTranscript = !session.transcript.turns.isEmpty || !session.items.isEmpty
        let hasDraft = !session.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasPendingAttachments = !session.pendingFileAttachments.isEmpty || !session.pendingTaggedFileAttachments.isEmpty
        let hasPendingInteraction = session.runState == .waitingForUser
            || session.hasPendingQuestionUI
            || session.pendingApproval != nil
            || session.hasPendingCodexHookReviewWait
            || session.pendingPermissionsRequest != nil
            || session.pendingApplyEditsReview != nil
        let hasActiveRun = session.runState.isActive

        return !(hasTranscript || hasDraft || hasPendingAttachments || hasPendingInteraction || hasActiveRun)
    }

    typealias FreshSessionCreation = AgentSessionCreationHandle

    func captureFreshSessionCreation(
        tab: ComposeTabState, claim: AgentSessionCreationClaim
    ) -> FreshSessionCreation? {
        guard !isAwaitingWorkspaceAdoption, workspaceManager?.activeWorkspaceID == claim.workspaceID,
              tab.activeAgentSessionID == nil || tab.activeAgentSessionID == claim.sessionID,
              sessions[tab.id] == nil else { return nil }
        // Build the complete blocked runtime before either the runtime map or tab carrier exposes it.
        let session = makeSession(for: tab.id)
        _ = installPersistentSessionBinding(
            sessionID: claim.sessionID, on: session, mutationTarget: .runtimeOnly,
            invalidateAsyncWork: false, freshCreation: claim
        )
        guard let handle = claim.creationHandle,
              session.creationHandleIsCurrent(handle) else { return nil }
        if tab.activeAgentSessionID == nil { session.unpublishedCarrier = .init(ownerID: handle.ownerID, displayName: tab.name) }
        installRuntimeSession(session)
        markSessionAsFreshlyCreated(session)
        return handle
    }

    func freshSessionCreationIsCurrent(_ creation: FreshSessionCreation) -> Bool {
        guard workspaceManager?.activeWorkspaceID == creation.workspaceID,
              sessions[creation.session.tabID] === creation.session,
              creation.session.currentRestorationBindingToken == creation.bindingToken,
              let carrier = workspaceManager?.uniqueSessionCarrier(tabID: creation.session.tabID),
              carrier.workspaceID == creation.workspaceID else { return false }
        if let pending = creation.session.unpublishedCarrier {
            guard pending.ownerID == creation.ownerID, carrier.stashedTabID == nil,
                  workspaceManager?.sessionCarriers(
                      sessionIDs: [creation.bindingToken.bindingIdentity.sessionID], tabIDs: [creation.session.tabID]
                  ).count == 1 else { return false }
        }
        let unpublished = creation.session.unpublishedCarrier?.installed == false
        guard carrier.tab.activeAgentSessionID == (unpublished ? nil : creation.bindingToken.bindingIdentity.sessionID) else { return false }
        return creation.session.creationHandleIsCurrent(creation)
            || creation.session.qualifiedRestorationReadiness == .authoritative(
                creation.bindingToken, .freshBindingDurablyCreated
            )
    }

    func requireCurrentCreationPreparation(_ handle: AgentSessionCreationHandle) throws {
        guard freshSessionCreationIsCurrent(handle), handle.session.creationHandleIsCurrent(handle) else {
            throw MCPError.invalidParams("This session's creation owner changed. Open the retained session or create a new one.")
        }
    }

    /// Runtime ownership is independent of the tab/window that presented this command.
    /// Local composition may address only its own exact writer; metadata never supplies a fallback.
    func runtimeCommand(
        sessionID: UUID, requirement: AgentSessionRuntimeStore.CommandRequirement = .restored
    ) throws -> AgentSessionRuntimeStore.Command? {
        guard let writer = try runtimeWriter(sessionID: sessionID) else { return nil }
        guard writer.scope === runtimeSessionStore else { throw PersistentBindingMutationError.staleTransition }
        return try writer.admitCommand(requirement).get()
    }

    func runtimeWriter(sessionID: UUID, expectedWorkspaceID: UUID? = nil) throws -> AgentSessionRuntimeStore.Writer? {
        switch AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID) {
        case .unavailable(.absent): return nil
        case .unavailable, .conflicting: throw PersistentBindingMutationError.staleTransition
        case let .unique(writer): return writer
        }
    }

    func requireLocalMCPRuntimeWriter(sessionID: UUID, expectedWorkspaceID: UUID?) throws {
        if case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
            sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID
        ), writer.scope !== runtimeSessionStore {
            if AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer) {
                throw MCPError.invalidParams(
                    "The Agent session is owned by a detached background runtime host; control it by session_id or reopen its workspace."
                )
            }
            throw MCPError.invalidParams("The Agent session is owned by another window's runtime; target it from that window.")
        }
    }

    func requireSessionConfigurationAdmission(
        _ session: TabSession, creationHandle: AgentSessionCreationHandle?
    ) throws {
        try Task.checkCancellation()
        guard !session.isAwaitingWorkspaceAdoption else {
            throw MCPError.invalidParams(TabSession.loadingAdmissionFailureMessage)
        }
        if let creationHandle {
            guard creationHandle.session === session else { throw PersistentBindingMutationError.staleTransition }
            try requireCurrentCreationPreparation(creationHandle)
            guard case .preparing = session.creationState?.phase else {
                throw MCPError.invalidParams("Initial session configuration is already prepared. Retry its save or create a new session.")
            }
        } else if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        guard let sessionID = session.activeAgentSessionID,
              let command = try runtimeCommand(
                  sessionID: sessionID, requirement: creationHandle.map { .creation($0) } ?? .restored
              ), command.writer.session === session else { throw PersistentBindingMutationError.staleTransition }
    }

    func failSessionCreation(_ handle: AgentSessionCreationHandle?, message: String) {
        guard let handle, freshSessionCreationIsCurrent(handle) else { return }
        handle.session.failCreationPreparation(handle, message: message)
    }

    func captureSessionCreationRetry(for session: TabSession) -> AgentSessionCreationHandle? {
        guard sessions[session.tabID] === session,
              let handle = session.captureCreationRetryHandle(),
              freshSessionCreationIsCurrent(handle) else { return nil }
        return handle
    }

    @discardableResult
    func commitConfiguredSessionCreation(target: MCPSessionTarget) async -> Bool {
        guard let handle = target.creationHandle else {
            guard let workspaceID = workspaceManager?.activeWorkspaceID,
                  let session = sessions[target.tabID], let sessionID = target.sessionID,
                  session.activeAgentSessionID == sessionID,
                  session.qualifiedRestorationReadiness.isAuthoritative,
                  (try? requireCurrentMCPWorkspaceTarget(target, expectedWorkspaceID: workspaceID)) != nil else { return false }
            return session.operationAdmissionFailureMessage == nil
        }
        guard let workspaceID = workspaceManager?.activeWorkspaceID,
              (try? requireCurrentMCPWorkspaceTarget(target, expectedWorkspaceID: workspaceID)) != nil,
              await commitConfiguredSessionCreation(handle: handle),
              (try? requireCurrentMCPWorkspaceTarget(target, expectedWorkspaceID: workspaceID)) != nil else { return false }
        // Configured durability is the completed-creation boundary. Later caller cancellation
        // must not invoke provisional rollback against the acknowledged new session.
        mcpAcceptSessionTarget(target)
        return true
    }

    @discardableResult
    func commitConfiguredSessionCreation(handle: AgentSessionCreationHandle) async -> Bool {
        if case .durablySaved = await commitConfiguredSessionCreationResult(handle: handle) {
            return true
        }
        return false
    }

    func commitConfiguredSessionCreationResult(
        handle: AgentSessionCreationHandle
    ) async -> AgentSessionSaveCoreResult {
        let result = await persistenceRuntime.commitConfiguredCreation(handle)
        return await publishCreationIfSaved(handle, result: result)
    }

    /// The workspace may be saved independently at any suspension. Keep the tab unbound
    /// until the persistence owner acknowledges the exact transcript, even on retry.
    func publishCreationIfSaved(
        _ handle: AgentSessionCreationHandle, result: AgentSessionSaveCoreResult
    ) async -> AgentSessionSaveCoreResult {
        guard case let .durablySaved(token) = result,
              handle.session.unpublishedCarrier?.ownerID == handle.ownerID else { return result }
        let binding = handle.bindingToken.bindingIdentity
        let session = handle.session
        guard token == handle.bindingToken, freshSessionCreationIsCurrent(handle), let workspaceManager,
              session.activeCreationSaveOwnerID == nil,
              let writer = try? runtimeWriter(sessionID: binding.sessionID, expectedWorkspaceID: handle.workspaceID),
              writer.scope === runtimeSessionStore, writer.session === session, writer.restoration == token
        else { return .deferred("The destination changed before its saved transcript could be linked.") }

        session.activeCreationSaveOwnerID = handle.ownerID
        defer {
            if session.activeCreationSaveOwnerID == handle.ownerID { session.activeCreationSaveOwnerID = nil }
        }
        if session.unpublishedCarrier?.installed == false {
            guard workspaceManager.compareAndSetActiveAgentSessionID(
                expected: nil, replacement: binding.sessionID, forTabID: binding.tabID, inWorkspaceID: handle.workspaceID
            ) else { return .deferred("The destination was rebound before publication.") }
            session.unpublishedCarrier?.installed = true
        }
        // The transcript already committed. Finish this exact publication even if the
        // requesting task is cancelled, without granting authority to a successor writer.
        let saved = await Task { @MainActor in
            guard writer.isCurrent, freshSessionCreationIsCurrent(handle) else { return false }
            #if DEBUG
                if let test_persistHandoffCarrier { return await test_persistHandoffCarrier(handle) }
            #endif
            guard let current = workspaceManager.activeWorkspace, current.id == handle.workspaceID,
                  !current.composeTabsDecodeWasLossy, current.consolidatedIntoWorkspaceID == nil else { return false }
            if !current.isEphemeral {
                return await workspaceManager.persistAgentCarrier(binding)
            }
            workspaceManager.pollAndSaveState()
            return true
        }.value
        guard saved, writer.isCurrent, freshSessionCreationIsCurrent(handle), session.confirmCarrierPublication(handle) else {
            return .deferred("The conversation was saved but its workspace binding could not be confirmed.")
        }
        return result
    }

    /// Retry restoration of the same identity. An absent payload is never a new-session claim.
    @discardableResult
    func retrySessionRestoration(tabID: UUID, expectedSession: TabSession? = nil) async -> Bool {
        guard let session = sessions[tabID], expectedSession == nil || expectedSession === session,
              session.qualifiedRestorationReadiness.terminalFailure != nil || session.qualifiedRestorationReadiness.isInterrupted,
              !session.runState.isActive else { return false }
        cancelPersistedLoad(for: session)
        let generation = session.beginPersistentBindingTransition()
        session.finishPersistentBindingTransition(generation: generation)
        let token = session.currentRestorationBindingToken
        session.hasLoadedPersistedState = false
        await loadSessionFromDisk(for: session)
        guard sessions[tabID] === session, session.currentRestorationBindingToken == token else { return false }
        if currentTabID == tabID {
            applySessionToBindings(session)
        }
        return session.qualifiedRestorationReadiness.isAuthoritative
    }

    /// The banner passes a receipt captured from its exact observed runtime and ready stamp.
    @discardableResult
    func retrySessionInitialSave(_ handle: AgentSessionCreationHandle) async -> Bool {
        guard handle.expectedConfigurationStamp != nil,
              freshSessionCreationIsCurrent(handle), handle.session.creationHandleIsCurrent(handle) else { return false }
        return await commitConfiguredSessionCreation(handle: handle)
    }

    /// Opening a composer is a presentation request. The first message owns the new
    /// Agent writer and its configured save.
    func openNewAgentComposer() async {
        guard let promptManager, let workspaceManager else { return }
        let host = runtimeHost
        guard host.workspaceActivation != nil, workspaceManager.activeWorkspace?.isEphemeral == false else {
            _ = await createAndActivateSessionTab()
            return
        }
        guard !isAwaitingWorkspaceAdoption else { return }
        guard case let .created(tab) = await promptManager.createBlankComposeTab(
            schedulesWorkspaceSave: false,
            onBlankTabCreated: { [self] tab in
                guard runtimeHost === host, sessions[tab.id] == nil else { return false }
                let draft = makeSession(for: tab.id)
                draft.initializeUnboundConversation(isForegroundDraft: true)
                installRuntimeSession(draft)
                return true
            }
        ), currentTabID == tab.id else { return }
        promptManager.requestUserComposerActivation(tabID: tab.id)
    }

    func sendFromForegroundDraft(
        _ text: String, repromptedText: String?, claim: AgentComposerSubmitClaim, host: AgentSessionRuntimeHost, draft: ComposeTabState
    ) async -> UserTurnSubmissionResult {
        let session = claim.sourceSession
        guard let workspaceID = host.workspaceActivation?.key.owner.workspaceID else {
            return .blocked(message: "This draft’s workspace is unavailable.")
        }
        if let blocked = preflightInitialUserTurn(text: text, session: session) { return blocked }
        func projectSavedBinding() {
            guard session.permitsBoundOperationAndSave, let binding = session.persistentSessionBindingIdentity,
                  binding.workspaceID == workspaceID, claim.cancellation.sourceWriterIdentity?.sessionID == binding.sessionID
            else { return }
            _ = workspaceManager?.compareAndSetActiveAgentSessionID(
                expected: nil, replacement: binding.sessionID, forTabID: binding.tabID, inWorkspaceID: workspaceID
            )
            if currentTabID == session.tabID, sessions[session.tabID] === session {
                updateBindingsFromSession(session)
            }
        }
        do {
            _ = try await host.prepareFreshCreation(submission: claim, draftCarrier: draft)
        } catch {
            projectSavedBinding()
            if claim.cancellation.isWithdrawn { return .blocked(message: "") }
            return .blocked(message: (error as? LocalizedError)?.errorDescription ?? "Couldn’t send this message. Your draft was kept.")
        }
        projectSavedBinding()
        return await submitClaimedComposerUserTurn(
            text: text, claim: claim, session: session, destinationTabID: session.tabID, repromptedText: repromptedText
        )
    }

    func createAndActivateSessionTab(composerClaim: AgentComposerSubmitClaim? = nil) async -> UUID? {
        guard let promptManager, let workspaceManager else { return nil }
        let host = runtimeHost
        let requiresCarrier = host.workspaceActivation != nil && workspaceManager.activeWorkspace?.isEphemeral == false
        var creation: FreshSessionCreation?
        guard case let .created(createdTab) = await promptManager.createBlankComposeTab(
            createAgentSession: true, schedulesWorkspaceSave: !requiresCarrier,
            onAgentSessionCreated: { [self] tab, claim in
                guard runtimeHost === host, let handle = captureFreshSessionCreation(tab: tab, claim: claim) else { return false }
                if let composerClaim {
                    guard host.scope.submissions.alias(composerClaim, to: handle.session, requirement: .creation(handle)) else {
                        if runtimeHost === host, sessions[tab.id] === handle.session { removeRuntimeSession(tabID: tab.id) }
                        return false
                    }
                    movePendingComposerSubmission(composerClaim, to: tab.id)
                }
                creation = handle
                return true
            }
        ), let creation else { return nil }
        #if DEBUG
            await test_afterFreshForegroundSessionCreation?(creation)
        #endif
        guard freshSessionCreationIsCurrent(creation), runtimeHost === host else { return nil }
        if requiresCarrier {
            guard await workspaceManager.persistAgentCarrier(creation.bindingToken.bindingIdentity),
                  freshSessionCreationIsCurrent(creation), runtimeHost === host
            else {
                failSessionCreation(creation, message: "The workspace could not save this new chat.")
                return nil
            }
        }
        let save = if let composerClaim {
            await host.scope.submissions.commitFirstSendCreation(creation, claim: composerClaim)
        } else {
            await commitConfiguredSessionCreationResult(handle: creation)
        }
        guard case .durablySaved = save, freshSessionCreationIsCurrent(creation) else { return nil }
        // The new row is admitted to the baseline (appended within its pin group) on the next sidebar
        // synchronization and selected immediately; existing rows keep their positions (§5.4).
        if currentTabID == createdTab.id {
            updateBindingsFromSession(creation.session)
            promptManager.requestUserComposerActivation(tabID: createdTab.id)
        }
        return createdTab.id
    }
}
