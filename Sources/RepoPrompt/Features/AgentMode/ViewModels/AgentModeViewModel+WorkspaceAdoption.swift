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
    @MainActor
    final class WorkspaceHostBinding {
        fileprivate(set) var host: AgentSessionRuntimeHost

        init(_ host: AgentSessionRuntimeHost) {
            self.host = host
        }
    }

    // MARK: - Workspace Handling

    /// First, prepare phase of workspace-switch discard: bookkeeping and
    /// cancellation preparation only. Provider/controller ownership is NOT
    /// captured here — the graceful `cancelAgentRun` loop that follows still
    /// needs the live session's provider state for interrupt, terminal
    /// publication, and provider-session capture. Ownership transfer happens in
    /// `finalizeWorkspaceSwitchSessionDiscard` after all cancellation awaits.
    func prepareWorkspaceSwitchSessionDiscard(
        _ session: TabSession,
        reason: String
    ) -> WorkspaceSwitchSessionDiscardContext {
        let context = WorkspaceSwitchSessionDiscardContext(
            tabID: session.tabID,
            session: session,
            boundSessionID: boundSessionID(for: session.tabID),
            preparedRunID: session.runID
        )
        removePendingUIRefresh(for: session.tabID)
        cancelPersistedLoad(for: session)
        // cancelEphemeralRuntimeState() cancels and nils agentTask before the
        // graceful cancelAgentRun() call in handleWorkspaceSwitch. See
        // prepareSessionForWindowClose for why this ordering is safe.
        session.cancelEphemeralRuntimeState()
        streamRuntime.clearPendingAssistantDelta(session)
        interactionRuntime.cancelPendingQuestion(for: session)
        interactionRuntime.cancelPendingApproval(for: session)
        AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
        if let runID = session.runID {
            _ = mcpRunToolCanceller(runID, "workspace_switch")
        }
        return context
    }

    /// Assembles the finalize-phase cleanup targets from the prepared discard
    /// contexts plus the current authoritative contents of `sessions`. Runs
    /// inside the no-await ownership-transfer slice. `workspaceSwitchInFlight`
    /// is not a universal admission fence, so a session may have been inserted
    /// into `sessions` (new tab) or replaced (same tab, new object) while the
    /// sequential cancellation loop was suspended; every such session is about
    /// to be erased by `sessions.removeAll()` and must be finalized too, or its
    /// provider/controllers/run routing would leak. Late-admitted sessions get
    /// the synchronous prepare bookkeeping here and skip graceful cancellation
    /// — context-terminal semantics, equivalent to detached teardown of a run
    /// that started during the switch. Each session object is finalized exactly
    /// once (object identity), so nothing is cleaned up twice.
    ///
    /// Order matters: the authoritative map contents are finalized FIRST, so
    /// tabID-keyed coordinator state (Claude/Codex tool trackers, launch
    /// metadata) is captured into the handle of the object that currently owns
    /// the tab. Finalizing a stale same-tab predecessor first would hand that
    /// tab-keyed state to the wrong target. Stale prepared objects — removed or
    /// replaced during the cancellation awaits — are finalized afterwards; by
    /// then they hold only their own instance state, which is exactly what
    /// still needs retiring.
    func assembleWorkspaceSwitchCleanupTargets(
        preparedContexts: [WorkspaceSwitchSessionDiscardContext],
        reason: String
    ) -> [WorkspaceSwitchSessionCleanupTarget] {
        var contextsBySessionIdentity: [ObjectIdentifier: WorkspaceSwitchSessionDiscardContext] = [:]
        for context in preparedContexts {
            contextsBySessionIdentity[ObjectIdentifier(context.session)] = context
        }
        var targets: [WorkspaceSwitchSessionCleanupTarget] = []
        var finalizedSessionIdentities = Set<ObjectIdentifier>()
        // Authoritative map contents first: use the matching prepared context
        // when the object identity matches; late-admitted or replacement
        // objects get synchronous prepare bookkeeping here.
        for session in sessions.values {
            let identity = ObjectIdentifier(session)
            let context = contextsBySessionIdentity[identity]
                ?? prepareWorkspaceSwitchSessionDiscard(session, reason: reason)
            targets.append(finalizeWorkspaceSwitchSessionDiscard(context))
            finalizedSessionIdentities.insert(identity)
        }
        // Then prepared contexts whose objects were removed or replaced during
        // the cancellation awaits — their instance handles still need retiring.
        for context in preparedContexts {
            let identity = ObjectIdentifier(context.session)
            guard !finalizedSessionIdentities.contains(identity) else { continue }
            targets.append(finalizeWorkspaceSwitchSessionDiscard(context))
            finalizedSessionIdentities.insert(identity)
        }
        return targets
    }

    /// Second, finalize phase of workspace-switch discard: the ownership-transfer
    /// point. Must run after every cancellation await and in the same
    /// uninterrupted main-actor slice as `sessions.removeAll()` — no suspension
    /// may separate finalize from discard, so a successor can never install or
    /// observe state on a session between ownership transfer and discard.
    /// Everything the background cleanup task needs is snapshotted here;
    /// afterwards the discarded session holds no provider, controller, or run
    /// identity.
    func finalizeWorkspaceSwitchSessionDiscard(
        _ context: WorkspaceSwitchSessionDiscardContext
    ) -> WorkspaceSwitchSessionCleanupTarget {
        let session = context.session
        var runIDs: [UUID] = []
        if let preparedRunID = context.preparedRunID {
            runIDs.append(preparedRunID)
        }
        if let currentRunID = session.runID, !runIDs.contains(currentRunID) {
            // A successor run started during the cancellation awaits; its MCP
            // routing needs cleanup alongside the prepared run's.
            runIDs.append(currentRunID)
        }
        let detachedClaude = claudeCoordinator.detachForWorkspaceSwitchFinalizeSync(session)
        let detachedCodex = codexCoordinator.detachForWorkspaceSwitchFinalizeSync(
            session,
            runIDs: runIDs
        )
        let provider = session.provider
        session.provider = nil
        session.acpSteeringFlushTask?.cancel()
        session.acpSteeringFlushTask = nil
        session.acpSteeringFlushID = nil
        session.settlePendingManagedACPSteeringAsNotAccepted()
        session.pendingACPSteeringInstructions.removeAll()
        let acpController = session.acpController
        session.acpController = nil
        // Workspace switch is context-terminal for the discarded session: force
        // semantics are correct here, and this slice is provably pre-successor.
        AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        return WorkspaceSwitchSessionCleanupTarget(
            tabID: context.tabID,
            session: session,
            boundSessionID: context.boundSessionID,
            runIDs: runIDs,
            provider: provider,
            acpController: acpController,
            detachedClaude: detachedClaude,
            detachedCodex: detachedCodex
        )
    }

    private enum WorkspaceExecutionDestination {
        case unowned
        case blocked
        case retained(AgentSessionRuntimeStore.Writer, AgentSessionRuntimeHost)
    }

    /// The workspace document names the carrier, but only the store can resolve its writer.
    /// Conflict or incomplete ownership never authorizes a second writer.
    private func workspaceExecutionDestination(_ workspace: WorkspaceModel) -> WorkspaceExecutionDestination {
        // Check the active tab first (preserving exact active-tab writer precedence and
        // pinned saved/child adoption semantics), then scan remaining tabs for any
        // unpinned visible workspace host retained from an earlier visit to this workspace.
        var orderedTabs: [(tabID: UUID, sessionID: UUID, isActiveTab: Bool)] = []
        if let activeTabID = workspace.activeComposeTabID,
           let activeSessionID = workspace.composeTabs.first(where: { $0.id == activeTabID })?.activeAgentSessionID
        {
            orderedTabs.append((activeTabID, activeSessionID, true))
        }
        for tab in workspace.composeTabs where tab.id != workspace.activeComposeTabID {
            if let sessionID = tab.activeAgentSessionID {
                orderedTabs.append((tab.id, sessionID, false))
            }
        }
        guard !orderedTabs.isEmpty else { return .unowned }

        var uniqueRetained: (writer: AgentSessionRuntimeStore.Writer, host: AgentSessionRuntimeHost)?
        for candidate in orderedTabs {
            switch runtimeSessionStore.resolveWriter(sessionID: candidate.sessionID, expectedWorkspaceID: workspace.id) {
            case .unavailable(.absent):
                continue
            case .unavailable, .conflicting:
                if candidate.isActiveTab { return .blocked }
                continue
            case let .unique(writer):
                guard let host = writer.scope.executableHost, host.route.identity.kind == .independent else {
                    if writer.scope === runtimeSessionStore { continue }
                    if candidate.isActiveTab { return .blocked }
                    continue
                }
                guard let activation = host.workspaceActivation,
                      activation.key.owner.workspaceID == workspace.id
                else {
                    if candidate.isActiveTab { return .blocked }
                    continue
                }
                // Pinned saved/child hosts serve only their own session; an inactive tab's
                // pinned host must not hijack or block visible adoption of a different active tab.
                if !candidate.isActiveTab, activation.retainedCarrierSessionID != nil {
                    continue
                }
                let session = writer.session
                let readiness = session.qualifiedRestorationReadiness
                // The exact retained writer can present its recovery UI. Command and save
                // admission still require authoritative restoration.
                let canPresentRecovery = !session.bindingTransitionInProgress
                    && !session.runState.isActive && session.activeRunOwnership == nil
                    && (readiness.isInterrupted || readiness.terminalFailure != nil)
                guard writer.binding.tabID == candidate.tabID, writer.isCurrent,
                      (session.hasLoadedPersistedState && session.permitsBoundOperationAndSave) || canPresentRecovery,
                      !host.scope.isRetiring,
                      activation.owns(scope: host.scope, route: host.route),
                      host.route.hasCurrentModelCatalogRoute,
                      host === runtimeHost || !host.scope.sessions.values.contains(where: { host.scope.presentation.hasPresenter(for: $0) })
                else { return .blocked }
                if candidate.isActiveTab { return .retained(writer, host) }
                if let existing = uniqueRetained {
                    if existing.host !== host { return .blocked }
                } else {
                    uniqueRetained = (writer, host)
                }
            }
        }
        if let uniqueRetained {
            return .retained(uniqueRetained.writer, uniqueRetained.host)
        }
        return .unowned
    }

    func handleWorkspaceSwitch(_ workspace: WorkspaceModel?) async {
        let preservesDrafts = refusedWorkspaceActivationOwner?.workspaceID == workspace?.id && workspace != nil
        let owner = sessionIndexStore.receiveWorkspaceSwitchNotification(workspace)
        await handleWorkspaceSwitch(workspace, owner: owner, preservesDrafts: preservesDrafts)
    }

    func handleWorkspaceSwitch(_ workspace: WorkspaceModel?, owner: SessionIndexOwner, preservesDrafts: Bool = false) async {
        await Self.performingWorkspaceAdoptionFor.withValue(ObjectIdentifier(self)) {
            await performWorkspaceAdoption(workspace, owner: owner, preservesDrafts: preservesDrafts)
        }
    }

    func performWorkspaceAdoption(
        _ workspace: WorkspaceModel?,
        owner: SessionIndexOwner,
        preservesDrafts: Bool = false
    ) async {
        // A refused or superseded adoption must wake only its own waiters.
        defer {
            finishDestructiveWorkspaceAdoption(owner)
            if let adoption = workspaceAdoption, adoption.owner == owner, adoption.result == nil {
                adoption.refuse()
                if refusedWorkspaceActivationOwner == owner, !hasPreparedForWindowClose, !hasDetachedClosingPresentation {
                    activeSessionLoadInProgressTabID = nil
                    if !isActiveUISyncSuppressed { syncComposerUIState() }
                }
            }
            clearQueuedWorkspaceSwitchOwner(owner)
        }
        logAgentSessionDiscoveryAdoption(owner: owner, workspace: workspace, stage: 1)
        guard sessionIndexStore.isWorkspaceActivationCurrent(owner, workspace: workspace) else { return }
        beginDestructiveWorkspaceAdoption(owner)
        ui.sessionSidebar.invalidateSelectionForWorkspaceChange()
        sessionSidebarArchivedVisibleSessionCount = Self.sessionSidebarArchivedPageSize
        lastKnownWorkspaceSnapshot = workspace
        installSessionIndexOwner(owner, workspace: workspace)
        clearQueuedWorkspaceSwitchOwner(owner)
        logAgentSessionDiscoveryAdoption(owner: owner, workspace: workspace, stage: 2)
        guard sessionIndexStore.isOwnerCurrent(owner) else { return }
        // One discovery level per activation that actually takes ownership. Opened *after* the
        // ownership guard, and before any suspension point, so an activation that bails without a
        // successor cannot leave a level open that nothing will ever settle — restoration would
        // wait on this window forever. Every exit below either completes this level (this
        // activation is still the owner) or leaves it to the successor that superseded it; a stale
        // owner can never settle a level it does not own.
        let discoveryEpoch = beginAgentSessionLinkDiscoveryEpoch(workspaceID: workspace?.id)
        // Synchronous: only schedules the delayed, low-priority sweep for this workspace's storage.
        scheduleSessionAttachmentSweepIfNeeded(for: workspace)
        #if DEBUG
            let workspaceSwitchStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let workspaceSwitchInitialSessions = sessions.count
            let workspaceSwitchInitialActiveTabID = workspace?.activeComposeTabID
            restorePerfRecorder.event(
                "agentMode.workspaceSwitch.begin",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace?.id),
                    "hasWorkspace": "\(workspace != nil)",
                    "sessionsBefore": "\(workspaceSwitchInitialSessions)",
                    "activeTabID": restorePerfRecorder.shortID(workspaceSwitchInitialActiveTabID),
                    "isSystemWorkspace": "\(workspace?.isSystemWorkspace ?? false)"
                ]
            )
        #endif
        if workspace?.isSystemWorkspace == false {
            finishInitialSystemWorkspaceSessionListRefreshDeferral(refreshIfStillSystem: false)
        }
        let initialActiveTabID = workspace?.activeComposeTabID
        workspaceSwitchInFlight = workspace != nil
        activeSessionLoadInProgressTabID = initialActiveTabID
        if workspace != nil {
            publishLoadingTranscriptPresentation(tabID: initialActiveTabID)
            if !isActiveUISyncSuppressed,
               isAgentModeActive || canonicalWorkspaceHostPreparation != nil || refusedWorkspaceActivationOwner != nil
            {
                syncComposerUIState(tabID: initialActiveTabID)
            }
        }
        stopOpenCodeModelsSubscription()
        stopCursorModelsSubscription()
        uiRefreshTask?.cancel()
        uiRefreshTask = nil
        pendingUIRefreshScopesByTabID.removeAll()
        pendingAssistantPresentationByTabID.removeAll()

        #if DEBUG
            let teardownStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let teardownSessionCount = sessions.count
        #endif
        let outgoing = runtimeHost
        let presenterWindowID = windowID
        let activityCoordinator = workspaceManager?.workspaceActivityCoordinator ?? WindowStatesManager.shared.workspaceActivityCoordinator
        let activationLease: WorkspaceActivityCoordinator.ActivationLease?
        if canonicalWorkspaceHostPreparation != nil, let workspace {
            guard let lease = activityCoordinator.beginActivation(workspaceID: workspace.id) else {
                Self.workspaceActivationLog.error("Activation refused by workspace activity coordinator. window=\(presenterWindowID) epoch=\(owner.activationEpoch)")
                workspaceSwitchInFlight = false
                activeSessionLoadInProgressTabID = nil
                completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
                return
            }
            activationLease = lease
        } else {
            activationLease = nil
        }
        defer { if let activationLease { activityCoordinator.endActivation(activationLease) } }
        // Even if an explicit drain has already claimed it, never send an independent
        // owner through the legacy presentation teardown.
        let preservesOrigin = outgoing.workspaceActivation != nil
        let originatingCleanup = outgoing.workspaceSwitchCleanup
        var prepared: AgentSessionRuntimeHost?
        var retainedWriter: AgentSessionRuntimeStore.Writer?
        var destination: AgentSessionRuntimeHost?
        func ownsCurrentPresentation() -> Bool {
            !hasPreparedForWindowClose && !hasDetachedClosingPresentation && runtimeHost === outgoing
                && sessionIndexStore.isOwnerCurrent(owner)
                && sessionIndexStore.isWorkspaceActivationCurrent(owner, workspace: workspace)
        }
        func adoptionIsCurrent() -> Bool {
            !Task.isCancelled && ownsCurrentPresentation()
        }
        func settleRefusedDestination(_ reason: String) {
            guard ownsCurrentPresentation() else { return }
            Self.workspaceActivationLog.error("Activation refused. window=\(presenterWindowID) epoch=\(owner.activationEpoch) reason=\(reason, privacy: .public)")
            workspaceSwitchInFlight = false
            activeSessionLoadInProgressTabID = nil
            completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
        }
        func abandonPreparedDestination() {
            // There are no admitted writers in an unpublished candidate. Release its exact
            // activation and execution lease through the normal drain, without blocking adoption.
            if let prepared, runtimeHost !== prepared { prepared.beginRetirement().startIfNeeded() }
        }
        if let workspace, let prepare = canonicalWorkspaceHostPreparation {
            switch workspaceExecutionDestination(workspace) {
            case let .retained(writer, host):
                retainedWriter = writer
                destination = host
            case .blocked:
                settleRefusedDestination("saved carrier writer unavailable for presentation")
                return
            case .unowned:
                do {
                    prepared = try await prepare(workspace, owner, sessionIndexStore)
                    destination = prepared
                    #if DEBUG
                        await test_afterPreparingWorkspaceHost?(owner)
                    #endif
                } catch {
                    settleRefusedDestination("host preparation failed (\(type(of: error)))")
                    return
                }
            }
        } else if preservesOrigin, workspace != nil {
            // A canonical host is never retargeted to cover for missing destination composition.
            settleRefusedDestination("missing host preparation")
            return
        }
        func destinationIsCurrent() -> Bool {
            guard let destination, let workspace else { return true }
            let visible = workspaceManager?.activeWorkspace ?? workspace
            guard visible.id == workspace.id else { return false }
            if let retainedWriter {
                guard case let .retained(currentWriter, currentHost) = workspaceExecutionDestination(visible) else { return false }
                return currentHost === destination && currentWriter.identity == retainedWriter.identity
            }
            guard case .unowned = workspaceExecutionDestination(visible) else { return false }
            return destination.workspaceActivation?.key.owner == owner
                && destination.workspaceActivation?.isPresenterCurrent == true
                && destination.route.hasCurrentModelCatalogRoute && destination.scope.sessions.isEmpty && !destination.scope.isRetiring
                && destination.scope.execution != nil && destination.scope.installedInteractions != nil
                && destination.scope.persistence.composition != nil
        }
        guard adoptionIsCurrent(), destinationIsCurrent() else {
            abandonPreparedDestination()
            settleRefusedDestination("prepared host failed adoption checks")
            return
        }
        let cleanupTargets: [WorkspaceSwitchSessionCleanupTarget]
        if preservesOrigin {
            cleanupTargets = []
        } else {
            let oracleDrains = sessions.values.compactMap {
                outgoing.scope.interactions(routeID: outgoing.routeID, approvalStore: applyEditsApprovalStore).closeOracleBackground(for: $0)
            }
            for drain in oracleDrains {
                await drain.value
            }
            guard adoptionIsCurrent() else {
                abandonPreparedDestination()
                settleRefusedDestination("adoption cancelled during legacy cleanup")
                return
            }
            let discardContexts = sessions.values.map {
                prepareWorkspaceSwitchSessionDiscard($0, reason: "Cancelled due to workspace switch")
            }
            for session in sessions.values where session.runState.isActive {
                guard adoptionIsCurrent() else {
                    abandonPreparedDestination()
                    settleRefusedDestination("adoption cancelled during legacy cleanup")
                    return
                }
                guard sessions[session.tabID] === session else { continue }
                await cancelAgentRun(tabID: session.tabID, origin: .internalLifecycle)
            }
            guard adoptionIsCurrent() else {
                abandonPreparedDestination()
                settleRefusedDestination("adoption cancelled during legacy cleanup")
                return
            }
            // Finalize and remove the legacy owner's sessions in the same actor turn.
            cleanupTargets = assembleWorkspaceSwitchCleanupTargets(
                preparedContexts: discardContexts, reason: "Cancelled due to workspace switch"
            )
            claudeCoordinator.detachAllClaudeToolTrackingHandlersForWorkspaceSwitch()
            codexCoordinator.stop()
            claudeCoordinator.stop()
        }
        #if DEBUG
            restorePerfRecorder.event(
                "agentMode.workspaceSwitch.discardPrepared",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace?.id),
                    "sessionCount": "\(teardownSessionCount)",
                    "duration": teardownStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
            let clearStateStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        func retryDrafts() -> [UUID: String] {
            guard preservesDrafts, let workspace else { return [:] }
            // Only move drafts for tabs still owned by this workspace. Capture after any
            // suspension during preparation so edits made while Retry runs are included.
            let current = workspaceManager?.activeWorkspace ?? workspace
            return Dictionary(uniqueKeysWithValues: current.composeTabs.compactMap { tab in
                let text = sessions[tab.id]?.draftText ?? tabDraftText[tab.id]
                return text.map { (tab.id, $0) }
            })
        }
        if !preservesOrigin {
            tabDraftText = retryDrafts()
            clearRuntimeSessions()
        }
        // Clear the departing presenter's projection, not the retained execution state.
        transcriptRestoration.removeAll()
        activeTranscriptPresentationScope = nil
        if workspace == nil {
            workspaceSwitchInFlight = false
            if !preservesOrigin { clearBindings() }
        }
        tabsWithActiveAgentRun.removeAll()
        mcpControlledTabIDs.removeAll()
        sidebarObservedRunStateByTabID.removeAll()
        if !preservesOrigin {
            draftRestorationLedger.removeAll()
            originatingCleanup.scheduleBackgroundCleanup(targets: cleanupTargets, reason: "workspace_switch")
        }
        // No session created after this point belongs to this adoption's discard. Release only
        // our fence; an adoption queued during cancellation owns its own, newer fence.
        if destination == nil { finishDestructiveWorkspaceAdoption(owner) }
        // End of the no-await ownership-transfer slice. The awaits below are
        // safe after discard: worktree release is keyed by session ID and does
        // not read `sessions`, and window-scope approval cleanup is
        // window-scoped.
        for sessionID in Set(cleanupTargets.compactMap(\.boundSessionID)) {
            await releaseSessionWorktreeOwnership(sessionID: sessionID)
        }
        if !preservesOrigin || outgoing.routeID != windowID {
            await applyEditsApprovalStore.cleanupWindowScopes(
                windowID: windowID,
                reason: "Cancelled due to workspace switch"
            )
        }
        logAgentSessionDiscoveryAdoption(owner: owner, workspace: workspace, stage: 3)
        guard adoptionIsCurrent(), destinationIsCurrent() else {
            abandonPreparedDestination()
            settleRefusedDestination("destination changed during workspace cleanup")
            return
        }
        if preservesOrigin {
            withdrawUnpublishedComposerSubmissionsForPresentationLoss()
            guard adoptionIsCurrent(), destinationIsCurrent() else {
                abandonPreparedDestination()
                settleRefusedDestination("destination changed while withdrawing unpublished input")
                return
            }
            // Deletion or explicit retirement may have taken the exact origin while preparation
            // or cleanup was suspended. Its drain owns release; never re-retain a retiring scope.
            if preservableExecutionHost() === outgoing { outgoing.scope.retainExecutableHost() }
            // The new session-index owner has already invalidated this window's old presentation
            // attachment. Honor any remaining current presenter before pausing the outgoing route.
            if let departingWorkspaceID = outgoing.workspaceActivation?.key.owner.workspaceID,
               departingWorkspaceID != workspace?.id,
               !outgoing.scope.isRetiring,
               !activityCoordinator.isDeleting(workspaceID: departingWorkspaceID),
               !outgoing.scope.sessions.values.contains(where: { outgoing.scope.presentation.hasPresenter(for: $0) })
            {
                await pauseAgentSessionLinksForWorkspaceSwitch(
                    routeID: outgoing.routeID,
                    workspaceID: departingWorkspaceID
                )
                guard adoptionIsCurrent(), destinationIsCurrent() else {
                    abandonPreparedDestination()
                    settleRefusedDestination("destination changed while pausing oversight")
                    return
                }
            }
            detachRunPresentation()
        }
        if let destination {
            if destination !== outgoing {
                for (tabID, text) in retryDrafts() {
                    destination.scope.drafts.write(tabID: tabID, text: text)
                }
            }
            destination.scope.retainExecutableHost()
            workspaceHostBinding.host = destination
            if destination !== outgoing {
                providerSwitchPreview = nil
                providerSwitchBackgroundOutcome = nil
            }
            if preservesOrigin, outgoing !== destination { retireEmptyDetachedHost(outgoing) }
            finishDestructiveWorkspaceAdoption(owner)
            synchronizeRunPresentationAttachments(previous: [:])
            destination.workspaceActivation?.recordLifecycleProjectionOwner(sessionIndexStore, owner: owner)
            completeWorkspaceAdoption(owner)
            agentSessionLinkProjectionDidChange()
            guard sessionIndexStore.isOwnerCurrent(owner), runtimeHost === destination,
                  !hasDetachedClosingPresentation, !hasPreparedForWindowClose
            else { return }
        } else {
            completeWorkspaceAdoption(owner)
        }
        #if DEBUG
            restorePerfRecorder.event(
                "agentMode.workspaceSwitch.clearState",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace?.id),
                    "duration": clearStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        scheduleSkillCatalogRefresh()

        guard let workspace else {
            activeSessionLoadInProgressTabID = nil
            if preservesOrigin, !isActiveUISyncSuppressed {
                syncComposerUIState(tabID: nil)
            }
            // A window with no workspace has no bindings to describe, which is a settled answer
            // rather than an unfinished one. Not completing here would make restoration wait forever
            // on a window that will never register a binding.
            completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
            #if DEBUG
                restorePerfRecorder.event(
                    "agentMode.workspaceSwitch.end",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(nil),
                        "outcome": "noWorkspace",
                        "duration": workspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        refreshSessionListCache(for: workspace, owner: owner)
        #if DEBUG
            restorePerfRecorder.event(
                "agentMode.workspaceSwitch.refreshScheduled",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "activeTabID": restorePerfRecorder.shortID(workspace.activeComposeTabID),
                    "baselineTabs": "\(sidebarRestoreBaseline?.entries.count ?? 0)"
                ]
            )
        #endif
        let resolvedActiveTabID = workspaceManager?.activeWorkspace?.activeComposeTabID ?? workspace.activeComposeTabID
        if let resolvedActiveTabID {
            activeSessionLoadInProgressTabID = resolvedActiveTabID
            // The workspace's compose-tab bindings are installed by now, so this window can describe
            // them. Only the active tab hydrates; the rest stay lazy and are described, not loaded.
            completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
            onTabChanged(resolvedActiveTabID, allowDuringWorkspaceSwitch: true)
            #if DEBUG
                restorePerfRecorder.event(
                    "agentMode.workspaceSwitch.end",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "outcome": "activeTabChanged",
                        "duration": workspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        activeSessionLoadInProgressTabID = nil
        completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
        if workspace.composeTabs.isEmpty {
            workspaceSwitchInFlight = false
            clearBindings()
            #if DEBUG
                restorePerfRecorder.event(
                    "agentMode.workspaceSwitch.end",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "outcome": "emptyWorkspace",
                        "duration": workspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
        } else {
            setActiveTranscriptBindingsHydrated(true)
            #if DEBUG
                restorePerfRecorder.event(
                    "agentMode.workspaceSwitch.end",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "outcome": "bindingsHydrated",
                        "duration": workspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
        }
    }

    private func persistedSidebarTabs(for workspace: WorkspaceModel) -> [ComposeTabState] {
        let activeTabIDs = Set(workspace.composeTabs.map(\.id))
        return workspace.composeTabs + workspace.stashedTabs.map(\.tab)
            .filter { !activeTabIDs.contains($0.id) }
    }

    nonisolated static func shouldSkipSessionListCacheRefresh(
        for workspace: WorkspaceModel,
        isInitialSystemWorkspaceRefreshDeferred: Bool
    ) -> Bool {
        workspace.isSystemWorkspace && isInitialSystemWorkspaceRefreshDeferred
    }

    func refreshSessionListCache(
        for workspace: WorkspaceModel,
        owner explicitOwner: SessionIndexOwner? = nil
    ) {
        guard let owner = explicitOwner ?? sessionIndexOwner,
              owner.workspaceID == workspace.id,
              sessionIndexStore.isOwnerCurrent(owner)
        else {
            return
        }

        #if DEBUG
            let requestBuildStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let persistedTabs = persistedSidebarTabs(for: workspace)
        var tabNameByID: [UUID: String] = [:]
        tabNameByID.reserveCapacity(persistedTabs.count)
        for tab in persistedTabs {
            tabNameByID[tab.id] = tab.name
        }
        let validTabIDs = Set(tabNameByID.keys)
        var boundSessionIDByTabID: [UUID: UUID] = [:]
        boundSessionIDByTabID.reserveCapacity(persistedTabs.count)
        for tab in persistedTabs {
            if let activeAgentSessionID = tab.activeAgentSessionID {
                boundSessionIDByTabID[tab.id] = activeAgentSessionID
            }
        }
        for session in sessions.values where validTabIDs.contains(session.tabID) {
            if let sessionID = session.activeAgentSessionID {
                boundSessionIDByTabID[session.tabID] = sessionID
            } else {
                boundSessionIDByTabID.removeValue(forKey: session.tabID)
            }
        }
        let prioritizedTabID = workspace.activeComposeTabID
        let fullRequest = AgentSessionSidebarBuildRequest(
            workspace: workspace,
            tabNameByID: tabNameByID,
            validTabIDs: validTabIDs,
            boundSessionIDByTabID: boundSessionIDByTabID,
            prioritizedTabID: nil
        )
        #if DEBUG
            restorePerfRecorder.event(
                "agentSessionIndex.requestBuilt",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "activationEpoch": "\(owner.activationEpoch)",
                    "duration": requestBuildStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured",
                    "persistedTabs": "\(persistedTabs.count)",
                    "validTabs": "\(validTabIDs.count)",
                    "boundSessions": "\(boundSessionIDByTabID.count)",
                    "baselineTabs": "\(ownerValidatedSidebarRestoreBaseline?.entries.count ?? 0)",
                    "hasPrioritizedTab": "\(prioritizedTabID != nil)",
                    "prioritizedTabID": restorePerfRecorder.shortID(prioritizedTabID),
                    "isSystemWorkspace": "\(workspace.isSystemWorkspace)",
                    "deferralArmed": "\(initialSystemWorkspaceSessionListRefreshDeferralReason != nil)"
                ]
            )
        #endif

        cancelSessionIndexRefresh()
        sessionListCacheGeneration &+= 1
        let token = SessionIndexRefreshToken(owner: owner, generation: sessionListCacheGeneration)
        activeSessionIndexRefreshToken = token
        // Pending, deferred or replaced index sides transfer to this token without release (§5.5).
        sessionIndexStore.beginSidebarRestoreIndex(generation: token.generation, owner: owner)
        activeSessionIndexRefreshWorkspace = workspace
        activeSessionIndexRefreshValidTabIDs = validTabIDs
        activeSessionIndexRefreshBoundSessionIDByTabID = boundSessionIDByTabID
        activeSessionIndexRefreshBaselineEntries = sessionIndex
        activeSessionIndexRefreshPrioritizedEntries.removeAll()
        activeSessionIndexRefreshFullEntries.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
        sessionIndexStore.setSessionListCacheReady(false, for: owner)

        if Self.shouldSkipSessionListCacheRefresh(
            for: workspace,
            isInitialSystemWorkspaceRefreshDeferred: initialSystemWorkspaceSessionListRefreshDeferralReason != nil
        ) {
            completeSkippedSessionListCacheRefresh(
                for: workspace,
                token: token,
                reason: initialSystemWorkspaceSessionListRefreshDeferralReason ?? "initialSystemWorkspaceDeferred"
            )
            return
        }

        let prioritizedBuilder = sidebarPrioritizedIndexBuilder
        let streamBuilder = sidebarIndexStreamBuilder
        let restoreBatchSize = Self.sessionSidebarRestoreBatchSize(forPersistedTabCount: persistedTabs.count)
        sessionListCacheTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            #if DEBUG
                let taskStartMS = restorePerfRecorder.timestampMSIfEnabled()
                var prioritizedDurationMS: Double?
                var streamDurationMS: Double?
                var streamBatchCount = 0
                var streamEntryCount = 0
            #endif
            do {
                if let prioritizedTabID, let prioritizedTabName = tabNameByID[prioritizedTabID] {
                    let prioritizedBoundSessionIDByTabID = boundSessionIDByTabID[prioritizedTabID]
                        .map { [prioritizedTabID: $0] } ?? [:]
                    #if DEBUG
                        let prioritizedStartMS = restorePerfRecorder.timestampMSIfEnabled()
                    #endif
                    let prioritizedResult = try await prioritizedBuilder(
                        AgentSessionSidebarBuildRequest(
                            workspace: workspace,
                            tabNameByID: [prioritizedTabID: prioritizedTabName],
                            validTabIDs: [prioritizedTabID],
                            boundSessionIDByTabID: prioritizedBoundSessionIDByTabID
                        )
                    )
                    #if DEBUG
                        if let prioritizedStartMS {
                            prioritizedDurationMS = restorePerfRecorder.elapsedMS(since: prioritizedStartMS)
                        }
                    #endif
                    guard !Task.isCancelled else { return }
                    await applySidebarIndexBatch(
                        AgentSessionSidebarBuildBatch(
                            entriesBySessionID: prioritizedResult.entriesBySessionID,
                            preferredSessionIDByTabID: prioritizedResult.preferredSessionIDByTabID
                        ),
                        token: token,
                        isFullRefresh: false
                    )
                }
                await Task.yield()
                guard await notePrioritizedActiveSessionRestoreStatus(
                    token: token,
                    prioritizedTabID: prioritizedTabID
                ) else {
                    return
                }

                var streamRetryCount = 0
                while true {
                    do {
                        #if DEBUG
                            let streamStartMS = restorePerfRecorder.timestampMSIfEnabled()
                        #endif
                        let stream = await streamBuilder(fullRequest, restoreBatchSize)
                        for try await batch in stream {
                            #if DEBUG
                                streamBatchCount += 1
                                streamEntryCount += batch.entriesBySessionID.count
                            #endif
                            guard !Task.isCancelled else { return }
                            await applySidebarIndexBatch(
                                batch,
                                token: token,
                                isFullRefresh: true
                            )
                        }
                        guard !Task.isCancelled else { return }
                        #if DEBUG
                            if let streamStartMS {
                                streamDurationMS = restorePerfRecorder.elapsedMS(since: streamStartMS)
                            }
                        #endif
                        break
                    } catch {
                        guard !Task.isCancelled else { return }
                        guard streamRetryCount < Self.sessionSidebarRestoreRetryLimit,
                              await prepareSidebarIndexStreamRetry(token: token)
                        else {
                            throw error
                        }
                        streamRetryCount += 1
                        #if DEBUG
                            restorePerfRecorder.log(
                                "agentSessionIndex.refreshRetry windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspace.id)) activationEpoch=\(owner.activationEpoch) generation=\(token.generation) retry=\(streamRetryCount) error=\(String(describing: error))"
                            )
                        #endif
                        await Task.yield()
                    }
                }
                #if DEBUG
                    if let taskStartMS {
                        restorePerfRecorder.log(
                            "agentSessionIndex.refreshComplete windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspace.id)) activationEpoch=\(owner.activationEpoch) generation=\(token.generation) batches=\(streamBatchCount) streamEntries=\(streamEntryCount) retries=\(streamRetryCount) prioritized=\(prioritizedDurationMS.map(restorePerfRecorder.formatMS) ?? "notRun") stream=\(streamDurationMS.map(restorePerfRecorder.formatMS) ?? "notMeasured") total=\(restorePerfRecorder.formatElapsedMS(since: taskStartMS))"
                        )
                    }
                #endif
                await applySidebarIndexCompletion(token: token)
            } catch {
                guard !Task.isCancelled else { return }
                #if DEBUG
                    if let taskStartMS {
                        restorePerfRecorder.log(
                            "agentSessionIndex.refreshFailure windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspace.id)) activationEpoch=\(owner.activationEpoch) generation=\(token.generation) batches=\(streamBatchCount) streamEntries=\(streamEntryCount) total=\(restorePerfRecorder.formatElapsedMS(since: taskStartMS)) error=\(String(describing: error))"
                        )
                    }
                #endif
                await applySidebarIndexFailure(token: token)
            }
        }
    }

    private func completeSkippedSessionListCacheRefresh(
        for workspace: WorkspaceModel,
        token: SessionIndexRefreshToken,
        reason: String
    ) {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner),
              workspace.id == token.owner.workspaceID
        else {
            return
        }
        activeSessionIndexRefreshBaselineEntries.removeAll()
        activeSessionIndexRefreshPrioritizedEntries.removeAll()
        activeSessionIndexRefreshFullEntries.removeAll()
        let joinIsActive = sessionIndexStore.ownerValidatedSidebarRestoreJoin != nil
        if joinIsActive {
            // Deliberate launch deferral, not a terminal skip: the scheduled real refresh adopts the
            // join; a declined deferral settles it explicitly (§5.5).
            sessionIndexStore.deferSidebarRestoreIndex(.initialSystemDeferral, owner: token.owner)
        } else {
            publishSessionIndexReplacement([:], token: token)
        }
        sessionListCacheTask = nil
        activeSessionIndexRefreshToken = nil
        activeSessionIndexRefreshWorkspace = nil
        activeSessionIndexRefreshValidTabIDs.removeAll()
        activeSessionIndexRefreshBoundSessionIDByTabID.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
        if !joinIsActive {
            sessionIndexStore.setSessionListCacheReady(true, for: token.owner)
        }
        #if DEBUG
            restorePerfRecorder.log(
                "agentSessionIndex.refreshSkipped windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspace.id)) activationEpoch=\(token.owner.activationEpoch) generation=\(token.generation) reason=\(reason) managerInitialized=\(workspaceManager?.isInitialized == true) managerSwitching=\(workspaceManager?.isSwitchingWorkspace == true)"
            )
        #endif
    }

    func shouldAcceptSidebarIndexEntry(_ entry: AgentSessionIndexEntry) -> Bool {
        switch persistentBindingResolution(for: entry.id) {
        case let .unique(tabID):
            return tabID == entry.tabID
        case .ambiguous:
            return false
        case .notFound:
            if let liveBinding = sessions[entry.tabID]?.activeAgentSessionID {
                return liveBinding == entry.id
            }
            if let workspaceBinding = workspaceManager?.activeAgentSessionID(forTabID: entry.tabID) {
                return workspaceBinding == entry.id
            }
            return true
        }
    }

    func shouldAcceptSidebarIndexEntry(
        _ entry: AgentSessionIndexEntry,
        token: SessionIndexRefreshToken
    ) -> Bool {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner),
              activeSessionIndexRefreshValidTabIDs.contains(entry.tabID)
        else {
            return false
        }
        if let explicitSessionID = activeSessionIndexRefreshBoundSessionIDByTabID[entry.tabID] {
            return explicitSessionID == entry.id
        }
        if activeSessionIndexRefreshBoundSessionIDByTabID.contains(where: { tabID, sessionID in
            sessionID == entry.id && tabID != entry.tabID
        }) {
            return false
        }
        if let liveBinding = sessions[entry.tabID]?.activeAgentSessionID {
            return liveBinding == entry.id
        }
        return true
    }

    private func applySidebarIndexBatch(
        _ batch: AgentSessionSidebarBuildBatch,
        token: SessionIndexRefreshToken,
        isFullRefresh: Bool
    ) {
        #if DEBUG
            let applyStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return
        }
        var acceptedEntries: [UUID: AgentSessionIndexEntry] = [:]
        var updatedTabIDs: Set<UUID> = []
        for (sessionID, entry) in batch.entriesBySessionID
            where shouldAcceptSidebarIndexEntry(entry, token: token)
        {
            acceptedEntries[sessionID] = entry
            updatedTabIDs.insert(entry.tabID)
        }
        for tabID in batch.preferredSessionIDByTabID.keys
            where activeSessionIndexRefreshValidTabIDs.contains(tabID)
        {
            updatedTabIDs.insert(tabID)
        }

        if isFullRefresh {
            activeSessionIndexRefreshFullEntries.merge(acceptedEntries) { _, new in new }
            activeSessionIndexRefreshHasPublishedFullBatch = true
            var provisional = activeSessionIndexRefreshBaselineEntries
            provisional.merge(activeSessionIndexRefreshPrioritizedEntries) { _, new in new }
            provisional.merge(activeSessionIndexRefreshFullEntries) { _, new in new }
            publishSessionIndexReplacement(provisional, token: token)
        } else if !activeSessionIndexRefreshHasPublishedFullBatch {
            activeSessionIndexRefreshPrioritizedEntries.merge(acceptedEntries) { _, new in new }
            var provisional = activeSessionIndexRefreshBaselineEntries
            provisional.merge(activeSessionIndexRefreshPrioritizedEntries) { _, new in new }
            publishSessionIndexReplacement(provisional, token: token)
        }
        let resumeTriggered = resumePendingActiveSessionLoadIfNeeded(updatedTabIDs: updatedTabIDs)
        #if DEBUG
            restorePerfRecorder.event(
                "agentSessionIndex.applyBatch",
                fields: [
                    "windowID": "\(windowID)",
                    "activationEpoch": "\(token.owner.activationEpoch)",
                    "generation": "\(token.generation)",
                    "isFullRefresh": "\(isFullRefresh)",
                    "entries": "\(batch.entriesBySessionID.count)",
                    "acceptedEntries": "\(acceptedEntries.count)",
                    "updatedTabs": "\(updatedTabIDs.count)",
                    "sessionIndexAfter": "\(sessionIndex.count)",
                    "resumeTriggered": "\(resumeTriggered)",
                    "total": applyStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
    }

    @discardableResult
    func resumePendingActiveSessionLoadIfNeeded(updatedTabIDs: Set<UUID>) -> Bool {
        guard let targetTabID = activeSessionLoadInProgressTabID,
              updatedTabIDs.contains(targetTabID)
        else {
            return false
        }
        guard explicitActiveSessionID(for: targetTabID) != nil else {
            return false
        }
        guard workspaceManager?.isSwitchingWorkspace != true else {
            return false
        }
        onTabChanged(targetTabID)
        return true
    }

    private func prepareSidebarIndexStreamRetry(token: SessionIndexRefreshToken) -> Bool {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return false
        }

        activeSessionIndexRefreshFullEntries.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
        var provisional = activeSessionIndexRefreshBaselineEntries
        provisional.merge(activeSessionIndexRefreshPrioritizedEntries) { _, new in new }
        publishSessionIndexReplacement(provisional, token: token)
        return true
    }

    /// Terminal index outcome for the current token: staged into an active restoration join (released
    /// once the selected side settles), otherwise published directly as an ordinary metadata refresh.
    private func finishSessionIndexRefresh(
        token: SessionIndexRefreshToken,
        entries: [UUID: AgentSessionIndexEntry],
        outcome: AgentSidebarRestoreJoin.IndexOutcome,
        ready: Bool
    ) {
        // A released join no longer absorbs stale callbacks; readiness needs the same token fence
        // as replacement publication, even when the positional deadline has already expired.
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else { return }
        let staged = sessionIndexStore.recordSidebarRestoreIndexTerminal(
            generation: token.generation,
            owner: token.owner,
            outcome: outcome,
            entries: entries,
            ready: ready
        )
        #if DEBUG
            restorePerfRecorder.event(
                "sidebarRestore.indexTerminal",
                fields: [
                    "windowID": "\(windowID)",
                    "activationEpoch": "\(token.owner.activationEpoch)",
                    "generation": "\(token.generation)",
                    "outcome": String(describing: outcome),
                    "staged": "\(staged)",
                    "released": "\(sessionIndexStore.sidebarRestoreBaseline == nil)"
                ]
            )
        #endif
        guard !staged else { return }
        publishSessionIndexReplacement(entries, token: token)
        sessionIndexStore.setSessionListCacheReady(ready, for: token.owner)
    }

    private func applySidebarIndexCompletion(token: SessionIndexRefreshToken) {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return
        }
        finishSessionIndexRefresh(
            token: token,
            entries: activeSessionIndexRefreshFullEntries,
            outcome: .success,
            ready: true
        )
        sessionListCacheTask = nil
        activeSessionIndexRefreshToken = nil
        activeSessionIndexRefreshWorkspace = nil
        activeSessionIndexRefreshValidTabIDs.removeAll()
        activeSessionIndexRefreshBoundSessionIDByTabID.removeAll()
        activeSessionIndexRefreshBaselineEntries.removeAll()
        activeSessionIndexRefreshPrioritizedEntries.removeAll()
        activeSessionIndexRefreshFullEntries.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
    }

    private func applySidebarIndexFailure(token: SessionIndexRefreshToken) {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return
        }
        // Existing conservative rollback: partial reads never imply authoritative deletion.
        finishSessionIndexRefresh(
            token: token,
            entries: activeSessionIndexRefreshBaselineEntries,
            outcome: .failed,
            ready: false
        )
        sessionListCacheTask = nil
        activeSessionIndexRefreshToken = nil
        activeSessionIndexRefreshWorkspace = nil
        activeSessionIndexRefreshValidTabIDs.removeAll()
        activeSessionIndexRefreshBoundSessionIDByTabID.removeAll()
        activeSessionIndexRefreshBaselineEntries.removeAll()
        activeSessionIndexRefreshPrioritizedEntries.removeAll()
        activeSessionIndexRefreshFullEntries.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
    }

    private func notePrioritizedActiveSessionRestoreStatus(
        token: SessionIndexRefreshToken,
        prioritizedTabID: UUID?
    ) -> Bool {
        #if DEBUG
            let waitStartMS = restorePerfRecorder.timestampMSIfEnabled()
            func logActiveRestoreWait(outcome: String, waited: Bool) {
                restorePerfRecorder.event(
                    "agentSessionIndex.activeRestoreWait",
                    fields: [
                        "windowID": "\(windowID)",
                        "generation": "\(token.generation)",
                        "prioritizedTabID": restorePerfRecorder.shortID(prioritizedTabID),
                        "outcome": outcome,
                        "waited": "\(waited)",
                        "duration": waitStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            }
        #endif
        guard let prioritizedTabID else {
            let shouldContinue = activeSessionIndexRefreshToken == token
                && sessionIndexStore.isOwnerCurrent(token.owner)
            #if DEBUG
                logActiveRestoreWait(outcome: "noPrioritizedTab", waited: false)
            #endif
            return shouldContinue
        }
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            #if DEBUG
                logActiveRestoreWait(outcome: "generationChangedBeforeStatus", waited: false)
            #endif
            return false
        }
        guard activeSessionLoadInProgressTabID == prioritizedTabID else {
            #if DEBUG
                logActiveRestoreWait(outcome: "notActiveLoadingTarget", waited: false)
            #endif
            return true
        }
        guard sessions[prioritizedTabID]?.persistedLoadTask != nil else {
            let shouldContinue = activeSessionIndexRefreshToken == token
                && sessionIndexStore.isOwnerCurrent(token.owner)
            #if DEBUG
                logActiveRestoreWait(outcome: "notWaitingNoPersistedLoadTask", waited: false)
            #endif
            return shouldContinue
        }
        #if DEBUG
            logActiveRestoreWait(outcome: "notWaitingLoadInProgress", waited: false)
        #endif
        return true
    }

    func preflightComposeTabsRemoval(
        _ tabIDs: Set<UUID>,
        reason _: PromptViewModel.ComposeTabRemovalReason,
        workspaceID: UUID
    ) async -> PromptViewModel.ComposeTabRemovalDecision {
        guard workspaceManager?.workspaces.contains(where: { $0.id == workspaceID }) == true else {
            return .abort(.init(
                stage: .requiredSessionFlush,
                tabID: nil,
                message: "The owning workspace changed before required session persistence."
            ))
        }
        let proof = PromptViewModel.exactRemovalPreflightProof
        guard proof?() != false else {
            return .abort(.init(stage: .requiredSessionFlush, tabID: nil, message: "A target binding changed before required persistence."))
        }
        let expectedClaims = proof.map { _ in
            Dictionary(uniqueKeysWithValues: tabIDs.map { ($0, removalPreflightSessionClaim(for: $0)) })
        }
        var flushedSessionClaims: [RemovalPreflightSessionClaim] = []
        var noSaveRequiredTabIDs: Set<UUID> = []
        for tabID in tabIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            if persistenceRuntime.canRemoveWithoutRequiredSave(for: tabID, workspaceID: workspaceID) {
                // No write or durability acknowledgement: removing this clean replica can
                // itself resolve a conflicting claim. Keep its snapshot in the final fence.
                noSaveRequiredTabIDs.insert(tabID)
                flushedSessionClaims.append(removalPreflightSessionClaim(for: tabID))
                continue
            }
            let admissionIsCurrent: (() -> Bool)? = expectedClaims?[tabID].map { expected in
                { self.removalPreflightSessionClaim(for: tabID) == expected }
            }
            switch await persistenceRuntime.flushSaveRequired(
                for: tabID, workspaceID: workspaceID, admissionIsCurrent: admissionIsCurrent, operationIsCurrent: proof
            ) {
            case .success:
                flushedSessionClaims.append(removalPreflightSessionClaim(for: tabID))
            case let .failure(failure):
                return .abort(.init(
                    stage: .requiredSessionFlush,
                    tabID: tabID,
                    message: failure.message
                ))
            }
        }
        guard flushedSessionClaims.allSatisfy({ removalPreflightSessionClaim(for: $0.tabID) == $0 }),
              noSaveRequiredTabIDs.allSatisfy({ persistenceRuntime.canRemoveWithoutRequiredSave(for: $0, workspaceID: workspaceID) })
        else {
            return .abort(.init(
                stage: .requiredSessionFlush,
                tabID: nil,
                message: "A target session changed after required persistence completed."
            ))
        }
        return .proceed
    }

    var ownedSubagentRetirementOverride: (@MainActor (TabSession) async -> Void)? {
        #if DEBUG
            test_providerSwitchRetirement
        #else
            nil
        #endif
    }

    /// The stash is committed but no listener has had a chance to restore its tab yet.
    /// Detach exact runtime resources now; the returned settlement does not depend on stash survival.
    func prepareExactStashRuntimeCleanup(
        bindings: [UUID: UUID?], workspaceID: UUID
    ) -> PromptViewModel.ExactStashSettlement {
        var issues: [PromptViewModel.ComposeTabPostRemovalIssue] = []
        var detachedTabs = Set<UUID>()
        var detachedOwners = Set<UUID>()
        let retiringHost = runtimeHost
        let releasePermits = OSAllocatedUnfairLock(initialState: Set<UUID>())
        var settlements: [@MainActor () async -> Void] = []
        for (tabID, boundID) in bindings {
            guard let session = sessions[tabID] else { continue }
            guard workspaceManager?.activeWorkspaceID == workspaceID, session.activeAgentSessionID == boundID else {
                issues.append(.init(tabID: tabID, reason: .stash, message: "The original stash runtime binding changed."))
                continue
            }
            let settleControl: (@MainActor () async -> Bool)?
            if let context = session.mcpControlContext {
                guard let settle = mcpRuntime.detachControlContext(
                    session: session, expectedContext: context, approvalStore: applyEditsApprovalStore,
                    cleanupRegistration: true, requireInactive: true, publishChanges: false
                ) else {
                    issues.append(.init(tabID: tabID, reason: .stash, message: "The original MCP control context could not be detached."))
                    continue
                }
                settleControl = settle
            } else {
                settleControl = nil
            }
            cancelPersistedLoad(for: session)
            session.cancelEphemeralRuntimeState()
            let approvalCleanup = interactionRuntime.beginApprovalSyncTeardown(for: session, cleanupScope: true)
            let runID = session.runID
            let retire = retiringHost.detachProviderResourcesForRetirement(session, retirementOverride: ownedSubagentRetirementOverride)
            removeRuntimeSession(tabID: tabID)
            transcriptRestoration.removeTab(tabID)
            removePendingUIRefresh(for: tabID)
            detachedTabs.insert(tabID)
            if let boundID { detachedOwners.insert(boundID) }
            settlements.append { [self] in
                await approvalCleanup.value
                _ = await settleControl?()
                await retire()
                if let runID, retiringHost.route.identity.kind == .legacyWindow {
                    await retiringHost.cleanupRunRouting(.legacyWindow(runID: runID), reason: "compose_tab_stash")
                }
                if let boundID, let workspaceFileContextStore {
                    #if DEBUG
                        await test_beforeExactStashWorktreeRelease?(boundID)
                    #endif
                    await workspaceFileContextStore.releaseSessionWorktreeOwnership(ownerID: boundID) {
                        releasePermits.withLock { $0.remove(boundID) != nil }
                    }
                }
            }
        }
        releasePermits.withLock { $0 = detachedOwners }
        // A restore publishes its compose binding before it can acquire worktree roots.
        // Revoke synchronously on publication, then claim at the store's mutation boundary.
        let observation = detachedOwners.isEmpty ? nil : workspaceManager?.$workspaces.sink { workspaces in
            let workspace = workspaces.first { $0.id == workspaceID }
            releasePermits.withLock { permits in
                if let workspace {
                    permits.subtract(workspace.composeTabs.lazy.compactMap(\.activeAgentSessionID))
                } else {
                    permits.removeAll()
                }
            }
        }
        cleanupSidebarRunAttention(tabIDs: detachedTabs)
        if !mcpControlledTabIDs.isDisjoint(with: detachedTabs) { mcpControlledTabIDs.subtract(detachedTabs) }
        return {
            defer { observation?.cancel() }
            await withTaskGroup(of: Void.self) { group in
                for settle in settlements {
                    group.addTask { await settle() }
                }
            }
            return issues
        }
    }

    func handleComposeTabsDidRemove(
        _ tabIDs: Set<UUID>,
        reason: PromptViewModel.ComposeTabRemovalReason,
        workspaceID: UUID
    ) async -> [PromptViewModel.ComposeTabPostRemovalIssue] {
        // The exact stash's runtime was detached synchronously at projection commit.
        guard !PromptViewModel.hasExactPostStashCleanup else { return [] }
        let removalWorkspace = workspaceManager?.workspaces.first(where: { $0.id == workspaceID })
        var issues: [PromptViewModel.ComposeTabPostRemovalIssue] = []
        let orderedTabIDs = tabIDs.sorted(by: { $0.uuidString < $1.uuidString })

        func tabIsRemoved(_ tabID: UUID, from workspace: WorkspaceModel) -> Bool {
            !workspace.composeTabs.contains(where: { $0.id == tabID })
                && !workspace.stashedTabs.contains(where: { $0.tab.id == tabID })
        }

        let runtimeCleanupTabIDs: Set<UUID> = if workspaceManager == nil {
            tabIDs
        } else if let removalWorkspace {
            Set(tabIDs.filter { tabID in
                guard PromptViewModel.permitsPostStashCleanup(tabID: tabID) else { return false }
                return switch reason {
                case .stash:
                    !removalWorkspace.composeTabs.contains(where: { $0.id == tabID })
                case .close, .deleteStashed:
                    tabIsRemoved(tabID, from: removalWorkspace)
                }
            })
        } else {
            []
        }
        if removalWorkspace != nil {
            issues.append(contentsOf: tabIDs.subtracting(runtimeCleanupTabIDs).map { tabID in
                .init(
                    tabID: tabID,
                    reason: reason,
                    message: "The chat was recreated before runtime cleanup."
                )
            })
        }

        if workspaceManager != nil, workspaceManager?.activeWorkspaceID != workspaceID {
            if reason != .stash {
                if let removalWorkspace {
                    let durableTabIDs = Set(tabIDs.filter { tabIsRemoved($0, from: removalWorkspace) })
                    let reintroducedTabIDs = tabIDs.subtracting(durableTabIDs)
                    issues.append(contentsOf: reintroducedTabIDs.map { tabID in
                        .init(
                            tabID: tabID,
                            reason: reason,
                            message: "The chat was recreated before durable cleanup."
                        )
                    })
                    let failures = await agentSessionsBatchDeleter(durableTabIDs, removalWorkspace)
                    issues.append(contentsOf: failures.map { tabID, failure in
                        .init(tabID: tabID, reason: reason, message: failure.localizedDescription)
                    })
                } else {
                    issues.append(contentsOf: orderedTabIDs.map { tabID in
                        .init(
                            tabID: tabID,
                            reason: reason,
                            message: "The owning workspace is no longer available for durable cleanup."
                        )
                    })
                }
            }
            return issues
        }
        let orderedRuntimeCleanupTabIDs = orderedTabIDs.filter(runtimeCleanupTabIDs.contains)
        let capturedSessionsByTabID = Dictionary(
            uniqueKeysWithValues: orderedRuntimeCleanupTabIDs.map { ($0, sessions[$0]) }
        )
        let capturedBoundSessionIDByTabID = Dictionary(
            uniqueKeysWithValues: orderedRuntimeCleanupTabIDs.map { ($0, boundSessionID(for: $0)) }
        )
        for tabID in orderedRuntimeCleanupTabIDs {
            if let capturedSession = capturedSessionsByTabID[tabID] ?? nil,
               sessions[tabID] === capturedSession
            {
                removeRuntimeSession(tabID: tabID)
                // Tab removal drops that tab's ephemeral presentation state (§4.1).
                transcriptRestoration.removeTab(tabID)
            }
        }
        // Drop any sidebar attention / observed run-state for tabs that are
        // going away so we don't leave dangling entries referring to dead IDs.
        if workspaceManager == nil || workspaceManager?.activeWorkspaceID == workspaceID {
            cleanupSidebarRunAttention(tabIDs: runtimeCleanupTabIDs)
        }
        for tabID in orderedRuntimeCleanupTabIDs {
            #if DEBUG
                if let test_composeTabRemovalTeardownObserver {
                    await test_composeTabRemovalTeardownObserver(tabID)
                }
            #endif
            let capturedSession = capturedSessionsByTabID[tabID] ?? nil
            let boundID = capturedBoundSessionIDByTabID[tabID] ?? nil
            if let session = capturedSession {
                if sessions[tabID] == nil {
                    removePendingUIRefresh(for: tabID)
                }
                cancelPersistedLoad(for: session)
                session.cancelEphemeralRuntimeState()
                // Cancel pending question
                interactionRuntime.cancelPendingQuestion(for: session)
                interactionRuntime.cancelPendingApproval(for: session)
                interactionRuntime.cancelPendingApplyEditsReview(for: session, reason: "Cancelled because tab is closing")
                await teardownApplyEditsApprovalSessionSync(for: session, cleanupScope: true)
                AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
                await teardownMCPControl(for: session, cleanupSessionStore: true)

                // Cancel agent run
                if session.runState.isActive {
                    await runService.cancelRun(tabID: tabID, session: session)
                }

                // All compose-tab removal reasons detach the live TabSession owner from `sessions`.
                // Release retained ACP runtimes before that controller handle can become unreachable.
                await cleanupACPStateForDeletedSession(session)
                await codexCoordinator.shutdownCodexSession(session)
                await claudeCoordinator.shutdownClaudeSession(session)
            }
            if sessions[tabID] == nil {
                await cleanupLegacyMCPRunRoutingIfPresent(
                    boundSessionID: boundID,
                    liveSession: capturedSession,
                    reason: "compose_tab_close"
                )
            }
            if sessions[tabID] == nil {
                await releaseSessionWorktreeOwnership(sessionID: boundID)
            }
            let currentRemovalWorkspace = workspaceManager?.workspaces.first(where: { $0.id == workspaceID })
            let projectionStillRemoved = currentRemovalWorkspace.map { workspace in
                switch reason {
                case .stash:
                    !workspace.composeTabs.contains(where: { $0.id == tabID })
                case .close, .deleteStashed:
                    tabIsRemoved(tabID, from: workspace)
                }
            } ?? false
            let tabCleanupIsStillOwned = sessions[tabID] == nil && (workspaceManager == nil || projectionStillRemoved)
            if tabCleanupIsStillOwned, tabsWithActiveAgentRun.contains(tabID) {
                tabsWithActiveAgentRun.remove(tabID)
            }
            if reason != .stash,
               workspaceManager == nil || workspaceManager?.activeWorkspaceID == workspaceID,
               tabCleanupIsStillOwned
            {
                removeSessionIndex(forTabID: tabID)
                tabDraftText.removeValue(forKey: tabID)
                draftRestorationLedger.remove(tabID: tabID)
                sessionIndexStore.removeSortDate(forTabID: tabID)
            }
            #if DEBUG
                perfRecorder.markSidebarDeleteAgentCleanupComplete(
                    tabID: tabID,
                    source: "AgentModeViewModel.handleComposeTabsDidRemove",
                    fields: ["reason": String(describing: reason)]
                )
            #endif
        }
        if reason != .stash {
            let durableWorkspace = workspaceManager?.workspaces.first(where: { $0.id == workspaceID }) ?? removalWorkspace
            if let durableWorkspace {
                let durableTabIDs = Set(tabIDs.filter { tabID in
                    tabIsRemoved(tabID, from: durableWorkspace) && sessions[tabID] == nil
                })
                let unsettledTabIDs = tabIDs.subtracting(durableTabIDs)
                issues.append(contentsOf: unsettledTabIDs.map { tabID in
                    .init(
                        tabID: tabID,
                        reason: reason,
                        message: "The chat was recreated before durable cleanup."
                    )
                })
                let failures = await agentSessionsBatchDeleter(durableTabIDs, durableWorkspace)
                for tabID in failures.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                    guard let failure = failures[tabID] else { continue }
                    print("[AgentModeVM] Failed to delete removed session data for \(tabID): \(failure)")
                    issues.append(.init(
                        tabID: tabID,
                        reason: reason,
                        message: failure.localizedDescription
                    ))
                }
            } else {
                issues.append(contentsOf: orderedTabIDs.map { tabID in
                    .init(
                        tabID: tabID,
                        reason: reason,
                        message: "The owning workspace is no longer available for durable cleanup."
                    )
                })
            }
        }
        #if DEBUG
            AgentTranscriptDebugInstrumentation.removeRefreshInputSignatures(for: tabIDs)
        #endif
        return issues
    }

    // MARK: - Persistence

    private func removalPreflightSessionClaim(for tabID: UUID) -> RemovalPreflightSessionClaim {
        guard let session = sessions[tabID] else {
            return RemovalPreflightSessionClaim(
                tabID: tabID,
                sessionIdentity: nil,
                activeAgentSessionID: nil,
                binding: nil,
                bindingTransitionGeneration: 0,
                sourceItemsRevision: 0,
                persistenceMutationGeneration: 0,
                saveRequestGeneration: 0
            )
        }
        return RemovalPreflightSessionClaim(
            tabID: tabID,
            sessionIdentity: ObjectIdentifier(session),
            activeAgentSessionID: session.activeAgentSessionID,
            binding: session.persistentSessionBindingIdentity,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            sourceItemsRevision: session.sourceItemsRevision,
            persistenceMutationGeneration: session.persistenceMutationGeneration,
            saveRequestGeneration: session.saveRequestGeneration
        )
    }

    var attachmentRuntime: AgentSessionAttachmentRuntime {
        let runtime = runtimeSessionStore.attachments
        guard runtime.configuration == nil else { return runtime }
        runtime.clearsConsumedFiles = clearConsumedAttachmentsAfterProviderConsumption
        runtime.limits = sessionAttachmentLimits
        runtime.configuration = .init(
            location: { [weak self] session in self?.attachmentLocation(for: session) },
            locationIsCurrent: { [weak self] location, session in
                guard let self, let current = attachmentLocation(for: session) else { return false }
                return current.retainedRoot == location.retainedRoot
            }
        )
        runtime.invalidatePreviews = { paths in
            guard !paths.isEmpty else { return }
            AttachmentTilePreviewCache.shared.retainedImages.invalidate(paths: paths)
        }
        // Both services share the same scope; the persistence adapter is installed before a
        // retention completion can schedule its canonical-path repair.
        _ = persistenceRuntime
        return runtime
    }

    var persistenceRuntime: AgentSessionPersistenceRuntime {
        let runtime = runtimeSessionStore.persistence
        if runtime.composition == nil { installPersistenceComposition(runtime) }
        return runtime
    }

    private func installPersistenceComposition(_ runtime: AgentSessionPersistenceRuntime) {
        runtime.perfRecorder = perfRecorder
        runtime.saver = agentSessionSaver
        runtime.composition = .init(
            workspace: { [weak self] in self?.workspaceManager?.activeWorkspace },
            workspaceWithID: { [weak self] id in self?.workspaceManager?.workspace(withID: id) },
            displayName: { [weak self] id in self?.resolvedSessionDisplayName(for: id) ?? AgentSessionRestoreSupport.normalizedSessionTitle(nil) },
            isSuppressed: { [weak self] in self?.suppressesAgentSessionPersistence ?? false },
            bypassesSuppression: { [weak self] in self?.bypassesAgentSessionPersistenceSuppressionForTesting ?? false },
            isPreparedSavedHost: { false },
            creationIsCurrent: { [weak self] handle in self?.freshSessionCreationIsCurrent(handle) == true },
            admitBinding: { [weak self] session in
                guard let self else { return nil }
                var creation: AgentSessionCreationHandle?
                guard let id = ensureSessionBoundToTab(session, onCreated: { creation = $0 }) else { return nil }
                return .init(sessionID: id, creation: creation)
            },
            isRestoringConfiguration: { [weak self] in self?.isRestoringState ?? false }
        )
        runtime.presentation = .init(
            currentTabID: { [weak self] in self?.currentTabID },
            isActivelyPresenting: { [weak self] in self?.canBuildOrPublishActiveTranscriptBindings(for: $0) == true },
            didRefreshDerivedState: { [weak self] in self?.publishDerivedTranscriptState(for: $0) },
            requestRefresh: { [weak self] in self?.requestUIRefresh(tabID: $0.tabID) },
            didCommit: { [weak self] session, receipt, count in
                self?.publishSessionSave(session, receipt: receipt, canonicalItemCount: count)
            }
        )
    }

    private typealias SessionCreationSave = AgentSessionCreationSave
    func publishSessionSave(_ session: TabSession, receipt: AgentSessionSaveRuntime.Receipt, canonicalItemCount: Int) {
        let tabID = session.tabID
        let agentSession = receipt.payload
        let sessionID = agentSession.id
        let sessionName = agentSession.name
        let lastUserMessageAt = agentSession.lastUserMessageAt
        if receipt.acknowledgedCreation, sessions[tabID] === session, currentTabID == tabID {
            // A zero-link new session needs a repaint at its configured-save boundary.
            syncStatusPillsUIStateIfMonitorStale()
        }
        if let lastUserMessageAt {
            sessionIndexStore.setSortDate(lastUserMessageAt, forTabID: tabID)
        } else {
            sessionIndexStore.removeSortDate(forTabID: tabID)
        }
        upsertSessionIndex(
            sessionID: sessionID,
            tabID: tabID,
            name: sessionName,
            lastUserMessageAt: lastUserMessageAt,
            savedAt: agentSession.savedAt,
            lastRunStateRaw: agentSession.lastRunState,
            itemCount: canonicalItemCount,
            agentKindRaw: agentSession.agentKind,
            agentModelRaw: agentSession.agentModel,
            agentReasoningEffortRaw: agentSession.agentReasoningEffort,
            acpModelParameterSelections: agentSession.acpModelParameterSelections,
            autoEditEnabled: agentSession.autoEditEnabled,
            autoWakeOnOversightUpdates: agentSession.autoWakeOnOversightUpdates,
            agentSessionLinkAutoWakeTargetSessionIDs: agentSession.agentSessionLinkAutoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: agentSession.routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: agentSession.routineWakeIntervalSeconds,
            periodicIdleWakeEnabled: agentSession.periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: agentSession.periodicIdleWakeIntervalSeconds,
            parentSessionID: agentSession.parentSessionID,
            createdByOverseerSessionID: agentSession.createdByOverseerSessionID,
            organizationalParentID: agentSession.organizationalParentID,
            delegationScopeID: agentSession.delegationScopeID,
            isMCPOriginated: agentSession.isMCPOriginated,
            worktreeBindingSummaries: agentSession.worktreeBindings.worktreeBindingSummaries,
            activeWorktreeMergeSummaries: agentSession.worktreeMergeOperations.activeWorktreeMergeSummaries,
            originWorkflowID: agentSession.originWorkflowID,
            originWorkflowDisplayName: agentSession.originWorkflowDisplayName,
            lastRunStartedAt: agentSession.lastRunStartedAt
        )
    }

    func persistCurrentSession() {
        guard !suppressesAgentSessionPersistence else { return }
        guard let tabID = currentTabID else { return }
        let requestID = UUID()
        workspaceSaveFlushTasks[requestID] = Task {
            defer { workspaceSaveFlushTasks.removeValue(forKey: requestID) }
            await persistenceRuntime.flushSave(for: tabID)
        }
    }
}

