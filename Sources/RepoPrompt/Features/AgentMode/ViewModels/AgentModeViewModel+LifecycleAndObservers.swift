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
    final class WindowCloseState {
        fileprivate var hasPrepared = false
        fileprivate var hasDetachedPresentation = false
        fileprivate var preparationTask: Task<Void, Never>?
    }

    var hasPreparedForWindowClose: Bool {
        windowCloseState.hasPrepared
    }

    var hasDetachedClosingPresentation: Bool {
        windowCloseState.hasDetachedPresentation
    }

    /// Transitional app composition for the scope-owned link executor. Only the remaining
    /// Inert bootstrap placeholder installed on canonical windows before their first workspace
    /// activation replaces `workspaceHostBinding.host` with an independent canonical host.
    /// Never wires VM-bound run execution, coordinators, or workspace mutations.
    func installBootstrapPlaceholderLinkExecution() {
        let runtime = runtimeSessionStore.makeLinkExecution(
            routeID: windowID,
            commands: BootstrapPlaceholderLinkExecutionCommands(
                viewModel: self,
                apiSettings: promptManager?.apiSettingsViewModel,
                input: providerInputRuntime
            ),
            diagnostics: catalogDiagnosticsSink
        )
        runtimeSessionStore.worktrees.terminalContinuationLauncher = { _, _, _, outcome in
            outcome.recordStartFailure(message: Self.staleComposerSubmitTargetMessage)
        }
        runtime.perfRecorder = perfRecorder
    }

    #if DEBUG
        /// Legacy test-only fallback for fixtures constructed without `MCPDomainRuntime` / canonical
        /// workspace host preparation. Production windows always use `installBootstrapPlaceholderLinkExecution()`
        /// until workspace activation installs the canonical independent `AgentSessionRuntimeHost`.
        func installLegacyLinkExecution() {
            _ = persistenceRuntime
            _ = attachmentRuntime
            _ = mcpRuntime
            _ = draftRuntime
            let runtime = runtimeSessionStore.makeLinkExecution(
                routeID: windowID,
                commands: LegacyAgentModeLinkExecutionCommands(
                    viewModel: self,
                    apiSettings: promptManager?.apiSettingsViewModel,
                    input: providerInputRuntime
                ),
                diagnostics: catalogDiagnosticsSink
            )
            runtime.codexCoordinator = codexCoordinator
            runtime.activeMCPToolProbe = { [tools = runtimeHost.route.toolExecutionRuntime] runID in
                tools.hasActiveToolExecutions(runID: runID)
            }
            runtimeSessionStore.worktrees.terminalContinuationLauncher = { [weak self] command, message, options, outcome in
                guard let self, command.isCurrent, command.writer.scope === runtimeSessionStore else {
                    outcome.recordStartFailure(message: "The legacy execution host is unavailable.")
                    return
                }
                let session = command.writer.session
                if let starter = test_selfWorktreeRelocationContinuationStarter {
                    await starter(session, message)
                    outcome.recordAccepted()
                    return
                }
                _ = await startAgentRun(
                    tabID: session.tabID, initialMessage: message,
                    directStartOptions: options,
                    startOutcome: outcome
                )
            }
            runtime.perfRecorder = perfRecorder
        }
    #endif

    var interactionRuntime: AgentSessionInteractionRuntime {
        let runtime = runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore)
        runtime.observer = codexCoordinator
        runtime.installClaudeCancellationCommands(claudeCoordinator)
        _ = persistenceRuntime
        return runtime
    }

    var usageRuntime: AgentSessionUsageRuntime {
        runtimeSessionStore.usage
    }

    var presentationRuntime: AgentSessionPresentationRuntime {
        runtimeSessionStore.presentation
    }

    var streamRuntime: AgentSessionStreamRuntime {
        runtimeSessionStore.stream
    }

    var mcpRuntime: AgentSessionMCPRuntime {
        let runtime = runtimeSessionStore.mcp
        if runtimeHost.workspaceActivation != nil { return runtime }
        if let mcpServer { runtime.installRunRoute(id: windowID, bindings: mcpServer.runRouteBindings) }
        if runtime.workspaceHasProvisionalClaim == nil {
            runtime.workspaceHasProvisionalClaim = { [weak self] workspaceID, sessionID in
                self?.workspaceManager?.hasActiveProvisionalAgentSession(workspaceID: workspaceID, sessionID: sessionID) == true
            }
        }
        if runtime.metadata == nil {
            runtime.metadata = .init(
                sessionName: { [weak self] session, sessionID in
                    guard let self else { return nil }
                    return workspaceManager?.composeTabName(with: session.tabID)
                        ?? ownerValidatedSessionIndex[sessionID]?.name
                },
                parentIsWorktreeBound: { [weak self] sessionID in
                    self?.worktreeBindingState(forAgentSessionID: sessionID).bindings.map { !$0.isEmpty }
                }
            )
            runtime.codexCoordinator = codexCoordinator
            runtime.claudeCoordinator = claudeCoordinator
        }
        return runtime
    }

    /// Composition installs concrete execution services independently of the optional UI attachment.
    func configureCodexRuntime(_ coordinator: CodexAgentModeCoordinator) {
        runtimeHost.installCodexRuntime(
            coordinator, routeID: windowID, approvalStore: applyEditsApprovalStore,
            links: linkExecutionRuntime, mcpServerEnabler: mcpServerEnabler,
            modelRouterSettingsStore: modelRouterSettingsStore
        )
    }

    func makeRunService(
        mcpServerEnabler: MCPServerEnabler? = nil,
        connectionPolicyInstaller: ConnectionPolicyInstaller? = nil,
        expectedPIDPolicyArmer: ((MCPBootstrapLeaseSpec) async -> Bool)? = nil
    ) -> AgentModeRunService {
        let publication = mcpRuntime
        let dependencies = AgentModeRunService.Dependencies(
            windowID: runtimeHost.routeID,
            connectionPolicyInstaller: connectionPolicyInstaller ?? self.connectionPolicyInstaller,
            expectedPIDPolicyArmer: expectedPIDPolicyArmer ?? { spec in
                guard spec.requiresExpectedAgentPID, let clientName = spec.clientName else {
                    return !spec.requiresExpectedAgentPID
                }
                return await ServerNetworkManager.shared.requireExpectedAgentPIDForPendingPolicy(
                    for: clientName,
                    runID: spec.runID,
                    windowID: spec.windowID
                )
            },
            mcpServerEnabler: mcpServerEnabler ?? self.mcpServerEnabler,
            codexCoordinator: codexCoordinator,
            claudeCoordinator: claudeCoordinator,
            shouldManageCodexTooling: shouldManageCodexTooling,
            providerRuntimePermissionResolver: { [providerBindingService] agent, profile in
                providerBindingService.runtimePermission(for: agent, profile: profile)
            },
            bindPendingOracleReviewContext: { tabID, runID in
                publication.mcpBindPendingAgentRunOracleReviewContext(tabID: tabID, runID: runID)
            },
            cancelMCPToolsForRun: { [mcpRunToolCanceller] runID, reason in
                _ = mcpRunToolCanceller(runID, reason)
            },
            awaitNoActiveMCPTools: { [weak self, tools = runtimeHost.route.toolExecutionRuntime] runID in
                #if DEBUG
                    if let hook = self?.test_beforeACPToolIdleWait {
                        try await hook()
                        return
                    }
                #endif
                try await tools.awaitNoActiveToolExecutions(runID: runID)
            },
            activeAgentRunWaitQuery: { [tools = runtimeHost.route.toolExecutionRuntime] runID in
                tools.hasActiveChildAgentRunWaits(runID: runID)
            },
            childAgentRunWaitDrainTimeoutSeconds: AgentSessionRuntimeHost.childAgentRunWaitDrainTimeoutSeconds
        )
        _ = persistenceRuntime
        _ = attachmentRuntime
        _ = draftRuntime
        _ = interactionRuntime
        return runtimeHost.makeExecution(
            dependencies: dependencies,
            inputEnvironmentForSession: { [source = runtimeInputEnvironmentSource] _ in source() },
            sessionTitle: { [weak manager = workspaceManager] session in
                AgentSessionRestoreSupport.normalizedSessionTitle(manager?.composeTabName(with: session.tabID))
            },
            prepareLaunch: { [weak self] in self?.makeFollowUpLaunch() },
            perfRecorder: perfRecorder
        )
    }

    func startFollowUpRun(for session: TabSession, instruction: TabSession.PendingInstruction) async {
        await runtimeSessionStore.continuation.startFollowUp(
            session: session, instruction: instruction, launch: makeFollowUpLaunch()
        )
    }

    /// Capture this request's existing authorities before scheduling its producer. The closure
    /// calls the concrete startup runtime, never back into a VM implementation of startup.
    /// Canonical host composition must replace these legacy workspace inputs at host cutover.
    private func makeFollowUpLaunch() -> AgentSessionRunContinuationRuntime.Launch {
        let environment = makeRunStartEnvironment()
        let startup = runtimeSessionStore.startup
        let coordinator = claudeCoordinator
        let links = linkExecutionRuntime
        return .init { session, instruction, outcome in
            _ = await startup.start(
                session: session, initialMessage: instruction.providerText,
                attachments: instruction.followUpAttachments, taggedFileAttachments: instruction.followUpTags,
                directStartOptions: instruction.followUpOptions,
                startOutcome: outcome, claudeCoordinator: coordinator, links: links, environment: environment
            )
        }
    }

    func toggleComputerUse(tabID: UUID, expectedSessionIdentity: ObjectIdentifier) async {
        guard let session = sessions[tabID], ObjectIdentifier(session) == expectedSessionIdentity,
              currentTabID == tabID, computerUseComposerProps(session: session).isVisible else { return }
        if session.isCodexComputerUseArmed {
            await codexCoordinator.revokeCodexComputerUse(session: session, reason: "user-off")
        } else if let message = await armComputerUseForLocalUser(session: session), !message.isEmpty {
            guard sessions[tabID] === session else { return }
            session.appendItem(.error(message, sequenceIndex: session.nextSequenceIndex))
        }
        requestUIRefresh(tabID: tabID, urgent: true)
    }

    /// No activation is published until consent and asynchronous eligibility both succeed.
    func armComputerUseForLocalUser(
        session: TabSession,
        inputIsCurrent: @MainActor () -> Bool = { true },
        confirmOptIn: (() async -> Bool)? = nil
    ) async -> String? {
        guard inputIsCurrent(), sessions[session.tabID] === session, currentTabID == session.tabID,
              computerUseComposerProps(session: session).isVisible else { return CodexComputerUseWorkflow.ineligibleMessage }
        if session.isCodexComputerUseArmed {
            return nil
        }
        guard session.codexComputerUseArmingRequestID == nil, !session.runState.isActive else {
            return "Wait for the current Codex operation to finish before enabling Computer Use."
        }
        let host = runtimeHost
        let presentation = host.scope.presentation
        guard let attachment = runPresentationAttachments[ObjectIdentifier(session)],
              presentation.admissionAttachment(for: session) == attachment else { return CodexComputerUseWorkflow.ineligibleMessage }
        let requestID = UUID()
        let binding = session.persistentSessionBindingIdentity
        let generation = session.bindingTransitionGeneration
        let bindingToken = session.currentRestorationBindingToken
        let focusGeneration = sessionActivationGeneration
        session.codexComputerUseArmingRequestID = requestID
        requestUIRefresh(tabID: session.tabID, urgent: true)
        defer {
            if session.codexComputerUseArmingRequestID == requestID {
                session.codexComputerUseArmingRequestID = nil
            }
            requestUIRefresh(tabID: session.tabID, urgent: true)
        }
        func originIsCurrent() -> Bool {
            inputIsCurrent() && presentation.admissionAttachment(for: session) == attachment
                && !Task.isCancelled && runtimeHost === host && !host.scope.isRetiring
                && (host.workspaceActivation == nil || !isAwaitingWorkspaceAdoption)
                && sessions[session.tabID] === session && currentTabID == session.tabID
                && sessionActivationGeneration == focusGeneration && session.codexComputerUseArmingRequestID == requestID
                && computerUseComposerProps(session: session).isVisible
        }
        func stillCurrent() -> Bool {
            originIsCurrent() && session.persistentSessionBindingIdentity == binding && session.bindingTransitionGeneration == generation
        }
        let coordinator = host.codexCoordinator
        let runtimeMessage = await coordinator.computerUseRuntimeRequirementMessage()
        guard stillCurrent() else { return CodexComputerUseWorkflow.ineligibleMessage }
        if let runtimeMessage { return runtimeMessage }
        if !CodexComputerUseWorkflow.isEnabled {
            let accepted: Bool = if let confirmOptIn {
                await confirmOptIn()
            } else {
                await presentComputerUseOptIn()
            }
            guard accepted else { return "" }
            guard stillCurrent() else { return CodexComputerUseWorkflow.ineligibleMessage }
            GlobalSettingsStore.shared.setCodexComputerUseEnabled(true)
        }
        guard stillCurrent() else { return CodexComputerUseWorkflow.ineligibleMessage }
        let hydrated = await ensureSessionReady(tabID: session.tabID)
        guard hydrated === session, stillCurrent() else { return CodexComputerUseWorkflow.ineligibleMessage }
        if let message = session.operationAdmissionFailureMessage {
            return message
        }
        var creation: AgentSessionCreationHandle?
        guard ensureSessionBoundToTab(session, onCreated: { creation = $0 }) != nil else {
            return CodexComputerUseWorkflow.ineligibleMessage
        }
        // The request may adopt the binding it just created, never a replacement presenter.
        let armedBindingToken = creation?.bindingToken ?? bindingToken
        if let creation, await !commitConfiguredSessionCreation(handle: creation) {
            return "This session could not be saved before enabling Computer Use. Retry Saving first."
        }
        func canCommitActivation() -> Bool {
            originIsCurrent() && session.currentRestorationBindingToken == armedBindingToken && session.operationAdmissionFailureMessage == nil
        }
        guard canCommitActivation() else { return CodexComputerUseWorkflow.ineligibleMessage }
        do {
            try await coordinator.armCodexComputerUse(session: session, requestID: requestID, requestIsCurrent: canCommitActivation)
            return nil
        } catch { return error.localizedDescription }
    }

    private func presentComputerUseOptIn() async -> Bool {
        guard let window = WindowStatesManager.shared.window(withID: windowID)?.nsWindow,
              window.attachedSheet == nil else { return false }
        let alert = NSAlert()
        alert.messageText = "Turn on Computer Use?"
        alert.informativeText = "Codex can control apps on your Mac in this chat when you ask. macOS may ask you to allow RepoPrompt CE to use Apple Events."
        alert.addButton(withTitle: "Turn On")
        alert.addButton(withTitle: "Cancel")
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
        }
    }

    func observeCodexComputerUseSetting() {
        // The subscription is owned by this presenter. Passing self as the publisher's
        // object filter would retain it even after its presentation lease is released.
        NotificationCenter.default.publisher(for: .agentSessionLinkOverseerProjectionDidChange)
            .sink { [weak self] notification in
                guard let self, notification.object as? AgentModeViewModel === self else { return }
                syncComposerUIState()
            }
            .store(in: &cancellables)
        // This notification is emitted synchronously by the MainActor settings setters. Take
        // admission holds now, so a rapid off/on cannot re-arm while teardown is suspended.
        NotificationCenter.default.publisher(for: .codexComputerUseDidChange)
            .sink { [weak self] _ in
                guard let self, !CodexComputerUseWorkflow.isEnabled else { return }
                for session in sessions.values where session.isCodexComputerUseArmed || session.codexComputerUseArmingRequestID != nil
                    || session.codexControllerFeatureState?.computerUseEnabled == true
                {
                    session.codexController?.revokeComputerUseAutoApproval()
                    session.codexComputerUseArmingRequestID = nil
                    let releaseAdmission = session.holdCodexComputerUseAdmission()
                    Task { @MainActor [weak self] in
                        defer {
                            releaseAdmission()
                            self?.requestUIRefresh(tabID: session.tabID, urgent: true)
                        }
                        await self?.codexCoordinator.revokeCodexComputerUse(session: session, reason: "setting-off")
                    }
                }
            }
            .store(in: &cancellables)
    }

    func setupObservers() {
        if let secureStore = providerBindingService.preferences.securePermissions {
            NotificationCenter.default.publisher(for: .agentPermissionPresentationDidChange, object: secureStore)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, let session = activeSession else { return }
                    let controlsChanged = updatePermissionBindingState(from: session, syncUI: false)
                    let guidanceChanged = refreshAutoEditPermissionGuidanceForActiveSession(syncUI: false)
                    if controlsChanged {
                        syncComposerUIState(tabID: session.tabID)
                    }
                    if controlsChanged || guidanceChanged {
                        ui.statusPills.update(makeStatusPillsSnapshot())
                    }
                }
                .store(in: &cancellables)
            NotificationCenter.default.publisher(for: .agentPermissionSecureStoreDidChange, object: secureStore)
                .filter { notification in
                    notification.userInfo?[AgentPermissionSecureStoreNotificationKey.domain] as? String == AgentPermissionSecureDomain.antigravity.rawValue
                }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.providerPreferenceDidChange(.antigravity, bumpProviderBindingRevision: false)
                }
                .store(in: &cancellables)
        }
        let registry = oracleBackgroundRegistry
        let token = registry.addAvailabilityObserver { [weak self] owner in
            Task { @MainActor [weak self] in
                guard let self, !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
                      owner.binding.tabID == currentTabID, sessions[owner.binding.tabID]?.oracleBackgroundOwner == owner else { return }
                syncComposerUIState(tabID: owner.binding.tabID)
            }
        }
        AnyCancellable { registry.removeAvailabilityObserver(token) }.store(in: &cancellables)
        guard let promptManager else { return }
        installPromptManagerCascadeResolvers(promptManager)
        installAgentSessionLifecycleProjectionAuthority()

        // Observe post-storage tab changes. This notification does not replay the current value;
        // setAgentModeActive(true) remains the explicit activation bootstrap.
        NotificationCenter.default.publisher(for: .activeComposeTabChanged)
            .sink { [weak self] notification in
                guard let self,
                      let notificationWindowID = notification.userInfo?["windowID"] as? Int,
                      notificationWindowID == windowID
                else {
                    return
                }
                onTabChanged(notification.userInfo?["tabID"] as? UUID)
            }
            .store(in: &cancellables)

        // Required persistence is the only vetoable removal phase.
        listeners.addToken(
            promptManager.setComposeTabsRemovalPreflight(prepareExactStash: { [weak self] bindings, workspaceID in
                self?.prepareExactStashRuntimeCleanup(bindings: bindings, workspaceID: workspaceID) ?? { [] }
            }) { [weak self] tabIDs, reason, workspaceID in
                guard let self else { return .proceed }
                return await preflightComposeTabsRemoval(tabIDs, reason: reason, workspaceID: workspaceID)
            }
        ) { [weak promptManager] token in
            promptManager?.removeComposeTabsRemovalPreflight(token)
        }
        listeners.addToken(
            promptManager.addComposeTabsDidRemoveListener { [weak self] tabIDs, reason, workspaceID in
                guard let self else { return [] }
                return await handleComposeTabsDidRemove(tabIDs, reason: reason, workspaceID: workspaceID)
            }
        ) { [weak promptManager] token in
            promptManager?.removeComposeTabsDidRemoveListener(token)
        }

        // Early pane invalidation (§4.5): record each emitted active workspace ID (delivered in willSet)
        // and resynchronize; never installs an owner or starts a load.
        workspaceManager?.$activeWorkspaceID
            .sink { [weak self] emittedWorkspaceID in
                guard let self else { return }
                emittedActiveWorkspace = .init(
                    workspaceID: emittedWorkspaceID,
                    duringSwitch: workspaceManager?.isSwitchingWorkspace == true,
                    switchOperationID: workspaceManager?.activeWorkspaceSwitch?.operationID
                )
                if !isActiveUISyncSuppressed {
                    syncTranscriptUIState()
                    if isAgentModeActive || isAwaitingWorkspaceAdoption || refusedWorkspaceActivationOwner != nil || workspaceSwitchInFlight {
                        syncComposerUIState()
                    }
                }
            }
            .store(in: &cancellables)
        // Switch start/finish re-evaluates awaiting targets (emitted value; the flag is not re-read).
        workspaceManager?.$activeWorkspaceSwitch
            .sink { [weak self] activity in
                guard let self else { return }
                activeSwitchOperationID = activity?.operationID
                if !isActiveUISyncSuppressed {
                    syncTranscriptUIState()
                    if isAgentModeActive || isAwaitingWorkspaceAdoption || refusedWorkspaceActivationOwner != nil || workspaceSwitchInFlight {
                        syncComposerUIState()
                    }
                }
                if activity == nil {
                    // Re-evaluate again after the manager finishes the switch operation (§3/§4.5).
                    Task { @MainActor [weak self] in
                        guard let self, !isActiveUISyncSuppressed else { return }
                        syncTranscriptUIState()
                        if isAgentModeActive || isAwaitingWorkspaceAdoption || refusedWorkspaceActivationOwner != nil || workspaceSwitchInFlight {
                            syncComposerUIState()
                        }
                    }
                }
            }
            .store(in: &cancellables)

        // Observe workspace changes
        listeners.addToken(
            workspaceManager?.addWorkspaceDidSwitchListener(label: "agentMode") { [weak self] workspace in
                guard let self else { return }
                let owner = sessionIndexStore.receiveWorkspaceSwitchNotification(workspace)
                queuedWorkspaceSwitchOwner = owner
                beginDestructiveWorkspaceAdoption(owner)
                logAgentSessionDiscoveryAdoption(owner: owner, workspace: workspace, stage: 0)
                Task { @MainActor in
                    #if DEBUG
                        defer { self.test_afterWorkspaceSwitchAdoptionCompleted?(owner) }
                    #endif
                    await Self.performingWorkspaceAdoptionFor.withValue(ObjectIdentifier(self)) {
                        #if DEBUG
                            await self.test_beforeWorkspaceSwitchAdoption?(owner)
                        #endif
                        await self.performWorkspaceAdoption(workspace, owner: owner)
                    }
                }
                #if DEBUG
                    test_afterWorkspaceSwitchAdoptionQueued?(owner)
                #endif
            }
        ) { [weak workspaceManager] token in
            workspaceManager?.removeWorkspaceDidSwitchListener(token)
        }

        // Save before workspace saves
        listeners.addToken(
            workspaceManager?.addBeforeSaveListener { [weak self] _ in
                guard let self else { return }
                persistCurrentSession()
            }
        ) { [weak workspaceManager] token in
            workspaceManager?.removeBeforeSaveListener(token)
        }

        if let apiSettingsViewModel = promptManager.apiSettingsViewModel {
            // Level-triggered: the current availability is replayed on subscription and
            // later changes arrive deduplicated by value.
            apiSettingsViewModel.$agentAvailability
                .combineLatest(apiSettingsViewModel.$isCLIAvailabilityInitialized)
                .filter(\.1)
                .map(\.0)
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.handleAgentProviderAvailabilityChanged()
                }
                .store(in: &cancellables)
            Publishers.CombineLatest(
                apiSettingsViewModel.$contextBuilderVerifiedCLIProviders,
                apiSettingsViewModel.$isContextBuilderProviderValidationComplete
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleModelRouterAvailabilityChanged()
            }
            .store(in: &cancellables)
        }

        // Observe workspace file-system deltas and invalidate the skill catalog
        // when changes touch skill directories (.agents/skills/ or .claude/skills/).
        // Mark dirty immediately (so any concurrent `refreshIfNeeded` will rescan),
        // then debounce the eager pre-fetch to coalesce bursts (e.g. multi-file installs).
        skillCatalogDeltaObservationTask?.cancel()
        let workspaceFileContextStore = promptManager.workspaceFileContextStore
        skillCatalogDeltaObservationTask = Task { @MainActor [weak self] in
            let stream = await workspaceFileContextStore.fileSystemDeltaEvents()
            for await event in stream {
                guard let self, containsSkillPathDelta(event) else { continue }
                skillCatalog.markDirty(reason: "fs_delta")
                skillCatalogRefreshDebounceTask?.cancel()
                skillCatalogRefreshDebounceTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: 300_000_000)
                        self?.scheduleSkillCatalogRefresh()
                    } catch {
                        // Cancellation is expected while coalescing bursts of file-system deltas.
                    }
                }
            }
        }

        listeners.addToken(
            workflowStore.addCustomWorkflowsDidChangeListener { [weak self] in
                self?.revalidateSelectedCustomWorkflows()
            }
        ) { [weak workflowStore] token in
            workflowStore?.removeCustomWorkflowsDidChangeListener(token)
        }
        revalidateSelectedCustomWorkflows()
    }

    func installAgentSessionLifecycleProjectionAuthority() {
        workspaceManager?.setAgentSessionProjectionReconciler { [weak self] projected, current, repairBaselines in
            guard let self else {
                return AgentSessionLifecycleAuthority.ProjectionOutcome(
                    workspaces: projected,
                    protectedWorkspaceIDs: [],
                    protectedClaimCount: 0,
                    newlyRequiredRepairWorkspaceIDs: []
                )
            }
            var hostCommitOwners: [AgentSessionHostWorkspaceActivation] = []
            let outcome = sessionLifecycleAuthority.reconcileProjection(
                projectedWorkspaces: projected,
                currentWorkspaces: current,
                claims: agentSessionLifecycleProtectionClaims(in: current, hostCommitOwners: &hostCommitOwners),
                repairBaselines: repairBaselines
            )
            for owner in hostCommitOwners {
                owner.settleHostContextCommits(outcome.adoptedHostContextCommitIDs)
            }
            return outcome
        }
        workspaceManager?.setLocalForegroundDraftComposeTabPredicate { [weak self] workspaceID, tabID in
            guard let self, !isAwaitingWorkspaceAdoption,
                  let tab = workspaceManager?.modelRoutingTab(workspaceID: workspaceID, tabID: tabID),
                  tab.activeAgentSessionID == nil
            else { return false }
            guard let session = sessions[tabID] else {
                // Reopening does not hydrate every tab. A stored pin still protects
                // its own draft without creating a runtime writer for it.
                return tab.isForegroundAgentDraft && tab.isPinned
            }
            guard session.isUnsentForegroundComposer else { return false }
            return tabID == currentTabID
                || tab.isPinned
                || !draftRuntime.text(for: tabID).isEmpty
                || !session.pendingFileAttachments.isEmpty
                || !session.pendingTaggedFileAttachments.isEmpty
                || session.isComposerSubmissionInFlight
                || session.isComposerStartPending
                || session.qualifiedRestorationReadiness.isCreating
        }
    }

    private func agentSessionLifecycleProtectionClaims(
        in workspaces: [WorkspaceModel],
        hostCommitOwners: inout [AgentSessionHostWorkspaceActivation]
    ) -> [AgentSessionLifecycleAuthority.ProtectionClaim] {
        let ownedWorkspaceID = workspaceManager?.activeWorkspaceID
        var owners: [AgentSessionHostWorkspaceActivation] = []
        defer { hostCommitOwners = owners }
        return workspaces.flatMap { workspace in
            workspace.composeTabs.compactMap { tab in
                let sessionID = tab.activeAgentSessionID
                if let sessionID, runtimeSessionStore.hasLaneArchiveClaim(
                    .init(workspaceID: workspace.id, tabID: tab.id, sessionID: sessionID)
                ) { return nil }
                if let sessionID, workspaceManager?.hasActiveProvisionalAgentSession(workspaceID: workspace.id, sessionID: sessionID) == true {
                    // A projection observed during first-save cannot repair an unpublished row
                    // after the initiating admission rolls it back.
                    return nil
                }
                if sessionID == nil,
                   workspace.id == ownedWorkspaceID,
                   tab.isForegroundAgentDraft || sessions[tab.id]?.isUnsentForegroundComposer == true
                {
                    // Unsent foreground drafts (including pinned drafts and drafts entering
                    // first-send `.creating`) are preserved by unpublished-tab reconciliation
                    // when absent from canonical, without emitting a nil-sessionID claim that
                    // could overwrite a newly bound canonical `activeAgentSessionID`.
                    return nil
                }
                let liveSession: AgentTabSession?
                var hostContextWrites: AgentSessionLifecycleAuthority.HostContextWrites?
                var presentedHostPrompt: String?
                if let sessionID, runtimeHost.workspaceActivation == nil, let local = sessions[tab.id],
                   local.activeAgentSessionID == sessionID, !local.qualifiedRestorationReadiness.isCreating
                {
                    liveSession = local
                } else if let sessionID, !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
                          !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID),
                          case let .unique(writer) = runtimeSessionStore.resolveWriter(sessionID: sessionID, expectedWorkspaceID: workspace.id),
                          writer.session.tabID == tab.id, !writer.scope.isRetiring,
                          !writer.session.qualifiedRestorationReadiness.isCreating,
                          let activation = writer.scope.executableHost?.workspaceActivation,
                          activation.isCurrent, activation.savedCarrierSessionID == nil
                {
                    // Writer discovery is global; stale carrier repair is not. Even a pin in
                    // this window's selected workspace cannot override the actual presenter.
                    guard activation.lifecycleProjectionOwner === sessionIndexStore else { return nil }
                    liveSession = writer.session
                    hostContextWrites = activation.hostContextWrites(for: tab.id)
                    if hostContextWrites != nil {
                        if !owners.contains(where: { $0 === activation }) { owners.append(activation) }
                        if let workspaceManager, !workspaceManager.isSwitchingWorkspace,
                           ownedWorkspaceID == workspace.id,
                           let selected = workspaceManager.promptViewModel.presentedComposeTabSelection,
                           selected.workspaceID == workspace.id, selected.tabID == tab.id,
                           !workspaceManager.isSnapshotCommitSuspended(forTabID: tab.id)
                        {
                            presentedHostPrompt = workspaceManager.promptViewModel.promptText
                        }
                    }
                } else {
                    liveSession = nil
                }
                let isLive = liveSession != nil
                // Every window mirrors the catalog, but a cold pin in an inactive workspace
                // is not this window's local intent. Protecting that cached row would undo an
                // authorized unpin or archive from the window that actually owns its presentation.
                guard isLive || (workspace.id == ownedWorkspaceID && tab.isPinned) else { return nil }
                return AgentSessionLifecycleAuthority.ProtectionClaim(
                    identity: AgentSessionLifecycleAuthority.Identity(
                        workspaceID: workspace.id,
                        tabID: tab.id,
                        sessionID: sessionID,
                        persistentBindingGeneration: liveSession?.persistentSessionBindingIdentity?.generation,
                        bindingTransitionGeneration: liveSession?.bindingTransitionGeneration ?? 0
                    ),
                    tab: tab,
                    isLive: isLive,
                    isActive: workspace.activeComposeTabID == tab.id,
                    isPinned: tab.isPinned,
                    hasActiveRun: liveSession?.runState.isActive == true,
                    hostContextWrites: hostContextWrites, presentedHostPrompt: presentedHostPrompt
                )
            }
        }
    }

    /// Narrow lifecycle-identity adapter.
    ///
    /// Cross-window oversight must derive its endpoint DTOs from exactly this identity rather than
    /// from a raw `(tabID, sessionID)` pair, so it is internal instead of private. It intentionally
    /// stays read-only: it produces an identity and never mutates or retargets anything.
    func agentSessionLifecycleIdentity(
        tabID: UUID,
        expectedSessionID: UUID
    ) -> AgentSessionLifecycleAuthority.Identity? {
        guard let session = sessions[tabID],
              session.activeAgentSessionID == expectedSessionID,
              let workspaceID = workspaceManager?.agentSessionLifecycleWorkspaceID(
                  tabID: tabID, sessionID: expectedSessionID
              )
        else { return nil }
        return AgentSessionLifecycleAuthority.Identity(
            workspaceID: workspaceID,
            tabID: tabID,
            sessionID: expectedSessionID,
            persistentBindingGeneration: session.persistentSessionBindingIdentity?.generation,
            bindingTransitionGeneration: session.bindingTransitionGeneration
        )
    }

    private func agentSessionLifecycleClaim(
        tabID: UUID,
        expectedSessionID: UUID
    ) -> AgentSessionLifecycleAuthority.ProtectionClaim? {
        guard let identity = agentSessionLifecycleIdentity(
            tabID: tabID,
            expectedSessionID: expectedSessionID
        ),
            let workspace = workspaceManager?.workspace(withID: identity.workspaceID),
            let tab = workspace.composeTabs.first(where: { $0.id == tabID }),
            let session = sessions[tabID]
        else { return nil }
        return AgentSessionLifecycleAuthority.ProtectionClaim(
            identity: identity,
            tab: tab,
            isLive: true,
            isActive: workspace.activeComposeTabID == tabID,
            isPinned: tab.isPinned,
            hasActiveRun: session.runState.isActive
        )
    }

    func resolveAgentSessionLifecycleMutationTarget(
        tabID: UUID,
        expectedSessionID: UUID?,
        intent: AgentSessionLifecycleAuthority.Intent
    ) throws -> AgentSessionLifecycleAuthority.MutationTarget {
        guard let expectedSessionID else {
            guard workspaceManager?.composeTab(with: tabID) != nil else {
                throw MCPError.invalidParams("The Agent session target no longer exists; bind the current context again.")
            }
            if let sessionID = sessions[tabID]?.activeAgentSessionID,
               let identity = agentSessionLifecycleIdentity(
                   tabID: tabID,
                   expectedSessionID: sessionID
               )
            {
                return .init(tabID: tabID, identity: identity)
            }
            return .init(tabID: tabID, identity: nil, unboundWorkspaceID: workspaceManager?.activeWorkspaceID)
        }

        guard let current = agentSessionLifecycleClaim(
            tabID: tabID,
            expectedSessionID: expectedSessionID
        ) else {
            sessionLifecycleAuthority.record(.init(
                caller: .agentSessionControl,
                intent: intent,
                phase: .mutationValidation,
                decision: .rejected,
                identity: nil,
                previousSessionID: expectedSessionID,
                currentSessionID: sessions[tabID]?.activeAgentSessionID,
                isPinned: workspaceManager?.composeTab(with: tabID)?.isPinned ?? false,
                isLive: sessions[tabID] != nil,
                isActive: workspaceManager?.activeWorkspace?.activeComposeTabID == tabID,
                isProtected: false,
                workspaceSaveResult: "not_applicable",
                reason: AgentSessionLifecycleAuthority.RejectionReason.sessionIdentityChanged.rawValue
            ))
            throw MCPError.invalidParams(
                "The Agent session binding changed before this operation completed; bind the current context again."
            )
        }
        return .init(tabID: tabID, identity: current.identity)
    }

    @discardableResult
    func requireCurrentAgentSessionLifecycleTarget(
        _ target: AgentSessionLifecycleAuthority.MutationTarget,
        intent: AgentSessionLifecycleAuthority.Intent
    ) throws -> TabSession? {
        guard let expected = target.identity else {
            guard workspaceManager?.composeTab(with: target.tabID) != nil else {
                throw MCPError.invalidParams("The Agent session target no longer exists; bind the current context again.")
            }
            return sessions[target.tabID]
        }
        guard let expectedSessionID = expected.sessionID else {
            throw MCPError.invalidParams(
                "The Agent session target has no session identity; no mutation was applied."
            )
        }
        let current = agentSessionLifecycleClaim(
            tabID: expected.tabID,
            expectedSessionID: expectedSessionID
        )
        switch sessionLifecycleAuthority.validateMutationTarget(expected: expected, current: current) {
        case .success:
            return sessions[target.tabID]
        case let .failure(reason):
            sessionLifecycleAuthority.record(.init(
                caller: .agentSessionControl,
                intent: intent,
                phase: .mutationValidation,
                decision: .rejected,
                identity: expected,
                previousSessionID: expected.sessionID,
                currentSessionID: sessions[target.tabID]?.activeAgentSessionID,
                isPinned: current?.isPinned ?? false,
                isLive: current?.isLive ?? false,
                isActive: current?.isActive ?? false,
                isProtected: current?.isProtected ?? false,
                workspaceSaveResult: "not_applicable",
                reason: reason.rawValue
            ))
            throw MCPError.invalidParams(
                "The Agent session identity changed before this operation completed; no mutation was applied."
            )
        }
    }

    func recordAgentSessionProviderLifecycle(
        target: MCPSessionTarget,
        phase: AgentSessionLifecycleAuthority.Phase,
        decision: AgentSessionLifecycleAuthority.Decision,
        reason: String
    ) {
        let claim = target.lifecycleIdentity.flatMap { identity in
            identity.sessionID.flatMap { sessionID in
                agentSessionLifecycleClaim(tabID: identity.tabID, expectedSessionID: sessionID)
            }
        }
        sessionLifecycleAuthority.record(.init(
            caller: .providerLifecycle,
            intent: .providerStart,
            phase: phase,
            decision: decision,
            identity: target.lifecycleIdentity,
            previousSessionID: target.sessionID,
            currentSessionID: sessions[target.tabID]?.activeAgentSessionID,
            isPinned: claim?.isPinned ?? false,
            isLive: claim?.isLive ?? false,
            isActive: claim?.isActive ?? false,
            isProtected: claim?.isProtected ?? false,
            workspaceSaveResult: target.lifecycleIdentity == nil ? "not_admitted" : "binding_persisted",
            reason: reason
        ))
    }

    /// Final lifecycle-admission fence used immediately before provider dispatch.
    /// Worktree preparation and other async setup may complete after the target was
    /// first resolved, so the immutable binding identity must still be current.
    func requireCurrentAgentSessionLifecycleAdmission(
        _ target: MCPSessionTarget
    ) throws {
        guard let sessionID = target.sessionID,
              let identity = target.lifecycleIdentity,
              identity.sessionID == Optional(sessionID)
        else {
            sessionLifecycleAuthority.record(.init(
                caller: .providerLifecycle,
                intent: .providerStart,
                phase: .beforeProviderStart,
                decision: .rejected,
                identity: target.lifecycleIdentity,
                previousSessionID: target.sessionID,
                currentSessionID: sessions[target.tabID]?.activeAgentSessionID,
                isPinned: workspaceManager?.composeTab(with: target.tabID)?.isPinned ?? false,
                isLive: sessions[target.tabID] != nil,
                isActive: workspaceManager?.activeWorkspace?.activeComposeTabID == target.tabID,
                isProtected: false,
                workspaceSaveResult: "not_admitted",
                reason: AgentSessionLifecycleAuthority.RejectionReason.sessionMissing.rawValue
            ))
            throw MCPError.invalidParams(
                "The Agent session did not retain a durable lifecycle identity. No provider was started."
            )
        }
        _ = try requireCurrentAgentSessionLifecycleTarget(
            .init(tabID: target.tabID, identity: identity),
            intent: .providerStart
        )
        if let recoveryClaim = target.recoveryClaim {
            if recoveryClaim.state == .accepted, let handle = target.creationHandle,
               freshSessionCreationIsCurrent(handle),
               handle.session.qualifiedRestorationReadiness == .authoritative(handle.bindingToken, .freshBindingDurablyCreated)
            {
                try requireSettledClaimlessMCPSessionTarget(target, discardAuthorityID: nil)
                return
            }
            guard outstandingProvisionalMCPSessionTargetMatches(target),
                  recoveryClaim.state == .provisional,
                  mcpSessionTargetDiscardAuthorityIsCurrent(target),
                  pendingMCPSessionTargetDiscards[recoveryClaim.identity.recoveryID] == nil,
                  retiringMCPSessionTargetDiscardSessionIDByRecoveryID[
                      recoveryClaim.identity.recoveryID
                  ] == nil
            else {
                throw MCPError.invalidParams(
                    "The Agent session recovery claim changed before provider dispatch."
                )
            }
        } else {
            try requireSettledClaimlessMCPSessionTarget(target, discardAuthorityID: nil)
        }
    }

    func installPromptManagerCascadeResolvers(_ promptManager: PromptViewModel) {
        promptManager.composeTabCascadeResolver = { [weak self] tabIDs, reason in
            guard let self else { return .init() }
            return await MainActor.run {
                self.sessionTreeCascadePlan(composeTabIDs: tabIDs, includingStashed: reason == .close)
            }
        }
        promptManager.stashedTabCascadeResolver = { [weak self] stashedTabIDs in
            guard let self else { return .init() }
            return await MainActor.run {
                self.sessionTreeCascadePlan(stashedTabIDs: stashedTabIDs)
            }
        }
        promptManager.agentSessionCascadeSnapshotResolver = makeAgentSessionCascadeSnapshotResolver()
    }

    private func makeAgentSessionCascadeSnapshotResolver() -> PromptViewModel.AgentSessionCascadeSnapshotResolver {
        { [weak self] composeTabIDs, archivedTargets, reason in
            guard let self else { return .init() }
            var plan = sessionTreeCascadePlan(composeTabIDs: composeTabIDs, includingStashed: reason == .close)
            let archivedPlan = sessionTreeCascadePlan(
                stashedTabIDs: Set(archivedTargets.map(\.stashedTabID))
            )
            plan.composeTabIDs.formUnion(archivedPlan.composeTabIDs)
            plan.archivedTargets.formUnion(archivedPlan.archivedTargets)
            return plan
        }
    }

    func isComposeTabProtectedFromSidebarArchiveSuggestion(_ tabID: UUID) -> Bool {
        guard let session = sessions[tabID] else { return true }
        if session.localConversationOrigin == .foregroundDraft {
            return true
        }
        if session.runState.isActive {
            return true
        }
        if tabsWithActiveAgentRun.contains(tabID) {
            return true
        }
        if session.mcpControlContext != nil {
            return true
        }
        if session.hasPendingQuestionUI {
            return true
        }
        if session.pendingApproval != nil {
            return true
        }
        if session.hasPendingCodexHookReviewWait {
            return true
        }
        if session.pendingPermissionsRequest != nil {
            return true
        }
        if session.pendingMCPElicitationRequest != nil {
            return true
        }
        if session.pendingApplyEditsReview != nil {
            return true
        }
        if session.pendingUserInputRequest != nil {
            return true
        }
        if session.waitingPrompt != nil {
            return true
        }
        if session.instructionContinuation != nil {
            return true
        }
        return false
    }

    func sessionTreeCascadePlan(
        composeTabIDs: Set<UUID> = [],
        stashedTabIDs: Set<UUID> = [],
        includingStashed: Bool = true
    ) -> PromptViewModel.AgentSessionCascadePlan {
        let rootSessionIDs = sessionTreeRootSessionIDs(composeTabIDs: composeTabIDs, stashedTabIDs: stashedTabIDs)
        guard !rootSessionIDs.isEmpty else {
            return .init()
        }
        let nodes = sessionTreeNodes()
        let descendantSessionIDs = descendantSessionTreeIDs(startingWith: rootSessionIDs, nodes: nodes)
        var composeDescendantTabIDs: Set<UUID> = []
        var stashedDescendantTabIDs: Set<UUID> = []
        for sessionID in descendantSessionIDs {
            guard let node = nodes[sessionID] else { continue }
            composeDescendantTabIDs.formUnion(node.composeTabIDs)
            if includingStashed {
                stashedDescendantTabIDs.formUnion(node.stashedTabIDs)
            }
        }
        composeDescendantTabIDs.subtract(composeTabIDs)
        stashedDescendantTabIDs.subtract(stashedTabIDs)
        return .init(
            composeTabIDs: composeDescendantTabIDs,
            archivedTargets: archivedMutationTargets(for: stashedDescendantTabIDs)
        )
    }

    private func archivedMutationTargets(
        for stashedTabIDs: Set<UUID>
    ) -> Set<PromptViewModel.ArchivedTabMutationTarget> {
        let stashedTabs = workspaceManager?.activeWorkspace?.stashedTabs ?? []
        return Set(stashedTabs.compactMap { stashedTab -> PromptViewModel.ArchivedTabMutationTarget? in
            guard stashedTabIDs.contains(stashedTab.id) else { return nil }
            return .init(stashedTabID: stashedTab.id, tabID: stashedTab.tab.id)
        })
    }

    private func sessionTreeRootSessionIDs(
        composeTabIDs: Set<UUID>,
        stashedTabIDs: Set<UUID>
    ) -> Set<UUID> {
        let currentWorkspace = workspaceManager?.activeWorkspace ?? lastKnownWorkspaceSnapshot
        let composeTabsByID = Dictionary(
            uniqueKeysWithValues: (promptManager?.currentComposeTabs ?? currentWorkspace?.composeTabs ?? [])
                .map { ($0.id, $0) }
        )
        let stashedTabsByID = Dictionary(
            uniqueKeysWithValues: (currentWorkspace?.stashedTabs ?? [])
                .map { ($0.id, $0) }
        )
        var rootSessionIDs: Set<UUID> = []
        for tabID in composeTabIDs {
            let composeTab = composeTabsByID[tabID]
            if let sessionID = composeTab.flatMap({ authoritativeSessionID(for: $0) })
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tabID, tabName: composeTab?.name, entries: sessionIndexStore.ownerValidatedEntries(forTabID: tabID))?.id
            {
                rootSessionIDs.insert(sessionID)
            }
        }
        for stashedTabID in stashedTabIDs {
            guard let stashedTab = stashedTabsByID[stashedTabID] else { continue }
            if let sessionID = authoritativeSessionID(for: stashedTab.tab)
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: stashedTab.tab.id, tabName: stashedTab.tab.name, entries: sessionIndexStore.ownerValidatedEntries(forTabID: stashedTab.tab.id))?.id
            {
                rootSessionIDs.insert(sessionID)
            }
        }
        return rootSessionIDs
    }

    func sessionTreeNodes() -> [UUID: SessionTreeNode] {
        let currentWorkspace = workspaceManager?.activeWorkspace ?? lastKnownWorkspaceSnapshot
        let composeTabs = promptManager?.currentComposeTabs ?? currentWorkspace?.composeTabs ?? []
        let stashedTabs = currentWorkspace?.stashedTabs ?? []
        let validComposeTabIDs = Set(composeTabs.map(\.id))
        let validStashedTabIDs = Set(stashedTabs.map(\.tab.id))
        let allTabs = composeTabs + stashedTabs.map(\.tab)
        var explicitSessionIDByTabID: [UUID: UUID] = [:]
        var explicitTabIDBySessionID: [UUID: UUID] = [:]
        for tab in allTabs {
            guard let sessionID = authoritativeSessionID(for: tab) else { continue }
            explicitSessionIDByTabID[tab.id] = sessionID
            explicitTabIDBySessionID[sessionID] = tab.id
        }
        var nodes: [UUID: SessionTreeNode] = [:]

        func merge(
            sessionID: UUID,
            parentSessionID: UUID?,
            composeTabID: UUID? = nil,
            stashedTabID: UUID? = nil
        ) {
            var node = nodes[sessionID] ?? SessionTreeNode()
            if node.parentSessionID == nil,
               let parentSessionID,
               parentSessionID != sessionID
            {
                node.parentSessionID = parentSessionID
            }
            if let composeTabID {
                node.composeTabIDs.insert(composeTabID)
            }
            if let stashedTabID {
                node.stashedTabIDs.insert(stashedTabID)
            }
            nodes[sessionID] = node
        }

        for (sessionID, parentSessionID) in provisionalParentSessionIDBySessionID {
            merge(sessionID: sessionID, parentSessionID: parentSessionID)
        }
        for session in sessions.values where validComposeTabIDs.contains(session.tabID) {
            guard let sessionID = session.activeAgentSessionID else { continue }
            if let explicitSessionID = explicitSessionIDByTabID[session.tabID],
               explicitSessionID != sessionID
            {
                continue
            }
            merge(
                sessionID: sessionID,
                parentSessionID: session.hasLoadedPersistedState ? session.parentSessionID : nil,
                composeTabID: session.tabID
            )
        }
        for entry in ownerValidatedSessionIndex.values {
            guard validComposeTabIDs.contains(entry.tabID) || validStashedTabIDs.contains(entry.tabID) else {
                continue
            }
            if let explicitSessionID = explicitSessionIDByTabID[entry.tabID],
               explicitSessionID != entry.id
            {
                continue
            }
            if let explicitTabID = explicitTabIDBySessionID[entry.id],
               explicitTabID != entry.tabID
            {
                continue
            }
            merge(
                sessionID: entry.id,
                parentSessionID: entry.parentSessionID,
                composeTabID: validComposeTabIDs.contains(entry.tabID) ? entry.tabID : nil
            )
        }
        for tab in composeTabs {
            if let sessionID = explicitSessionIDByTabID[tab.id]
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tab.id, tabName: tab.name, entries: sessionIndexStore.ownerValidatedEntries(forTabID: tab.id))?.id
            {
                merge(sessionID: sessionID, parentSessionID: nil, composeTabID: tab.id)
            }
        }
        for stashedTab in stashedTabs {
            if let sessionID = explicitSessionIDByTabID[stashedTab.tab.id]
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: stashedTab.tab.id, tabName: stashedTab.tab.name, entries: sessionIndexStore.ownerValidatedEntries(forTabID: stashedTab.tab.id))?.id
            {
                merge(sessionID: sessionID, parentSessionID: nil, stashedTabID: stashedTab.id)
            }
        }
        return nodes
    }

    private func descendantSessionTreeIDs(
        startingWith rootSessionIDs: Set<UUID>,
        nodes: [UUID: SessionTreeNode]
    ) -> Set<UUID> {
        guard !rootSessionIDs.isEmpty else { return [] }
        var childrenByParent: [UUID: Set<UUID>] = [:]
        for (sessionID, node) in nodes {
            guard let parentSessionID = node.parentSessionID,
                  parentSessionID != sessionID
            else {
                continue
            }
            childrenByParent[parentSessionID, default: []].insert(sessionID)
        }
        var visited: Set<UUID> = []
        var stack = Array(rootSessionIDs)
        while let sessionID = stack.popLast() {
            guard visited.insert(sessionID).inserted else { continue }
            if let children = childrenByParent[sessionID] {
                stack.append(contentsOf: children)
            }
        }
        return visited
    }

    static func reconciledCustomWorkflowSelection(
        _ selectedWorkflow: AgentWorkflowDefinition?,
        against customWorkflows: [AgentWorkflowDefinition]
    ) -> AgentWorkflowDefinition? {
        guard let selectedWorkflow else { return nil }
        guard let customID = selectedWorkflow.customID else {
            return selectedWorkflow
        }
        return customWorkflows.first(where: { $0.customID == customID }) ?? selectedWorkflow
    }

    static func pendingUserTurnState(from session: TabSession?) -> PendingUserTurnState {
        PendingUserTurnState(
            workflow: session?.selectedWorkflow,
            attachments: session?.pendingFileAttachments ?? [],
            taggedFileAttachments: session?.pendingTaggedFileAttachments ?? [],
            initialStartLocation: session?.pendingInitialStartLocation ?? .local
        )
    }

    func installPendingUserTurnState(_ pendingState: PendingUserTurnState, on destinationSession: TabSession) {
        #if DEBUG
            assert(
                destinationSession.selectedWorkflow == nil
                    && destinationSession.pendingFileAttachments.isEmpty
                    && destinationSession.pendingTaggedFileAttachments.isEmpty,
                "installPendingUserTurnState should only target a fresh destination session"
            )
        #endif
        destinationSession.selectedWorkflow = pendingState.workflow
        destinationSession.pendingFileAttachments = pendingState.attachments
        destinationSession.pendingTaggedFileAttachments = pendingState.taggedFileAttachments
        destinationSession.pendingInitialStartLocation = pendingState.initialStartLocation
    }

    func clearPendingUserTurnState(on session: TabSession?) {
        session?.selectedWorkflow = nil
        session?.pendingFileAttachments.removeAll()
        session?.pendingTaggedFileAttachments.removeAll()
        session?.pendingInitialStartLocation = .local
    }

    private func revalidateSelectedCustomWorkflows() {
        var didUpdateCurrentTab = false
        for (tabID, session) in sessions {
            guard let reconciledWorkflow = Self.reconciledCustomWorkflowSelection(
                session.selectedWorkflow,
                against: workflowStore.customWorkflows
            ) else {
                continue
            }
            guard reconciledWorkflow != session.selectedWorkflow else { continue }

            session.selectedWorkflow = reconciledWorkflow
            if tabID == currentTabID {
                selectedWorkflow = reconciledWorkflow
                didUpdateCurrentTab = true
            }
            persistenceRuntime.scheduleSave(for: tabID)
        }
        if didUpdateCurrentTab {
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
    }

    func toggleContextComposerIfActive() {
        guard isAgentModeActive else { return }
        ui.contextDrawer.toggle()
    }

    /// Toggle whether agent mode UI is active (used to defer heavy session loads).
    func setAgentModeActive(_ isActive: Bool) {
        #if DEBUG
            let activationStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let activationCount = isActive ? restorePerfRecorder.nextAgentActivationTrueCount() : nil
            let workspaceIDForLog = workspaceManager?.activeWorkspace?.id
        #endif
        isAgentModeActive = isActive
        NotificationService.shared.agentNotifications.visibilityMayHaveChanged()
        guard isActive else {
            #if DEBUG
                restorePerfRecorder.log(
                    "agentActivation.inactive windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspaceIDForLog))"
                )
            #endif
            if canonicalWorkspaceHostPreparation == nil, runtimeHost.workspaceActivation == nil {
                codexCoordinator.stop()
                claudeCoordinator.stop()
            }
            stopCodexModelsSubscription()
            stopOpenCodeModelsSubscription()
            stopCursorModelsSubscription()
            let cancelledOwner = activeSessionIndexRefreshToken?.owner
            cancelSessionIndexRefresh()
            // Not a terminal cancellation: keep the baseline/join deferred-inactive until the same owner
            // reactivates or tears down; the selected side settles not-presented (§5.5).
            if let owner = cancelledOwner ?? currentPaneOwner {
                sessionIndexStore.deferSidebarRestoreIndex(.agentModeInactive, owner: owner)
                // Selected hydration is intentionally deferred; never force a load for sidebar release.
                recordSidebarRestoreSelected(.settled(.notPresented), owner: owner)
            }
            return
        }
        updateCodexModelPolling()
        let targetTabID = pendingTabIDForLoad ?? currentTabID
        #if DEBUG
            let targetTabIDForLog = targetTabID?.uuidString.prefix(8).description ?? "nil"
            restorePerfRecorder.log(
                "agentActivation.begin windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspaceIDForLog)) activationTrueCount=\(activationCount ?? 0) targetTabID=\(targetTabIDForLog) sessionCount=\(sessions.count) indexedSessionCount=\(sessionIndex.count)"
            )
        #endif
        pendingTabIDForLoad = nil
        activeSessionLoadInProgressTabID = targetTabID
        if let workspace = workspaceManager?.activeWorkspace,
           let owner = sessionIndexOwner,
           sessionIndexStore.isOwnerCurrent(owner),
           owner.workspaceID == workspace.id
        {
            sessionIndexStore.setSessionListCacheReady(false, for: owner)
            refreshSessionListCache(for: workspace, owner: owner)
        }
        #if DEBUG
            let tabChangeStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        onTabChanged(targetTabID)
        #if DEBUG
            if let activationStartMS {
                let tabChangeDuration = tabChangeStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                restorePerfRecorder.log(
                    "agentActivation.end windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspaceIDForLog)) activationTrueCount=\(activationCount ?? 0) targetTabID=\(targetTabIDForLog) onTabChanged=\(tabChangeDuration) total=\(restorePerfRecorder.formatElapsedMS(since: activationStartMS))"
                )
            }
        #endif
    }

    /// Removes observer registrations owned by this view model.
    ///
    /// Called from `prepareForWindowClose()` (the primary teardown path). Not
    /// called from `deinit`, which is nonisolated and cannot safely hop to
    /// @MainActor — see `deinit` and `WindowState.deinit` for the rationale.
    private func unregisterObserverRegistrations() {
        listeners.removeAll()
        cancellables.removeAll()
    }

    /// Only an independent activation can keep its originating resources without a window.
    func preservableExecutionHost() -> AgentSessionRuntimeHost? {
        let host = runtimeHost
        guard host.route.identity.kind == .independent, !host.scope.isRetiring,
              host.workspaceActivation?.owns(scope: host.scope, route: host.route) == true
        else { return nil }
        return host
    }

    /// Withdraw this presenter before window teardown can suspend. The scope remains admitted.
    func detachExecutionForWindowClose() -> AgentSessionRuntimeHost? {
        guard !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
              let host = preservableExecutionHost()
        else { return nil }
        host.scope.retainExecutableHost()
        ui.sharedSession.detach()
        windowCloseState.hasDetachedPresentation = true
        withdrawUnpublishedComposerSubmissionsForPresentationLoss()
        detachRunPresentation()
        cleanUpClosingPresentation()
        retireEmptyDetachedHost(host)
        return host
    }

    func retireEmptyDetachedHost(_ host: AgentSessionRuntimeHost) {
        guard host.scope.sessions.isEmpty, !host.scope.isRetiring, !host.scope.hasPendingHostEffects else { return }
        host.beginRetirement().startIfNeeded()
    }

    func prepareForWindowClose() async {
        if let task = windowCloseState.preparationTask {
            await task.value
            return
        }
        guard !hasPreparedForWindowClose, !hasDetachedClosingPresentation else { return }
        if detachExecutionForWindowClose() == nil { await retireAndCancelRuntime() }
    }

    /// Quit and a non-preserving close explicitly retire the runtime. Do not reconsider detach.
    func retireRuntimeForClosingOrQuit() async {
        await retireAndCancelRuntime()
    }

    #if DEBUG
        /// Fixture cleanup deliberately retires/cancels the runtime, even after window close
        /// becomes presentation-only. Characterisation tests still call the real close entry.
        func test_retireAndCancelFixture() async {
            await retireAndCancelRuntime()
            await attachmentRuntime.waitForRetention()
            await test_drainSessionPersistenceAfterWindowClose()
        }
    #endif

    private func retireAndCancelRuntime() async {
        autoWorkflowJudgments.values.forEach { $0.cancel() }
        autoWorkflowJudgments.removeAll()
        cancelReprompt()
        repromptUIStore.recoveries.removeAll()
        if let task = windowCloseState.preparationTask {
            await task.value
            return
        }
        guard !hasPreparedForWindowClose else { return }
        windowCloseState.hasPrepared = true
        workspaceAdoption?.refuse()
        // Explicit retirement and the legacy owner fence producers before the first await.
        // Final originating IO remains permitted.
        let canonicalDrain = runtimeHost.workspaceActivation == nil ? nil : runtimeHost.beginAuthorizedRetirement()
        if canonicalDrain == nil { runtimeSessionStore.beginRetirement() }
        closeOracleBackgroundWindowAdmission()
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await performWindowClosePreparation(canonicalDrain: canonicalDrain)
        }
        windowCloseState.preparationTask = task
        await task.value
        // Preserve the legacy close path's terminal notifications/activity projection until
        // its existing drain finishes. Runtime-host detachment need not cancel that drain.
        runtimeSessionStore.removeDetachedNotificationSink()
        detachRunPresentation()
    }

    private func cleanUpClosingPresentation() {
        workspaceAdoption?.refuse()
        queuedWorkspaceSwitchOwner = nil
        unregisterObserverRegistrations()
        stopCodexModelsSubscription()
        stopOpenCodeModelsSubscription()
        stopCursorModelsSubscription()
        uiRefreshTask?.cancel()
        uiRefreshTask = nil
        pendingUIRefreshScopesByTabID.removeAll()
        pendingAssistantPresentationByTabID.removeAll()
        cancelSessionIndexRefresh()
        // Teardown drops the ephemeral restoration join/baseline; nothing publishes into a successor.
        sessionIndexStore.abandonSidebarRestore(owner: nil)
    }

    private func performWindowClosePreparation(canonicalDrain: AgentSessionHostDrainRuntime?) async {
        cleanUpClosingPresentation()
        workspaceSwitchProvider.cancelAllBackgroundCleanup()
        if let canonicalDrain {
            // The host retained the producer. A window wait is not a release receipt.
            _ = await canonicalDrain.wait(until: .now.advanced(by: .seconds(2)))
            return
        }
        let tabIDs = Array(sessions.keys)
        await withTaskGroup(of: Void.self) { group in
            for tabID in tabIDs {
                group.addTask { @MainActor [weak self] in
                    guard let self, let session = sessions[tabID] else { return }
                    await prepareSessionForWindowClose(session)
                }
            }
        }
        // Window teardown drops ephemeral presentation state; late producers find no current attempt.
        transcriptRestoration.removeAll()
        liveActivationContinuation = nil
        activeTranscriptPresentationScope = nil
        codexCoordinator.stop()
        claudeCoordinator.stop()
        await runtimeSessionStore.continuation.drainPendingStarts()
        await interactionRuntime.drainPendingEffects()
        await runtimeSessionStore.linkExecution?.drainPendingSendEffects()
        await runtimeSessionStore.linkExecution?.drainPendingStopEffects()
        await applyEditsApprovalStore.cleanupWindowScopes(
            windowID: windowID,
            reason: "Cancelled because window is closing"
        )
    }

    func stopCodexSessionsForManagedLogout() async {
        codexCoordinator.stopRuntimeTasksForManagedLogout()
        let codexSessions = sessions.values.filter(Self.sessionOwnsCodexRuntimeState)
        await withTaskGroup(of: Void.self) { group in
            for session in codexSessions {
                group.addTask { @MainActor [weak self, weak session] in
                    guard let self, let session else { return }
                    if session.selectedAgent == .codexExec {
                        session.cancelEphemeralRuntimeState()
                        interactionRuntime.cancelPendingQuestion(for: session)
                        interactionRuntime.cancelPendingApproval(for: session)
                        await teardownApplyEditsApprovalSessionSync(for: session, cleanupScope: true)
                        AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
                        await teardownMCPControl(for: session, cleanupSessionStore: true)
                        if session.runState.isActive {
                            await cancelAgentRun(
                                tabID: session.tabID,
                                completion: .terminalTeardownCompleted,
                                origin: .internalLifecycle
                            )
                        }
                        await session.disposeProviderIfPresent()
                        await codexCoordinator.shutdownCodexSession(session)
                        let sessionID = boundSessionID(for: session.tabID)
                        await cleanupLegacyMCPRunRoutingIfPresent(
                            boundSessionID: sessionID,
                            liveSession: session,
                            reason: "managed_codex_logout"
                        )
                    } else {
                        await codexCoordinator.shutdownCodexSession(
                            session,
                            preserveNonCodexRunState: true
                        )
                    }
                    persistenceRuntime.scheduleSave(for: session.tabID)
                }
            }
        }
    }

    private static func sessionOwnsCodexRuntimeState(_ session: TabSession) -> Bool {
        session.selectedAgent == .codexExec
            || session.codexController != nil
            || session.codexConversationID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || session.codexRolloutPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    func prepareSessionForWindowClose(_ session: TabSession) async {
        if let drain = runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).closeOracleBackground(for: session), !OracleBackgroundInvocationRegistry.shared.isShuttingDown {
            await drain.value
        }
        removePendingUIRefresh(for: session.tabID)
        cancelPersistedLoad(for: session)
        // cancelEphemeralRuntimeState() cancels and nils agentTask before the
        // graceful cancelAgentRun() path below. This ordering is safe because
        // cancelAgentRun → runService.cancelRun only uses agentTask for a
        // belt-and-suspenders cancel() call (a no-op when nil); the real work
        // — terminal commit barrier, provider dispose, MCP tool cancellation —
        // does not depend on agentTask being non-nil. Cancelling the task
        // handle early just sends the stop signal sooner; the graceful path
        // still finalizes run state and disposes the provider.
        session.cancelEphemeralRuntimeState()
        interactionRuntime.cancelPendingQuestion(for: session)
        interactionRuntime.cancelPendingApproval(for: session)
        await teardownApplyEditsApprovalSessionSync(for: session, cleanupScope: true)
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
        await teardownMCPControl(for: session, cleanupSessionStore: true)
        if session.runState.isActive {
            await cancelAgentRun(tabID: session.tabID, origin: .internalLifecycle)
        }
        await cleanupACPStateForDeletedSession(session)
        await session.disposeProviderIfPresent()
        await codexCoordinator.shutdownCodexSession(session)
        await claudeCoordinator.shutdownClaudeSession(session)
        let sessionID = boundSessionID(for: session.tabID)
        await cleanupLegacyMCPRunRoutingIfPresent(
            boundSessionID: sessionID,
            liveSession: session,
            reason: "window_close"
        )
        await releaseSessionWorktreeOwnership(sessionID: sessionID)
    }
}

