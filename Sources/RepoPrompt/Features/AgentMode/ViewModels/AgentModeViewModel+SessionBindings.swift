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
    // MARK: - Tab Management

    func onTabChanged(_ tabID: UUID?, allowDuringWorkspaceSwitch: Bool = false) {
        // An actual duplicate of the complete target with live work joins it; it never advances the
        // generation and abandons that work's continuation (§4.5).
        if let tabID, isDuplicateActivationOfLiveTarget(tabID) {
            return
        }
        ui.sharedSession.detach()
        let activationGeneration = advanceSessionActivationGeneration()
        noteSidebarRestoreSelection(tabID)
        let shouldDeferForWorkspaceSwitch = !allowDuringWorkspaceSwitch && workspaceManager?.isSwitchingWorkspace == true
        // Opening a session is the canonical "I've seen it" interaction —
        // clear any unseen-run-state badge the sidebar had queued for it.
        // Runs for every tab activation path (click, keyboard shortcut,
        // programmatic switch, deep link), not just sidebar row selection.
        if let tabID {
            acknowledgeSidebarRunAttention(tabID: tabID)
        }

        guard let tabID else {
            if workspaceSwitchInFlight || shouldDeferForWorkspaceSwitch {
                pendingTabIDForLoad = nil
                publishLoadingTranscriptPresentation(tabID: nil)
                if !isActiveUISyncSuppressed { syncComposerUIState(tabID: nil) }
                return
            }
            activeSessionLoadInProgressTabID = nil
            clearBindings()
            return
        }

        if refusedWorkspaceActivationOwner != nil {
            pendingTabIDForLoad = tabID
            activeSessionLoadInProgressTabID = nil
            if !isActiveUISyncSuppressed { syncComposerUIState(tabID: tabID) }
            return
        }
        if shouldDeferForWorkspaceSwitch || (canonicalWorkspaceHostPreparation != nil && isAwaitingWorkspaceAdoption) {
            pendingTabIDForLoad = tabID
            activeSessionLoadInProgressTabID = tabID
            publishLoadingTranscriptPresentation(tabID: tabID)
            if !isActiveUISyncSuppressed, isAgentModeActive || isAwaitingWorkspaceAdoption || workspaceSwitchInFlight {
                syncComposerUIState(tabID: tabID)
            }
            return
        }

        // Preserve the visible editor's composition fence until a different tab is active.
        dispatchPendingBackgroundRepromptAutoSends(excluding: tabID)
        if presentSharedSessionIfNeeded(tabID: tabID) {
            workspaceSwitchInFlight = false
            pendingTabIDForLoad = nil
            clearBindings()
            return
        }
        guard isAgentModeActive else {
            // Only a committed canonical host has settled independently of the
            // UI. The legacy path still needs activation before a passive editor
            // refresh may allocate a session in the selected tab.
            if allowDuringWorkspaceSwitch, runtimeHost.workspaceActivation != nil, !isAwaitingWorkspaceAdoption {
                workspaceSwitchInFlight = false
                activeSessionLoadInProgressTabID = nil
            }
            pendingTabIDForLoad = tabID
            return
        }

        guard let session = session(for: tabID, createIfNeeded: false) else {
            if workspaceSwitchInFlight,
               !allowDuringWorkspaceSwitch,
               workspaceManager?.composeTab(with: tabID) == nil
            {
                activeSessionLoadInProgressTabID = tabID
                publishLoadingTranscriptPresentation(tabID: tabID)
                if !isActiveUISyncSuppressed { syncComposerUIState(tabID: tabID) }
                return
            }
            workspaceSwitchInFlight = false
            // No bound agent session for this tab yet.
            activeSessionLoadInProgressTabID = nil
            clearBindings()
            return
        }

        guard !session.hasLoadedPersistedState else {
            workspaceSwitchInFlight = false
            activeSessionLoadInProgressTabID = nil
            attachSelectedHostWriterIfNeeded(session)
            ui.sharedSession.restoreDraftIfNeeded(session, in: self)
            applySessionToBindings(session)
            return
        }

        // Newer local content left by a cancelled load owns the scope: re-present it and never
        // automatically retry disk over it (§4.3/§4.5).
        if retainsCancelledLocalDrift(session) {
            workspaceSwitchInFlight = false
            activeSessionLoadInProgressTabID = nil
            publishRetainedLocalProjection(session)
            return
        }

        activeSessionLoadInProgressTabID = tabID
        publishLoadingTranscriptPresentation(tabID: tabID)
        applySessionToBindings(session)
        liveActivationContinuation = (tabID, activationGeneration)
        Task { [weak self] in
            guard let self else { return }
            defer {
                if liveActivationContinuation?.tabID == tabID,
                   liveActivationContinuation?.generation == activationGeneration
                {
                    liveActivationContinuation = nil
                }
            }
            #if DEBUG
                defer { test_afterTabActivationContinuation?(tabID, activationGeneration) }
            #endif
            await loadSessionFromDisk(for: session)
            guard sessionActivationGeneration == activationGeneration else { return }
            guard currentTabID == tabID else { return }
            guard sessions[tabID] === session else { return }
            workspaceSwitchInFlight = false
            // A cancelled load whose newer local content owns the scope keeps that projection instead
            // of the strict loading frame (§4.3).
            if retainsCancelledLocalDrift(session) {
                activeSessionLoadInProgressTabID = nil
                publishRetainedLocalProjection(session)
                return
            }
            attachSelectedHostWriterIfNeeded(session)
            ui.sharedSession.restoreDraftIfNeeded(session, in: self)
            applySessionToBindings(session)
            activeSessionLoadInProgressTabID = nil
            if session.operationAdmissionFailureMessage == nil,
               session.selectedAgent == .codexExec, session.runState.isActive
            {
                await codexCoordinator.ensureCodexNativeSession(session: session)
            }
            if session.operationAdmissionFailureMessage == nil,
               session.selectedAgent.usesClaudeNativeRuntime, session.runState.isActive
            {
                await reconnectClaudeNativeSessionIfNeeded(session)
            }
        }
    }

    func authoritativeSessionID(for tab: ComposeTabState) -> UUID? {
        sessions[tab.id]?.activeAgentSessionID ?? tab.activeAgentSessionID
    }

    func explicitActiveSessionID(for tabID: UUID) -> UUID? {
        if let sessionID = sessions[tabID]?.activeAgentSessionID {
            return sessionID
        }
        if let carrier = workspaceManager?.firstTabCarrier(tabID: tabID, includeStashed: true) {
            return carrier.tab.activeAgentSessionID
        }
        let canUseWorkspaceSnapshot = workspaceSwitchInFlight
            || workspaceManager?.isSwitchingWorkspace == true
            || workspaceManager == nil
        guard canUseWorkspaceSnapshot, lastKnownWorkspaceSnapshot?.consolidatedIntoWorkspaceID == nil else {
            return nil
        }
        if let tabSessionID = lastKnownWorkspaceSnapshot?.composeTabs.first(where: { $0.id == tabID })?.activeAgentSessionID {
            return tabSessionID
        }
        if let tabSessionID = lastKnownWorkspaceSnapshot?.stashedTabs.first(where: { $0.tab.id == tabID })?.tab.activeAgentSessionID {
            return tabSessionID
        }
        return nil
    }

    func composerSourceAgentSessionID(tabID: UUID, session: TabSession?) -> UUID? {
        session?.activeAgentSessionID ?? explicitActiveSessionID(for: tabID)
    }

    private func preferredSidebarSessionID(for tabID: UUID) -> UUID? {
        if let workspaceManager,
           let workspaceID = workspaceManager.activeWorkspaceID,
           let tab = workspaceManager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID)
        {
            return preferredActiveSidebarEntry(for: tabID, tabName: tab.name, workspaceID: workspaceID)?.id
        }
        return AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tabID, tabName: nil, entries: sessionIndexStore.ownerValidatedEntries(forTabID: tabID))?.id
    }

    func boundSessionID(for tabID: UUID) -> UUID? {
        explicitActiveSessionID(for: tabID) ?? preferredSidebarSessionID(for: tabID)
    }

    func agentWorkspaceLookupContextIdentity(tabID: UUID?, session: TabSession? = nil) -> AgentWorkspaceLookupContextIdentity {
        guard let tabID else {
            return AgentWorkspaceLookupContextSource(activeAgentSessionID: nil, worktreeBindings: []).identity
        }
        let resolvedSession = session ?? sessions[tabID]
        return AgentWorkspaceLookupContextSource(
            activeAgentSessionID: composerSourceAgentSessionID(tabID: tabID, session: resolvedSession),
            worktreeBindings: resolvedSession?.worktreeBindings ?? []
        ).identity
    }

    func agentWorkspaceLookupContext(tabID: UUID, session: TabSession? = nil) async -> WorkspaceLookupContext {
        guard let source = providerWorkspaceSource(tabID: tabID, session: session) else { return .visibleWorkspace }
        return await source.lookupContext()
    }

    func providerWorkspaceSource(tabID: UUID?, session: TabSession?) -> AgentSessionProviderInputRuntime.WorkspaceSource? {
        guard let store = promptManager?.workspaceFileContextStore else { return nil }
        guard let tabID else { return .init(store: store, lookupSource: nil) }
        let resolvedSession = session ?? sessions[tabID]
        let source: AgentWorkspaceLookupContextSource? = resolvedSession?.worktreeBindingTransitionInProgress == true ? nil : .init(
            activeAgentSessionID: composerSourceAgentSessionID(tabID: tabID, session: resolvedSession),
            worktreeBindings: resolvedSession?.worktreeBindings ?? []
        )
        return .init(store: store, lookupSource: source)
    }

    func makeSession(for tabID: UUID) -> TabSession {
        _ = persistenceRuntime
        _ = mcpRuntime
        #if DEBUG
            // Only headless test fixtures need immediate projections. Detached writers
            // outlive their original window and continue coalescing canonical work.
            runtimeSessionStore.observation.coalescesDerivedRefresh = { [weak self] in
                guard let self else { return true }
                return promptManager != nil || test_allowsScheduledDerivedTranscriptRefreshWithoutPromptManager
            }
        #endif
        let newSession = runtimeSessionStore.makeSession(tabID: tabID, perfRecorder: perfRecorder)
        // Initialize new session with current UI selection
        newSession.selectedAgent = selectedAgent
        newSession.selectedModelRaw = selectedModelRaw
        newSession.selectedReasoningEffortRaw = selectedReasoningEffortRaw
        newSession.autoEditEnabled = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()
        if let sessionID = explicitActiveSessionID(for: tabID),
           let indexEntry = ownerValidatedSessionIndex[sessionID]
        {
            seedUnhydratedSession(newSession, from: indexEntry)
        } else if explicitActiveSessionID(for: tabID) == nil, newSession.selectedAgent.usesClaudeTooling {
            newSession.selectedClaudeEffortRaw = newSession.selectedClaudeEffortRaw ?? providerBindingService.claudeEffortLevel(
                forModelRaw: newSession.selectedModelRaw,
                agentKind: newSession.selectedAgent
            ).rawValue
        }
        if let draft = tabDraftText.removeValue(forKey: tabID) {
            newSession.draftText = draft
        }
        return newSession
    }

    func agentMessageRuntimeFooters(for tabID: UUID?) -> [UUID: AgentMessageRuntimeFooter] {
        guard let tabID,
              let session = sessions[tabID]
        else {
            return [:]
        }
        return session.agentMessageRuntimeFootersByItemID
    }

    /// Reversal record for `recordAgentTurnUserAnchor`, so an optimistic user
    /// bubble that is later removed before provider dispatch can also roll back
    /// the turn-runtime bookkeeping recorded for it. Every restore is guarded
    /// against interleaved mutations: state is only reverted when it still
    /// matches what `recordAgentTurnUserAnchor` wrote.
    typealias AgentTurnUserAnchorRollbackState = RepoPromptAgentRuntime.AgentTurnUserAnchorRollbackState

    /// Internal rather than private so the cross-session send transaction records and rolls back
    /// exactly the same turn-runtime bookkeeping as a local submit. A parallel implementation would
    /// be a second source of truth for elapsed timers and turn footers.
    @discardableResult
    func recordAgentTurnUserAnchor(
        for session: TabSession,
        userItem: AgentChatItem
    ) -> AgentTurnUserAnchorRollbackState {
        runtimeSessionStore.turnTiming.recordAgentTurnUserAnchor(for: session, userItem: userItem)
    }

    /// Rolls back the turn-runtime bookkeeping recorded for an optimistic user
    /// bubble whose turn was never delivered to the provider. Restores are
    /// conditional so state mutated by other runtime activity in the meantime
    /// is never overwritten.
    func rollbackAgentTurnUserAnchor(
        _ rollback: AgentTurnUserAnchorRollbackState,
        session: TabSession
    ) {
        runtimeSessionStore.turnTiming.rollbackAgentTurnUserAnchor(rollback, session: session)
    }

    @discardableResult
    private func completeNextAgentTurnRuntimeFooterIfNeeded(
        for session: TabSession,
        endedAt: Date,
        maxSequenceIndexExclusive explicitMaxSequenceIndexExclusive: Int? = nil
    ) -> AgentTurnUserAnchorRollbackState.CompletedFooter? {
        runtimeSessionStore.turnTiming.completeNextAgentTurnRuntimeFooterIfNeeded(for: session, endedAt: endedAt, maxSequenceIndexExclusive: explicitMaxSequenceIndexExclusive)
    }

    func prepareSessionForRunStart(tabID: UUID, session: TabSession) async {
        if session.activeAgentSessionID == nil,
           let explicitSessionID = explicitActiveSessionID(for: tabID)
        {
            _ = installPersistentSessionBinding(
                sessionID: explicitSessionID,
                on: session,
                mutationTarget: .runtimeOnly,
                invalidateAsyncWork: false
            )
        }

        guard session.activeAgentSessionID != nil else {
            return
        }

        if !session.hasLoadedPersistedState {
            await loadSessionFromDisk(for: session)
        }
    }

    func session(for tabID: UUID, createIfNeeded: Bool) -> TabSession? {
        if let existing = sessions[tabID] {
            interactionRuntime.ensureApprovalSync(for: existing)
            return existing
        }
        guard canonicalWorkspaceHostPreparation == nil || !isAwaitingWorkspaceAdoption else { return nil }
        let explicitSessionID = explicitActiveSessionID(for: tabID)
        guard createIfNeeded || explicitSessionID != nil else {
            return nil
        }
        // A projection has no local writer slot. Never turn a rejected persistent
        // binding into a new, unbound conversation in the same carrier.
        if let explicitSessionID, canonicalWorkspaceHostPreparation != nil {
            switch runtimeSessionStore.resolveWriter(sessionID: explicitSessionID) {
            case .unavailable(.absent): break
            case .unique, .unavailable, .conflicting: return nil
            }
        }
        let newSession = makeSession(for: tabID)
        if let explicitSessionID {
            _ = installPersistentSessionBinding(
                sessionID: explicitSessionID,
                on: newSession,
                mutationTarget: .runtimeOnly,
                invalidateAsyncWork: false
            )
        }
        if newSession.activeAgentSessionID == nil {
            let draft = workspaceManager.flatMap { manager in
                manager.activeWorkspaceID.flatMap { workspaceID in
                    manager.composeTab(for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID))
                }
            }
            newSession.initializeUnboundConversation(isForegroundDraft: draft?.isForegroundAgentDraft == true)
        }
        seedSortMetadataForUnhydratedSession(newSession, tabID: tabID)
        installRuntimeSession(newSession)
        if let scope = transcriptPresentationScope(for: newSession) {
            if explicitSessionID != nil { transcriptRestoration.expectSavedBinding(in: scope) }
            if tabID == currentTabID, !isActiveUISyncSuppressed { syncTranscriptUIState() }
        }
        interactionRuntime.ensureApprovalSync(for: newSession)
        return newSession
    }

    private func seedSortMetadataForUnhydratedSession(_ session: TabSession, tabID: UUID) {
        guard session.activeAgentSessionID != nil, !session.hasLoadedPersistedState else { return }
        if let sessionID = session.activeAgentSessionID,
           let indexEntry = ownerValidatedSessionIndex[sessionID]
        {
            seedUnhydratedSession(session, from: indexEntry)
        }
        if let cachedLastUserMessageAt = ownerValidatedSessionListSortDates[tabID] {
            session.lastUserMessageAt = cachedLastUserMessageAt
        }
        if let tabLastModified = promptManager?.currentComposeTabs.first(where: { $0.id == tabID })?.lastModified
            ?? workspaceManager?.composeTab(with: tabID)?.lastModified
        {
            session.lastActivityAt = tabLastModified
        }
    }

    private func seedUnhydratedSession(_ session: TabSession, from indexEntry: AgentSessionIndexEntry) {
        let normalizedSelection = AgentModelCatalog.normalizePersistedSelection(
            agentRaw: indexEntry.agentKindRaw,
            modelRaw: indexEntry.agentModelRaw
        )
        session.selectedAgent = normalizedSelection.agent
        session.selectedModelRaw = normalizedSelection.modelRaw
        session.selectedReasoningEffortRaw = indexEntry.agentReasoningEffortRaw
        session.selectedClaudeEffortRaw = session.selectedAgent.usesClaudeTooling
            ? indexEntry.agentReasoningEffortRaw : nil
        session.acpModelParameterSelections = indexEntry.acpModelParameterSelections
        session.createdByOverseerSessionID = indexEntry.createdByOverseerSessionID
        session.organizationalParentID = indexEntry.organizationalParentID
        session.delegationScopeID = indexEntry.delegationScopeID
        session.autoEditEnabled = indexEntry.autoEditEnabled
        session.oversight.autoWakeOnUpdates = indexEntry.autoWakeOnOversightUpdates
        session.oversight.autoWakeTargetSessionIDs = indexEntry.agentSessionLinkAutoWakeTargetSessionIDs
        session.oversight.routineWakeIntervalEnabled = indexEntry.routineWakeIntervalEnabled
        session.oversight.routineWakeIntervalSeconds = AgentSessionLinkRoutineWakeInterval.normalized(indexEntry.routineWakeIntervalSeconds)
        session.oversight.periodicIdleWakeEnabled = indexEntry.periodicIdleWakeEnabled
        // The index cannot opt a replacement binding into standalone provider turns.
        session.oversight.periodicIdleWakeAllowsStandalone = false
        session.oversight.periodicIdleWakeIntervalSeconds = AgentSessionLinkPeriodicWakeInterval.normalized(indexEntry.periodicIdleWakeIntervalSeconds)
    }

    func applyTranscriptViewportBindingState(
        to session: TabSession,
        viewportState: AgentTranscriptViewportState,
        armingState: AgentTranscriptAutoFollowArmingState? = nil
    ) {
        let nextArmingState = armingState ?? session.transcriptAutoFollowArmingState
        guard session.transcriptViewportState != viewportState
            || session.transcriptAutoFollowArmingState != nextArmingState
        else {
            return
        }
        session.transcriptViewportState = viewportState
        session.transcriptAutoFollowArmingState = nextArmingState
        guard session.tabID == currentTabID else { return }
        updateBindingsFromSession(session)
    }

    func cancelPersistedLoad(for session: TabSession) {
        session.persistedLoadTask?.cancel()
        session.persistedLoadTask = nil
    }

    func markSessionAsFreshlyCreated(_ session: TabSession) {
        guard case .creating = session.qualifiedRestorationReadiness else { return }
        cancelPersistedLoad(for: session)
        let isLiveSession = sessions[session.tabID] === session
        if isLiveSession { transcriptRestoration.invalidateBinding(for: session.tabID) }
        defer {
            if isLiveSession { syncTranscriptUIState() }
        }
        session.hasLoadedPersistedState = true
        session.lastActivityAt = Date()
        session.lastUserMessageAt = nil
        session.parentSessionID = nil
        session.createdByOverseerSessionID = nil
        session.ownedSubagentOf = nil
        session.organizationalParentID = nil
        session.delegationScopeID = nil
        session.worktreeBindings = []
        session.worktreeMergeOperations = []
        sessionIndexStore.removeSortDate(forTabID: session.tabID)
        if currentTabID == session.tabID {
            activeSessionLoadInProgressTabID = nil
            workspaceSwitchInFlight = false
            setActiveTranscriptBindingsHydrated(true)
        }
    }

    func session(for tabID: UUID) -> TabSession {
        // The create-if-needed path only refuses while the canonical presenter lacks authority.
        // Never bypass it by inserting a fallback into the old scope.
        session(for: tabID, createIfNeeded: true) ?? unadmittedSession(tabID: tabID)
    }

    func applyEditsScope(for tabID: UUID) -> ApplyEditsApprovalScope {
        ApplyEditsApprovalScope(windowID: windowID, tabID: tabID)
    }

    func teardownApplyEditsApprovalSessionSync(
        for session: TabSession,
        cleanupScope: Bool
    ) async {
        await interactionRuntime.teardownApprovalSync(for: session, cleanupScope: cleanupScope)
    }

    private func handleSidebarRefreshBindingMutation(
        tabID: UUID,
        sessionID: UUID?
    ) {
        // Native row providers capture the UUID from the sidebar's cached row.
        // Publish identity changes even when no index refresh is in flight.
        syncSidebarUIState(refresh: true, reason: .sessionList)
        guard let token = activeSessionIndexRefreshToken,
              sessionIndexStore.isOwnerCurrent(token.owner),
              activeSessionIndexRefreshValidTabIDs.contains(tabID)
        else {
            return
        }
        let expectedSessionID = activeSessionIndexRefreshBoundSessionIDByTabID[tabID]
        guard expectedSessionID != sessionID else { return }

        let workspace = currentWorkspaceSnapshot(for: token.owner)
            ?? activeSessionIndexRefreshWorkspace
        cancelSessionIndexRefresh()
        sessionIndexStore.setSessionListCacheReady(false, for: token.owner)
        guard let workspace,
              workspace.id == token.owner.workspaceID,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            // Mismatched owner/workspace abandons the old transaction (§5.5).
            sessionIndexStore.abandonSidebarRestore(owner: token.owner)
            return
        }
        // Same-owner restart is a replacement: the join transfers to the new token.
        refreshSessionListCache(for: workspace, owner: token.owner)
    }

    /// Identity-only preparation of already-loaded state. Never mounts, hydrates, or resumes.
    /// A repaired binding remains pending: menu activity cannot earn restoration authority.
    func prepareSidebarOversightSession(tabID: UUID, sessionID: UUID, workspaceID: UUID) {
        guard let session = sessions[tabID], session.activeAgentSessionID == nil,
              session.hasLoadedPersistedState, session.persistedLoadTask == nil,
              !session.bindingTransitionInProgress, !bindingHasSynchronousOwnership(session), !session.isDirty,
              !Task.isCancelled, workspaceManager?.activeWorkspaceID == workspaceID,
              agentSessionLinkComposeTabDescriptors().contains(where: {
                  $0.tabID == tabID && $0.sessionID == sessionID && $0.workspaceID == workspaceID
              }),
              AgentSessionLinkRuntimeBridge.shared.canPrepareSidebarSession(.init(
                  windowID: windowID, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID
              )),
              !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
              !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID)
        else { return }
        _ = installPersistentSessionBinding(
            sessionID: sessionID, on: session, mutationTarget: .runtimeOnly, invalidateAsyncWork: false
        )
        if currentTabID == session.tabID {
            publishTranscriptPresentation(from: session)
        }
    }

    enum PersistentSessionBindingMutationTarget {
        case runtimeOnly
        case compareAndSet(workspaceID: UUID)
    }

    /// Single mutation path for the runtime binding between a compose tab and a
    /// persistent Agent session. Workspace metadata mirrors this identity but is
    /// never used as a generation source.
    @discardableResult
    func installPersistentSessionBinding(
        sessionID: UUID?,
        on session: TabSession,
        mutationTarget: PersistentSessionBindingMutationTarget,
        invalidateAsyncWork: Bool,
        freshCreation: AgentSessionCreationClaim? = nil
    ) -> AgentPersistentSessionBindingIdentity? {
        if let sessionID, !runtimeSessionStore.permitsBinding(sessionID, on: session) { return nil }
        if let sessionID,
           preparedSessionRuntimes?.hasPreparedRuntime(sessionID) == true
        {
            return nil
        }
        if let freshCreation, case let .compareAndSet(workspaceID) = mutationTarget,
           freshCreation.workspaceID != workspaceID { return nil }
        var qualifiesUnscopedBinding = false
        if session.activeAgentSessionID == sessionID {
            guard case let .compareAndSet(workspaceID) = mutationTarget,
                  let binding = session.persistentSessionBindingIdentity
            else {
                return session.persistentSessionBindingIdentity
            }
            if let boundWorkspaceID = binding.workspaceID {
                return boundWorkspaceID == workspaceID ? binding : nil
            }
            // An explicit carrier CAS may qualify an otherwise idle unscoped binding. Rotate
            // its incarnation and rehydrate; neither UI selection nor old readiness earns the
            // new workspace's payload authority. Never disturb admitted work or an in-flight save.
            guard !session.bindingTransitionInProgress, !session.isDirty,
                  !session.qualifiedRestorationReadiness.isCreating,
                  !bindingHasSynchronousOwnership(session),
                  !saveInFlightSessionIDs.contains(binding.sessionID),
                  workspaceManager?.activeAgentSessionID(forTabID: session.tabID, inWorkspaceID: workspaceID) == binding.sessionID
            else { return nil }
            qualifiesUnscopedBinding = true
        }

        if let owner = session.oracleBackgroundOwner {
            runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).closeOracleBackground(for: session)
            guard OracleBackgroundInvocationRegistry.shared.isDrained(owner) else { return nil }
            session.oracleBackgroundOwner = nil
            session.oracleBackgroundDrain = nil
            session.oracleBackgroundAwareness.resetContext()
        }
        let previousSessionID = session.activeAgentSessionID
        let previousBinding = session.persistentSessionBindingIdentity
        var deferredCreationWorkspaceID: UUID?
        switch mutationTarget {
        case .runtimeOnly:
            break
        case let .compareAndSet(workspaceID):
            guard let workspaceManager else { return nil }
            let currentWorkspaceSessionID = workspaceManager.activeAgentSessionID(
                forTabID: session.tabID,
                inWorkspaceID: workspaceID
            )
            guard currentWorkspaceSessionID == previousSessionID else {
                #if DEBUG
                    perfRecorder.event(
                        "agentSessionBinding.workspaceConflict",
                        tabID: session.tabID,
                        fields: [
                            "expectedSessionID": previousSessionID?.uuidString ?? "nil",
                            "currentSessionID": currentWorkspaceSessionID?.uuidString ?? "nil",
                            "requestedSessionID": sessionID?.uuidString ?? "nil"
                        ]
                    )
                #endif
                return nil
            }
            if freshCreation != nil {
                guard previousSessionID == nil else { return nil }
                deferredCreationWorkspaceID = workspaceID
            } else {
                guard workspaceManager.compareAndSetActiveAgentSessionID(
                    expected: previousSessionID,
                    replacement: sessionID,
                    forTabID: session.tabID,
                    inWorkspaceID: workspaceID
                ) else {
                    return nil
                }
            }
        }

        if session.claudeController != nil {
            let retiredRunID = session.runID
            claudeCoordinator.prepareForConversationResetSync(session)
            if let retiredRunID {
                Task { await self.cleanupLegacyMCPRunRoutingIfPresent(boundSessionID: previousSessionID, liveSession: nil, explicitRunID: retiredRunID, reason: "claudeNative.rebind") }
            }
        }
        if invalidateAsyncWork {
            cancelPersistedLoad(for: session)
            removePendingUIRefresh(for: session.tabID)
        }
        _ = session.beginPersistentBindingTransition()
        let bindingWorkspaceID: UUID?
        switch mutationTarget {
        case let .compareAndSet(workspaceID):
            bindingWorkspaceID = workspaceID
        case .runtimeOnly:
            // Multiple physical claims can identify one workspace. Keep them all for
            // mutation admission, which must still refuse an ambiguous tab.
            if let freshCreation {
                bindingWorkspaceID = freshCreation.workspaceID
            } else {
                let claims = workspaceManager?.sessionCarriers(sessionIDs: [], tabIDs: [session.tabID]) ?? []
                let owner = claims.first?.workspaceID
                bindingWorkspaceID = claims.allSatisfy { $0.workspaceID == owner } ? owner : nil
            }
        }
        let binding = sessionID.map {
            AgentPersistentSessionBindingIdentity(tabID: session.tabID, sessionID: $0, workspaceID: bindingWorkspaceID)
        }
        session.installPersistentSessionBinding(binding)
        if qualifiesUnscopedBinding { session.hasLoadedPersistedState = false }
        if let freshCreation {
            _ = session.acceptFreshCreation(freshCreation, workspaceID: freshCreation.workspaceID)
        }
        if let workspaceID = deferredCreationWorkspaceID {
            guard freshCreation?.creationHandle != nil,
                  workspaceManager?.compareAndSetActiveAgentSessionID(
                      expected: previousSessionID, replacement: sessionID,
                      forTabID: session.tabID, inWorkspaceID: workspaceID
                  ) == true
            else {
                // Only this unpublished fresh binding is rolled back. Its consumed claim is retired.
                session.installPersistentSessionBinding(previousBinding)
                return nil
            }
        }
        // The previous incarnation's presentation evidence never describes the new scope (§4.1/§4.2).
        if sessions[session.tabID] === session {
            transcriptRestoration.invalidateBinding(for: session.tabID)
            if !isActiveUISyncSuppressed {
                syncTranscriptUIState()
            }
        }
        handleSidebarRefreshBindingMutation(
            tabID: session.tabID,
            sessionID: sessionID
        )
        rebuildAgentSessionLinkSubagentCensus()
        postAgentSessionBindingDidChange(
            tabID: session.tabID,
            previousSessionID: previousSessionID,
            sessionID: sessionID
        )

        if session.tabID == currentTabID {
            publishLoadingTranscriptPresentation(tabID: session.tabID)
        }
        #if DEBUG
            let workspaceMetadataUpdated = switch mutationTarget {
            case .runtimeOnly: false
            case .compareAndSet: true
            }
            perfRecorder.event(
                "agentSessionBinding.mutated",
                tabID: session.tabID,
                fields: [
                    "sessionID": sessionID?.uuidString ?? "nil",
                    "bindingGeneration": binding?.generation.uuidString ?? "nil",
                    "transitionGeneration": String(session.bindingTransitionGeneration),
                    "workspaceMetadataUpdated": String(workspaceMetadataUpdated)
                ]
            )
        #endif
        return binding
    }

    @discardableResult
    func installPersistentSessionBindingUpdatingInferredWorkspace(
        sessionID: UUID?,
        on session: TabSession,
        invalidateAsyncWork: Bool,
        freshCreation: AgentSessionCreationClaim? = nil
    ) -> AgentPersistentSessionBindingIdentity? {
        guard let workspaceManager else {
            return installPersistentSessionBinding(
                sessionID: sessionID,
                on: session,
                mutationTarget: .runtimeOnly,
                invalidateAsyncWork: invalidateAsyncWork,
                freshCreation: freshCreation
            )
        }

        let workspaceID: UUID? = if let activeWorkspaceID = workspaceManager.activeWorkspaceID {
            activeWorkspaceID
        } else if let ownerWorkspaceID = sessionIndexOwner?.workspaceID {
            ownerWorkspaceID
        } else if let snapshotWorkspaceID = lastKnownWorkspaceSnapshot?.id {
            snapshotWorkspaceID
        } else {
            workspaceManager.uniqueSessionCarrier(tabID: session.tabID)?.workspaceID
        }
        guard let workspaceID else { return nil }
        return installPersistentSessionBinding(
            sessionID: sessionID,
            on: session,
            mutationTarget: .compareAndSet(workspaceID: workspaceID),
            invalidateAsyncWork: invalidateAsyncWork,
            freshCreation: freshCreation
        )
    }

    func postAgentSessionBindingDidChange(
        tabID: UUID,
        previousSessionID: UUID?,
        sessionID: UUID?
    ) {
        NotificationCenter.default.post(
            name: .agentSessionBindingDidChange,
            object: self,
            userInfo: [
                "tabID": tabID,
                "windowID": windowID,
                "routeID": runtimeHost.routeID,
                "previousSessionID": previousSessionID as Any,
                "sessionID": sessionID as Any
            ]
        )
    }

    /// Single creation point for attaching an Agent session identity to a compose tab.
    @discardableResult
    func ensureSessionBoundToTab(
        _ session: TabSession, onCreated: ((AgentSessionCreationHandle) -> Void)? = nil
    ) -> UUID? {
        if let existing = session.activeAgentSessionID {
            return existing
        }
        guard let workspaceID = workspaceManager?.activeWorkspaceID else { return nil }
        let creation = AgentSessionCreationClaim(workspaceID: workspaceID)
        let binding = runtimeSessionStore.presentation.withActiveUISyncSuppressed {
            installPersistentSessionBindingUpdatingInferredWorkspace(
                sessionID: creation.sessionID,
                on: session,
                invalidateAsyncWork: true,
                freshCreation: creation
            )
        }
        syncTranscriptUIState()
        if let handle = creation.creationHandle {
            onCreated?(handle)
        }
        return binding?.sessionID
    }

    /// A point snapshot closes over the target's real tab claims, including claims by another
    /// identity on those tabs. No unrelated carrier or metadata row participates in resolution.
    func makePersistentBindingResolutionSnapshot(for sessionIDs: Set<UUID>) -> PersistentBindingResolutionSnapshot {
        guard let workspaceManager else { return makePersistentBindingResolutionSnapshot() }
        #if DEBUG
            test_persistentBindingResolutionSnapshotBuildCount &+= 1
        #endif
        let index = ownerValidatedSessionIndex
        var indexed: [UUID: UUID] = [:]
        var tabIDs: Set<UUID> = []
        for id in sessionIDs {
            if let tabID = index[id]?.tabID {
                indexed[id] = tabID
                tabIDs.insert(tabID)
            }
            tabIDs.formUnion(runtimeSessionStore.liveSessionTabIDs(for: id))
        }
        let persisted = workspaceManager.sessionBindingCarrierSnapshot(sessionIDs: sessionIDs, additionalTabIDs: tabIDs)
        tabIDs.formUnion(persisted.claims.keys)
        var live: [UUID: UUID] = [:]
        for tabID in tabIDs {
            #if DEBUG
                test_persistentBindingClaimRowsVisited += 1
            #endif
            if let id = sessions[tabID]?.activeAgentSessionID {
                live[tabID] = id
            }
        }
        return persistentBindingSnapshot(
            liveClaimsByTabID: live, workspaceClaimsByTabID: persisted.claims,
            indexedTabIDBySessionID: indexed, composeTabIDs: persisted.composeTabIDs
        )
    }

    private func persistentBindingSnapshot(
        liveClaimsByTabID: [UUID: UUID], workspaceClaimsByTabID: [UUID: Set<UUID>],
        indexedTabIDBySessionID: [UUID: UUID], composeTabIDs: Set<UUID>
    ) -> PersistentBindingResolutionSnapshot {
        var claimedTabIDsBySessionID: [UUID: Set<UUID>] = [:]
        var conflictingTabIDsBySessionID: [UUID: Set<UUID>] = [:]
        for (tabID, sessionID) in liveClaimsByTabID {
            claimedTabIDsBySessionID[sessionID, default: []].insert(tabID)
        }
        for (tabID, persistedClaims) in workspaceClaimsByTabID {
            for sessionID in persistedClaims {
                claimedTabIDsBySessionID[sessionID, default: []].insert(tabID)
            }
            if persistedClaims.count > 1 || liveClaimsByTabID[tabID].map({ !persistedClaims.isEmpty && !persistedClaims.contains($0) }) == true {
                for sessionID in persistedClaims {
                    conflictingTabIDsBySessionID[sessionID, default: []].insert(tabID)
                }
                if let liveID = liveClaimsByTabID[tabID] {
                    conflictingTabIDsBySessionID[liveID, default: []].insert(tabID)
                }
            }
        }
        return PersistentBindingResolutionSnapshot(
            liveClaimsByTabID: liveClaimsByTabID, workspaceClaimsByTabID: workspaceClaimsByTabID,
            claimedTabIDsBySessionID: claimedTabIDsBySessionID, conflictingTabIDsBySessionID: conflictingTabIDsBySessionID,
            indexedTabIDBySessionID: indexedTabIDBySessionID, composeTabIDs: composeTabIDs
        )
    }

    func makePersistentBindingResolutionSnapshot() -> PersistentBindingResolutionSnapshot {
        #if DEBUG
            test_persistentBindingResolutionSnapshotBuildCount &+= 1
        #endif
        let liveClaimsByTabID = Dictionary(uniqueKeysWithValues: sessions.values.compactMap { session in
            session.activeAgentSessionID.map { (session.tabID, $0) }
        })
        var workspaceClaimsByTabID: [UUID: Set<UUID>] = [:]
        var composeTabIDs = Set<UUID>()

        let workspaces = workspaceManager?.workspaces ?? lastKnownWorkspaceSnapshot.map { [$0] } ?? []
        for workspace in workspaces where workspace.consolidatedIntoWorkspaceID == nil {
            for tab in workspace.composeTabs {
                if workspaceManager != nil {
                    composeTabIDs.insert(tab.id)
                }
                if let claimedSessionID = tab.activeAgentSessionID {
                    workspaceClaimsByTabID[tab.id, default: []].insert(claimedSessionID)
                }
            }
            for stashed in workspace.stashedTabs {
                if let claimedSessionID = stashed.tab.activeAgentSessionID {
                    workspaceClaimsByTabID[stashed.tab.id, default: []].insert(claimedSessionID)
                }
            }
        }

        return persistentBindingSnapshot(
            liveClaimsByTabID: liveClaimsByTabID,
            workspaceClaimsByTabID: workspaceClaimsByTabID,
            indexedTabIDBySessionID: ownerValidatedSessionIndex.mapValues(\.tabID),
            composeTabIDs: composeTabIDs
        )
    }

    func persistentBindingResolution(
        for sessionID: UUID,
        using snapshot: PersistentBindingResolutionSnapshot,
        includeIndexFallback: Bool = true
    ) -> PersistentBindingResolution {
        let authoritativeCandidates = snapshot.claimedTabIDsBySessionID[sessionID] ?? []
        let conflictingTabIDs = snapshot.conflictingTabIDsBySessionID[sessionID] ?? []

        if !conflictingTabIDs.isEmpty || authoritativeCandidates.count > 1 {
            let candidates = authoritativeCandidates.union(conflictingTabIDs).sorted { $0.uuidString < $1.uuidString }
            #if DEBUG
                perfRecorder.event(
                    "mcp.routing.ambiguousAgentSession",
                    fields: [
                        "sessionID": sessionID.uuidString,
                        "candidateTabIDs": candidates.map(\.uuidString).joined(separator: ","),
                        "conflictingTabIDs": conflictingTabIDs.map(\.uuidString).sorted().joined(separator: ",")
                    ]
                )
            #endif
            return .ambiguous(tabIDs: candidates)
        }
        if let tabID = authoritativeCandidates.first {
            return .unique(tabID: tabID)
        }
        if includeIndexFallback,
           let indexedTabID = snapshot.indexedTabIDBySessionID[sessionID],
           snapshot.composeTabIDs.contains(indexedTabID),
           snapshot.liveClaimsByTabID[indexedTabID] == nil,
           snapshot.workspaceClaimsByTabID[indexedTabID]?.isEmpty != false
        {
            return .unique(tabID: indexedTabID)
        }
        return .notFound
    }

    func persistentBindingResolution(
        for sessionID: UUID,
        includeIndexFallback: Bool = true
    ) -> PersistentBindingResolution {
        persistentBindingResolution(
            for: sessionID,
            using: makePersistentBindingResolutionSnapshot(for: [sessionID]),
            includeIndexFallback: includeIndexFallback
        )
    }

    func ambiguousAgentSessionError() -> MCPError {
        MCPError.invalidParams(
            "ambiguous_agent_session: The requested agent session is bound to multiple tabs."
        )
    }

    func authoritativeLiveSession(for sessionID: UUID) throws -> TabSession? {
        try authoritativeLiveSession(for: sessionID, using: makePersistentBindingResolutionSnapshot(for: [sessionID]))
    }

    /// Fresh rich liveness values sharing one carrier census, for synchronous inventory projection.
    func authoritativeLiveSessions(for sessionIDs: Set<UUID>) -> [UUID: Result<TabSession?, Error>] {
        guard !sessionIDs.isEmpty else { return [:] }
        let snapshot = makePersistentBindingResolutionSnapshot(for: sessionIDs)
        return Dictionary(uniqueKeysWithValues: sessionIDs.map { id in
            (id, Result { try authoritativeLiveSession(for: id, using: snapshot) })
        })
    }

    /// Immutable observations from one synchronous binding census. Never retain these across an
    /// await or mutation as an authority proof; each operation must take a fresh census.
    typealias AuthoritativeLiveSessionState = AgentModeAuthoritativeLiveSessionState

    func authoritativeLiveSessionStates(for sessionIDs: Set<UUID>) -> [UUID: AuthoritativeLiveSessionState] {
        authoritativeLiveSessionCensus(for: sessionIDs).states
    }

    /// Rich liveness values and their states observed from one binding census, for a read that needs
    /// both (runtime owners and liveness accounting) without building a second census in the same turn.
    struct AuthoritativeLiveSessionCensus {
        let sessions: [UUID: Result<TabSession?, Error>]
        /// Observed when the census is taken, never re-derived later from a mutated session.
        let states: [UUID: AuthoritativeLiveSessionState]
    }

    func authoritativeLiveSessionCensus(for sessionIDs: Set<UUID>) -> AuthoritativeLiveSessionCensus {
        let sessions = authoritativeLiveSessions(for: sessionIDs)
        return AuthoritativeLiveSessionCensus(sessions: sessions, states: sessions.mapValues { result in
            switch result {
            case let .success(session?): session.runState.isActive ? .running : .idle
            case .success(nil): .notFound
            case .failure: .ambiguous
            }
        })
    }

    func authoritativeLiveSession(
        for sessionID: UUID,
        using snapshot: PersistentBindingResolutionSnapshot
    ) throws -> TabSession? {
        switch persistentBindingResolution(for: sessionID, using: snapshot) {
        case let .unique(tabID):
            guard let session = sessions[tabID], session.activeAgentSessionID == sessionID else { return nil }
            return session
        case .notFound:
            return nil
        case .ambiguous:
            throw ambiguousAgentSessionError()
        }
    }

    func persistentBindingTransitionIsCurrent(_ token: PersistentBindingTransitionToken) -> Bool {
        guard let session = sessions[token.tabID] else { return false }
        return token.matches(session)
    }

    private func bindingHasSynchronousOwnership(_ session: TabSession) -> Bool {
        session.activeRunOwnership != nil
            || session.runState.isActive
            || session.mcpControlContext != nil
            || session.hasBindingBlockingInteraction
    }

    private func bindingHasOwnership(_ session: TabSession, sessionID: UUID?) async -> Bool {
        if bindingHasSynchronousOwnership(session) {
            return true
        }
        guard let sessionID else { return false }
        return await AgentRunSessionStore.hasActiveRegistration(sessionID: sessionID)
    }

    @discardableResult
    func rebindPersistentSession(
        _ requestedSessionID: UUID,
        to targetSession: TabSession,
        expectedTransition: PersistentBindingTransitionToken? = nil,
        requiresHydration: Bool = false,
        workspaceLink: Bool = false,
        visitIntent: UUID? = nil,
        bindingCommitIsCurrent: (@MainActor () -> Bool)? = nil
    ) async throws -> AgentPersistentSessionBindingIdentity {
        let owners = preparedSessionRuntimes
        let intent = visitIntent
        func visitIsCurrent() -> Bool {
            intent == nil || owners?.isRuntimeVisitIntentCurrent(requestedSessionID, intent: intent) == true
        }
        guard visitIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
        func checkPreparedOwner() throws {
            if workspaceLink, preparedSessionRuntimes?.hasPreparedRuntime(requestedSessionID) == true {
                throw PersistentBindingMutationError.blockedByOwnership
            }
        }
        try checkPreparedOwner()
        guard let targetMembership = runtimeSessionStore.membership(of: targetSession),
              targetMembership.permitsBindingPreparation else { throw PersistentBindingMutationError.staleTransition }
        if !workspaceLink,
           let owners,
           await !(owners.releasePreparedOversightOwnerForVisit(sessionID: requestedSessionID, preparingReplacement: false))
        {
            if let workspace = workspaceManager?.activeWorkspace {
                let tabID = targetSession.tabID
                let expectedVisibleID = workspaceManager?.activeAgentSessionID(forTabID: tabID)
                owners.queuePreparedRuntimeVisit(requestedSessionID, intent: intent) { [weak self, weak targetSession] in
                    guard let self, let targetSession, !self.hasPreparedForWindowClose,
                          sessions[tabID] === targetSession,
                          workspaceManager?.activeWorkspaceID == workspace.id,
                          workspaceManager?.activeAgentSessionID(forTabID: tabID) == expectedVisibleID else { return }
                    _ = await activateRoutedAgentSession(tabID: tabID, sessionID: requestedSessionID, workspace: workspace, visitIntent: intent)
                }
            }
            throw PersistentBindingMutationError.blockedByOwnership
        }
        guard visitIsCurrent(), targetMembership.permitsBindingPreparation else { throw PersistentBindingMutationError.staleTransition }
        if targetSession.activeAgentSessionID == requestedSessionID,
           let binding = targetSession.persistentSessionBindingIdentity
        {
            return binding
        }
        guard await runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).awaitOracleBackgroundDrain(for: targetSession) else { throw PersistentBindingMutationError.blockedByOwnership }
        try checkPreparedOwner()
        guard targetMembership.permitsBindingPreparation else { throw PersistentBindingMutationError.staleTransition }

        let existingSourceTabID: UUID? = switch persistentBindingResolution(for: requestedSessionID) {
        case let .unique(tabID): tabID
        case .notFound: nil
        case .ambiguous: throw ambiguousAgentSessionError()
        }
        let sourceSession = existingSourceTabID.flatMap { sessions[$0] }
        let sourceMembership = sourceSession.flatMap { runtimeSessionStore.membership(of: $0) }
        @MainActor func preparationIsCurrent() -> Bool {
            visitIsCurrent() && targetMembership.permitsBindingPreparation
                && (sourceSession == nil || sourceMembership?.permitsBindingPreparation == true)
        }
        guard preparationIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
        if let sourceSession, sourceSession !== targetSession {
            guard await runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).awaitOracleBackgroundDrain(for: sourceSession) else { throw PersistentBindingMutationError.blockedByOwnership }
            try checkPreparedOwner()
        }
        guard preparationIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
        let targetCurrentSessionID = targetSession.activeAgentSessionID

        let targetToken: PersistentBindingTransitionToken
        if let expectedTransition {
            guard targetSession.bindingTransitionInProgress,
                  persistentBindingTransitionIsCurrent(expectedTransition)
            else {
                throw PersistentBindingMutationError.staleTransition
            }
            targetToken = expectedTransition
        } else {
            guard !targetSession.bindingTransitionInProgress else {
                throw PersistentBindingMutationError.blockedByOwnership
            }
            _ = targetSession.beginPersistentBindingTransition()
            targetToken = targetSession.persistentBindingTransitionToken()
        }
        var sourceToken: PersistentBindingTransitionToken?
        var sourceReadiness: AgentSessionRestorationReadiness?
        let sourceWorkspaceID = workspaceManager?.activeWorkspaceID
        defer {
            // Finish only the generations this operation began. Releasing that preparation
            // latch is not permission to restore a proof onto a reacquired membership.
            targetSession.finishPersistentBindingTransition(generation: targetToken.transitionGeneration)
            if let sourceSession, let sourceToken {
                sourceSession.finishPersistentBindingTransition(generation: sourceToken.transitionGeneration)
                // A refused move must not strand the unchanged source in pending restoration.
                // Requalify only its prior proof while this exact transition still owns its carrier.
                if let sourceReadiness, sourceReadiness.isAuthoritative,
                   sourceMembership?.isCurrent == true,
                   persistentBindingTransitionIsCurrent(sourceToken),
                   sourceSession.restorationReadiness == .unbound,
                   let sourceWorkspaceID,
                   workspaceManager?.activeWorkspaceID == sourceWorkspaceID,
                   workspaceManager?.activeAgentSessionID(forTabID: sourceSession.tabID, inWorkspaceID: sourceWorkspaceID)
                   == sourceToken.binding?.sessionID
                {
                    restoreReadinessAfterRefusedTransition(sourceReadiness, for: sourceSession, expectedTransition: sourceToken)
                }
            }
        }

        guard preparationIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
        if let sourceSession, sourceSession !== targetSession {
            guard !sourceSession.bindingTransitionInProgress else {
                throw PersistentBindingMutationError.blockedByOwnership
            }
            if sourceSession.permitsBoundOperationAndSave {
                sourceReadiness = sourceSession.qualifiedRestorationReadiness
            }
            _ = sourceSession.beginPersistentBindingTransition()
            sourceToken = sourceSession.persistentBindingTransitionToken()
        }
        guard preparationIsCurrent() else { throw PersistentBindingMutationError.staleTransition }

        if await bindingHasOwnership(targetSession, sessionID: targetCurrentSessionID) {
            throw PersistentBindingMutationError.blockedByOwnership
        }
        try checkPreparedOwner()
        guard preparationIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
        if let sourceSession, sourceSession !== targetSession,
           await bindingHasOwnership(sourceSession, sessionID: requestedSessionID)
        {
            throw PersistentBindingMutationError.blockedByOwnership
        }

        try checkPreparedOwner()
        guard preparationIsCurrent(), persistentBindingTransitionIsCurrent(targetToken) else {
            throw PersistentBindingMutationError.staleTransition
        }
        if let sourceToken, !persistentBindingTransitionIsCurrent(sourceToken) {
            throw PersistentBindingMutationError.staleTransition
        }
        let targetHasRegistration = await AgentRunSessionStore.hasActiveRegistration(
            sessionID: targetCurrentSessionID ?? requestedSessionID
        )
        try checkPreparedOwner()
        guard preparationIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
        guard !bindingHasSynchronousOwnership(targetSession),
              !targetHasRegistration
        else {
            throw PersistentBindingMutationError.blockedByOwnership
        }
        if let sourceSession, sourceSession !== targetSession {
            let sourceHasRegistration = await AgentRunSessionStore.hasActiveRegistration(
                sessionID: requestedSessionID
            )
            try checkPreparedOwner()
            guard preparationIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
            guard !bindingHasSynchronousOwnership(sourceSession),
                  !sourceHasRegistration
            else {
                throw PersistentBindingMutationError.blockedByOwnership
            }
        }

        #if DEBUG
            await test_afterRebindOwnershipChecks?()
        #endif
        func validateVisibleBindings() throws {
            guard let workspaceManager else { return }
            guard workspaceManager.activeAgentSessionID(forTabID: targetSession.tabID) == targetCurrentSessionID else {
                throw PersistentBindingMutationError.staleTransition
            }
            if let sourceSession, sourceSession !== targetSession {
                guard workspaceManager.activeAgentSessionID(forTabID: sourceSession.tabID) == requestedSessionID else {
                    throw PersistentBindingMutationError.staleTransition
                }
            }
        }
        func validateRebindCommit() throws {
            guard !Task.isCancelled, !hasPreparedForWindowClose, preparationIsCurrent(),
                  bindingCommitIsCurrent?() != false,
                  workspaceManager?.activeWorkspaceID == sourceWorkspaceID,
                  !workspaceLink || workspaceManager?.isSwitchingWorkspace == false,
                  persistentBindingTransitionIsCurrent(targetToken),
                  sourceToken.map({ persistentBindingTransitionIsCurrent($0) }) ?? true
            else { throw PersistentBindingMutationError.staleTransition }
            if preparedSessionRuntimes?.hasPreparedRuntime(requestedSessionID) == true {
                throw PersistentBindingMutationError.blockedByOwnership
            }
            guard !bindingHasSynchronousOwnership(targetSession),
                  sourceSession.map({ !bindingHasSynchronousOwnership($0) }) ?? true
            else { throw PersistentBindingMutationError.blockedByOwnership }
            try validateVisibleBindings()
        }
        try validateRebindCommit()
        if let targetCurrentSessionID, targetCurrentSessionID != requestedSessionID {
            await releaseSessionWorktreeOwnership(sessionID: targetCurrentSessionID)
            #if DEBUG
                await test_afterRebindWorktreeRelease?()
            #endif
            // Releasing the old worktree can suspend. Keep both bindings intact until the
            // original visit and both carriers are still current at the point of mutation.
            try validateRebindCommit()
        }

        if let sourceSession, sourceSession !== targetSession {
            _ = installPersistentSessionBindingUpdatingInferredWorkspace(
                sessionID: nil,
                on: sourceSession,
                invalidateAsyncWork: true
            )
            guard sourceSession.activeAgentSessionID == nil else {
                throw PersistentBindingMutationError.staleTransition
            }
        }

        if requiresHydration {
            targetSession.hasLoadedPersistedState = false
        }
        guard let binding = installPersistentSessionBindingUpdatingInferredWorkspace(
            sessionID: requestedSessionID,
            on: targetSession,
            invalidateAsyncWork: true
        ), binding.sessionID == requestedSessionID else {
            if let sourceSession, sourceSession !== targetSession {
                _ = installPersistentSessionBindingUpdatingInferredWorkspace(
                    sessionID: requestedSessionID,
                    on: sourceSession,
                    invalidateAsyncWork: true
                )
            }
            throw PersistentBindingMutationError.staleTransition
        }
        return binding
    }

    func loadSessionFromDisk(
        for session: TabSession,
        admittedAttempt: AgentPersistedLoadAttempt? = nil
    ) async {
        if case .creating = session.qualifiedRestorationReadiness {
            return
        }
        #if DEBUG
            let loadStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let debugTabID = session.tabID
            let debugStartRevision = session.sourceItemsRevision
            let debugExpectedSessionID = explicitActiveSessionID(for: session.tabID)
            func logLoadTask(outcome: String) {
                restorePerfRecorder.event(
                    "agentSessionHydration.loadTask",
                    fields: [
                        "windowID": "\(windowID)",
                        "tabID": restorePerfRecorder.shortID(debugTabID),
                        "sessionID": restorePerfRecorder.shortID(debugExpectedSessionID),
                        "outcome": outcome,
                        "startRevision": "\(debugStartRevision)",
                        "duration": loadStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            }
        #endif
        if session.hasLoadedPersistedState {
            #if DEBUG
                logLoadTask(outcome: "alreadyLoaded")
            #endif
            return
        }
        if let persistedLoadTask = session.persistedLoadTask {
            Self.logCodexDebug("[AgentModeVM][PersistedLoad] join inflight tab=\(session.tabID)")
            await persistedLoadTask.value
            #if DEBUG
                logLoadTask(outcome: "joinedExistingTask")
            #endif
            return
        }
        // The current attempt's cancelled producer is still unwinding and will settle its own scope;
        // never mint an automatic successor for the same scope meanwhile (§4.3/§4.5).
        if isCurrentAttemptProducerUnwinding(session) {
            #if DEBUG
                logLoadTask(outcome: "currentAttemptUnwinding")
            #endif
            return
        }
        // A fully current cancelled saved outcome is retried only explicitly (§4.3); automatic loaders
        // never reload it, and never overwrite newer local content.
        if admittedAttempt == nil,
           session.qualifiedRestorationReadiness.isInterrupted || isCurrentCancelledSavedOutcome(session)
        {
            #if DEBUG
                logLoadTask(outcome: "currentCancelledOutcome")
            #endif
            return
        }
        let startRevision: Int
        let hydrationToken: AgentPersistedHydrationCommitToken?
        let hydration: AgentSessionHydrationRuntime.Attempt?
        let loadAttempt: AgentPersistedLoadAttempt?
        if let admittedAttempt {
            // Explicit Retry pre-admitted this attempt; adopt it (never mint twice) while still current.
            guard transcriptRestoration.record(for: session.tabID)?.phase == .loading(admittedAttempt),
                  admittedAttempt.scope == transcriptPresentationScope(for: session),
                  let commitToken = admittedAttempt.commitToken
            else { return }
            startRevision = admittedAttempt.sourceItemsRevision
            hydrationToken = commitToken
            guard let captured = AgentSessionHydrationRuntime.Attempt.capture(
                session, in: runtimeSessionStore, transition: commitToken.transition
            ) else {
                if !runtimeSessionStore.isRetiring {
                    settleCancelledSavedLoadAttempt(for: session, attempt: admittedAttempt)
                }
                return
            }
            hydration = captured
            loadAttempt = admittedAttempt
        } else {
            startRevision = session.sourceItemsRevision
            hydrationToken = session.persistentSessionBindingIdentity.map {
                AgentPersistedHydrationCommitToken(
                    transition: session.persistentBindingTransitionToken(),
                    requestedSessionID: $0.sessionID
                )
            }
            if let hydrationToken {
                guard let captured = AgentSessionHydrationRuntime.Attempt.capture(
                    session, in: runtimeSessionStore, transition: hydrationToken.transition
                ) else {
                    settleUnstartedPersistedLoadFailure(
                        for: session,
                        commitToken: hydrationToken,
                        startRevision: startRevision
                    )
                    #if DEBUG
                        logLoadTask(outcome: "captureUnavailable")
                    #endif
                    return
                }
                hydration = captured
            } else {
                hydration = nil
            }
            loadAttempt = hydrationToken.flatMap {
                admitSavedLoadAttempt(for: session, commitToken: $0, sourceItemsRevision: startRevision)
            }
        }
        let expectedSessionID = hydrationToken?.requestedSessionID
        let loadOperationID = UUID()
        session.activePersistedLoadID = loadOperationID
        let persistedLoadTask = Task { [weak self, loadAttempt] in
            guard let self else { return }
            #if DEBUG
                if hydration != nil { await test_beforePersistedHydrationExecution?() }
            #endif
            await performPersistedSessionLoad(
                for: session,
                hydrationToken: hydrationToken,
                hydration: hydration,
                startRevision: startRevision,
                attempt: loadAttempt,
                loadOperationID: loadOperationID
            )
        }
        session.persistedLoadTask = persistedLoadTask
        if let loadAttempt,
           sessions[session.tabID] === session,
           loadAttempt.scope == transcriptPresentationScope(for: session)
        {
            transcriptRestoration.trackProducer(persistedLoadTask, attempt: loadAttempt)
        }
        defer {
            // Attempt-owned cleanup: never clear a successor's task or producer entry (§4.3).
            if session.activePersistedLoadID == loadOperationID {
                session.activePersistedLoadID = nil
            }
            if session.persistedLoadTask == persistedLoadTask {
                session.persistedLoadTask = nil
            }
            transcriptRestoration.finishProducer(persistedLoadTask, tabID: session.tabID)
        }
        Self.logCodexDebug(
            "[AgentModeVM][PersistedLoad] start tab=\(session.tabID) revision=\(startRevision) sessionID=\(expectedSessionID?.uuidString ?? "nil")"
        )
        await persistedLoadTask.value
        #if DEBUG
            logLoadTask(outcome: "createdTaskComplete")
        #endif
    }
}
