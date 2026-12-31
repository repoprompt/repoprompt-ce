import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptInstrumentation
import RepoPromptSettingsCore

extension AgentModeViewModel {
    func composerOracleBackgroundCancelTarget(tabID: UUID?) -> OracleBackgroundCancelTarget? {
        guard let tabID, let session = sessions[tabID], !session.runState.isActive,
              session.activeRunAttemptID == nil, !session.bindingTransitionInProgress,
              composerSubmitRuntime[freshTaskRouting: tabID] == nil,
              let owner = session.oracleBackgroundOwner,
              session.persistentSessionBindingIdentity == owner.binding,
              workspaceManager?.activeWorkspaceID == owner.workspaceID,
              let epoch = oracleBackgroundRegistry.cancellableEpoch(for: owner)
        else { return nil }
        return .init(owner: owner, epoch: epoch, session: session, parentTerminalCommitID: session.lastTerminalCommitRevision?.commitID)
    }

    @discardableResult
    func cancelOracleBackground(target: OracleBackgroundCancelTarget) async -> Bool {
        let tabID = target.owner.binding.tabID
        guard composerOracleBackgroundCancelTarget(tabID: tabID) == target,
              let session = sessions[tabID],
              let drain = interactionRuntime.closeOracleBackground(for: session)
        else { return false }
        _ = await OracleBackgroundInvocationRegistry.awaitDrain(drain, timeout: 30)
        return true
    }