@MainActor
private final class BootstrapPlaceholderLinkExecutionCommands: AgentSessionLinkExecutionCommands {
    private weak var viewModel: AgentModeViewModel?
    private weak var apiSettings: APISettingsViewModel?
    let input: AgentSessionProviderInputRuntime

    init(
        viewModel: AgentModeViewModel,
        apiSettings: APISettingsViewModel?,
        input: AgentSessionProviderInputRuntime
    ) {
        self.viewModel = viewModel
        self.apiSettings = apiSettings
        self.input = input
    }

    func isAvailable() -> Bool {
        false
    }

    func modelAvailability() -> AgentModelCatalog.AvailabilityContext? {
        apiSettings?.agentAvailability
    }

    func workspaceID(_: AgentTabSession) -> UUID? {
        nil
    }

    func modelDisplayName(_ session: AgentTabSession) -> String {
        viewModel?.inputBarModelDisplayName(rawModel: session.selectedModelRaw, agentKind: session.selectedAgent)
            ?? session.selectedModelRaw
    }

    func start(
        _: AgentSessionRuntimeStore.Command,
        _: String,
        _: [AgentFileAttachment],
        _: AgentDirectRunStartOptions,
        _ startOutcome: AgentRunStartOutcomeRecorder?,
        _: AgentProviderSwitchSendPreparation?
    ) async -> CodexAgentModeCoordinator.NativeSendOutcome? {
        startOutcome?.recordStartFailure(message: AgentModeViewModel.staleComposerSubmitTargetMessage)
        return .preDispatchRejected(message: AgentModeViewModel.staleComposerSubmitTargetMessage)
    }
}

