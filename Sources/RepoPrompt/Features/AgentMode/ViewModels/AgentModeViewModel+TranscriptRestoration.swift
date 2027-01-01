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
    func restoreReadinessAfterRefusedTransition(
        _ readiness: AgentSessionRestorationReadiness, for session: TabSession,
        expectedTransition: AgentPersistentBindingTransitionToken
    ) {
        session.restoreReadinessAfterRefusedTransition(readiness, expectedTransition: expectedTransition)
        // A refused route restores readiness, not the old endpoint's retired timer.
        if sessions[session.tabID] === session,
           session.oversight.periodicIdleWakeEnabled, session.permitsBoundOperationAndSave,
           let endpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: session.tabID)
        {
            linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        }

        // An approval refresh can publish a loading frame while the binding is reserved.
        // Restore the selected writer's current rows and controls together on refusal.
        guard !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
              currentTabID == session.tabID,
              let owner = currentPaneOwner, transcriptPaneTargetOwner() == .owner(owner),
              persistentBindingTransitionIsCurrent(expectedTransition),
              session.qualifiedRestorationReadiness.isAuthoritative, session.permitsBoundOperationAndSave,
              canBuildOrPublishActiveTranscriptBindings(for: session)
        else { return }
        _ = runtimeSessionStore.observation.catchUpDerivedTranscriptIfNeeded(
            for: session, reason: .liveMutation, publishPresentation: false
        )
        updateBindingsFromSession(session)
    }

    @MainActor
    final class WorkspaceAdoptionState {
        /// Readiness stays withheld through teardown/discard after the queued owner is cleared.
        fileprivate var destructiveOwner: SessionIndexOwner?
        fileprivate var fencedLegacyScope: AgentSessionRuntimeStore.Scope?
        fileprivate var current: WorkspaceAdoption?
    }

    var workspaceAdoption: WorkspaceAdoption? {
        workspaceAdoptionState.current
    }

    @MainActor
    final class WorkspaceAdoption {
        enum Result {
            case ready(ObjectIdentifier)
            case refused
        }

        let owner: SessionIndexOwner
        let canJoin: Bool
        private(set) var result: Result?
        private var waiters: [UUID: CheckedContinuation<Result, Never>] = [:]

        fileprivate init(owner: SessionIndexOwner, canJoin: Bool) {
            self.owner = owner
            self.canJoin = canJoin
        }

        func refuse() {
            finish(.refused)
        }

        fileprivate func finish(_ result: Result) {
            guard self.result == nil else { return }
            self.result = result
            let pending = waiters
            waiters.removeAll()
            for waiter in pending.values {
                waiter.resume(returning: result)
            }
        }

        func wait() async -> Result {
            guard canJoin, !Task.isCancelled else { return .refused }
            let id = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(returning: .refused)
                    } else if let result {
                        continuation.resume(returning: result)
                    } else {
                        waiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor in
                    self.waiters.removeValue(forKey: id)?.resume(returning: .refused)
                }
            }
        }
    }

    // MARK: - Transcript restoration presentation (§4.1)

    /// Projection ownership exists independently of classifier evidence. An unowned target
    /// authorizes no rows even though transcriptPaneInput deliberately supplies no content facts.
    func activeTranscriptContentScopeMismatches(_ target: AgentTranscriptPaneTarget) -> Bool {
        if let contentScope = activeTranscriptPresentationScope { return contentScope != target.scope }
        // A late refresh can lose its owner during a switch. Keep empty loading frames and headless projections.
        if target.owner == .noWorkspace, workspaceManager == nil { return false }
        let content = activeTranscriptPresentation
        return !content.workingRows.isEmpty || !content.visibleRows.isEmpty
            || !content.workingBlocks.isEmpty || !content.visibleBlocks.isEmpty
    }

    /// An emitted workspace still expects owner adoption: its own switch is in flight, or a real
    /// listener queued adoption for it.
    private func expectsOwnerAdoption(_ emission: ActiveWorkspaceEmission) -> Bool {
        if emission.duringSwitch, let operationID = emission.switchOperationID, operationID == activeSwitchOperationID {
            return true
        }
        return hasPendingOwnerAdoption(forWorkspaceID: emission.workspaceID)
    }

    /// Whether `workspaceID`'s model has a selected tab with an explicit saved binding.
    private func workspaceHasSelectedSavedBinding(_ workspaceID: UUID) -> Bool {
        guard let workspace = workspaceManager?.workspace(withID: workspaceID),
              let selectedTabID = workspace.activeComposeTabID
        else { return false }
        return workspace.composeTabs.first { $0.id == selectedTabID }?.activeAgentSessionID != nil
    }

    /// The requested tab already has a current live activation continuation whose live loader task owns
    /// an attempt admitted for the complete current scope (owner, tab, object, binding incarnation,
    /// transition). Such a re-entry joins that work instead of abandoning it.
    func isDuplicateActivationOfLiveTarget(_ tabID: UUID) -> Bool {
        guard isAgentModeActive,
              let continuation = liveActivationContinuation,
              continuation.tabID == tabID,
              continuation.generation == sessionActivationGeneration,
              let session = sessions[tabID]
        else { return false }
        // The current continuation has not taken its first turn yet: it will start this target's load,
        // so a resume queued ahead of it joins rather than abandoning it (§4.5).
        guard session.persistedLoadTask != nil || session.hasLoadedPersistedState
            || transcriptRestoration.producer(for: tabID) != nil
        else { return true }
        guard let liveTask = session.persistedLoadTask,
              let producer = transcriptRestoration.producer(for: tabID),
              producer.task == liveTask,
              !liveTask.isCancelled,
              transcriptRestoration.record(for: tabID)?.attempt == producer.attempt
        else { return false }
        return producer.attempt.scope == transcriptPresentationScope(for: session)
    }

    /// The current attempt's own producer was cancelled for this same live scope and has not
    /// finished unwinding.
    func isCurrentAttemptProducerUnwinding(_ session: TabSession) -> Bool {
        guard let producer = transcriptRestoration.producer(for: session.tabID),
              producer.task.isCancelled,
              sessions[session.tabID] === session,
              transcriptRestoration.record(for: session.tabID)?.phase == .loading(producer.attempt)
        else { return false }
        return producer.attempt.scope == transcriptPresentationScope(for: session)
    }

    /// Existing source-superseded producer outcome: keep local items, record the existing proof and
    /// latch, build/synchronize the current local projection, then settle presentation.
    private func completeSourceSupersededLoad(
        _ session: TabSession,
        attempt: AgentPersistedLoadAttempt?,
        hydration: AgentSessionHydrationRuntime.Attempt
    ) {
        guard AgentSessionHydrationRuntime.settleTerminal(hydration, reason: .sourceRevisionSuperseded) else { return }
        if sessions[session.tabID] === session, session.tabID == currentTabID {
            applySessionToBindings(session)
        }
        settlePersistedLoadAttempt(attempt, exit: .sourceRevisionSuperseded)
    }

    /// Explicit Retry of an unavailable saved restoration (§4.6). Admits a replacement attempt for
    /// the existing loader atomically; never rebinds, clears, writes, or starts a provider.
    func retryTranscriptRestoration(_ target: AgentTranscriptRetryTarget) -> AgentTranscriptRetryResult {
        guard let tabID = target.target.tabID,
              tabID == currentTabID,
              let session = sessions[tabID],
              // The full current pane target: owner kind, tab, activation generation and scope.
              target.target == transcriptPaneInput(tabID: tabID, session: session).target,
              let scope = transcriptPresentationScope(for: session),
              let record = transcriptRestoration.record(for: tabID), record.scope == scope
        else { return .stale }
        // Safety is revalidated before any deduplication or admission.
        guard session.sourceItemsRevision == target.sourceItemsRevision,
              !suppressesAgentSessionPersistence,
              session.items.isEmpty,
              session.archivedTranscriptSnapshot.blocks.isEmpty,
              !session.runState.isActive,
              !session.hasBindingBlockingInteraction,
              let binding = session.persistentSessionBindingIdentity
        else { return .notRetryable }
        switch record.phase {
        case let .loading(attempt) where attempt.retriedAttemptID == target.attemptID:
            return .alreadyLoading
        case let .settled(attempt, exit) where attempt.attemptID == target.attemptID:
            guard exit == .missingPayload || exit == .loadFailed || exit == .cancelled else { return .notRetryable }
        default:
            return .stale
        }
        // Reset only the compatibility completion latch and interrupted readiness this admitted
        // load needs; terminal proof retention stays untouched.
        session.hasLoadedPersistedState = false
        session.resetInterruptedRestorationToPending()
        let commitToken = AgentPersistedHydrationCommitToken(
            transition: session.persistentBindingTransitionToken(),
            requestedSessionID: binding.sessionID
        )
        guard let replacement = admitSavedLoadAttempt(
            for: session,
            commitToken: commitToken,
            sourceItemsRevision: session.sourceItemsRevision,
            retriedAttemptID: target.attemptID
        ) else { return .stale }
        Task { [weak self] in
            await self?.loadSessionFromDisk(for: session, admittedAttempt: replacement)
        }
        return .started
    }

    /// Admits a saved persisted-load attempt for the live session's current scope (§4.1/§4.3).
    func admitSavedLoadAttempt(
        for session: TabSession,
        commitToken: AgentPersistedHydrationCommitToken,
        sourceItemsRevision: Int,
        retriedAttemptID: UUID? = nil
    ) -> AgentPersistedLoadAttempt? {
        guard sessions[session.tabID] === session, let scope = transcriptPresentationScope(for: session) else {
            return nil
        }
        let attempt = transcriptRestoration.admit(
            in: scope, commitToken: commitToken, sourceItemsRevision: sourceItemsRevision,
            retriedAttemptID: retriedAttemptID
        )
        syncTranscriptUIState()
        return attempt
    }

    #if DEBUG
        /// Exercises a replaced presentation attempt independently of persistent writer rotation.
        /// Uses the real admission path; no producer, readiness proof or binding is manufactured.
        func test_replacePersistedLoadPresentationAttempt(for session: TabSession) -> AgentPersistedLoadAttempt? {
            guard let binding = session.persistentSessionBindingIdentity else { return nil }
            return admitSavedLoadAttempt(
                for: session,
                commitToken: .init(transition: session.persistentBindingTransitionToken(), requestedSessionID: binding.sessionID),
                sourceItemsRevision: session.sourceItemsRevision
            )
        }
    #endif

    /// The live session's current saved attempt settled cancelled for its full current scope.
    private func currentCancelledSavedAttempt(_ session: TabSession) -> AgentPersistedLoadAttempt? {
        guard sessions[session.tabID] === session,
              !session.hasLoadedPersistedState,
              let record = transcriptRestoration.record(for: session.tabID),
              case let .settled(attempt, .cancelled) = record.phase,
              attempt.scope == transcriptPresentationScope(for: session)
        else { return nil }
        return attempt
    }

    func isCurrentCancelledSavedOutcome(_ session: TabSession) -> Bool {
        currentCancelledSavedAttempt(session) != nil
    }

    /// A cancelled saved load whose current scope has newer local source: local items own it.
    func retainsCancelledLocalDrift(_ session: TabSession) -> Bool {
        guard let attempt = currentCancelledSavedAttempt(session) else { return false }
        return session.sourceItemsRevision != attempt.sourceItemsRevision
    }

    /// Publishes the current local projection for a retained cancelled-drift scope, without latching
    /// completion, recording proof or marking the binding hydrated. Revalidates synchronously right
    /// before publication. Returns whether this scope owns the local projection, including a no-op
    /// publication, so ordinary refreshes never replace its unchanged content with a loading frame.
    @discardableResult
    func publishRetainedLocalProjection(_ session: TabSession) -> Bool {
        guard session.tabID == currentTabID,
              retainsCancelledLocalDrift(session),
              canPresentDerivedTranscript(for: session, requiringLoadedPersistedState: false)
        else { return false }
        // This cancelled load intentionally stays unhydrated. Canonical work continued
        // while hidden, so materialize the retained local rows before presenting them.
        let protection = AgentSessionTranscriptRefreshRuntime.transcriptProjectionProtection(for: session)
        if !AgentSessionTranscriptRefreshRuntime.canReuseDisplayProjection(for: session, projectionProtection: protection) {
            refreshDerivedTranscriptState(for: session, reason: .liveMutation, publishActivePresentation: false)
        }
        guard session.tabID == currentTabID, retainsCancelledLocalDrift(session),
              canPresentDerivedTranscript(for: session, requiringLoadedPersistedState: false)
        else { return false }
        _ = publishTranscriptPresentation(from: session)
        return true
    }

    /// Cancelled current attempt whose source changed: project current local items without latching
    /// completion, recording proof or marking the binding hydrated, then settle `.cancelled`.
    private func synchronizeCancelledLocalProjection(_ session: TabSession, attempt: AgentPersistedLoadAttempt?) {
        if session.tabID == currentTabID,
           canPresentDerivedTranscript(for: session, requiringLoadedPersistedState: false)
        {
            refreshDerivedTranscriptState(for: session, reason: .liveMutation, publishActivePresentation: false)
            if let attempt, attempt.scope == transcriptPresentationScope(for: session) {
                _ = publishTranscriptPresentation(from: session)
            }
        }
        settleCancelledSavedLoadAttempt(for: session, attempt: attempt)
    }

    private func isPersistedLoadAttemptCurrent(
        _ attempt: AgentPersistedLoadAttempt?,
        for session: TabSession
    ) -> Bool {
        guard sessions[session.tabID] === session else { return false }
        if let attempt {
            return transcriptRestoration.record(for: session.tabID)?.phase == .loading(attempt)
                && attempt.scope == transcriptPresentationScope(for: session)
        }
        return transcriptRestoration.record(for: session.tabID)?.attempt == nil
    }

    /// A retained host keeps its own load operation when the presenter switches elsewhere.
    /// While still presented, the matching presentation attempt also has to remain current.
    private func isPersistedLoadOperationCurrent(
        _ operationID: UUID,
        for session: TabSession,
        attempt: AgentPersistedLoadAttempt?
    ) -> Bool {
        guard session.activePersistedLoadID == operationID, !session.bindingTransitionInProgress else { return false }
        return sessions[session.tabID] !== session || isPersistedLoadAttemptCurrent(attempt, for: session)
    }

    /// Settles an interrupted saved load only while it remains the active attempt for the
    /// unchanged pending binding, keeping presentation and readiness aligned.
    func settleCancelledSavedLoadAttempt(
        for session: TabSession,
        attempt: AgentPersistedLoadAttempt?
    ) {
        guard !runtimeSessionStore.isRetiring,
              isPersistedLoadAttemptCurrent(attempt, for: session),
              !session.bindingTransitionInProgress
        else { return }
        session.recordRestorationInterrupted()
        settlePersistedLoadAttempt(attempt, exit: .cancelled)
    }

    /// Settles a bound session when no `AgentSessionHydrationRuntime.Attempt` is active (e.g.
    /// unscoped binding or conflicting/lost writer) without overriding a retiring scope or
    /// reacquired writer incarnation.
    private func settleTerminalWithoutHydrationAttempt(
        for session: TabSession,
        attempt: AgentPersistedLoadAttempt?,
        startRevision: Int,
        scope: AgentSessionRuntimeStore.Scope? = nil
    ) {
        guard !(scope ?? runtimeSessionStore).isRetiring else { return }
        if session.sourceItemsRevision != startRevision {
            session.recordRestorationTerminal(.sourceRevisionSuperseded)
            session.hasLoadedPersistedState = true
            if sessions[session.tabID] === session, session.tabID == currentTabID {
                applySessionToBindings(session)
            }
            settlePersistedLoadAttempt(attempt, exit: .sourceRevisionSuperseded)
            return
        }
        session.recordRestorationTerminal(.loadFailed)
        session.hasLoadedPersistedState = true
        settlePersistedLoadAttempt(attempt, exit: .loadFailed)
    }

    func settleUnstartedPersistedLoadFailure(
        for session: TabSession,
        commitToken: AgentPersistedHydrationCommitToken,
        startRevision: Int
    ) {
        guard sessions[session.tabID] === session,
              !session.bindingTransitionInProgress,
              !runtimeSessionStore.isRetiring,
              session.persistentSessionBindingIdentity == commitToken.transition.binding,
              session.bindingTransitionGeneration == commitToken.transition.transitionGeneration
        else { return }
        if suppressesAgentSessionPersistence {
            let attempt = admitSavedLoadAttempt(
                for: session, commitToken: commitToken, sourceItemsRevision: startRevision
            )
            session.hasLoadedPersistedState = true
            settlePersistedLoadAttempt(attempt, exit: .persistenceSuppressed)
            return
        }
        guard !session.qualifiedRestorationReadiness.isCreating,
              !session.qualifiedRestorationReadiness.isAuthoritative
        else { return }
        let attempt = admitSavedLoadAttempt(
            for: session, commitToken: commitToken, sourceItemsRevision: startRevision
        )
        settleTerminalWithoutHydrationAttempt(for: session, attempt: attempt, startRevision: startRevision)
    }

    private func settleEarlyExitPersistedLoadIfUnreplaced(
        for session: TabSession,
        hydrationToken: AgentPersistedHydrationCommitToken?,
        hydration: AgentSessionHydrationRuntime.Attempt?,
        attempt: AgentPersistedLoadAttempt?,
        startRevision: Int,
        loadOperationID: UUID
    ) {
        guard isPersistedLoadOperationCurrent(loadOperationID, for: session, attempt: attempt),
              hydration != nil || sessions[session.tabID] === session
        else { return }
        if let hydrationToken {
            guard session.persistentSessionBindingIdentity == hydrationToken.transition.binding,
                  session.bindingTransitionGeneration == hydrationToken.transition.transitionGeneration
            else { return }
        }
        guard !session.qualifiedRestorationReadiness.isCreating,
              !session.qualifiedRestorationReadiness.isAuthoritative
        else { return }

        let scope = hydration?.writer.scope ?? runtimeSessionStore
        guard !scope.isRetiring else { return }
        let ownsBinding = hydration?.ownsBinding == true
        // A removed and reacquired session has a different writer incarnation.
        if let hydration, !ownsBinding {
            guard scope.holdsPresentationIncarnation(of: hydration.writer.identity, session: session) else { return }
        }
        if Task.isCancelled {
            if sessions[session.tabID] === session, session.sourceItemsRevision != startRevision {
                synchronizeCancelledLocalProjection(session, attempt: attempt)
            } else {
                session.recordRestorationInterrupted()
                settlePersistedLoadAttempt(attempt, exit: .cancelled)
            }
            return
        }
        if let hydration, ownsBinding {
            if session.sourceItemsRevision != startRevision {
                completeSourceSupersededLoad(session, attempt: attempt, hydration: hydration)
            } else if AgentSessionHydrationRuntime.settleTerminal(hydration, reason: .loadFailed) {
                settlePersistedLoadAttempt(attempt, exit: .loadFailed)
            }
            return
        }

        settleTerminalWithoutHydrationAttempt(
            for: session,
            attempt: attempt,
            startRevision: startRevision,
            scope: scope
        )
    }

    /// Records a terminal exit for `attempt` only while it is still the tab's current attempt and its
    /// scope still describes the live session.
    private func settlePersistedLoadAttempt(
        _ attempt: AgentPersistedLoadAttempt?, exit: AgentPersistedLoadExit,
        missingOrigin: AgentMissingPayloadOrigin? = nil
    ) {
        guard let attempt, let liveSession = sessions[attempt.scope.tabID],
              transcriptPresentationScope(for: liveSession) == attempt.scope,
              transcriptRestoration.settle(attempt, exit: exit, missingOrigin: missingOrigin)
        else { return }
        syncTranscriptUIState()
    }

    /// Launch-configured session-persistence suppression; production reads the launch configuration.
    var suppressesAgentSessionPersistence: Bool {
        #if DEBUG
            if let test_suppressesAgentSessionPersistenceOverride {
                return test_suppressesAgentSessionPersistenceOverride
            }
        #endif
        return AppLaunchConfiguration.current.suppressesAgentSessionPersistence
    }

    /// Drives the sidebar join's selected side from the same pane facts (§5.5). Follows only the
    /// initially selected restoration; explicit selection changes are settled by `onTabChanged`.
    func synchronizeSidebarRestoreSelectedSide() {
        // Inactive at installation is not a settlement: launch can install the owner before the Agent
        // view activates, and the selected restoration then proceeds on activation. Only an explicit
        // deactivation during the transaction settles not-presented (`setAgentModeActive(false)`).
        guard isAgentModeActive,
              let owner = currentPaneOwner,
              let join = sessionIndexStore.ownerValidatedSidebarRestoreJoin,
              !join.selected.isSettled
        else { return }
        let side: AgentSidebarRestoreJoin.SelectedSide = if currentTabID != join.initialTabID {
            // During the switch the selection lags owner installation; afterwards a different
            // selection is an explicit change and settles the initial barrier.
            workspaceManager?.isSwitchingWorkspace == true ? .discovering : .settled(.selectionChanged)
        } else if let boundID = activeSession?.activeAgentSessionID, boundID != join.initialBindingID,
                  join.initialBindingID != nil || agentSessionLinkDiscoveryState.isComplete
        {
            // Same-tab rebind. Only a binding arriving while an initially unbound target's discovery
            // is still pending is discovery (waits for its attempt); index entries never bind.
            .settled(.bindingChanged)
        } else {
            switch selectedRestorationSettlement() {
            case let .settled(reason): .settled(.restoration(reason))
            case .pending: agentSessionLinkDiscoveryState.isComplete ? .waiting : .discovering
            }
        }
        recordSidebarRestoreSelected(side, owner: owner)
    }

    /// An explicit selection of another tab settles the initial barrier as selection-changed; the new
    /// target's pane restores independently and startup freezing is not extended.
    func noteSidebarRestoreSelection(_ tabID: UUID?) {
        guard let owner = currentPaneOwner,
              let join = sessionIndexStore.ownerValidatedSidebarRestoreJoin,
              !join.selected.isSettled,
              tabID != join.initialTabID,
              workspaceManager?.isSwitchingWorkspace != true
        else { return }
        recordSidebarRestoreSelected(.settled(.selectionChanged), owner: owner)
    }

    func recordSidebarRestoreSelected(_ side: AgentSidebarRestoreJoin.SelectedSide, owner: SessionIndexOwner) {
        #if DEBUG
            let before = sessionIndexStore.ownerValidatedSidebarRestoreJoin?.selected
        #endif
        sessionIndexStore.recordSidebarRestoreSelected(side, owner: owner)
        #if DEBUG
            if before != side, before?.isSettled == false {
                restorePerfRecorder.event(
                    "sidebarRestore.selectedSide",
                    fields: [
                        "windowID": "\(windowID)",
                        "activationEpoch": "\(owner.activationEpoch)",
                        "side": String(describing: side),
                        "released": "\(sessionIndexStore.sidebarRestoreBaseline == nil)"
                    ]
                )
            }
        #endif
    }

    /// Read-only fact for title/sidebar consumers: a real switch listener queued owner adoption for
    /// `workspaceID` that has not been installed yet. Presentation qualification, never owner authority.
    func hasPendingOwnerAdoption(forWorkspaceID workspaceID: UUID?) -> Bool {
        guard let queued = queuedWorkspaceSwitchOwner,
              queued.workspaceID == workspaceID,
              sessionIndexStore.latestSessionIndexOwner == queued,
              sessionIndexStore.sessionIndexOwner != queued
        else { return false }
        return activeWorkspaceIDForSessionIndexOwnership == workspaceID
    }

    var refusedWorkspaceActivationOwner: SessionIndexOwner? {
        guard canonicalWorkspaceHostPreparation != nil || runtimeHost.workspaceActivation != nil,
              let adoption = workspaceAdoption, case .refused? = adoption.result,
              adoption.owner.workspaceID != nil, sessionIndexStore.isOwnerCurrent(adoption.owner)
        else { return nil }
        return adoption.owner
    }

    func retryWorkspaceActivation(_ owner: SessionIndexOwner) async {
        guard refusedWorkspaceActivationOwner == owner,
              !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
              let workspaceManager, !workspaceManager.isSwitchingWorkspace,
              let workspace = workspaceManager.activeWorkspace, workspace.id == owner.workspaceID
        else { return }
        await handleWorkspaceSwitch(workspace)
    }

    func workspaceAdoptionMCPError(expectedWorkspaceID: UUID?) -> MCPError {
        if let owner = refusedWorkspaceActivationOwner,
           expectedWorkspaceID == nil || expectedWorkspaceID == owner.workspaceID
        {
            return .invalidParams("Agent Mode could not start for this workspace. Use Retry in Agent Mode, then run this command again.")
        }
        return .invalidParams(TabSession.loadingAdmissionFailureMessage)
    }

    func workspaceActivationRefusalMCPError(expectedWorkspaceID: UUID?) -> MCPError? {
        guard let refused = refusedWorkspaceActivationOwner,
              expectedWorkspaceID == nil || refused.workspaceID == expectedWorkspaceID
        else { return nil }
        return workspaceAdoptionMCPError(expectedWorkspaceID: expectedWorkspaceID)
    }

    var isAwaitingWorkspaceAdoption: Bool {
        if workspaceAdoptionState.destructiveOwner != nil || runtimeSessionStore.isAwaitingWorkspaceAdoption { return true }
        if canonicalWorkspaceHostPreparation != nil, let workspaceAdoption {
            guard case let .ready(host) = workspaceAdoption.result, host == ObjectIdentifier(runtimeHost),
                  sessionIndexStore.isOwnerCurrent(workspaceAdoption.owner) else { return true }
        }
        // A refused destination preparation leaves the last owner intact, not authorized to
        // serve the newly selected workspace through the old presenter.
        guard let activation = runtimeHost.workspaceActivation else {
            return canonicalWorkspaceHostPreparation != nil && activeWorkspaceIDForSessionIndexOwnership != nil
        }
        return activation.key.owner.workspaceID != activeWorkspaceIDForSessionIndexOwnership
    }

    func beginDestructiveWorkspaceAdoption(_ owner: SessionIndexOwner) {
        if workspaceAdoption?.owner != owner {
            workspaceAdoption?.refuse()
            // Legacy teardown can join a tool/provider that is itself asking for readiness.
            // Independent hosts aren't drained by presentation adoption.
            let needsLegacyDrain = runtimeHost.workspaceActivation == nil && sessions.values.contains { session in
                session.runState.isActive || session.oracleBackgroundOwner != nil
            }
            workspaceAdoptionState.current = WorkspaceAdoption(owner: owner, canJoin: !needsLegacyDrain)
        }
        workspaceAdoptionState.destructiveOwner = owner
        // Activation changes fence the presenter, not the independent owner's commands.
        if runtimeHost.workspaceActivation == nil {
            workspaceAdoptionState.fencedLegacyScope = runtimeSessionStore
            runtimeSessionStore.setWorkspaceAdoptionPending(true)
        }
    }

    func finishDestructiveWorkspaceAdoption(_ owner: SessionIndexOwner) {
        guard workspaceAdoptionState.destructiveOwner == owner else { return }
        workspaceAdoptionState.destructiveOwner = nil
        let fencedScope = workspaceAdoptionState.fencedLegacyScope
        workspaceAdoptionState.fencedLegacyScope = nil
        fencedScope?.setWorkspaceAdoptionPending(false)
    }

    func completeWorkspaceAdoption(_ owner: SessionIndexOwner) {
        guard workspaceAdoption?.owner == owner, sessionIndexStore.isOwnerCurrent(owner) else { return }
        workspaceAdoption?.finish(.ready(ObjectIdentifier(runtimeHost)))
    }

    /// Join one activation, never follow the window to a successor (even A → B → A).
    /// Ready means an exact host was installed, not merely that its pending flag was cleared.
    func awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: UUID? = nil) async -> Bool {
        let workspaceID = expectedWorkspaceID ?? activeWorkspaceIDForSessionIndexOwnership
        guard !Task.isCancelled, !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
              workspaceID == activeWorkspaceIDForSessionIndexOwnership else { return false }
        guard let adoption = workspaceAdoption else { return !isAwaitingWorkspaceAdoption }
        guard adoption.owner.workspaceID == workspaceID else { return false }
        let result: WorkspaceAdoption.Result
        if let settled = adoption.result {
            result = settled
        } else {
            guard Self.performingWorkspaceAdoptionFor.get() != ObjectIdentifier(self) else { return false }
            result = await adoption.wait()
        }
        guard case let .ready(host) = result else { return false }
        return !Task.isCancelled && !hasPreparedForWindowClose && !hasDetachedClosingPresentation
            && workspaceAdoption === adoption && sessionIndexStore.isOwnerCurrent(adoption.owner)
            && activeWorkspaceIDForSessionIndexOwnership == workspaceID
            && ObjectIdentifier(runtimeHost) == host && !isAwaitingWorkspaceAdoption
    }

    func clearQueuedWorkspaceSwitchOwner(_ owner: SessionIndexOwner) {
        guard queuedWorkspaceSwitchOwner == owner else { return }
        queuedWorkspaceSwitchOwner = nil
        // Settling the queued adoption can settle an awaiting target; publish it (§4.5).
        if !isActiveUISyncSuppressed {
            syncTranscriptUIState()
        }
    }

    /// Installed session-index owner that is still current (excludes a same-workspace old epoch).
    var currentPaneOwner: SessionIndexOwner? {
        guard let owner = sessionIndexOwner, sessionIndexStore.isOwnerCurrent(owner) else { return nil }
        return owner
    }

    func transcriptPresentationScope(for session: TabSession) -> AgentSessionPresentationScope? {
        guard let owner = currentPaneOwner else { return nil }
        return AgentSessionPresentationScope(
            owner: owner,
            tabID: session.tabID,
            sessionIdentity: ObjectIdentifier(session),
            binding: session.persistentSessionBindingIdentity,
            bindingTransitionGeneration: session.bindingTransitionGeneration
        )
    }

    func sessionIndexPresentationOwner() -> AgentTranscriptPaneTarget.Owner {
        let emitted = emittedActiveWorkspace
        return if let owner = currentPaneOwner,
                  emitted == nil || emitted?.workspaceID == owner.workspaceID
        {
            .owner(owner)
        } else if let emitted, let workspaceID = emitted.workspaceID, !expectsOwnerAdoption(emitted) {
            // Settled with no owner adoption pending (authority-only, finished or bailed switch).
            .settledUnowned(workspaceID: workspaceID, hasSelectedSavedBinding: workspaceHasSelectedSavedBinding(workspaceID))
        } else if let workspaceID = emitted.map(\.workspaceID) ?? workspaceManager?.activeWorkspaceID {
            .awaitingOwner(workspaceID: workspaceID)
        } else {
            .noWorkspace
        }
    }

    func transcriptPaneTargetOwner() -> AgentTranscriptPaneTarget.Owner {
        if let owner = refusedWorkspaceActivationOwner {
            return .activationFailed(owner)
        }
        if canonicalWorkspaceHostPreparation != nil, isAwaitingWorkspaceAdoption,
           let workspaceID = activeWorkspaceIDForSessionIndexOwnership
        {
            return .awaitingOwner(workspaceID: workspaceID)
        }
        return sessionIndexPresentationOwner()
    }

    private func isActivationTargetedPersistedHydration(for session: TabSession) -> Bool {
        if session.tabID == currentTabID {
            return true
        }
        return activeSessionLoadInProgressTabID == session.tabID
            && activeTranscriptPresentation.tabID == session.tabID
    }

    func persistedHydrationTranscriptViewportState(for session: TabSession) -> AgentTranscriptViewportState {
        guard isActivationTargetedPersistedHydration(for: session) else {
            return session.transcriptViewportState
        }
        // AgentModeView's activation restore target is always `.liveBottom`.
        // Cold hydration for an activation-targeted tab should build the initial
        // projection for that target instead of protecting a stale detached viewport
        // persisted from a prior activation. During deferred/workspace restore,
        // `currentTabID` may lag, so the active loading snapshot also declares the
        // activation target.
        return .liveBottom
    }

    func performPersistedSessionLoad(
        for session: TabSession,
        hydrationToken: AgentPersistedHydrationCommitToken?,
        hydration: AgentSessionHydrationRuntime.Attempt?,
        startRevision: Int,
        attempt: AgentPersistedLoadAttempt?,
        loadOperationID: UUID
    ) async {
        let expectedSessionID = hydrationToken?.requestedSessionID
        #if DEBUG
            let performStartMS = restorePerfRecorder.timestampMSIfEnabled()
            var prepareDurationMS: Double?
            var applyDurationMS: Double?
            func logPerform(outcome: String, currentRevision: Int? = nil, error: Error? = nil) {
                var fields: [String: String] = [
                    "windowID": "\(windowID)",
                    "tabID": restorePerfRecorder.shortID(session.tabID),
                    "sessionID": restorePerfRecorder.shortID(expectedSessionID),
                    "outcome": outcome,
                    "startRevision": "\(startRevision)",
                    "currentRevision": "\(currentRevision ?? session.sourceItemsRevision)",
                    "prepareDuration": prepareDurationMS.map(restorePerfRecorder.formatMS) ?? "notRun",
                    "applyDuration": applyDurationMS.map(restorePerfRecorder.formatMS) ?? "notRun",
                    "total": performStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
                if let error {
                    fields["error"] = String(describing: error)
                }
                restorePerfRecorder.event("agentSessionHydration.perform", fields: fields)
            }
        #endif
        if let hydration, !hydration.ownsBinding {
            settleEarlyExitPersistedLoadIfUnreplaced(
                for: session,
                hydrationToken: hydrationToken,
                hydration: hydration,
                attempt: attempt,
                startRevision: startRevision,
                loadOperationID: loadOperationID
            )
            return
        }
        if suppressesAgentSessionPersistence {
            session.hasLoadedPersistedState = true
            settlePersistedLoadAttempt(attempt, exit: .persistenceSuppressed)
            #if DEBUG
                logPerform(outcome: "suppressedPersistence")
            #endif
            return
        }
        guard let workspace = workspaceManager?.activeWorkspace ?? lastKnownWorkspaceSnapshot else {
            if expectedSessionID == nil {
                session.hasLoadedPersistedState = true
            } else {
                settleEarlyExitPersistedLoadIfUnreplaced(
                    for: session,
                    hydrationToken: hydrationToken,
                    hydration: hydration,
                    attempt: attempt,
                    startRevision: startRevision,
                    loadOperationID: loadOperationID
                )
            }
            #if DEBUG
                logPerform(outcome: "noWorkspace")
            #endif
            return
        }
        guard let sessionID = expectedSessionID, let hydrationToken else {
            session.hasLoadedPersistedState = true
            #if DEBUG
                logPerform(outcome: "noExpectedSessionID")
            #endif
            return
        }

        guard let hydration, hydration.ownsBinding,
              workspace.id == hydration.writer.identity.workspaceID
        else {
            settleEarlyExitPersistedLoadIfUnreplaced(
                for: session,
                hydrationToken: hydrationToken,
                hydration: hydration,
                attempt: attempt,
                startRevision: startRevision,
                loadOperationID: loadOperationID
            )
            return
        }
        let request = AgentSessionHydrationRequest(
            workspace: workspace,
            tabID: session.tabID,
            sessionID: sessionID,
            resolvedDisplayName: resolvedSessionDisplayName(for: session.tabID),
            hasPendingQuestionUI: session.hasPendingQuestionUI,
            transcriptViewportState: persistedHydrationTranscriptViewportState(for: session),
            isCompressedHistoryRevealed: session.isCompressedHistoryRevealed,
            initialPerformanceSnapshot: session.transcriptPerformanceSnapshot
        )

        #if DEBUG
            let prepareStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let missingOrigin = workspaceManager?.qualifiedUnavailableTabDocument(for: workspace).map {
            AgentMissingPayloadOrigin(writer: hydration.writer.identity, workspace: workspace, document: $0)
        }
        let outcome = await AgentSessionHydrationRuntime.read(request, attempt: hydration, dataService: dataService)
        #if DEBUG
            if let prepareStartMS {
                prepareDurationMS = restorePerfRecorder.elapsedMS(since: prepareStartMS)
            }
        #endif
        guard isPersistedLoadOperationCurrent(loadOperationID, for: session, attempt: attempt) else { return }
        // Another loader can complete this writer while the presenter is reading. A
        // same-binding refresh retains its previous proof with the completion latch cleared.
        if session.hasLoadedPersistedState, session.qualifiedRestorationReadiness.isAuthoritative, hydration.ownsBinding {
            settlePersistedLoadAttempt(attempt, exit: .payloadApplied)
            return
        }
        switch outcome {
        case .obsolete:
            settleEarlyExitPersistedLoadIfUnreplaced(
                for: session,
                hydrationToken: hydrationToken,
                hydration: hydration,
                attempt: attempt,
                startRevision: startRevision,
                loadOperationID: loadOperationID
            )
            return
        case .sourceSuperseded:
            completeSourceSupersededLoad(session, attempt: attempt, hydration: hydration)
            #if DEBUG
                logPerform(outcome: "revisionSuperseded", currentRevision: session.sourceItemsRevision)
            #endif
        case let .localProjection(error):
            guard hydration.ownsBinding, session.sourceItemsRevision != startRevision else { return }
            if sessions[session.tabID] === session {
                synchronizeCancelledLocalProjection(session, attempt: attempt)
            } else {
                session.recordRestorationInterrupted()
            }
            #if DEBUG
                let label = error == nil ? "cancelledWithSourceDrift"
                    : (error is CancellationError || Task.isCancelled ? "cancelledDuringPrepare" : "error")
                logPerform(outcome: label, currentRevision: session.sourceItemsRevision, error: error)
            #endif
        case let .cancelled(error):
            guard hydration.isCurrent else { return }
            if error == nil {
                Self.logCodexDebug("[AgentModeVM][PersistedLoad] cancelled before hydrate tab=\(session.tabID)")
            }
            session.recordRestorationInterrupted()
            settlePersistedLoadAttempt(attempt, exit: .cancelled)
            #if DEBUG
                logPerform(outcome: error == nil ? "cancelledBeforeHydrate" : "cancelledDuringPrepare", error: error)
            #endif
        case .missing:
            guard AgentSessionHydrationRuntime.settleTerminal(hydration, reason: .missingPayload) else { return }
            settlePersistedLoadAttempt(
                attempt, exit: .missingPayload,
                missingOrigin: missingOrigin
            )
            #if DEBUG
                logPerform(outcome: "noPayload")
            #endif
        case let .failed(error):
            guard AgentSessionHydrationRuntime.settleTerminal(hydration, reason: .loadFailed) else { return }
            settlePersistedLoadAttempt(attempt, exit: .loadFailed)
            #if DEBUG
                logPerform(outcome: "error", error: error)
            #endif
        case let .payload(payload):
            guard !session.hasLoadedPersistedState else {
                Self.logCodexDebug("[AgentModeVM][PersistedLoad] skip already loaded tab=\(session.tabID)")
                #if DEBUG
                    logPerform(outcome: "alreadyLoaded")
                #endif
                return
            }
            let mayApply = !Task.isCancelled && sessions[session.tabID] === session
            if !mayApply, hydration.isCurrent {
                // Applying payload repairs requires the originating presenter. The retained
                // writer can report interruption and keep the same binding for explicit retry.
                session.recordRestorationInterrupted()
                settlePersistedLoadAttempt(attempt, exit: .cancelled)
                #if DEBUG
                    logPerform(outcome: "interruptedBeforeApply")
                #endif
                return
            }

            #if DEBUG
                let applyStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            guard mayApply,
                  applyPersistedHydration(payload, to: session, token: hydrationToken, hydration: hydration)
            else {
                settleEarlyExitPersistedLoadIfUnreplaced(
                    for: session,
                    hydrationToken: hydrationToken,
                    hydration: hydration,
                    attempt: attempt,
                    startRevision: startRevision,
                    loadOperationID: loadOperationID
                )
                #if DEBUG
                    logPerform(outcome: "staleBeforeApply")
                #endif
                return
            }
            settlePersistedLoadAttempt(attempt, exit: .payloadApplied)
            #if DEBUG
                if let applyStartMS {
                    applyDurationMS = restorePerfRecorder.elapsedMS(since: applyStartMS)
                }
                logPerform(outcome: "applied")
            #endif
        }
    }

    @discardableResult
    private func applyPersistedHydration(
        _ payload: AgentSessionHydrationPayload,
        to session: TabSession,
        token: AgentPersistedHydrationCommitToken,
        hydration: AgentSessionHydrationRuntime.Attempt
    ) -> Bool {
        guard hydration.writer.session === session, hydration.isCurrent,
              payload.sessionID == token.requestedSessionID,
              persistentBindingTransitionIsCurrent(token.transition)
        else {
            #if DEBUG
                perfRecorder.event(
                    "agentSessionHydration.rejected",
                    tabID: session.tabID,
                    fields: [
                        "requestedSessionID": token.requestedSessionID.uuidString,
                        "payloadSessionID": payload.sessionID.uuidString,
                        "reason": payload.sessionID == token.requestedSessionID ? "staleBinding" : "payloadMismatch"
                    ]
                )
            #endif
            return false
        }
        let selection = AgentSessionHydrationRuntime.selection(
            for: payload, availability: agentAvailabilityContext, codexDynamicModels: codexDynamicModels
        )
        // Install the existing app composition before entering the runtime transaction.
        // The cold saved-target loader supplies its own configuration and remains separate.
        _ = attachmentRuntime
        _ = persistenceRuntime
        return AgentSessionHydrationRuntime.commit(
            payload, attempt: hydration, selection: selection,
            codexPolicy: codexCoordinator.selectionPolicy(forModelRaw: selection.modelRaw, includeGlobalFallback: true),
            indexedPlacement: ownerValidatedSessionIndex[payload.sessionID],
            codex: codexCoordinator, claude: claudeCoordinator
        )
    }

    func reconnectClaudeNativeSessionIfNeeded(_ session: TabSession) async {
        guard session.operationAdmissionFailureMessage == nil,
              session.selectedAgent.usesClaudeNativeRuntime,
              session.runState.isActive,
              session.activeRunOwnership == nil
        else {
            return
        }

        let currency = session.persistentBindingTransitionToken()
        let expectedRunID = session.runID
        let expectedProviderSessionID = session.providerSessionID
        guard let expectedRunID,
              let expectedProviderSessionID,
              !expectedProviderSessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            recoverOwnershiplessClaudeReconnectFailure(
                session,
                currency: currency,
                expectedRunID: expectedRunID,
                expectedProviderSessionID: expectedProviderSessionID,
                message: "Claude reconnect failed because the prior runtime identity is unavailable."
            )
            return
        }

        let outcome = await claudeCoordinator.ensureClaudeNativeSession(
            session: session,
            intent: .reconnect(
                runID: expectedRunID,
                providerSessionID: expectedProviderSessionID,
                currency: currency
            )
        )
        guard case let .failed(message) = outcome else { return }
        recoverOwnershiplessClaudeReconnectFailure(
            session,
            currency: currency,
            expectedRunID: expectedRunID,
            expectedProviderSessionID: expectedProviderSessionID,
            message: message
        )
    }

    private func recoverOwnershiplessClaudeReconnectFailure(
        _ session: TabSession,
        currency: PersistentBindingTransitionToken,
        expectedRunID: UUID?,
        expectedProviderSessionID: String?,
        message: String
    ) {
        guard session.operationAdmissionFailureMessage == nil,
              persistentBindingTransitionIsCurrent(currency),
              sessions[session.tabID] === session,
              session.selectedAgent.usesClaudeNativeRuntime,
              session.runState.isActive,
              session.activeRunOwnership == nil,
              session.runID == expectedRunID,
              session.providerSessionID == expectedProviderSessionID
        else {
            return
        }

        if session.items.last?.kind != .error || session.items.last?.text != message {
            session.appendItem(
                AgentChatItem.error(
                    message,
                    sequenceIndex: session.nextSequenceIndex
                )
            )
        }
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        session.waitingPrompt = nil
        session.runState = .idle
        session.isDirty = true
        setAgentRunActive(session, isActive: false)
        updateBindingsFromSession(session)
        requestUIRefresh(tabID: session.tabID, urgent: true)
        persistenceRuntime.scheduleSave(for: session)
        publishMCPStateChange(for: session)
    }

    func unadmittedSession(tabID: UUID) -> TabSession {
        let session = TabSession(tabID: tabID)
        session.workspaceAdoptionPending = { true }
        return session
    }

    /// Ensures a session exists for the given tab ID and loads any persisted state.
    /// Used by MCP tool handlers to ensure session is ready before accessing it.
    func ensureSessionReady(
        tabID: UUID, reconnectActiveProviders: Bool = false, visitIntent: UUID? = nil, expectedWorkspaceID: UUID? = nil
    ) async -> TabSession {
        let activation = sessionIndexStore.latestSessionIndexOwner
        let requestedWorkspaceID = expectedWorkspaceID ?? activeWorkspaceIDForSessionIndexOwnership
        func requestedTabIsCurrent() -> Bool {
            guard requestedWorkspaceID == activeWorkspaceIDForSessionIndexOwnership,
                  sessionIndexStore.latestSessionIndexOwner == activation else { return false }
            guard canonicalWorkspaceHostPreparation != nil else { return true }
            // A stale tab from the previous workspace must not be materialized by the new host.
            return workspaceManager?.activeWorkspace?.composeTabs.contains { $0.id == tabID } == true
        }
        guard requestedTabIsCurrent() else { return unadmittedSession(tabID: tabID) }
        // A failed join must not materialize a writer in the departing or successor host.
        if isAwaitingWorkspaceAdoption, await !awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: requestedWorkspaceID) {
            return unadmittedSession(tabID: tabID)
        }
        let host = runtimeHost
        func activationIsCurrent() -> Bool {
            !Task.isCancelled && !isAwaitingWorkspaceAdoption && !hasPreparedForWindowClose && !hasDetachedClosingPresentation
                && requestedTabIsCurrent() && runtimeHost === host
        }
        guard activationIsCurrent() else { return unadmittedSession(tabID: tabID) }
        let owners = preparedSessionRuntimes
        let visibleSessionID = workspaceManager?.activeAgentSessionID(forTabID: tabID)
        let visibleWorkspaceID = workspaceManager?.activeWorkspaceID
        // Readiness can carry an explicit visit, but a passive tool probe cannot supersede one.
        let intent = visitIntent
        func visitIsCurrent() -> Bool {
            guard let intent else { return true }
            guard let visibleSessionID,
                  workspaceManager?.activeWorkspaceID == visibleWorkspaceID,
                  workspaceManager?.activeAgentSessionID(forTabID: tabID) == visibleSessionID
            else { return false }
            return owners?.isRuntimeVisitIntentCurrent(visibleSessionID, intent: intent) == true
        }
        guard visitIsCurrent() else { return session(for: tabID) }
        let preparedVisitID = visibleSessionID.flatMap { owners?.hasPreparedRuntime($0) == true ? $0 : nil }
        if let preparedVisitID {
            // Only an explicit visit may take over a prepared owner and consume its queued visit.
            guard intent != nil, owners?.claimPreparedRuntimeVisit(preparedVisitID) == true else {
                return session(for: tabID)
            }
        }
        defer {
            if let preparedVisitID {
                owners?.finishPreparedRuntimeVisit(preparedVisitID)
            }
        }
        if let id = preparedVisitID, let owners,
           await !(owners.releasePreparedOversightOwnerForVisit(sessionID: id, preparingReplacement: false))
        {
            // Keep one writer while the run settles; the user's visit is resumed by the
            // owner's existing run-state observation, without a second click or polling timer.
            owners.queuePreparedRuntimeVisit(id, intent: intent) { [weak self] in
                guard let self, !self.hasPreparedForWindowClose,
                      workspaceManager?.activeWorkspaceID == visibleWorkspaceID,
                      workspaceManager?.activeAgentSessionID(forTabID: tabID) == id else { return }
                _ = await ensureSessionReady(
                    tabID: tabID, reconnectActiveProviders: reconnectActiveProviders, visitIntent: intent,
                    expectedWorkspaceID: visibleWorkspaceID
                )
            }
            return session(for: tabID)
        }
        guard activationIsCurrent(), visitIsCurrent() else { return unadmittedSession(tabID: tabID) }
        let session = session(for: tabID)

        // Load persisted session if we haven't already.
        if !session.hasLoadedPersistedState {
            await loadSessionFromDisk(for: session)
        }

        guard activationIsCurrent(), visitIsCurrent(), sessions[tabID] === session else { return unadmittedSession(tabID: tabID) }
        // Apply to bindings if this is the active tab
        if tabID == currentTabID {
            applySessionToBindings(session)
        }

        if reconnectActiveProviders, session.pendingHandoff.providerSwitchDelivery == nil,
           session.operationAdmissionFailureMessage == nil,
           sessions[tabID] === session, session.selectedAgent == .codexExec, session.runState.isActive
        {
            await codexCoordinator.ensureCodexNativeSession(session: session)
        }
        if activationIsCurrent(), visitIsCurrent(), reconnectActiveProviders, session.pendingHandoff.providerSwitchDelivery == nil,
           session.operationAdmissionFailureMessage == nil,
           sessions[tabID] === session, session.selectedAgent.usesClaudeNativeRuntime, session.runState.isActive
        {
            await reconnectClaudeNativeSessionIfNeeded(session)
        }

        return activationIsCurrent() && visitIsCurrent() && sessions[tabID] === session ? session : unadmittedSession(tabID: tabID)
    }

    /// The stash has no active writer until restoration. Prepare the transcript before
    /// changing placement and carry that exact read across the two activation passes.
    final class SessionLookup {
        let isCurrent: @MainActor () -> Bool
        fileprivate var preparedStash: AgentSessionHydrationPayload?

        init(isCurrent: @escaping @MainActor () -> Bool) {
            self.isCurrent = isCurrent
        }
    }

    func activateRoutedAgentSession(
        tabID: UUID,
        sessionID: UUID?,
        workspace: WorkspaceModel,
        workspaceLink: Bool = false,
        restoringStashedCarrier: Bool = false,
        visitIntent: UUID? = nil,
        lookup: SessionLookup? = nil,
        resumePreparedVisit: (@MainActor (UUID) async -> Void)? = nil
    ) async -> AgentRouteSessionActivationResult {
        let owners = preparedSessionRuntimes
        let qualifiesForVisit = !workspaceLink
        let visitSessionID = sessionID ?? workspaceManager?.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspace.id)
        let intent = qualifiesForVisit ? visitIntent ?? visitSessionID.flatMap { owners?.beginRuntimeVisitIntent($0) } : nil
        func visitIsCurrent() -> Bool {
            guard qualifiesForVisit, let visitSessionID, let owners else { return true }
            return owners.isRuntimeVisitIntentCurrent(visitSessionID, intent: intent)
        }
        if let adoption = workspaceAdoption, adoption.result == nil,
           await !awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
        {
            return .blockedByActiveDifferentSession
        }
        guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
        if workspaceLink, let sessionID, owners?.hasPreparedRuntime(sessionID) == true {
            return .blockedByActiveDifferentSession
        }
        let preparedVisitID = qualifiesForVisit
            ? visitSessionID.flatMap { owners?.hasPreparedRuntime($0) == true ? $0 : nil } : nil
        if let preparedVisitID, owners?.claimPreparedRuntimeVisit(preparedVisitID) != true {
            return .blockedByActiveDifferentSession
        }
        defer {
            if let preparedVisitID {
                owners?.finishPreparedRuntimeVisit(preparedVisitID)
            }
        }
        if let preparedVisitID, let owners,
           await !(owners.releasePreparedOversightOwnerForVisit(sessionID: preparedVisitID, preparingReplacement: false))
        {
            let expectedVisibleID = workspaceManager?.activeAgentSessionID(forTabID: tabID)
            let expectedActivation = sessionIndexStore.latestSessionIndexOwner
            owners.queuePreparedRuntimeVisit(preparedVisitID, intent: intent) { [weak self] in
                guard let self, !hasPreparedForWindowClose, !hasDetachedClosingPresentation, let intent,
                      sessionIndexStore.latestSessionIndexOwner == expectedActivation, workspaceManager?.activeWorkspaceID == workspace.id,
                      workspaceManager?.activeAgentSessionID(forTabID: tabID) == expectedVisibleID else { return }
                if let resumePreparedVisit {
                    await resumePreparedVisit(intent)
                } else {
                    _ = await activateRoutedAgentSession(tabID: tabID, sessionID: sessionID, workspace: workspace, visitIntent: intent)
                }
            }
            return .blockedByActiveDifferentSession
        }
        guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
        if qualifiesForVisit, canonicalWorkspaceHostPreparation != nil, isAwaitingWorkspaceAdoption,
           workspaceAdoptionState.destructiveOwner == nil, queuedWorkspaceSwitchOwner == nil,
           workspaceManager?.activeWorkspaceID == workspace.id,
           !hasPreparedForWindowClose, !hasDetachedClosingPresentation
        {
            // The initial activation could not adopt while an exact drain owned the writer.
            // The same explicit visit may now install the new host after durable release.
            await handleWorkspaceSwitch(workspace)
            guard visitIsCurrent(), !isAwaitingWorkspaceAdoption, !hasDetachedClosingPresentation,
                  !hasPreparedForWindowClose, workspaceManager?.activeWorkspaceID == workspace.id
            else { return .blockedByActiveDifferentSession }
        }
        let routeOwner = sessionIndexStore.latestSessionIndexOwner
        let routeHost = runtimeHost
        func routeActivationIsCurrent(requiresActiveCarrier: Bool = true) -> Bool {
            lookup?.isCurrent() != false && !Task.isCancelled && !isAwaitingWorkspaceAdoption && !hasPreparedForWindowClose && !hasDetachedClosingPresentation
                && workspaceManager?.activeWorkspaceID == workspace.id && workspaceManager?.isSwitchingWorkspace == false
                && sessionIndexStore.latestSessionIndexOwner == routeOwner && runtimeHost === routeHost
                && (
                    !requiresActiveCarrier || canonicalWorkspaceHostPreparation == nil
                        || workspaceManager?.activeWorkspace?.composeTabs.contains { $0.id == tabID } == true
                )
        }
        if restoringStashedCarrier, canonicalWorkspaceHostPreparation != nil, let sessionID {
            /// The router restores this carrier only after the old writer settles. This first
            /// check reads the durable binding but does not install a session in the active host.
            func stashedCarrierIsCurrent() -> Bool {
                guard routeActivationIsCurrent(requiresActiveCarrier: false), visitIsCurrent(),
                      owners?.hasPreparedRuntime(sessionID) != true,
                      !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
                      !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID),
                      let current = workspaceManager?.activeWorkspace, current.customStoragePath == workspace.customStoragePath,
                      !current.composeTabs.contains(where: { $0.id == tabID }),
                      current.stashedTabs.filter({ $0.tab.id == tabID }).map(\.tab.activeAgentSessionID) == [sessionID],
                      case .unavailable(.absent) = routeHost.scope.resolveWriter(sessionID: sessionID, expectedWorkspaceID: workspace.id)
                else { return false }
                return true
            }
            guard stashedCarrierIsCurrent() else { return .blockedByActiveDifferentSession }
            let saved: AgentSession
            if let lookup {
                let request = AgentSessionHydrationRequest(
                    workspace: workspace, tabID: tabID, sessionID: sessionID,
                    resolvedDisplayName: resolvedSessionDisplayName(for: tabID), hasPendingQuestionUI: false,
                    transcriptViewportState: .liveBottom, isCompressedHistoryRevealed: false, initialPerformanceSnapshot: .empty
                )
                guard let prepared = try? await dataService.preparePersistedHydration(request),
                      prepared.sourceWorkspaceID == workspace.id, prepared.sessionID == sessionID else { return .sessionNotFound }
                saved = prepared.persistedSession
                lookup.preparedStash = prepared
            } else {
                guard let stored = try? await dataService.loadAgentSession(id: sessionID, for: workspace) else { return .sessionNotFound }
                saved = stored
            }
            guard saved.id == sessionID else { return .sessionNotFound }
            guard stashedCarrierIsCurrent() else { return .blockedByActiveDifferentSession }
            if let storedWorkspaceID = saved.workspaceID, storedWorkspaceID != workspace.id { return .sessionWorkspaceMismatch }
            if let storedTabID = saved.composeTabID, storedTabID != tabID { return .sessionTabMismatch }
            return .ready
        }
        guard routeActivationIsCurrent() else { return .blockedByActiveDifferentSession }
        guard let sessionID else {
            guard !workspaceLink else { return .sessionNotFound }
            let session = await ensureSessionReady(
                tabID: tabID, reconnectActiveProviders: true, visitIntent: intent, expectedWorkspaceID: workspace.id
            )
            guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
            return sessions[tabID] === session && session.operationAdmissionFailureMessage == nil
                ? .ready : .sessionNotFound
        }

        let currentBinding = sessions[tabID]?.activeAgentSessionID
            ?? workspaceManager?.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspace.id)
        func finishWorkspaceLink(_ session: TabSession) -> AgentRouteSessionActivationResult {
            guard preparedSessionRuntimes?.hasPreparedRuntime(sessionID) != true else { return .blockedByActiveDifferentSession }
            guard sessions[tabID] === session, session.activeAgentSessionID == sessionID,
                  session.permitsBoundOperationAndSave else { return .sessionNotFound }
            if tabID == currentTabID { applySessionToBindings(session) }
            return .ready
        }
        if currentBinding == sessionID, workspaceLink, let session = sessions[tabID], session.hasLoadedPersistedState {
            return finishWorkspaceLink(session)
        }
        if currentBinding == sessionID, !workspaceLink {
            let session = await ensureSessionReady(
                tabID: tabID, reconnectActiveProviders: true, visitIntent: intent, expectedWorkspaceID: workspace.id
            )
            guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
            return sessions[tabID] === session && session.activeAgentSessionID == sessionID
                && session.permitsBoundOperationAndSave ? .ready : .sessionNotFound
        }

        if let existing = sessions[tabID], existing.runState.isActive {
            return .blockedByActiveDifferentSession
        }

        let session = session(for: tabID)
        let previousMembership = runtimeSessionStore.membership(of: session)
        let previousReadiness = session.permitsBoundOperationAndSave ? session.qualifiedRestorationReadiness : nil
        let transitionGeneration = session.beginPersistentBindingTransition()
        let transitionToken = session.persistentBindingTransitionToken()
        defer {
            session.finishPersistentBindingTransition(generation: transitionGeneration)
            // A failed route has not replaced the visible payload. Preserve its earned readiness
            // only while this exact transition still owns the unchanged runtime and carrier.
            // The new endpoint remains a new incarnation; overseer activation is never restored.
            if let previousReadiness, previousReadiness.isAuthoritative,
               runtimeHost === routeHost, previousMembership?.isCurrent == true,
               persistentBindingTransitionIsCurrent(transitionToken),
               session.restorationReadiness == .unbound,
               workspaceManager?.activeWorkspaceID == workspace.id,
               workspaceManager?.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspace.id)
               == transitionToken.binding?.sessionID
            {
                restoreReadinessAfterRefusedTransition(previousReadiness, for: session, expectedTransition: transitionToken)
            }
        }
        let hydrationRequest = AgentSessionHydrationRequest(
            workspace: workspace,
            tabID: tabID,
            sessionID: sessionID,
            resolvedDisplayName: resolvedSessionDisplayName(for: tabID),
            hasPendingQuestionUI: session.hasPendingQuestionUI,
            transcriptViewportState: persistedHydrationTranscriptViewportState(for: session),
            isCompressedHistoryRevealed: session.isCompressedHistoryRevealed,
            initialPerformanceSnapshot: session.transcriptPerformanceSnapshot
        )

        let payload: AgentSessionHydrationPayload
        #if DEBUG
            let routePrepareStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        do {
            let prepared: AgentSessionHydrationPayload?
            if let stash = lookup?.preparedStash {
                guard workspaceManager?.activeAgentSessionID(forTabID: tabID) == sessionID else { return .sessionTabMismatch }
                prepared = stash
            } else {
                prepared = try await dataService.preparePersistedHydration(hydrationRequest)
            }
            guard let preparedPayload = prepared else {
                #if DEBUG
                    restorePerfRecorder.event(
                        "agentSessionHydration.routeActivationPrepare",
                        fields: [
                            "windowID": "\(windowID)",
                            "tabID": restorePerfRecorder.shortID(tabID),
                            "sessionID": restorePerfRecorder.shortID(sessionID),
                            "outcome": "notFound",
                            "duration": routePrepareStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                #endif
                return .sessionNotFound
            }
            #if DEBUG
                restorePerfRecorder.event(
                    "agentSessionHydration.routeActivationPrepare",
                    fields: [
                        "windowID": "\(windowID)",
                        "tabID": restorePerfRecorder.shortID(tabID),
                        "sessionID": restorePerfRecorder.shortID(sessionID),
                        "outcome": "payload",
                        "duration": routePrepareStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            payload = preparedPayload
        } catch {
            #if DEBUG
                restorePerfRecorder.event(
                    "agentSessionHydration.routeActivationPrepare",
                    fields: [
                        "windowID": "\(windowID)",
                        "tabID": restorePerfRecorder.shortID(tabID),
                        "sessionID": restorePerfRecorder.shortID(sessionID),
                        "outcome": "error",
                        "duration": routePrepareStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured",
                        "error": String(describing: error)
                    ]
                )
            #endif
            return .sessionNotFound
        }

        guard routeActivationIsCurrent(), visitIsCurrent(), payload.sessionID == sessionID,
              persistentBindingTransitionIsCurrent(transitionToken)
        else {
            return .sessionNotFound
        }

        let persistedSession = payload.persistedSession
        if workspaceLink {
            guard preparedSessionRuntimes?.hasPreparedRuntime(sessionID) != true else { return .blockedByActiveDifferentSession }
            guard !Task.isCancelled, !hasPreparedForWindowClose, workspaceManager?.activeWorkspaceID == workspace.id,
                  workspaceManager?.isSwitchingWorkspace == false else { return .sessionNotFound }
            if currentBinding != sessionID, persistedSession.workspaceID == nil || persistedSession.composeTabID == nil {
                return .sessionNotFound
            }
        }
        if let persistedWorkspaceID = persistedSession.workspaceID,
           persistedWorkspaceID != workspace.id
        {
            return .sessionWorkspaceMismatch
        }
        if let persistedTabID = persistedSession.composeTabID,
           persistedTabID != tabID
        {
            return .sessionTabMismatch
        }

        do {
            _ = try await rebindPersistentSession(
                sessionID,
                to: session,
                expectedTransition: transitionToken,
                requiresHydration: true,
                workspaceLink: workspaceLink,
                visitIntent: intent,
                bindingCommitIsCurrent: lookup?.isCurrent
            )
        } catch PersistentBindingMutationError.blockedByOwnership {
            return .blockedByActiveDifferentSession
        } catch {
            return .sessionNotFound
        }

        guard routeActivationIsCurrent(), visitIsCurrent() else { return .blockedByActiveDifferentSession }
        if workspaceLink, preparedSessionRuntimes?.hasPreparedRuntime(sessionID) == true {
            return .blockedByActiveDifferentSession
        }
        // An unchanged binding can skip the rebind commit. End lookup preparation before
        // publishing hydration readiness for that same binding.
        if lookup != nil {
            session.finishPersistentBindingTransition(generation: transitionGeneration)
        }
        if let currentBinding, currentBinding != sessionID {
            ui.transcript.disclosures.clearDisclosureChoices(for: tabID, workspaceID: workspace.id)
        }
        prepareSessionForRouteActivation(session)
        guard let binding = session.persistentSessionBindingIdentity else {
            return .sessionNotFound
        }
        let hydrationToken = AgentPersistedHydrationCommitToken(
            transition: session.persistentBindingTransitionToken(),
            requestedSessionID: binding.sessionID
        )
        guard let hydration = AgentSessionHydrationRuntime.Attempt.capture(
            session, in: runtimeSessionStore, transition: hydrationToken.transition
        ) else { return .sessionNotFound }
        let routeAttempt = admitSavedLoadAttempt(
            for: session,
            commitToken: hydrationToken,
            sourceItemsRevision: session.sourceItemsRevision
        )
        guard applyPersistedHydration(payload, to: session, token: hydrationToken, hydration: hydration) else {
            return .sessionNotFound
        }
        settlePersistedLoadAttempt(routeAttempt, exit: .payloadApplied)
        if workspaceLink { return finishWorkspaceLink(session) }
        let hydrated = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: true, visitIntent: intent)
        guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
        return sessions[tabID] === hydrated && hydrated.activeAgentSessionID == sessionID
            && hydrated.permitsBoundOperationAndSave ? .ready : .sessionNotFound
    }

    private func prepareSessionForRouteActivation(_ session: TabSession) {
        cancelPersistedLoad(for: session)
        session.hasLoadedPersistedState = false
        session.parentSessionID = nil
        session.createdByOverseerSessionID = nil
        session.ownedSubagentOf = nil
        session.organizationalParentID = nil
        session.delegationScopeID = nil
        session.setItemsSilently([], reason: .routeActivation)
        session.clearDerivedTranscriptCaches()
        session.hasSentFirstMessage = false
        session.nextSequenceIndex = 0
        session.runState = .idle
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        session.activeAgentRunStartedAt = nil
        session.deferredActiveAgentRunTimerRollback = nil
        session.originWorkflowID = nil
        session.originWorkflowDisplayName = nil
        session.lastRunStartedAt = nil
        session.waitingPrompt = nil
        session.pendingAskUser = nil
        session.pendingUserInputRequest = nil
        session.clearPendingApprovals()
        if session.hasActiveCodexHookGateOperation {
            session.resetCodexHookGateBinding()
        }
        session.pendingPermissionsRequest = nil
        session.pendingMCPElicitationRequest = nil
        session.pendingApplyEditsReview = nil
        interactionRuntime.cancelPendingWorktreeMergeReview(for: session, reason: "Session reset")
        session.queuedUserInputRequests.removeAll()
        session.queuedMCPElicitationRequests.removeAll()
        session.pendingInstructions.removeAll()
        if session.composerState.recoveredQueue.isEmpty {
            session.pendingFileAttachments.removeAll()
            session.pendingTaggedFileAttachments.removeAll()
        }
        session.pendingTurnRuntimeAnchors.removeAll()
        session.agentMessageRuntimeFootersByItemID.removeAll()
        session.providerSessionID = nil
        session.providerCleanupHandle = nil
        session.providerTokenUsageByTurn.removeAll()
        session.automationTurnAudit.removeAll()
        session.lastUserMessageAt = nil
        session.isDirty = false
    }
}