    /// The guarded target behind the composer Stop button; `nil` when there is nothing to stop.
    func composerRunCancelTarget(tabID: UUID?) -> AgentRunCancelTarget? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        if session.composerStartCancellation?.canWithdraw(on: session) == true {
            return makeRunCancelTarget(tabID: tabID, session: session)
        }
        guard session.runState.isActive,
              session.runState != .waitingForUser,
              session.runID != nil
        else { return nil }
        return makeRunCancelTarget(tabID: tabID, session: session)
    }

    func makeComposerProps(tabID: UUID? = nil) -> AgentComposerProps {
        AgentComposerProjection.props(vm: self, subject: .currentTab, tabID: tabID)
    }

    /// Pure presentation: no companion lookup, configuration IO, or permission probing.
    func computerUseComposerProps(session: AgentTabSession?) -> AgentComputerUseComposerProps {
        guard let session, session.selectedAgent == .codexExec, session.parentSessionID == nil,
              sessions[session.tabID] === session,
              !session.bindingTransitionInProgress else { return .hidden }
        return .init(
            isVisible: true,
            isOn: session.isCodexComputerUseArmed,
            isBusy: session.codexComputerUseArmingRequestID != nil || !session.codexComputerUseOwnershipTransitionHolds.isEmpty
        )
    }

    func acpModelParameterControls(session: TabSession?, agent: AgentProviderKind? = nil, model: String? = nil, parameterSelections: [ACPModelParameterSelection]? = nil) -> [AgentComposerModelParameterControlProps] {
        let selectedAgent = agent ?? selectedAgent
        let selectedModelRaw = model ?? selectedModelRaw
        guard let providerID = selectedAgent.acpProviderID else { return [] }
        // Pure projection over the held demand-scoped observation (OpenCode) or the
        // runtime Cursor snapshot. Never invent choices or launch discovery here. While the OpenCode observation
        // is loading/failed/has no usable parameters, this yields no parameter set, so the
        // effort control is omitted while model selection, permissions, and submission stay
        // usable. Every returned choice renders, including a one-option menu.
        // Unwrap the KEY itself and pass its possibly-nil workspacePath separately: optional
        // chaining (`key?.workspacePath`) would collapse "resolution failed" (no key) into
        // "resolved nil-workspace" (key with workspacePath: nil). A held nil-workspace
        // observation resolves only via a constructed nil-workspace key, while a failed
        // authority resolution withholds the control entirely.
        let workspacePath: String?
        if providerID == .openCode {
            guard let key = openCodeParameterDiscoveryKey(session: session, modelRaw: selectedModelRaw) else {
                return []
            }
            workspacePath = key.workspacePath
        } else if let session {
            workspacePath = try? effectiveWorkspacePath(for: session)
        } else {
            workspacePath = workspacePathProvider()
        }
        let resolved = ACPModelParameterResolver.resolve(
            providerID: providerID,
            selectedModelRaw: selectedModelRaw,
            persistedSelections: session?.acpModelParameterSelections ?? parameterSelections ?? [],
            workspacePath: workspacePath,
            openCodeParameters: providerID == .openCode ? openCodeModelParameterObservation : nil
        )
        return resolved.map { parameter in
            .init(
                providerID: providerID,
                kind: parameter.definition.kind,
                baseModelRaw: parameter.baseModelRaw,
                configID: parameter.definition.configID,
                displayName: parameter.definition.displayName,
                selectedValueRaw: parameter.selectedChoice.rawValue,
                savedValueRaw: ACPModelParameterResolver.effectiveSelections(providerID: providerID, selectedModelRaw: selectedModelRaw, persistedSelections: session?.acpModelParameterSelections ?? parameterSelections ?? []).last {
                    $0.identity == ACPModelParameterIdentity(providerID: providerID, baseModelRaw: parameter.baseModelRaw, kind: parameter.definition.kind)
                }?.valueRaw,
                selectedDisplayName: parameter.selectedChoice.displayName,
                choices: parameter.definition.choices,
                openCodeDiscoveryKey: providerID == .openCode ? openCodeModelParameterObservation?.key : nil
            )
        }
    }

    func makeComposerSubmitTarget(tabID: UUID?, session: TabSession?) -> AgentComposerSubmitTarget? {
        guard let tabID,
              refusedWorkspaceActivationOwner == nil,
              canonicalWorkspaceHostPreparation == nil || !isAwaitingWorkspaceAdoption
        else { return nil }
        let expectedInitialStartLocation = initialStartLocationProps(tabID: tabID)?.selection
        if workspaceSwitchInFlight, (expectedInitialStartLocation ?? .local) == .local {
            return nil
        }
        let resolvedSession: TabSession
        if let heldSession = session ?? sessions[tabID] {
            resolvedSession = heldSession
        } else {
            // Saved-session activation owns materialization. Repainting a composer during
            // recovery must not recreate a detached runtime from its still-visible carrier.
            // Refreshing a hidden, empty editor must not pin the workspace by
            // allocating an unbound session after its adoption fence settles.
            guard isAgentModeActive || canonicalWorkspaceHostPreparation == nil,
                  explicitActiveSessionID(for: tabID) == nil else { return nil }
            resolvedSession = self.session(for: tabID)
        }
        guard resolvedSession.operationAdmissionFailureMessage == nil,
              !resolvedSession.isComposerSubmissionInFlight,
              !resolvedSession.isPreparingInitialWorktree,
              !resolvedSession.isChangingExecutionLocation
        else { return nil }
        let expectedSourceAgentSessionID = composerSourceAgentSessionID(tabID: tabID, session: resolvedSession)
        let hasLinkedSession = hasLinkedAgentSession(for: tabID)
        let route: AgentComposerSubmitTarget.Route
        let writerIdentity: AgentSessionRuntimeStore.WriterIdentity?
        if hasLinkedSession {
            guard let sessionID = expectedSourceAgentSessionID,
                  let command = try? runtimeCommand(sessionID: sessionID),
                  command.writer.session === resolvedSession else { return nil }
            writerIdentity = command.identity
            route = .existingAgentSession
        } else {
            guard expectedSourceAgentSessionID == nil else { return nil }
            guard !resolvedSession.runState.isActive,
                  resolvedSession.runID == nil,
                  resolvedSession.activeRunAttemptID == nil
            else { return nil }
            writerIdentity = nil
            route = .createAgentSessionFromSourceTab
        }

        let expectedRunState = resolvedSession.runState
        let expectedRunID = resolvedSession.runID
        let expectedRunAttemptID = resolvedSession.activeRunAttemptID
        guard !expectedRunState.isActive || expectedRunID != nil else { return nil }
        return AgentComposerSubmitTarget(
            tabID: tabID,
            route: route,
            expectedSourceTabSessionIdentity: ObjectIdentifier(resolvedSession),
            expectedSourceAgentSessionID: expectedSourceAgentSessionID,
            expectedPersistentBindingIdentity: resolvedSession.persistentSessionBindingIdentity,
            expectedBindingTransitionGeneration: resolvedSession.bindingTransitionGeneration,
            expectedRunState: expectedRunState,
            expectedRunID: expectedRunID,
            expectedRunAttemptID: expectedRunAttemptID,
            expectedSubmissionToken: resolvedSession.composerSubmissionToken,
            expectedInitialStartLocation: expectedInitialStartLocation,
            expectedWriterIdentity: writerIdentity,
            expectedCodexTurn: resolvedSession.selectedAgent == .codexExec ? resolvedSession.codexAuthoritativeActiveTurn : nil
        )
    }

    /// Single-authority explanation for why Send is currently unavailable for this tab.
    /// Read-only: never allocates or mutates a `TabSession`.
    func composerSubmitDisabledReason(tabID: UUID?, session: TabSession?) -> String? {
        if refusedWorkspaceActivationOwner != nil {
            return Self.workspaceActivationFailureMessage
        }
        if canonicalWorkspaceHostPreparation != nil, isAwaitingWorkspaceAdoption {
            return "Wait for this workspace to finish loading."
        }
        guard let tabID else { return nil }
        let expectedInitialStartLocation = initialStartLocationProps(tabID: tabID)?.selection
        if workspaceSwitchInFlight, (expectedInitialStartLocation ?? .local) == .local {
            return "Wait for this workspace to finish loading."
        }
        let resolvedSession = session ?? sessions[tabID]
        if resolvedSession?.composerStartCancellation != nil {
            return nil
        }
        if let message = resolvedSession?.operationAdmissionFailureMessage {
            return message
        }
        if resolvedSession == nil, explicitActiveSessionID(for: tabID) != nil {
            return TabSession.loadingAdmissionFailureMessage
        }
        if resolvedSession?.isPreparingInitialWorktree == true {
            return "Wait for worktree preparation to finish."
        }
        if resolvedSession?.isChangingExecutionLocation == true {
            return "Wait for execution location changes to finish."
        }
        return nil
    }

    func syncComposerUIState(tabID: UUID? = nil, syncUsagePillIfChanged: Bool = true) {
        invalidateRepromptIfNeeded()
        #if DEBUG
            test_syncComposerCallCount += 1
        #endif
        reconcileOpenCodeModelParameterObservation()
        ui.composer.update(makeComposerProps(tabID: tabID))
        if syncUsagePillIfChanged {
            self.syncUsagePillIfChanged(for: tabID)
        }
    }

    func syncUsagePillIfChanged(for tabID: UUID? = nil) {
        let targetTabID = tabID ?? currentTabID
        guard targetTabID == currentTabID else { return }
        var snapshot = ui.statusPills.snapshot
        // The composer can switch before the rest of the pills rebind. During
        // that gap neither the old nor the incoming account belongs on this row.
        let input = snapshot.currentTabID == targetTabID
            ? usagePillInput(for: targetTabID.flatMap { sessions[$0] }, currentTabID: targetTabID)
            : nil
        guard input != snapshot.usagePill else { return }
        // Session-link projections must not query worktrees or rebuild unrelated pills.
        snapshot.usagePill = input
        ui.statusPills.update(snapshot)
    }

    func syncAllActiveUIState(tabID: UUID? = nil) {
        #if DEBUG
            perfRecorder.increment("ui.syncAllActiveUIState", tabID: tabID)
            perfRecorder.event("ui.syncAllActiveUIState", tabID: tabID)
        #endif
        syncComposerUIState(tabID: tabID, syncUsagePillIfChanged: false)
        ui.statusPills.update(makeStatusPillsSnapshot())
        syncRuntimeMetricsUIState()
        // Sidebar revision should publish only on sidebar-relevant changes (session
        // list, sort, search, visible count). `syncSidebarUIState()` still republishes
        // the snapshot when those inputs differ; callers that truly need to force a
        // sidebar revision bump (e.g. sessions/sessionIndex/run-state mutations) call
        // `syncSidebarUIState(refresh: true)` directly.
        syncSidebarUIState()
        syncTranscriptUIState()
        syncRunInteractionUIState()
        if let active = (tabID ?? currentTabID).flatMap({ sessions[$0] }) {
            syncSessionBannersUIState(for: active)
        }
    }

    func syncActiveUIState(tabID: UUID? = nil, invalidation: ActiveUIInvalidation) {
        guard !invalidation.isEmpty else { return }
        #if DEBUG
            perfRecorder.increment("ui.syncActiveUIState", tabID: tabID)
            perfRecorder.event(
                "ui.syncActiveUIState",
                tabID: tabID,
                fields: [
                    "composer": String(invalidation.contains(.composer)),
                    "status": String(invalidation.contains(.statusPills)),
                    "runtime": String(invalidation.contains(.runtimeMetrics)),
                    "transcript": String(invalidation.contains(.transcript)),
                    "run": String(invalidation.contains(.runInteraction))
                ]
            )
        #endif
        if invalidation.contains(.composer) {
            syncComposerUIState(tabID: tabID, syncUsagePillIfChanged: !invalidation.contains(.statusPills))
        }
        if invalidation.contains(.statusPills) {
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
        if invalidation.contains(.runtimeMetrics) {
            syncRuntimeMetricsUIState()
        }
        if invalidation.contains(.transcript) {
            syncTranscriptUIState()
        }
        if invalidation.contains(.runInteraction) {
            syncRunInteractionUIState()
        }
    }
}