#if DEBUG
    @MainActor
    private final class LegacyAgentModeLinkExecutionCommands: AgentSessionLinkExecutionCommands {
        private weak var viewModel: AgentModeViewModel?
        private weak var apiSettings: APISettingsViewModel?
        let input: AgentSessionProviderInputRuntime

        init(
            viewModel: AgentModeViewModel,
            apiSettings: APISettingsViewModel?,
            input: AgentSessionProviderInputRuntime
        ) {
            self.viewModel = viewModel
            self.apiSettings = apiSettings
            self.input = input
        }

        func isAvailable() -> Bool {
            viewModel != nil
        }

        func modelAvailability() -> AgentModelCatalog.AvailabilityContext? {
            apiSettings?.agentAvailability
        }

        func workspaceID(_ session: AgentTabSession) -> UUID? {
            guard let viewModel, viewModel.sessions[session.tabID] === session else { return nil }
            return viewModel.workspaceManager?.activeWorkspaceID
        }

        func workspacePaths() -> [String] {
            viewModel?.runtimeInputWorkspacePaths() ?? []
        }

        func inputWorkspace(
            _ session: AgentTabSession,
            _: AgentSessionRuntimeStore.Command?
        ) async throws -> AgentSessionProviderInputRuntime.WorkspaceSource? {
            viewModel?.runtimeInputWorkspaceSource(session: session)
        }

        func initialThreadInput(
            _ session: AgentTabSession,
            _: AgentSessionRuntimeStore.Command?
        ) async throws -> AgentSessionProviderInputRuntime.InitialThreadInput? {
            guard let viewModel else { return nil }
            return viewModel.captureInitialThreadInput(
                tabID: session.tabID,
                workspace: viewModel.runtimeInputWorkspaceSource(session: session)
            )
        }

        func modelDisplayName(_ session: AgentTabSession) -> String {
            viewModel?.inputBarModelDisplayName(rawModel: session.selectedModelRaw, agentKind: session.selectedAgent)
                ?? session.selectedModelRaw
        }

        func start(
            _ command: AgentSessionRuntimeStore.Command,
            _ initialMessage: String,
            _ attachments: [AgentFileAttachment],
            _ directStartOptions: AgentDirectRunStartOptions,
            _ startOutcome: AgentRunStartOutcomeRecorder?,
            _ providerSwitchPreparation: AgentProviderSwitchSendPreparation?
        ) async -> CodexAgentModeCoordinator.NativeSendOutcome? {
            let session = command.writer.session
            guard let viewModel, command.writer.scope === viewModel.runtimeSessionStore,
                  command.isCurrent, viewModel.sessions[session.tabID] === session else { return nil }
            return await viewModel.startAgentRun(
                tabID: session.tabID,
                initialMessage: initialMessage,
                attachments: attachments,
                directStartOptions: directStartOptions,
                startOutcome: startOutcome,
                providerSwitchPreparation: providerSwitchPreparation
            )
        }

        func managedInputEnvironment(_: AgentTabSession) -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment? {
            viewModel?.runtimeInputEnvironmentSource()
        }
    }
#endif