// MARK: - AgentWorkspaceSessionIndexStoreDelegate

@MainActor
extension AgentModeViewModel: AgentWorkspaceSessionIndexStoreDelegate {
    var activeWorkspaceIDForSessionIndexOwnership: UUID? {
        #if DEBUG
            if let test_activeWorkspaceIDForSessionIndexOverride {
                return test_activeWorkspaceIDForSessionIndexOverride
            }
        #endif
        return workspaceManager?.activeWorkspaceID ?? lastKnownWorkspaceSnapshot?.id
    }

    var activeWorkspaceIDForWorkspaceUnloadValidation: UUID? {
        workspaceManager?.activeWorkspaceID
    }

    var enforcesActiveWorkspaceIDForSessionIndexOwnership: Bool {
        #if DEBUG
            if test_activeWorkspaceIDForSessionIndexOverride != nil {
                return true
            }
        #endif
        return workspaceManager != nil
    }

    func makeSidebarRestoreBaseline(
        for workspace: WorkspaceModel,
        owner: SessionIndexOwner,
        now: Date,
        calendar: Calendar
    ) -> AgentSidebarRestoreBaseline {
        AgentModeSidebarSessionBuilder.makeRestoreBaseline(
            for: persistedSidebarTabs(for: workspace),
            owner: owner,
            now: now,
            calendar: calendar
        )
    }

