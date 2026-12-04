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
    #if DEBUG
        func test_setAgentSessionSaver(_ saver: @escaping AgentSessionSaver) {
            bypassesAgentSessionPersistenceSuppressionForTesting = true
            agentSessionSaver = saver
        }

        func test_drainSessionPersistenceAfterWindowClose() async {
            precondition(hasPreparedForWindowClose)
            while true {
                let debounces = sessions.values.compactMap { session -> Task<Void, Never>? in
                    let task = session.saveDebounceTask
                    session.saveDebounceTask = nil
                    task?.cancel()
                    return task
                }
                let flushes = Array(workspaceSaveFlushTasks.values)
                let inFlightIDs = Array(saveInFlightSessionIDs)
                guard !debounces.isEmpty || !flushes.isEmpty || !inFlightIDs.isEmpty else { return }
                test_beforeSessionPersistenceDrainWait?()
                for task in debounces + flushes {
                    await task.value
                }
                for sessionID in inFlightIDs {
                    await persistenceRuntime.waitForInFlightSave(sessionID: sessionID)
                }
            }
        }

        func test_setAgentSessionLinkInheritanceHandler(
            _ handler: @escaping @MainActor (
                DomainAgentSessionLinkEndpointIdentity,
                DomainAgentSessionLinkEndpointIdentity
            ) async -> AgentSessionLinkForkInheritanceSummary
        ) {
            agentSessionLinkInheritanceHandler = handler
        }

        func test_setAgentSessionsDeleter(_ deleter: @escaping AgentSessionsDeleter) {
            agentSessionsBatchDeleter = { tabIDs, workspace in
                var failures: [UUID: Error] = [:]
                for tabID in tabIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
                    do {
                        try await deleter(tabID, workspace)
                    } catch {
                        failures[tabID] = error
                    }
                }
                return failures
            }
        }

        func test_setAgentSessionDeleter(_ deleter: @escaping AgentSessionDeleter) {
            agentSessionDeleter = deleter
        }

        func test_setComposeTabRemovalTeardownObserver(_ observer: @escaping @MainActor (UUID) async -> Void) {
            test_composeTabRemovalTeardownObserver = observer
        }

        func test_setBeforeMCPSessionTargetDiscardAuthorityEstablishment(
            _ observer: (@MainActor (UUID) async -> Void)?
        ) {
            test_beforeMCPSessionTargetDiscardAuthorityEstablishment = observer
        }

        func test_setAfterMCPSessionTargetDiscardRetired(
            _ observer: (@MainActor (UUID) async -> Void)?
        ) {
            test_afterMCPSessionTargetDiscardRetired = observer
        }

        func test_setAfterMCPPersistedSessionResolution(
            _ observer: (@MainActor (UUID) async -> Void)?
        ) {
            test_afterMCPPersistedSessionResolution = observer
        }

        func test_installMCPSessionTargetDiscardAuthority(
            _ discardAuthorityID: UUID,
            sessionID: UUID
        ) {
            mcpSessionTargetDiscardAuthorityBySessionID[sessionID] = MCPSessionTargetDiscardAuthority(
                authorityID: discardAuthorityID,
                workspaceID: nil
            )
        }

        var test_pendingMCPSessionTargetDiscardCount: Int {
            pendingMCPSessionTargetDiscards.count
        }

        var test_outstandingProvisionalMCPSessionTargetCount: Int {
            mcpRuntime.outstandingProvisionalTargets.count
        }

        var test_provisionalRuntimeTargetIdentityCount: Int {
            provisionalRuntimeTargetIdentityByRecoveryID.count
        }

        func test_outstandingProvisionalMCPSessionTarget(
            sessionID: UUID
        ) -> MCPSessionTarget? {
            mcpRuntime.outstandingProvisionalTargets.values.first {
                $0.sessionID == sessionID
            }
        }

        func test_registerOutstandingProvisionalMCPSessionTarget(_ target: MCPSessionTarget) {
            registerOutstandingProvisionalMCPSessionTarget(target)
        }

        var test_codexCoordinator: CodexAgentModeCoordinator {
            codexCoordinator
        }

        var test_claudeCoordinator: ClaudeAgentModeCoordinator {
            claudeCoordinator
        }

        @discardableResult
        func test_initializeRunService(
            mcpServerEnabler: MCPServerEnabler? = nil,
            connectionPolicyInstaller: ConnectionPolicyInstaller? = nil,
            expectedPIDPolicyArmer: ((MCPBootstrapLeaseSpec) async -> Bool)? = nil
        ) -> AgentModeRunService {
            if mcpServerEnabler == nil, connectionPolicyInstaller == nil, expectedPIDPolicyArmer == nil {
                _ = runService
            } else {
                precondition(sessions.values.allSatisfy { $0.activeRunOwnership == nil })
                runtimeSessionStore.test_replaceExecution(makeRunService(mcpServerEnabler: mcpServerEnabler, connectionPolicyInstaller: connectionPolicyInstaller, expectedPIDPolicyArmer: expectedPIDPolicyArmer))
            }
            return runService
        }

        func test_composeRunService(_ execution: AgentModeRunService) -> AgentModeRunComposition {
            AgentModeRunComposition(execution: execution, resources: runtimeHost.providerResources, workspace: .init(fallbackWorkspacePath: workspacePathProvider()))
        }

        func test_consumeClaudeTerminalEvents(
            _ events: AsyncStream<NativeAgentRuntimeEvent>, session: TabSession,
            runID: UUID, owner: AgentRunOwnership
        ) async -> AgentRunTerminalCommitRevision? {
            await runService.test_consumeClaudeTerminalEvents(events, session: session, runID: runID, owner: owner)
        }

        func test_startFollowUpRun(
            for session: TabSession,
            initialMessage: String
        ) async {
            await startFollowUpRun(for: session, instruction: .providerOnly(initialMessage))
        }

        var test_isCursorModelPollingActive: Bool {
            cursorModelsSubscriptionTask != nil
        }

        func test_setActiveSessionBindingsAreHydrated(_ value: Bool) {
            setActiveTranscriptBindingsHydrated(value)
        }

        func test_setCurrentTabIDOverride(_ tabID: UUID?) {
            test_currentTabIDOverride = tabID
        }

        /// Installs the real production observers for a fixture-attached prompt manager.
        func test_setupObservers() {
            setupObservers()
        }

        /// Fixture input for launch-configured persistence suppression; reset to nil after teardown drains.
        func test_setSuppressesAgentSessionPersistence(_ value: Bool?) {
            test_suppressesAgentSessionPersistenceOverride = value
        }

        /// Passive observation of the activation generation a tab change actually used.
        var test_sessionActivationGeneration: Int {
            sessionActivationGeneration
        }

        func test_setWorkspaceSwitchInFlight(_ isInFlight: Bool) {
            workspaceSwitchInFlight = isInFlight
        }

        func test_setPersistedProviderConversationCleaner(
            _ cleaner: @escaping PersistedProviderConversationCleaner
        ) {
            providerConversationCleanupRegistry = ProviderConversationCleanupRegistry(codexCleaner: cleaner)
        }

        func test_setSidebarAutoArchiveDependencies(
            promptManager: PromptViewModel,
            workspaceManager: WorkspaceManagerViewModel
        ) {
            self.promptManager = promptManager
            self.workspaceManager = workspaceManager
            installPromptManagerCascadeResolvers(promptManager)
            installAgentSessionLifecycleProjectionAuthority()
        }

        func test_setAllowsScheduledDerivedTranscriptRefreshWithoutPromptManager(_ value: Bool) {
            test_allowsScheduledDerivedTranscriptRefreshWithoutPromptManager = value
        }

        func test_setAfterDurableChildTabCreation(_ hook: (@MainActor () async -> Void)?) {
            test_afterDurableChildTabCreation = hook
        }

        func test_setAfterExplicitTabSessionReady(_ hook: (@MainActor () async -> Void)?) {
            test_afterExplicitTabSessionReady = hook
        }

        func test_setAfterProvisionalExistingTabBindingInstalled(_ hook: (@MainActor () async -> Void)?) {
            test_afterProvisionalExistingTabBindingInstalled = hook
        }

        func test_setAfterDurableExplicitTabSessionBinding(_ hook: (@MainActor () async -> Void)?) {
            test_afterDurableExplicitTabSessionBinding = hook
        }

        func test_setTerminalPublicationOverride(
            _ hook: ((
                AgentRunTerminalCommitRevision,
                AgentRunEpochTransitionKind?,
                TabSession
            ) async -> AgentRunTerminalPublicationResult)?
        ) {
            test_terminalPublicationOverride = hook
        }

        func test_publishTerminalCommit(
            _ revision: AgentRunTerminalCommitRevision,
            successorKind: AgentRunEpochTransitionKind?,
            for session: TabSession
        ) async -> AgentRunTerminalPublicationResult {
            await mcpRuntime.publishTerminalCommit(revision, successorKind: successorKind, for: session)
        }

        var test_pendingAssistantPresentationCount: Int {
            pendingAssistantPresentationByTabID.count
        }

        func test_installLiveSession(_ session: TabSession) {
            sessions[session.tabID] = session
        }

        func test_installPersistentSessionBinding(
            sessionID: UUID?,
            on session: TabSession
        ) -> AgentPersistentSessionBindingIdentity? {
            installPersistentSessionBinding(
                sessionID: sessionID,
                on: session,
                mutationTarget: .runtimeOnly,
                invalidateAsyncWork: true
            )
        }

        func test_installPersistentSessionBinding(
            sessionID: UUID?,
            on session: TabSession,
            compareAndSetInWorkspaceID workspaceID: UUID
        ) -> AgentPersistentSessionBindingIdentity? {
            installPersistentSessionBinding(
                sessionID: sessionID,
                on: session,
                mutationTarget: .compareAndSet(workspaceID: workspaceID),
                invalidateAsyncWork: true
            )
        }

        func test_installPersistentSessionBinding(
            sessionID: UUID?,
            on session: TabSession,
            updateWorkspaceMetadata: Bool
        ) -> AgentPersistentSessionBindingIdentity? {
            if updateWorkspaceMetadata {
                installPersistentSessionBindingUpdatingInferredWorkspace(
                    sessionID: sessionID,
                    on: session,
                    invalidateAsyncWork: true
                )
            } else {
                installPersistentSessionBinding(
                    sessionID: sessionID,
                    on: session,
                    mutationTarget: .runtimeOnly,
                    invalidateAsyncWork: true
                )
            }
        }

        func test_ensureSessionBoundToTab(_ session: TabSession) -> UUID? {
            ensureSessionBoundToTab(session)
        }

        /// Removes one live tab session through the same `sessions` mutation every real teardown path
        /// uses, so its `didSet` lifecycle hooks fire exactly as they do in production.
        func test_removeSession(tabID: UUID) {
            sessions.removeValue(forKey: tabID)
        }

        func test_bindingResolution(sessionID: UUID) -> PersistentBindingResolution {
            persistentBindingResolution(for: sessionID)
        }

        func test_worktreeBindingStates(
            forAgentSessionIDs sessionIDs: Set<UUID>
        ) -> [UUID: AgentSessionWorktreeBindingState] {
            worktreeBindingStates(forAgentSessionIDs: sessionIDs)
        }

        /// The single production mutation point for a session's worktree bindings.
        ///
        /// Exposed so the oversight location tests drive the real commit — including its
        /// before/after effective-label comparison and its notification — instead of assigning
        /// `session.worktreeBindings` directly, which would prove the sink fires without proving
        /// anything about the production site that has to fire it.
        @discardableResult
        func test_commitWorktreeBindings(
            _ bindings: [AgentSessionWorktreeBinding],
            to session: TabSession
        ) -> [AgentSessionWorktreeBinding] {
            commitWorktreeBindings(bindings, to: session)
        }

        func test_resetPersistentBindingResolutionSnapshotBuildCount() {
            test_persistentBindingResolutionSnapshotBuildCount = 0
        }

        var test_persistentBindingResolutionBuildCount: Int {
            test_persistentBindingResolutionSnapshotBuildCount
        }

        func test_bindingTransitionToken(for session: TabSession) -> PersistentBindingTransitionToken {
            session.persistentBindingTransitionToken()
        }

        func test_isBindingTransitionCurrent(_ token: PersistentBindingTransitionToken) -> Bool {
            persistentBindingTransitionIsCurrent(token)
        }

        func test_canCommitHydration(
            payloadSessionID: UUID,
            token: AgentPersistedHydrationCommitToken
        ) -> Bool {
            payloadSessionID == token.requestedSessionID
                && persistentBindingTransitionIsCurrent(token.transition)
        }

        func test_rebindPersistentSession(
            _ sessionID: UUID,
            to session: TabSession,
            visitIntent: UUID? = nil
        ) async throws -> AgentPersistentSessionBindingIdentity {
            try await rebindPersistentSession(sessionID, to: session, visitIntent: visitIntent)
        }

        func test_saveCommitToken(for session: TabSession, workspaceID: UUID) -> SessionSaveCommitToken? {
            guard let workspace = workspaceManager?.workspace(withID: workspaceID) else { return nil }
            return persistenceRuntime.makeSaveCommitToken(for: session, workspace: workspace)
        }

        func test_isSaveCommitTokenCurrent(_ token: SessionSaveCommitToken) -> Bool {
            persistenceRuntime.isSaveCommitTokenCurrent(token, requireWorkspaceMatch: false)
        }

        func test_shouldAcceptSidebarIndexEntry(_ entry: AgentSessionIndexEntry) -> Bool {
            shouldAcceptSidebarIndexEntry(entry)
        }

        /// Delivers the real index-batch resume synchronously (models a batch already queued ahead of
        /// the activation continuation's first turn).
        func test_resumePendingActiveSessionLoadIfNeeded(updatedTabIDs: Set<UUID>) -> Bool {
            resumePendingActiveSessionLoadIfNeeded(updatedTabIDs: updatedTabIDs)
        }

        func test_setSidebarIndexBuilders(
            prioritized: @escaping SidebarPrioritizedIndexBuilder,
            stream: @escaping SidebarIndexStreamBuilder
        ) {
            sidebarPrioritizedIndexBuilder = prioritized
            sidebarIndexStreamBuilder = stream
        }

        func test_receiveWorkspaceSwitchNotification(_ workspace: WorkspaceModel?) -> SessionIndexOwner {
            sessionIndexStore.receiveWorkspaceSwitchNotification(workspace)
        }

        func test_handleWorkspaceSwitch(
            _ workspace: WorkspaceModel?,
            owner: SessionIndexOwner
        ) async {
            await handleWorkspaceSwitch(workspace, owner: owner)
        }

        func test_refreshSessionListCache(for workspace: WorkspaceModel) {
            guard let owner = sessionIndexStore.sessionIndexOwner else { return }
            refreshSessionListCache(for: workspace, owner: owner)
        }

        func test_waitForSessionListCacheRefresh() async {
            // Await each distinct refresh task actually published. A stale-owner completion keeps its
            // finished handle, so stop once the current handle has already been awaited.
            var awaited: Task<Void, Never>?
            while let task = sessionListCacheTask, task != awaited {
                awaited = task
                await task.value
                await Task.yield()
            }
        }

        func test_drainWorkspaceSwitchBackgroundCleanup(
            timeoutNanoseconds: UInt64 = 5_000_000_000
        ) async throws {
            try await workspaceSwitchProvider.test_drainBackgroundCleanup(
                timeoutNanoseconds: timeoutNanoseconds
            )
        }

        func test_prepareWorkspaceSwitchSessionDiscard(
            _ session: TabSession,
            reason: String = "Cancelled due to workspace switch"
        ) -> WorkspaceSwitchSessionDiscardContext {
            prepareWorkspaceSwitchSessionDiscard(session, reason: reason)
        }

        func test_finalizeWorkspaceSwitchSessionDiscard(
            _ context: WorkspaceSwitchSessionDiscardContext
        ) -> WorkspaceSwitchSessionCleanupTarget {
            finalizeWorkspaceSwitchSessionDiscard(context)
        }

        func test_scheduleWorkspaceSwitchBackgroundCleanup(
            targets: [WorkspaceSwitchSessionCleanupTarget],
            reason: String = "workspace_switch"
        ) {
            workspaceSwitchProvider.scheduleBackgroundCleanup(targets: targets, reason: reason)
        }

        func test_assembleWorkspaceSwitchCleanupTargets(
            preparedContexts: [WorkspaceSwitchSessionDiscardContext],
            reason: String = "Cancelled due to workspace switch"
        ) -> [WorkspaceSwitchSessionCleanupTarget] {
            assembleWorkspaceSwitchCleanupTargets(preparedContexts: preparedContexts, reason: reason)
        }

        func test_setActiveWorkspaceIDForSessionIndex(_ workspaceID: UUID?) {
            test_activeWorkspaceIDForSessionIndexOverride = workspaceID
        }

        var test_sessionIndexOwner: SessionIndexOwner? {
            sessionIndexStore.sessionIndexOwner
        }

        var test_activeSessionIndexRefreshGeneration: UInt64? {
            activeSessionIndexRefreshToken?.generation
        }

        var test_ownerValidatedSessionIndex: [UUID: AgentSessionIndexEntry] {
            ownerValidatedSessionIndex
        }

        var test_ownerValidatedSessionListCacheReady: Bool {
            ownerValidatedSessionListCacheReady
        }

        var test_ownerValidatedSidebarRestoreBaseline: AgentSidebarRestoreBaseline? {
            ownerValidatedSidebarRestoreBaseline
        }

        var test_ownerValidatedSidebarRestoreJoin: AgentSidebarRestoreJoin? {
            sessionIndexStore.ownerValidatedSidebarRestoreJoin
        }

        func test_installSessionIndexSnapshot(
            _ entries: [UUID: AgentSessionIndexEntry],
            owner: SessionIndexOwner,
            latestOwner: SessionIndexOwner,
            activeWorkspace: WorkspaceModel
        ) {
            sessionIndexStore.test_installOwnerState(owner: owner, latestOwner: latestOwner)
            lastKnownWorkspaceSnapshot = activeWorkspace
            test_activeWorkspaceIDForSessionIndexOverride = activeWorkspace.id
            sessionIndexStore.setSessionIndex(entries)
            sessionIndexStore.rebuildSessionSortDatesFromIndex()
            sessionIndexStore.setSessionListCacheReadyDirectly(true)
        }

        func test_sessionTreeCascadePlan(
            forComposeTabIDs tabIDs: Set<UUID>,
            reason: PromptViewModel.ComposeTabRemovalReason
        ) -> PromptViewModel.AgentSessionCascadePlan {
            sessionTreeCascadePlan(composeTabIDs: tabIDs, includingStashed: reason == .close)
        }

        func test_flushPendingUIRefresh() {
            flushPendingUIRefresh(cancelScheduled: true)
        }

        func test_pendingUIRefreshScopes(for tabID: UUID) -> Set<UIRefreshScope> {
            pendingUIRefreshScopesByTabID[tabID] ?? []
        }

        func test_drainScheduledDerivedTranscriptRefresh(tabID: UUID) async {
            while let session = sessions[tabID], let task = session.derivedTranscriptRefreshTask {
                let generation = session.derivedTranscriptRefreshGeneration
                await task.value
                await Task.yield()
                if session.derivedTranscriptRefreshTask != nil,
                   session.derivedTranscriptRefreshGeneration == generation
                {
                    session.derivedTranscriptRefreshTask = nil
                }
            }
        }

        func test_setMCPControlledTabIDs(_ tabIDs: Set<UUID>) {
            mcpControlledTabIDs = tabIDs
        }

        func test_setActiveSessionLoadInProgressTabID(_ tabID: UUID?) {
            activeSessionLoadInProgressTabID = tabID
        }
    #endif
}