    func sessionIndexStore(
        _ store: AgentWorkspaceSessionIndexStore,
        didChangeStateWithReason reason: SessionIndexStateChangeReason
    ) {
        switch reason {
        case .sessionIndex:
            rebuildAgentSessionLinkSubagentCensus()
            syncSidebarUIState(refresh: true, reason: .sessionIndex)
        case .sessionMetadata:
            syncSidebarUIState(refresh: true, reason: .sessionIndex)
        case .sortDates:
            syncSidebarUIState(refresh: true, reason: .sortDates)
        case .sessionList:
            syncSidebarUIState(refresh: true, reason: .sessionList)
        case .restoreProjection:
            #if DEBUG
                restorePerfRecorder.event(
                    "sidebarRestore.projectionChanged",
                    fields: [
                        "windowID": "\(windowID)",
                        "baselineReleased": "\(store.sidebarRestoreBaseline == nil)",
                        "ready": "\(store.sessionListCacheReady)"
                    ]
                )
            #endif
            rebuildAgentSessionLinkSubagentCensus()
            syncSidebarUIState(refresh: true, reason: .restoreProjection)
        }
    }
}

// MARK: - WorkspaceSwitchSessionProviderDelegate

@MainActor
extension AgentModeViewModel: WorkspaceSwitchSessionProviderDelegate {
    func teardownMCPControlForDiscardedSession(
        _ session: TabSession,
        cleanupSessionStore: Bool,
        publishChanges: Bool,
        deactivateLiveControlContext: Bool
    ) async {
        await teardownMCPControl(
            for: session,
            cleanupSessionStore: cleanupSessionStore,
            publishChanges: publishChanges,
            deactivateLiveControlContext: deactivateLiveControlContext
        )
    }

    func cleanupMCPRunRoutingForDiscardedSession(
        boundSessionID: UUID?,
        liveSession: TabSession,
        explicitRunID: UUID?,
        reason: String
    ) async {
        await cleanupLegacyMCPRunRoutingIfPresent(
            boundSessionID: boundSessionID,
            liveSession: liveSession,
            explicitRunID: explicitRunID,
            reason: reason
        )
    }
}
