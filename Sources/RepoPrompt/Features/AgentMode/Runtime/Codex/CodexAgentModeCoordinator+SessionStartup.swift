import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
#if canImport(Darwin)
    import Darwin
#endif

@MainActor
extension CodexAgentModeCoordinator {
    @discardableResult
    func markCodexReconnectNeeded(
        for session: AgentTabSession,
        source: String,
        scheduleSave: Bool = true
    ) -> Bool {
        let wasReconnectNeeded = session.codexNeedsReconnect
        session.codexNeedsReconnect = true
        if !wasReconnectNeeded {
            session.isDirty = true
            if scheduleSave {
                persistenceRuntime?.scheduleSave(for: session)
            }
        }
        logCodex("[AgentModeVM][CodexReconnect] reconnect flag set for tab \(session.tabID) source=\(source) (changed=\(!wasReconnectNeeded))")
        return !wasReconnectNeeded
    }

    private func codexFeatureReconnectSource(
        previous: AgentTabSession.CodexControllerFeatureState?,
        desired: AgentTabSession.CodexControllerFeatureState
    ) -> String {
        guard let previous else { return "feature-state-unknown" }
        if previous.computerUseEnabled != desired.computerUseEnabled {
            return desired.computerUseEnabled ? "computer-use-enabled" : "computer-use-disabled"
        }
        if previous.goalSupportEnabled != desired.goalSupportEnabled {
            return desired.goalSupportEnabled ? "goal-support-enabled" : "goal-support-disabled"
        }
        if previous.reasoningSummariesEnabled != desired.reasoningSummariesEnabled {
            return desired.reasoningSummariesEnabled ? "reasoning-summaries-enabled" : "reasoning-summaries-disabled"
        }
        if previous.memoriesEnabled != desired.memoriesEnabled {
            return desired.memoriesEnabled ? "memories-enabled" : "memories-disabled"
        }
        if previous.capabilities.appsEnabled != desired.capabilities.appsEnabled {
            return desired.capabilities.appsEnabled ? "apps-enabled" : "apps-disabled"
        }
        if previous.capabilities.pluginsEnabled != desired.capabilities.pluginsEnabled {
            return desired.capabilities.pluginsEnabled ? "plugins-enabled" : "plugins-disabled"
        }
        if previous.capabilities.mcpElicitationEnabled != desired.capabilities.mcpElicitationEnabled {
            return desired.capabilities.mcpElicitationEnabled ? "mcp-elicitation-enabled" : "mcp-elicitation-disabled"
        }
        if previous.capabilities.toolSuggestionsEnabled != desired.capabilities.toolSuggestionsEnabled {
            return desired.capabilities.toolSuggestionsEnabled ? "tool-suggestions-enabled" : "tool-suggestions-disabled"
        }
        return "feature-state-unknown"
    }

    func retireIdleControllerForWindowChange(_ session: AgentTabSession) {
        guard session.prepareCodexWindowChange(defaults: preferenceDefaults),
              let controller = session.codexController,
              session.canRetireCodexControllerForWindowChange(isQuiescent: isQuiescentForControllerReplacement(session), hasStartupClaim: hasCodexStartupClaim(for: session))
        else { return }
        invalidateCodexControllerForReconnect(session: session, expectedController: controller, source: "context-window-change")
    }

    /// Clears the correlated fields that describe one installed Codex controller instance.
    /// `codexController` clears first: its `didSet` rotates the controller generation and
    /// invalidates turn identities before the creation metadata goes away. Caller-specific
    /// lifecycle work — shutdown, event tasks, run IDs, reconnect flags, pending interactions,
    /// tracking — stays with each teardown path.
    func clearCodexControllerInstanceState(
        for session: AgentTabSession,
        preserveFallbackQueue: Bool = false
    ) {
        discardPendingCodexStart(for: session, controllerID: session.codexController.map(ObjectIdentifier.init))
        if !preserveFallbackQueue {
            abandonCodexFallbackQueueForRetiredCodexController(session: session)
        }
        // A companion approval must not survive into an ordinary replacement controller.
        if session.codexControllerFeatureState?.computerUseEnabled == true {
            session.clearPendingApprovals()
            session.pendingPermissionsRequest = nil
            session.pendingMCPElicitationRequest = nil
            session.queuedMCPElicitationRequests.removeAll()
            session.pendingUserInputRequest = nil
            session.queuedUserInputRequests.removeAll()
        }
        session.codexController = nil
        session.codexControllerPermissionProfile = nil
        session.codexControllerTaskLabelKind = nil
        session.codexControllerWorkspacePaths = nil
        session.codexControllerContextWindow = nil
        session.codexControllerFeatureState = nil
    }

    /// Queued follow-ups are pinned to the controller instance that accepted them, so a
    /// retired controller leaves them unclaimable by construction — no later lineage check can
    /// ever match them again. Returning them to the composer is the only disposition that does
    /// not silently drop the user's text.
    private func abandonCodexFallbackQueueForRetiredCodexController(session: AgentTabSession) {
        guard session.codexController != nil,
              !session.codexFallbackQueue.isEmpty
              || session.codexFallbackDispatchInFlight != nil
              || session.codexFallbackHookGateOwnerBlocker != nil
        else { return }
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-up was cancelled because the controller was replaced."
        )
    }

    /// Cancels every tab-scoped background task that watches or drives the
    /// active Codex controller. Callers own semantic teardown — reconnect
    /// marking, queue abandonment, interaction/liveness settlement, shutdown
    /// sequencing, and tool-tracking waits.
    func cancelCodexTabScopedControllerTasks(for tabID: UUID) {
        cancelCodexIdleShutdown(for: tabID)
        cancelCodexTransportClosedFallback(for: tabID)
        stopCodexStallWatchdog(for: tabID)
    }

    /// Mechanically retires per-controller runtime state on the session — the
    /// event stream task, watchdog state, and controller-instance metadata —
    /// so every teardown route clears new controller-scoped fields in one place.
    func clearCodexControllerRuntimeState(
        for session: AgentTabSession,
        cancelEventTask: Bool = true,
        preserveFallbackQueue: Bool = false
    ) {
        if cancelEventTask {
            session.codexEventTask?.cancel()
        }
        session.codexEventTask = nil
        session.codexEventTaskRunID = nil
        session.codexLastEventAt = nil
        resetCodexWatchdogState(session)
        clearCodexControllerInstanceState(
            for: session,
            preserveFallbackQueue: preserveFallbackQueue
        )
    }

    /// Look up only the captured controller's existing cleanup. This neither schedules
    /// shutdown nor uses the tab's current controller/retirement to infer completion.
    func codexControllerRetirementReceipt(for controller: any CodexSessionControlling) -> CodexControllerRetirementReceipt? {
        guard let claim = codexControllerRetirementClaims[ObjectIdentifier(controller)],
              let claimedController = claim.controller,
              Self.sameCodexControllerInstance(claimedController, controller) else { return nil }
        return claim.receipt(for: controller)
    }

    @discardableResult
    func retireCodexController(
        _ controller: any CodexSessionControlling,
        tabID: UUID,
        source: String,
        includesComputerUse: Bool = false,
        beforeShutdown: (@MainActor () async -> Void)? = nil
    ) -> CodexControllerRetirementReceipt {
        if includesComputerUse { controller.revokeComputerUseAutoApproval() }
        codexControllerRetirementClaims = codexControllerRetirementClaims.filter { $0.value.controller != nil }
        let controllerID = ObjectIdentifier(controller)
        if let receipt = codexControllerRetirementReceipt(for: controller) {
            logCodex("[AgentModeVM][CodexRetirement] joined existing controller retirement tab=\(tabID) source=\(source)")
            return receipt
        }

        let previousRetirement = codexControllerRetirementTaskByTabID[tabID]
        let previousTask = previousRetirement?.task
        let includesComputerUse = includesComputerUse || previousRetirement?.includesComputerUse == true
        let generation = UUID()
        let task = Task { @MainActor [weak self] in
            await previousTask?.value
            await beforeShutdown?()
            await controller.shutdown()
            guard let self,
                  codexControllerRetirementTaskByTabID[tabID]?.generation == generation
            else {
                return
            }
            codexControllerRetirementTaskByTabID.removeValue(forKey: tabID)
            logCodex("[AgentModeVM][CodexRetirement] completed tab=\(tabID) source=\(source)")
        }
        let claim = CodexControllerRetirementClaim(controller: controller, tabID: tabID, generation: generation, task: task)
        codexControllerRetirementClaims[controllerID] = claim
        codexControllerRetirementTaskByTabID[tabID] = (generation: generation, task: task, includesComputerUse: includesComputerUse)
        logCodex("[AgentModeVM][CodexRetirement] scheduled tab=\(tabID) source=\(source)")
        return claim.receipt(for: controller)
    }

    func awaitCodexComputerUseRetirement(for tabID: UUID) async {
        guard codexControllerRetirementTaskByTabID[tabID]?.includesComputerUse == true else { return }
        await awaitCodexControllerRetirement(for: tabID)
    }

    func awaitCodexControllerRetirement(for tabID: UUID) async {
        while let retirement = codexControllerRetirementTaskByTabID[tabID] {
            await retirement.task.value
        }
    }

    @discardableResult
    func invalidateCodexControllerForReconnect(
        session: AgentTabSession,
        expectedController: (any CodexSessionControlling)?,
        source: String,
        cancelEventTask: Bool = true,
        cancelStallWatchdog: Bool = true,
        preserveRunID: Bool = false,
        preserveFallbackQueue: Bool = false,
        beforeShutdown: (@MainActor () async -> Void)? = nil
    ) -> Bool {
        let controllerToShutdown: (any CodexSessionControlling)?
        if let expectedController {
            guard let activeController = session.codexController,
                  Self.sameCodexControllerInstance(activeController, expectedController)
            else {
                return false
            }
            controllerToShutdown = activeController
        } else {
            controllerToShutdown = session.codexController
        }
        let includesComputerUse = session.codexControllerFeatureState?.computerUseEnabled == true
        if controllerToShutdown?.hasActiveThread == false, !hasPersistedCodexThreadMetadata(session) {
            // A failed fresh start left a process, but no conversation to reconnect.
            session.codexNeedsReconnect = false
        } else {
            markCodexReconnectNeeded(for: session, source: source)
        }
        if cancelStallWatchdog {
            cancelCodexTabScopedControllerTasks(for: session.tabID)
        } else {
            cancelCodexIdleShutdown(for: session.tabID)
            cancelCodexTransportClosedFallback(for: session.tabID)
        }
        clearCodexControllerRuntimeState(
            for: session,
            cancelEventTask: cancelEventTask,
            preserveFallbackQueue: preserveFallbackQueue
        )
        if !preserveFallbackQueue {
            abandonCodexFallbackQueue(
                session: session,
                reason: "Codex queued follow-up was cancelled because the controller was replaced."
            )
        }
        if !preserveRunID {
            // Force reset: controller invalidation for reconnect is decided
            // synchronously against the expected controller instance.
            AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        }
        if let controllerToShutdown {
            retireCodexController(
                controllerToShutdown,
                tabID: session.tabID,
                source: source,
                includesComputerUse: includesComputerUse,
                beforeShutdown: beforeShutdown
            )
        }
        return true
    }

    /// Spends — at most once per repair cycle — the controller replacement a stuck session-link
    /// catalog projection needs, then re-drives the observer's existing passive snapshot.
    ///
    /// The cycle is opened by the projection reconciler, which is the only place the mismatch is
    /// observable atomically (`AgentSessionLinkCodexCatalogRepair.isStuckProjection`). This
    /// entrypoint only *spends* it, so it is safe to re-enter from repeated higher-revision false
    /// publications and from the winning terminal commit.
    ///
    /// Retiring the process run is the point, not a side effect: `preserveRunID: false` clears the
    /// process run ID while deliberately preserving `codexConversationID`/`codexRolloutPath`, so the
    /// next start resumes the same Codex conversation while `agentSessionLinkPromptContext`'s
    /// cold-bootstrap exception can finally admit a wake. Preserving the run instead would leave the
    /// same false projection gating admission, with no way to reach a successor catalog short of the
    /// route-successor protocol this design exists to avoid.
    func codexRepairSessionLinkCatalogIfQuiescent(for session: AgentTabSession) {
        guard let cycle = session.codexSessionLinkCatalogRepairCycle,
              session.selectedAgent == .codexExec
        else {
            return
        }
        let cycleRunID = session.runID
        // Re-sampled rather than inherited from the open. A cycle opened while the tool was enabled
        // can be spent much later, at a terminal commit that never passes through the projection
        // reconciler's own gate. Disabled oversight alone does not withdraw independently granted
        // session administration; both paths use the same current-surface decision.
        guard linkExecutionRuntime?.agentSessionLinkCatalogRepairIsEnabled(for: session) == true else {
            session.codexSessionLinkCatalogRepairCycle = nil
            logCodex("[AgentModeVM][CodexSessionLinkRepair] closed tab=\(session.tabID) reason=tool-disabled")
            catalogDiagnosticsSink.record(.repairTransition(
                runID: cycleRunID,
                tabID: session.tabID,
                outcome: .closedToolDisabled
            ))
            return
        }
        guard isQuiescentForControllerReplacement(session) else {
            // Leave the cycle pending. The next projection reconciliation or the winning terminal
            // commit re-evaluates it; no task, timer, queue, or new phase is introduced.
            logCodex("[AgentModeVM][CodexSessionLinkRepair] deferred tab=\(session.tabID) reason=not-quiescent")
            return
        }
        switch cycle.state(currentControllerGeneration: session.codexControllerGeneration) {
        case .spent:
            // Computer-use settlement, a feature-state or tool-preference recycle, stream recovery,
            // or any other reconnect already spent this cycle's one replacement. Never invalidate
            // again — only re-drive, because that replacement may have left the session cold with
            // the same passive snapshot still unadmitted.
            //
            // One spent shape is a dead end rather than a recovery: a `preserveRunID: true`
            // reconnect retired the controller but its `ensureCodexNativeSession` never produced a
            // replacement, so the session holds an established run with no provider at all. Nothing
            // will publish a healed catalog for that run, and the established-run gate in
            // `agentSessionLinkPromptContext` keeps failing closed. Retiring the run identity here
            // completes what the cycle was for, using the same host-authoritative reset the
            // pending path performs, without a second controller replacement.
            if session.codexController == nil, session.runID != nil {
                AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                session.codexSessionLinkCatalogRepairCycle = nil
                logCodex("[AgentModeVM][CodexSessionLinkRepair] retired-stranded-run tab=\(session.tabID)")
                catalogDiagnosticsSink.record(.repairTransition(
                    runID: cycleRunID,
                    tabID: session.tabID,
                    outcome: .spentStrandedRunRetired
                ))
            } else {
                logCodex("[AgentModeVM][CodexSessionLinkRepair] consumed tab=\(session.tabID)")
            }
            linkExecutionRuntime?.agentSessionLinkRedriveCurrentPassiveSnapshot(for: session)
        case .pending:
            guard let expectedController = session.codexController else { return }
            // The expected controller is read and compared inside this one synchronous MainActor
            // frame, so the identity check inside the invalidation cannot fail: a `false` return is
            // unreachable in this call shape, and the replacement's own generation rotation spends
            // the cycle.
            invalidateCodexControllerForReconnect(
                session: session,
                expectedController: expectedController,
                source: "session-link-catalog-repair",
                preserveRunID: false
            )
            logCodex("[AgentModeVM][CodexSessionLinkRepair] replaced tab=\(session.tabID)")
            catalogDiagnosticsSink.record(.repairTransition(
                runID: cycleRunID,
                tabID: session.tabID,
                outcome: .spentReplaced
            ))
            linkExecutionRuntime?.agentSessionLinkRedriveCurrentPassiveSnapshot(for: session)
        }
    }

    /// Whether this session provably owns no provider transport, fallback work, or interaction that
    /// a controller replacement would abandon.
    ///
    /// The quiescence gate for anything that retires a Codex controller out from under a session.
    /// Fallback ownership is mandatory rather than advisory: `invalidateCodexControllerForReconnect`
    /// deliberately abandons the queue with the controller, so replacing under fallback ownership
    /// would drop the user's queued text. A terminal commit that has staged its revision but not
    /// finished publishing still owns the run, and the barrier's own `postCommit` re-drives callers
    /// from the safe side of that phase. The Auto-wake transport boundary is the same fence the
    /// tombstone protects (`pendingAutoWakeOwnsTransportBoundary`) — a wake that may already own a
    /// physical call must not have its provider retired underneath it.
    private func isQuiescentForControllerReplacement(_ session: AgentTabSession) -> Bool {
        !session.runState.isActive
            && !session.terminalCommitInProgress
            && !hasPendingCodexInteraction(for: session)
            && session.codexFallbackQueue.isEmpty
            && session.codexFallbackDispatchInFlight == nil
            && session.codexFallbackHookGateOwnerBlocker == nil
            && !session.oversight.pendingAutoWakeOwnsTransportBoundary
    }

    func scheduleCodexTransportClosedFallback(
        for session: AgentTabSession,
        sourceController: any CodexSessionControlling
    ) {
        let tabID = session.tabID
        let runID = session.runID
        guard let runAttemptID = session.activeRunAttemptID else { return }
        let graceIntervalNanos = UInt64(codexTransportClosedRecoveryGraceInterval * 1_000_000_000)
        codexTransportClosedFallbackTasksByTabID.set(
            tabID,
            task: Task { [weak self, weak session] in
                guard let self else { return }
                try? await Task.sleep(nanoseconds: graceIntervalNanos)
                guard !Task.isCancelled else { return }
                guard let session,
                      session.runID == runID,
                      session.activeRunAttemptID == runAttemptID,
                      session.selectedAgent == .codexExec,
                      session.runState.isActive,
                      !self.hasPendingCodexInteraction(for: session),
                      let activeController = session.codexController,
                      Self.sameCodexControllerInstance(activeController, sourceController)
                else {
                    return
                }
                logCodex("[AgentModeVM][CodexRecovery] transport-closed grace expired for tab \(tabID); attempting fallback recovery")
                switch await attemptCodexRecovery(
                    session: session,
                    trigger: .unexpectedStreamEnd,
                    sourceController: sourceController,
                    expectedRunAttemptID: runAttemptID
                ) {
                case .recovered:
                    return
                case .skipped:
                    return
                case let .unrecoverable(errorMessage):
                    guard shouldFinalizeAfterRecovery(
                        session: session,
                        expectedRunID: runID,
                        expectedRunAttemptID: runAttemptID,
                        source: "transport-closed-fallback"
                    ) else { return }
                    await finalizeCodexRun(
                        session,
                        turnStatus: .failed,
                        reason: "transport-closed-fallback",
                        errorMessage: errorMessage,
                        deleteDeferredFilesWhenFailureHasNoInFlight: true
                    )
                }
            }
        )
    }

    func cancelCodexTransportClosedFallback(for tabID: UUID) {
        codexTransportClosedFallbackTasksByTabID.cancel(tabID)
    }

    func stopAllCodexTransportClosedFallbackTasks() {
        codexTransportClosedFallbackTasksByTabID.cancelAll()
    }

    private func publishUnownedStartupFailure(_ message: String, alreadyReported: Bool, session: AgentTabSession) {
        if !alreadyReported {
            session.appendItem(AgentChatItem.error(message, sequenceIndex: session.nextSequenceIndex))
        }
        session.runState = .failed
        setRunningStatus(nil, source: nil, session: session)
        presentationRuntime.setAgentRunActive(session, isActive: false)
    }

    func failCodexStartupBeforeLaunch(
        session: AgentTabSession,
        error: Error,
        reason: String = "workspace-resolution"
    ) async {
        let message = AgentRunExecutionContracts.providerStartupFailureMessage(for: error)
        if session.activeRunOwnership != nil, terminalCommitBarrier != nil {
            await finalizeCodexRun(
                session,
                turnStatus: .failed,
                reason: reason,
                errorMessage: message,
                notifyOnCompleted: false,
                deleteDeferredFilesWhenFailureHasNoInFlight: true
            )
        } else {
            let alreadyReported = session.items.last.map { $0.kind == .error && $0.text == message } ?? false
            publishUnownedStartupFailure(message, alreadyReported: alreadyReported, session: session)
            presentationRuntime.requestUIRefresh(for: session, urgent: true)
            persistenceRuntime?.scheduleSave(for: session)
        }
        #if DEBUG
            if reason == "workspace-resolution", let testWorkspaceResolutionFailurePublicationGate {
                await testWorkspaceResolutionFailurePublicationGate()
            }
        #endif
    }

    /// Fail-closed teardown for a Codex child whose RepoPrompt MCP routing never confirmed before its
    /// first turn (issue #514). The app-server thread has already started, so the live controller is
    /// torn down — leaving no active thread — and the readiness failure is published as the run's
    /// terminal outcome. The message carries the native-start failure prefix so that when control
    /// returns to the send path, its no-active-thread guard treats the failure as already reported and
    /// finalizes without dispatching a first turn or appending a second error.
    private func failCodexStartupForRoutingReadiness(
        session: AgentTabSession,
        error: Error,
        startupDisposition: AgentModeViewModel.CodexNativeStartupDisposition,
        expectedController: any CodexSessionControlling,
        expectedRunID: UUID,
        expectedRunAttemptID: UUID?
    ) async {
        guard session.runID == expectedRunID,
              session.activeRunAttemptID == expectedRunAttemptID,
              session.codexController.map({ Self.sameCodexControllerInstance($0, expectedController) }) == true
        else { return }
        let failurePrefix = Self.codexNativeSessionFailurePrefix(disposition: startupDisposition)
        let message = "\(failurePrefix) \(AgentRunExecutionContracts.providerStartupFailureMessage(for: error))"
        _ = invalidateCodexControllerForReconnect(
            session: session,
            expectedController: expectedController,
            source: "mcp-routing-readiness",
            preserveRunID: true
        )
        // With no active controller the committed tuple itself supplies the next
        // resume candidate; a failed fresh start must not leave a transient reconnect flag.
        session.codexNeedsReconnect = false
        if session.activeRunOwnership != nil, terminalCommitBarrier != nil {
            await finalizeCodexRun(
                session,
                turnStatus: .failed,
                reason: "mcp-routing-readiness",
                errorMessage: message,
                notifyOnCompleted: false,
                deleteDeferredFilesWhenFailureHasNoInFlight: true
            )
        } else {
            let alreadyReported = session.items.last.map {
                $0.kind == .error && Self.isCodexNativeSessionFailureText(
                    $0.text,
                    disposition: startupDisposition
                )
            } ?? false
            publishUnownedStartupFailure(message, alreadyReported: alreadyReported, session: session)
        }
        presentationRuntime.requestUIRefresh(for: session, urgent: true)
        persistenceRuntime?.scheduleSave(for: session)
    }

    private func retireCodexControllerAfterWorkspaceResolutionFailure(
        session: AgentTabSession,
        controller: any CodexSessionControlling
    ) async {
        let includesComputerUse = session.codexControllerFeatureState?.computerUseEnabled == true
        if let activeController = session.codexController,
           Self.sameCodexControllerInstance(activeController, controller)
        {
            cancelCodexThreadNameSync(for: session.tabID)
            cancelCodexTabScopedControllerTasks(for: session.tabID)
            clearCodexControllerRuntimeState(for: session)
            session.pendingCommandRunningFlushTask?.cancel()
            session.pendingCommandRunningFlushTask = nil
            session.pendingCommandRunningByKey.removeAll()
            abandonCodexFallbackQueue(
                session: session,
                reason: "Codex queued follow-up was cancelled because the workspace root became unavailable."
            )
            resetTrackedCodexTurns(session)
            session.codexComputerUseArmingRequestID = nil
            session.pendingCodexComputerUseActivation = nil
            clearCodexPendingInteractions(in: session)
            clearCodexNativeToolLiveness(session)
            let tracking = toolTrackingByTabID.removeValue(forKey: session.tabID)
            retireCodexController(
                controller,
                tabID: session.tabID,
                source: "workspace-resolution-failure",
                includesComputerUse: includesComputerUse,
                beforeShutdown: { await tracking?.stopTracking() }
            )
        } else {
            retireCodexController(
                controller,
                tabID: session.tabID,
                source: "stale-workspace-resolution-failure"
            )
        }
        await awaitCodexControllerRetirement(for: session.tabID)
    }

    /// Request-local bootstrap inputs, retained through recursive controller replacement.
    /// The lease owns registration cleanup; the original Stop fence remains start admission.
    struct StartupRouting {
        let lease: MCPBootstrapLease
        let stopFence: AgentRunStartStopFence
    }

    func captureCodexLaunchInput(for session: AgentTabSession) async throws -> AgentProviderLaunchInput? {
        #if DEBUG
            if routingOwner == nil { return nil }
        #endif
        guard let interactions else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        let command = try interactions.codexHookCommand(for: session)
        guard let host = command.writer.scope.executableHost else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let startup = try await host.captureStartupResources(for: command)
        return try await startup.captureProviderLaunchInput(for: command)
    }

    func ensureCodexNativeSession(
        session: AgentTabSession,
        policyAlreadyInstalled: Bool = false,
        deferPublicationUntilRouting: Bool = false,
        allowMissingRolloutFallback: Bool = true,
        forIdleNativeCompact: Bool = false,
        deferReconnectForCurrentActiveTurn: Bool = false,
        startingNewTurn: Bool = false,
        preserveExistingRunID: Bool = false,
        preserveFallbackQueueForReconnect: Bool = false,
        skipResumeWhenNoPriorCodexHistory: Bool = false,
        semanticRunState: AgentSessionRunState? = nil,
        startupClaimToken: UUID? = nil,
        providerLaunchInput: AgentProviderLaunchInput? = nil,
        startupRouting: StartupRouting? = nil,
        handoverStartup: HandoverStartup? = nil
    ) async {
        guard session.operationAdmissionFailureMessage == nil else { return }
        let managedSessionFence = CodexManagedSessionFence.shared
        let sessionInstallationToken = managedSessionFence.capturePublicationToken()
        guard session.selectedAgent == .codexExec,
              managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken),
              providerLaunchInput?.isCurrent(for: session) != false,
              startupRouting.map({ session.runID == $0.lease.runID && $0.stopFence.permitsStart(of: session) }) != false
        else { return }
        let sessionID = ObjectIdentifier(session)
        let claimToken: UUID
        let ownsClaim: Bool
        if let claim = codexStartupClaimsByTabID[session.tabID], claim.sessionID == sessionID {
            guard startupClaimToken == claim.token else { return }
            claimToken = claim.token
            ownsClaim = false
        } else {
            guard startupClaimToken == nil else { return }
            claimToken = UUID()
            codexStartupClaimsByTabID[session.tabID] = (sessionID, claimToken)
            ownsClaim = true
        }
        defer {
            if ownsClaim, codexStartupClaimsByTabID[session.tabID]?.token == claimToken {
                codexStartupClaimsByTabID.removeValue(forKey: session.tabID)
            }
        }
        // Another caller must not treat an uncommitted controller thread as ready.
        if pendingCodexStartsByTabID[session.tabID]?.sessionID == sessionID {
            return
        }
        // A startup outcome belongs to this attempt, never a later retry.
        session.codexNativeStartupDisposition = nil
        if Self.hasBlockedOversizedResume(session) {
            appendOversizedResumeFailure(to: session)
            return
        }
        let runAttemptIDAtEntry = session.activeRunAttemptID
        let bootstrapStopFenceAtEntry = AgentRunStartStopFence(session: session)
        let effectiveRunState = semanticRunState ?? session.runState
        let compactedThread = compactedCodexThread(for: session)
        func canReconnectAfterCompaction(_ intent: CodexTurnRuntimeState.CompactionReconnect) -> Bool {
            !session.terminalCommitInProgress && (
                !session.runState.isActive || session.activeRunAttemptID != intent.attemptID || preserveFallbackQueueForReconnect
            )
        }
        let reconnectAfterCompaction = compactedThread.map(canReconnectAfterCompaction) ?? false
        let requiredThreadID = compactedThread?.threadID ?? session.matchingCodexWindowResumeThreadID(session.codexWindowResumeThreadID)
        let mayUseFreshThread = allowMissingRolloutFallback && requiredThreadID == nil
        let maySkipResume = skipResumeWhenNoPriorCodexHistory && requiredThreadID == nil
        cancelCodexIdleShutdown(for: session.tabID)

        // A send publishes .running before startup. Tab reattachment and steering also enter
        // here while running, but must keep the current controller until a new turn starts.
        let reconnectForWindow = session.codexContextWindowRequiresReconnect(defaults: preferenceDefaults)
            && (startingNewTurn || preserveFallbackQueueForReconnect || isQuiescentForControllerReplacement(session))
        // A new send may already have published .running. The response to an
        // outstanding approval or input request still belongs to this controller.
        if reconnectForWindow, hasPendingCodexInteraction(for: session) { return }
        if session.codexNeedsReconnect || reconnectAfterCompaction || reconnectForWindow,
           let activeController = session.codexController,
           activeController.hasActiveThread || reconnectForWindow
        {
            guard !deferReconnectForCurrentActiveTurn else {
                logCodex("[AgentModeVM][CodexReconnect] deferring reconnect for tab \(session.tabID) until the active Codex thread goes idle")
                if let runID = session.runID {
                    await ensureCodexToolTrackingForReadySessionIfNeeded(for: session, runID: runID)
                }
                return
            }
            if reconnectForWindow { session.codexWindowResumeThreadID = session.codexWindowResumeCandidateThreadID }
            if invalidateCodexControllerForReconnect(
                session: session,
                expectedController: activeController,
                source: reconnectForWindow ? "context-window-change" : "idle-controller-reconnect",
                preserveRunID: startupRouting != nil,
                preserveFallbackQueue: preserveFallbackQueueForReconnect
            ) {
                await ensureCodexNativeSession(
                    session: session,
                    policyAlreadyInstalled: policyAlreadyInstalled,
                    deferPublicationUntilRouting: deferPublicationUntilRouting,
                    allowMissingRolloutFallback: mayUseFreshThread,
                    forIdleNativeCompact: forIdleNativeCompact,
                    preserveFallbackQueueForReconnect: preserveFallbackQueueForReconnect,
                    skipResumeWhenNoPriorCodexHistory: false,
                    semanticRunState: semanticRunState,
                    startupClaimToken: claimToken,
                    providerLaunchInput: providerLaunchInput,
                    startupRouting: startupRouting,
                    handoverStartup: handoverStartup
                )
                return
            }
        }

        var currentTaskLabelKind = session.mcpControlContext?.taskLabelKind
        var controllerPermissionProfile = session.permissionProfile
        var runtimeWorkspacePaths: CodexRuntimeWorkspacePaths
        do {
            runtimeWorkspacePaths = try providerLaunchInput.map { try $0.codexWorkspacePaths(for: session) }
                ?? runtimeWorkspacePathsProvider(session)
        } catch {
            let controllerToShutdown = session.codexController
            await failCodexStartupBeforeLaunch(session: session, error: error)
            if let controllerToShutdown {
                await retireCodexControllerAfterWorkspaceResolutionFailure(
                    session: session,
                    controller: controllerToShutdown
                )
            }
            return
        }
        let wantsGoalSupport = CodexGoalSupport.isEnabled
        let wantsReasoningSummaries = CodexReasoningSummaries.isEnabled
        let wantsMemories = CodexMemories.isEnabled
        let wantsCapabilities = codexCapabilitiesForLaunch(session.isMCPRelated)
        let computerUseActivationID = session.pendingCodexComputerUseActivation?.id
        var wantsComputerUse: Bool
        do {
            wantsComputerUse = try await computerUseForNextTurn(session: session)
        } catch {
            guard session.activeRunAttemptID == runAttemptIDAtEntry,
                  managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken),
                  providerLaunchInput?.isCurrent(for: session) != false else { return }
            _ = invalidateCodexControllerForReconnect(session: session, expectedController: session.codexController, source: "computer-use-admission")
            await failCodexStartupBeforeLaunch(session: session, error: error, reason: "computer-use-admission")
            return
        }
        guard session.selectedAgent == .codexExec,
              session.activeRunAttemptID == runAttemptIDAtEntry,
              managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken),
              providerLaunchInput?.isCurrent(for: session) != false else { return }
        var desiredFeatureState = AgentTabSession.CodexControllerFeatureState(
            computerUseEnabled: wantsComputerUse,
            goalSupportEnabled: wantsGoalSupport,
            reasoningSummariesEnabled: wantsReasoningSummaries,
            memoriesEnabled: wantsMemories,
            capabilities: wantsComputerUse ? .computerUse : wantsCapabilities
        )
        if let existingController = session.codexController,
           session.codexControllerFeatureState != desiredFeatureState
        {
            _ = invalidateCodexControllerForReconnect(
                session: session,
                expectedController: existingController,
                source: codexFeatureReconnectSource(
                    previous: session.codexControllerFeatureState,
                    desired: desiredFeatureState
                ),
                preserveRunID: startupRouting != nil
            )
        }
        // A controller with no recorded pair keys as nil/nil — the shape of a session without
        // any workspace — so it is only replaced when the runtime pair actually differs.
        if let existingController = session.codexController,
           session.codexControllerWorkspacePaths ?? .uniform(nil) != runtimeWorkspacePaths
        {
            _ = invalidateCodexControllerForReconnect(
                session: session,
                expectedController: existingController,
                source: "workspace-path-change",
                preserveRunID: startupRouting != nil
            )
        }
        if let existingController = session.codexController,
           let existingProfile = session.codexControllerPermissionProfile,
           existingProfile != controllerPermissionProfile || session.codexControllerTaskLabelKind != currentTaskLabelKind
        {
            let source = existingProfile != controllerPermissionProfile
                ? "permission-profile-change"
                : "task-label-kind-change"
            _ = invalidateCodexControllerForReconnect(
                session: session,
                expectedController: existingController,
                source: source,
                preserveRunID: startupRouting != nil
            )
        }

        let runID: UUID = {
            if preserveExistingRunID || startupRouting != nil, let existingRunID = session.runID {
                return existingRunID
            }
            if let existingController = session.codexController {
                _ = existingController
                if let existingRunID = session.runID {
                    return existingRunID
                }
            }
            return AgentModeProcessRunIdentity.startFreshProcessRun(for: session)
        }()

        let computerUseStartupStopFence = AgentRunStartStopFence(session: session)
        func computerUseStartupIsCurrent(_ controller: any CodexSessionControlling) async -> Bool {
            guard providerLaunchInput?.isCurrent(for: session) != false,
                  startupRouting.map({ $0.stopFence.permitsStart(of: session)
                          && session.runID == $0.lease.runID && session.activeRunAttemptID == runAttemptIDAtEntry
                          && session.codexController.map(ObjectIdentifier.init) == ObjectIdentifier(controller)
                          && session.selectedAgent == .codexExec && !Task.isCancelled
                          && managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken)
                  }) != false else { return false }
            if computerUseActivationID != nil {
                guard computerUseStartupStopFence.permitsStart(of: session),
                      session.runID == runID, session.activeRunAttemptID == runAttemptIDAtEntry else { return false }
            }
            guard await validateCodexComputerUseScope(session: session, controller: controller, activationID: computerUseActivationID) else { return false }
            return providerLaunchInput?.isCurrent(for: session) != false
                && startupRouting.map { $0.stopFence.permitsStart(of: session)
                    && session.runID == $0.lease.runID && session.activeRunAttemptID == runAttemptIDAtEntry
                    && session.codexController.map(ObjectIdentifier.init) == ObjectIdentifier(controller)
                    && session.selectedAgent == .codexExec && !Task.isCancelled
                    && managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken)
                } != false
                && (
                    computerUseActivationID == nil
                        || (
                            computerUseStartupStopFence.permitsStart(of: session)
                                && session.runID == runID && session.activeRunAttemptID == runAttemptIDAtEntry
                        )
                )
        }

        func prepareCodexController() async -> (any CodexSessionControlling)? {
            await awaitCodexControllerRetirement(for: session.tabID)
            guard session.selectedAgent == .codexExec,
                  session.runID == runID,
                  session.activeRunAttemptID == runAttemptIDAtEntry,
                  managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken),
                  providerLaunchInput?.isCurrent(for: session) != false,
                  startupRouting?.stopFence.permitsStart(of: session) != false
            else {
                logCodex("[AgentModeVM][CodexRetirement] replacement abandoned after state changed tab=\(session.tabID) run=\(runID)")
                return nil
            }

            let refreshedWorkspacePaths: CodexRuntimeWorkspacePaths
            do {
                refreshedWorkspacePaths = try providerLaunchInput.map { try $0.codexWorkspacePaths(for: session) }
                    ?? runtimeWorkspacePathsProvider(session)
            } catch {
                let controllerToShutdown = session.codexController
                await failCodexStartupBeforeLaunch(session: session, error: error)
                if let controllerToShutdown {
                    await retireCodexControllerAfterWorkspaceResolutionFailure(
                        session: session,
                        controller: controllerToShutdown
                    )
                }
                return nil
            }
            let refreshedTaskLabelKind = session.mcpControlContext?.taskLabelKind
            let refreshedPermissionProfile = session.permissionProfile
            let refreshedWantsComputerUse: Bool
            do {
                refreshedWantsComputerUse = try await computerUseForNextTurn(session: session)
                if computerUseActivationID != nil,
                   !refreshedWantsComputerUse || session.pendingCodexComputerUseActivation?.id != computerUseActivationID
                {
                    throw CodexAppServerClient.ClientError.executableUnavailable(CodexComputerUseWorkflow.ineligibleMessage)
                }
            } catch {
                guard session.runID == runID, session.activeRunAttemptID == runAttemptIDAtEntry,
                      managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken),
                      providerLaunchInput?.isCurrent(for: session) != false else { return nil }
                _ = invalidateCodexControllerForReconnect(session: session, expectedController: session.codexController, source: "computer-use-admission")
                await failCodexStartupBeforeLaunch(session: session, error: error, reason: "computer-use-admission")
                return nil
            }
            guard session.selectedAgent == .codexExec, session.runID == runID,
                  session.activeRunAttemptID == runAttemptIDAtEntry,
                  managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken),
                  providerLaunchInput?.isCurrent(for: session) != false,
                  startupRouting?.stopFence.permitsStart(of: session) != false else { return nil }
            let refreshedFeatureState = AgentTabSession.CodexControllerFeatureState(
                computerUseEnabled: refreshedWantsComputerUse,
                goalSupportEnabled: CodexGoalSupport.isEnabled,
                reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled,
                memoriesEnabled: CodexMemories.isEnabled,
                capabilities: refreshedWantsComputerUse ? .computerUse : codexCapabilitiesForLaunch(session.isMCPRelated)
            )

            if let existingController = session.codexController,
               session.codexControllerWorkspacePaths ?? .uniform(nil) != refreshedWorkspacePaths
               || session.codexControllerPermissionProfile != refreshedPermissionProfile
               || session.codexControllerTaskLabelKind != refreshedTaskLabelKind
               || session.codexControllerFeatureState != refreshedFeatureState
            {
                guard invalidateCodexControllerForReconnect(
                    session: session,
                    expectedController: existingController,
                    source: "state-change-during-controller-retirement",
                    preserveRunID: true
                ) else {
                    return nil
                }
                return await prepareCodexController()
            }

            runtimeWorkspacePaths = refreshedWorkspacePaths
            currentTaskLabelKind = refreshedTaskLabelKind
            controllerPermissionProfile = refreshedPermissionProfile
            wantsComputerUse = refreshedWantsComputerUse
            desiredFeatureState = refreshedFeatureState

            if session.codexController == nil {
                let contextWindowSelection = session.codexContextWindowForBinding(current: CodexContextWindowPreferences.selection(defaults: preferenceDefaults))
                let controller = codexControllerFactory(
                    runID,
                    session.tabID,
                    windowID,
                    runtimeWorkspacePaths,
                    controllerPermissionProfile,
                    currentTaskLabelKind,
                    wantsComputerUse,
                    desiredFeatureState.capabilities,
                    contextWindowSelection
                )
                guard managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken),
                      providerLaunchInput?.isCurrent(for: session) != false
                else {
                    logCodex("[AgentModeVM][CodexLogout] retiring controller created after managed sign-out invalidated its session token tab=\(session.tabID)")
                    await controller.shutdown()
                    return nil
                }
                session.codexController = controller
                session.codexControllerPermissionProfile = controllerPermissionProfile
                session.codexControllerTaskLabelKind = currentTaskLabelKind
                session.codexControllerWorkspacePaths = runtimeWorkspacePaths
                session.codexControllerContextWindow = contextWindowSelection
                session.codexControllerFeatureState = desiredFeatureState
            }
            guard let controller = session.codexController,
                  managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken),
                  providerLaunchInput?.isCurrent(for: session) != false
            else { return nil }
            if let startupRouting {
                let lease = startupRouting.lease
                let generation = session.codexControllerGeneration
                var receipts = await lease.originatingRoutingCleanupReceipts()
                guard session.selectedAgent == .codexExec, session.runID == lease.runID,
                      session.activeRunAttemptID == runAttemptIDAtEntry,
                      session.codexControllerGeneration == generation,
                      session.codexController.map(ObjectIdentifier.init) == ObjectIdentifier(controller),
                      startupRouting.stopFence.permitsStart(of: session), !Task.isCancelled,
                      managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken),
                      providerLaunchInput?.isCurrent(for: session) != false
                else {
                    await lease.failAndCleanup()
                    return nil
                }
                if receipts?.isEmpty == true {
                    // Retirement joined the old controller's exact cleanup. Re-arm the same
                    // originating lease before starting this replacement, including auth retries.
                    guard await lease.reinstallPolicyForReplacementProcess() else {
                        await lease.failAndCleanup()
                        return nil
                    }
                    receipts = await lease.originatingRoutingCleanupReceipts()
                }
                guard session.selectedAgent == .codexExec, session.runID == lease.runID,
                      session.activeRunAttemptID == runAttemptIDAtEntry,
                      session.codexControllerGeneration == generation,
                      session.codexController.map(ObjectIdentifier.init) == ObjectIdentifier(controller),
                      startupRouting.stopFence.permitsStart(of: session), !Task.isCancelled,
                      managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken),
                      providerLaunchInput?.isCurrent(for: session) != false,
                      let receipts, !receipts.isEmpty,
                      receipts.allSatisfy({ controller.retainRoutingCleanup($0) })
                else {
                    await lease.failAndCleanup()
                    return nil
                }
            }
            controller.ensureEventsStreamReady()
            if session.codexEventTask == nil || session.codexEventTaskRunID != runID {
                session.codexEventTask?.cancel()
                logCodex("[AgentModeVM] Setting up codex event listener task")
                // Capture run identity at task start for stale-task protection.
                let taskRunID = runID
                session.codexEventTaskRunID = taskRunID
                session.codexEventTask = Task { [weak self, weak session] in
                    guard let self, let session else {
                        return
                    }
                    logCodex("[AgentModeVM] Event task: starting to iterate controller.events")
                    let coalescedEvents = AgentStreamEventCoalescer.batches(
                        of: controller.events,
                        isCoalescable: AgentStreamEventCoalescer.isCoalescableCodexEvent,
                        merge: AgentStreamEventCoalescer.mergeCodexEvent
                    )
                    eventLoop: for await batch in coalescedEvents {
                        for event in batch {
                            guard !Task.isCancelled else { break eventLoop }
                            // Guard against stale events from a previous run reaching a new session.
                            guard session.runID == taskRunID else { break eventLoop }
                            guard let activeController = session.codexController,
                                  Self.sameCodexControllerInstance(activeController, controller)
                            else {
                                break eventLoop
                            }
                            logCodex("[AgentModeVM] Event task: received event \(event)")
                            await handleCodexNativeEvent(event, session: session, sourceController: controller, dispatchedOnEventTask: true)
                            // Recovery may have replaced this controller; leave the retired stream.
                            guard let activeController = session.codexController,
                                  Self.sameCodexControllerInstance(activeController, controller)
                            else {
                                break eventLoop
                            }
                        }
                    }
                    logCodex("[AgentModeVM] Event task: events stream ended")

                    // --- Stream ended without an explicit terminal event ---
                    // If the task was cancelled (intentional teardown) or run has moved on, do nothing.
                    guard !Task.isCancelled else { return }
                    guard session.runID == taskRunID else { return }
                    // A controller replacement (reconnect, managed-auth recovery) installs a new
                    // listener; a torn-down listener must not run stream-end recovery for it.
                    guard let activeController = session.codexController,
                          Self.sameCodexControllerInstance(activeController, controller)
                    else {
                        return
                    }

                    cancelCodexTransportClosedFallback(for: session.tabID)
                    guard session.runState.isActive else {
                        guard invalidateCodexControllerForReconnect(
                            session: session,
                            expectedController: controller,
                            source: "unexpected-stream-end",
                            cancelEventTask: false
                        ) else {
                            return
                        }
                        presentationRuntime.requestUIRefresh(for: session, urgent: true)
                        persistenceRuntime?.scheduleSave(for: session)
                        return
                    }

                    if hasPendingCodexInteraction(for: session) {
                        logCodex("[AgentModeVM][CodexRecovery] events stream ended while Codex interaction is pending for tab \(session.tabID); preserving pending UI and restarting listener")
                        session.codexEventTask = nil
                        session.codexEventTaskRunID = nil
                        AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
                        presentationRuntime.requestUIRefresh(for: session, urgent: true)
                        mcpRuntime?.handleObservedMCPStateChange(for: session)
                        await ensureCodexNativeSession(
                            session: session,
                            policyAlreadyInstalled: true,
                            preserveExistingRunID: true,
                            providerLaunchInput: providerLaunchInput,
                            startupRouting: startupRouting
                        )
                        return
                    }

                    guard let recoveryRunAttemptID = session.activeRunAttemptID else { return }
                    switch await attemptCodexRecovery(
                        session: session,
                        trigger: .unexpectedStreamEnd,
                        sourceController: controller,
                        expectedRunAttemptID: recoveryRunAttemptID
                    ) {
                    case .recovered:
                        return
                    case .skipped:
                        return
                    case let .unrecoverable(errorMessage):
                        guard shouldFinalizeAfterRecovery(
                            session: session,
                            expectedRunID: taskRunID,
                            expectedRunAttemptID: recoveryRunAttemptID,
                            source: "unexpected-stream-end"
                        ) else { return }
                        await finalizeCodexRun(
                            session,
                            turnStatus: .failed,
                            reason: "unexpected-stream-end",
                            errorMessage: errorMessage,
                            deleteDeferredFilesWhenFailureHasNoInFlight: true
                        )
                    }
                }
            }
            return controller
        }
        guard let preparedController = await prepareCodexController(),
              await computerUseStartupIsCurrent(preparedController) else { return }

        let hasActiveThread = session.codexController?.hasActiveThread == true

        let requiresTransportStart = !hasActiveThread || session.codexNeedsReconnect
        let shouldBootstrapSessionInitialization = effectiveRunState.isActive
            || forIdleNativeCompact
            || requiresTransportStart
        let hasLiveRunRoute = await shouldManageCodexTooling
            ? (ServerNetworkManager.shared.authoritativeRunCatalogRouteToken(
                runID: runID,
                windowID: windowID,
                tabID: session.tabID
            ) != nil)
            : true
        guard await computerUseStartupIsCurrent(preparedController) else { return }
        let shouldForceReconnectForMissingLiveRoute = shouldManageCodexTooling
            && shouldBootstrapSessionInitialization
            && hasActiveThread
            && !requiresTransportStart
            && !hasLiveRunRoute
            // An active compacted turn can still have provider interactions. Ordinary
            // re-adoption must reattach its listener and leave that controller in place.
            && (compactedCodexThread(for: session).map(canReconnectAfterCompaction) ?? true)
        if shouldForceReconnectForMissingLiveRoute {
            logCodex("[AgentModeVM][CodexReconnect] forcing reconnect for tab \(session.tabID) because run \(runID) has cached tool policy but no live MCP route")
            let expectedController = session.codexController
            _ = invalidateCodexControllerForReconnect(
                session: session,
                expectedController: expectedController,
                source: "missing-live-route",
                preserveRunID: startupRouting != nil,
                preserveFallbackQueue: preserveFallbackQueueForReconnect
            )
            await ensureCodexNativeSession(
                session: session,
                policyAlreadyInstalled: policyAlreadyInstalled,
                deferPublicationUntilRouting: deferPublicationUntilRouting,
                allowMissingRolloutFallback: mayUseFreshThread,
                forIdleNativeCompact: forIdleNativeCompact,
                preserveFallbackQueueForReconnect: preserveFallbackQueueForReconnect,
                skipResumeWhenNoPriorCodexHistory: maySkipResume,
                semanticRunState: semanticRunState,
                startupClaimToken: claimToken,
                providerLaunchInput: providerLaunchInput,
                startupRouting: startupRouting,
                handoverStartup: handoverStartup
            )
            return
        }
        // Cold native compact needs the same PID-owned policy before required MCP discovery.
        // Its control-plane resume may become ready while idle; compaction claims an active
        // attempt only after routing and the final compaction admission check succeed.
        let shouldInstallPolicy = shouldManageCodexTooling
            && startupRouting == nil
            && shouldBootstrapSessionInitialization
            && (!policyAlreadyInstalled || !deferPublicationUntilRouting)
            && requiresTransportStart
        let shouldWaitForRouting = requiresTransportStart
        if shouldInstallPolicy {
            if forIdleNativeCompact {
                guard session.runID == runID,
                      session.activeRunAttemptID == runAttemptIDAtEntry
                else { return }
            }
            let startupController = session.codexController
            let startupControllerID = startupController.map(ObjectIdentifier.init)
            let startupControllerGeneration = session.codexControllerGeneration
            let routingStateOwner: (@MainActor @Sendable () -> Bool)? = if forIdleNativeCompact {
                { [weak session] in
                    guard let session, session.runID == runID, session.codexController != nil else { return true }
                    return session.codexControllerGeneration == startupControllerGeneration
                        && session.codexController.map(ObjectIdentifier.init) == startupControllerID
                }
            } else {
                nil
            }
            let allowsAgentExternalControlTools = session.mcpControlContext != nil && session.parentSessionID == nil
            guard let initialLease = makeCodexRunLease(
                tabID: session.tabID,
                runID: runID,
                taskLabelKind: session.mcpControlContext?.taskLabelKind,
                allowsAgentExternalControlTools: allowsAgentExternalControlTools,
                routingStateOwner: routingStateOwner,
                reusingController: startupController
            ) else { return }
            let lease = initialLease
            func cleanupIdleCompactStartup() async {
                let originalControllerInstalled = session.codexControllerGeneration == startupControllerGeneration
                    && session.codexController.map(ObjectIdentifier.init) == startupController.map(ObjectIdentifier.init)
                let hasSameRunSuccessor = session.runID == runID
                    && session.codexController != nil && !originalControllerInstalled
                if originalControllerInstalled, let startupController {
                    _ = invalidateCodexControllerForReconnect(
                        session: session, expectedController: startupController,
                        source: "idle-compact-resume-failed", preserveRunID: true
                    )
                } else if let startupController,
                          session.codexController.map(ObjectIdentifier.init) != ObjectIdentifier(startupController)
                {
                    retireCodexController(startupController, tabID: session.tabID, source: "superseded-idle-compact-resume")
                }
                if hasSameRunSuccessor {
                    await lease.releaseGateForDeferredRouting()
                } else {
                    // The startup claim remains held through revocation; normal send/compact
                    // cannot install a successor policy until this cleanup has settled.
                    await lease.failAndCleanup()
                    await awaitCodexControllerRetirement(for: session.tabID)
                }
            }
            let acquired = await lease.acquire()
            guard acquired else {
                if forIdleNativeCompact { await cleanupIdleCompactStartup() }
                return
            }
            let originatingReceipts = await lease.originatingRoutingCleanupReceipts()
            if let receipts = originatingReceipts {
                guard bootstrapStopFenceAtEntry.permitsStart(of: session),
                      !receipts.isEmpty, let startupController,
                      receipts.allSatisfy({ startupController.retainRoutingCleanup($0) })
                else {
                    await lease.failAndCleanup()
                    return
                }
            }

            guard await computerUseStartupIsCurrent(preparedController) else {
                await lease.failAndCleanup()
                return
            }
            await lease.providerInitializationStarted(provider: AgentProviderKind.codexExec.rawValue)
            let routingReadinessResumeCandidate = session.codexResumeCandidate(skipResumeWhenNoPriorCodexHistory: maySkipResume)
            let routingReadinessAttemptedResume = Self.isCodexResumeAttempt(routingReadinessResumeCandidate)
            if forIdleNativeCompact {
                guard session.runID == runID,
                      session.activeRunAttemptID == runAttemptIDAtEntry,
                      session.codexControllerGeneration == startupControllerGeneration,
                      session.codexController.map(ObjectIdentifier.init) == startupController.map(ObjectIdentifier.init)
                else {
                    await cleanupIdleCompactStartup()
                    return
                }
            }
            session.codexNativeStartupDisposition = nil
            await ensureCodexNativeSession(
                session: session,
                policyAlreadyInstalled: true,
                deferPublicationUntilRouting: true,
                allowMissingRolloutFallback: mayUseFreshThread,
                forIdleNativeCompact: forIdleNativeCompact,
                preserveFallbackQueueForReconnect: preserveFallbackQueueForReconnect,
                skipResumeWhenNoPriorCodexHistory: maySkipResume,
                semanticRunState: semanticRunState,
                startupClaimToken: claimToken,
                providerLaunchInput: providerLaunchInput,
                startupRouting: originatingReceipts == nil ? nil : StartupRouting(lease: lease, stopFence: bootstrapStopFenceAtEntry),
                handoverStartup: handoverStartup
            )

            let pendingStart = pendingCodexStartsByTabID[session.tabID]
            let routingReadinessStartupDisposition = pendingStart?.result.disposition
                ?? (routingReadinessAttemptedResume ? .resumed : .fresh)
            let providerReady = (effectiveRunState.isActive || forIdleNativeCompact)
                && pendingStart?.sessionID == ObjectIdentifier(session)
                && pendingStart?.runID == runID
                && pendingStart?.runAttemptID == runAttemptIDAtEntry
                && session.codexController.map(ObjectIdentifier.init) == pendingStart?.controllerID
                && session.codexController?.hasActiveThread == true
            await lease.providerInitializationCompleted(
                provider: AgentProviderKind.codexExec.rawValue,
                outcome: providerReady ? "ready" : (Task.isCancelled ? "cancelled" : "failed")
            )
            guard providerReady,
                  let pendingStart,
                  let expectedController = session.codexController,
                  session.runID == runID,
                  session.activeRunAttemptID == runAttemptIDAtEntry,
                  session.codexControllerGeneration == pendingStart.controllerGeneration
            else {
                if forIdleNativeCompact {
                    discardPendingCodexStart(for: session, controllerID: startupControllerID)
                    await cleanupIdleCompactStartup()
                    return
                }
                // A provider response with no owning startup is not a routable session.
                discardPendingCodexStart(for: session)
                if let pendingStart,
                   let controller = session.codexController
                {
                    retireUncommittedCodexControllerIfInstalled(
                        for: session,
                        pending: pendingStart,
                        controller: controller,
                        source: "uncommitted-start-not-ready"
                    )
                }
                await lease.failAndRelease()
                return
            }

            let expectedControllerID = pendingStart.controllerID
            if shouldWaitForRouting {
                // The committed connection belongs to this startup lease, not the window census.
                // Keep the compatibility validator only for originless legacy leases.
                let registration = await lease.originatingRoutingCleanupReceipts()?.last
                func validateRoutingProcess() async -> Bool {
                    guard let routingOwner else {
                        return await routeOwnerValidator(expectedController, runID, windowID, session.tabID)
                    }
                    guard let registration, registration.routeOwner === routingOwner,
                          let pid = await expectedController.routingProcessID() else { return false }
                    return await ServerNetworkManager.shared.isRunRouteAuthoritativelyCommitted(
                        runID: runID, windowID: windowID, tabID: session.tabID,
                        expectedAgentPID: pid, registration: registration
                    )
                }
                do {
                    try await lease.requireRouting(
                        timeoutMs: codexLeaseRoutingTimeoutMs,
                        beforeRoutingCleanup: { [weak self, weak session] in
                            guard let self, let session,
                                  !Task.isCancelled,
                                  session.runID == runID,
                                  session.activeRunAttemptID == runAttemptIDAtEntry,
                                  session.codexController.map(ObjectIdentifier.init) == expectedControllerID,
                                  session.codexControllerGeneration == pendingStart.controllerGeneration,
                                  managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken),
                                  providerLaunchInput?.isCurrent(for: session) != false
                            else { return false }
                            guard let linkExecutionRuntime else { return false }
                            let readiness = await linkExecutionRuntime.qualifyProviderInputRoute(for: session)
                            guard readiness.allowsDispatch else { return false }
                            // Validate inside the lease boundary: a stale .routed outcome
                            // cannot retain an unconsumed policy for another process.
                            let routeBelongsToController = await validateRoutingProcess()
                            return !Task.isCancelled
                                && routeBelongsToController
                                && linkExecutionRuntime.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: readiness)
                                && session.runID == runID
                                && session.activeRunAttemptID == runAttemptIDAtEntry
                                && session.codexController.map(ObjectIdentifier.init) == expectedControllerID
                                && session.codexControllerGeneration == pendingStart.controllerGeneration
                                && managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken)
                                && providerLaunchInput?.isCurrent(for: session) != false
                        }
                    )
                    guard await computerUseStartupIsCurrent(expectedController) else {
                        discardPendingCodexStart(for: session, controllerID: expectedControllerID)
                        await lease.failAndCleanup()
                        return
                    }
                    // Scope validation suspends after the lease's final route check. Revalidate
                    // that exact process/run route before publishing a companion-enabled thread.
                    if computerUseActivationID != nil {
                        let readiness = await linkExecutionRuntime?.qualifyProviderInputRoute(for: session) ?? .unavailable
                        let routeIsOwned = await validateRoutingProcess()
                        guard !Task.isCancelled, computerUseStartupStopFence.permitsStart(of: session), routeIsOwned,
                              session.runID == runID, session.activeRunAttemptID == runAttemptIDAtEntry,
                              session.codexController.map(ObjectIdentifier.init) == expectedControllerID,
                              session.codexControllerGeneration == pendingStart.controllerGeneration,
                              session.pendingCodexComputerUseActivation?.id == computerUseActivationID,
                              computerUseAdmissionMessage(session: session) == nil,
                              linkExecutionRuntime?.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: readiness) == true
                        else {
                            discardPendingCodexStart(for: session, controllerID: expectedControllerID)
                            await lease.failAndCleanup()
                            if session.runID == runID, session.activeRunAttemptID == runAttemptIDAtEntry,
                               session.codexController.map(ObjectIdentifier.init) == expectedControllerID,
                               session.pendingCodexComputerUseActivation?.id == computerUseActivationID
                            {
                                session.codexComputerUseArmingRequestID = nil
                                session.pendingCodexComputerUseActivation = nil
                            }
                            await failCodexStartupForRoutingReadiness(
                                session: session, error: CodexAppServerClient.ClientError.invalidResponse,
                                startupDisposition: routingReadinessStartupDisposition,
                                expectedController: expectedController, expectedRunID: runID,
                                expectedRunAttemptID: runAttemptIDAtEntry
                            )
                            retireUncommittedCodexControllerIfInstalled(for: session, pending: pendingStart, controller: expectedController, source: "computer-use-stale-route")
                            return
                        }
                    }
                    guard managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken),
                          providerLaunchInput?.isCurrent(for: session) != false,
                          commitPendingCodexStart(for: session, runID: runID)
                    else {
                        discardPendingCodexStart(for: session, controllerID: expectedControllerID)
                        if !Task.isCancelled {
                            await failCodexStartupForRoutingReadiness(
                                session: session,
                                error: CodexAppServerClient.ClientError.invalidResponse,
                                startupDisposition: routingReadinessStartupDisposition,
                                expectedController: expectedController,
                                expectedRunID: runID,
                                expectedRunAttemptID: runAttemptIDAtEntry
                            )
                        }
                        retireUncommittedCodexControllerIfInstalled(
                            for: session,
                            pending: pendingStart,
                            controller: expectedController,
                            source: "uncommitted-routing-or-attempt"
                        )
                        if forIdleNativeCompact { await cleanupIdleCompactStartup() }
                        return
                    }
                    await ensureCodexToolTrackingForReadySessionIfNeeded(for: session, runID: runID)
                    return
                } catch is CancellationError {
                    // Cancellation cannot publish a staged reference even if the provider
                    // already reported an active thread.
                    discardPendingCodexStart(for: session, controllerID: expectedControllerID)
                    retireUncommittedCodexControllerIfInstalled(
                        for: session,
                        pending: pendingStart,
                        controller: expectedController,
                        source: "mcp-routing-cancelled"
                    )
                    logCodex("[AgentModeVM][CodexBootstrap] routing wait cancelled for tab \(session.tabID) run \(runID)")
                } catch {
                    // Fail closed: RepoPrompt MCP routing was never confirmed for this run, so the
                    // child cannot be trusted to hold RepoPrompt tools and must not reach its first
                    // turn. requireRouting has released the gate and any still-owned policy and routing
                    // waiter; tear down the started thread and publish the readiness failure as the
                    // run's terminal outcome so the parent sees a failed start instead of a tool-less
                    // child.
                    logCodex("[AgentModeVM][CodexBootstrap] routing wait failed for tab \(session.tabID) run \(runID): \(error)")
                    discardPendingCodexStart(for: session, controllerID: expectedControllerID)
                    await failCodexStartupForRoutingReadiness(
                        session: session,
                        error: error,
                        startupDisposition: routingReadinessStartupDisposition,
                        expectedController: expectedController,
                        expectedRunID: runID,
                        expectedRunAttemptID: runAttemptIDAtEntry
                    )
                    retireUncommittedCodexControllerIfInstalled(
                        for: session,
                        pending: pendingStart,
                        controller: expectedController,
                        source: "uncommitted-routing-failure"
                    )
                }
            } else {
                discardPendingCodexStart(for: session, controllerID: pendingStart.controllerID)
                retireUncommittedCodexControllerIfInstalled(
                    for: session,
                    pending: pendingStart,
                    controller: expectedController,
                    source: "uncommitted-no-routing-wait"
                )
                await lease.releaseWithoutRoutingWait()
            }
            if forIdleNativeCompact { await cleanupIdleCompactStartup() }
            return
        }
        guard requiresTransportStart else {
            guard let controller = session.codexController,
                  await validateCodexComputerUseScope(session: session, controller: controller, activationID: computerUseActivationID) else { return }
            await ensureCodexToolTrackingForReadySessionIfNeeded(for: session, runID: runID)
            return
        }

        let preferenceGenerationAtStart = session.codexToolPreferencesGeneration
        let selection = effectiveCodexSelection(for: session)
        let basePrompt = SystemPromptService.agentModePrompt(
            agentKind: .codexExec,
            taskLabelKind: session.mcpControlContext?.taskLabelKind,
            codeMapsDisabled: GlobalSettingsStore.shared.globalCodeMapsDisabled()
        )
        let developerInstructions = Self.codexDeveloperInstructionPlan(for: session)
        let resumeCandidate = session.codexResumeCandidate(skipResumeWhenNoPriorCodexHistory: maySkipResume)
        let existingRef = resumeCandidate
        guard let startController = session.codexController else { return }
        let controllerGenerationAtStart = session.codexControllerGeneration
        guard await computerUseStartupIsCurrent(startController) else { return }
        do {
            let startResult = try await startCodexNativeSession(
                controller: startController,
                existingRef: existingRef,
                baseInstructions: basePrompt,
                developerInstructions: developerInstructions,
                model: selection.model,
                reasoningEffort: selection.reasoningEffort,
                serviceTier: selection.serviceTier,
                allowMissingRolloutFallback: mayUseFreshThread,
                requiredResumeThreadID: requiredThreadID,
                beforeStart: { await computerUseStartupIsCurrent(startController) }
            )
            guard await computerUseStartupIsCurrent(startController) else { return }
            if deferPublicationUntilRouting {
                guard stageCodexNativeSessionStartResult(
                    startResult,
                    for: session,
                    preferenceGeneration: preferenceGenerationAtStart,
                    runID: runID,
                    runAttemptID: runAttemptIDAtEntry,
                    controller: startController
                ) else {
                    _ = invalidateCodexControllerForReconnect(
                        session: session,
                        expectedController: startController,
                        source: "stale-uncommitted-start",
                        preserveRunID: true
                    )
                    return
                }
            } else {
                guard session.runID == runID,
                      session.activeRunAttemptID == runAttemptIDAtEntry,
                      session.codexController.map({ Self.sameCodexControllerInstance($0, startController) }) == true
                else { return }
                applyCodexNativeSessionStartResult(
                    startResult,
                    to: session,
                    preferenceGenerationAtStart: preferenceGenerationAtStart
                )
                await ensureCodexToolTrackingForReadySessionIfNeeded(for: session, runID: runID)
            }
        } catch {
            if forIdleNativeCompact {
                guard session.runID == runID,
                      session.activeRunAttemptID == runAttemptIDAtEntry,
                      session.codexControllerGeneration == controllerGenerationAtStart,
                      session.codexController.map({ Self.sameCodexControllerInstance($0, startController) }) == true
                else { return }
            }
            if computerUseActivationID != nil {
                guard session.pendingCodexComputerUseActivation?.id == computerUseActivationID,
                      session.runID == runID, session.activeRunAttemptID == runAttemptIDAtEntry,
                      session.codexController.map(ObjectIdentifier.init) == ObjectIdentifier(startController) else { return }
            }
            var effectiveError: Error = error
            // Keep the last startup RPC separate from any guidance shown in place of its error.
            var startupError = error
            var failedGeneration = controllerGenerationAtStart
            func ownsFailedStart() -> Bool {
                !Task.isCancelled && bootstrapStopFenceAtEntry.permitsStart(of: session)
                    && session.runID == runID && session.activeRunAttemptID == runAttemptIDAtEntry
                    && session.codexControllerGeneration == failedGeneration
            }
            func mayRecoverStart() -> Bool {
                // Even without a handover, a refresh can outlive its controller.
                ownsFailedStart() && handoverStartup?.isCurrent() != false
            }
            guard mayRecoverStart() else {
                handoverStartup?.failed = true
                return
            }
            if session.runState.isActive,
               let runID = session.runID,
               CodexManagedAuthRecoveryClassifier.isRecoverable(message: error.localizedDescription),
               codexAuthRecoveryAttemptedRunIDs.insert(runID).inserted
            {
                setRunningStatus("Refreshing Codex authentication…", source: .reconnect, session: session, urgent: true)
                presentationRuntime.requestUIRefresh(for: session, urgent: true)
                let recovery = await authRecovery.refreshManagedAccount()
                // Refresh can outlive the writer or controller that requested it.
                guard mayRecoverStart() else {
                    handoverStartup?.failed = true
                    return
                }
                switch recovery {
                case let .requiresUserLogin(guidance):
                    _ = markCodexReconnectNeeded(for: session, source: "managed-auth-recovery-required-during-start")
                    effectiveError = AIProviderError.invalidConfiguration(detail: guidance)
                case let .executableUnavailable(message), let .temporarilyUnavailable(message):
                    effectiveError = AIProviderError.invalidConfiguration(detail: message)
                case .recovered:
                    let expectedController = session.codexController
                    _ = invalidateCodexControllerForReconnect(
                        session: session,
                        expectedController: expectedController,
                        source: "managed-auth-recovery-during-start",
                        preserveRunID: true
                    )
                    guard let recoveredController = await prepareCodexController(), handoverStartup?.isCurrent() != false else {
                        handoverStartup?.failed = true
                        // Controller preparation can now abandon after its retirement await when
                        // the run or attempt moved on. That is stale recovery, not an auth failure.
                        return
                    }
                    failedGeneration = session.codexControllerGeneration
                    do {
                        let recoveredStartResult = try await startCodexNativeSession(
                            controller: recoveredController,
                            existingRef: existingRef,
                            baseInstructions: basePrompt,
                            developerInstructions: developerInstructions,
                            model: selection.model,
                            reasoningEffort: selection.reasoningEffort,
                            serviceTier: selection.serviceTier,
                            allowMissingRolloutFallback: mayUseFreshThread,
                            requiredResumeThreadID: requiredThreadID,
                            beforeStart: { await computerUseStartupIsCurrent(recoveredController) }
                        )
                        guard await computerUseStartupIsCurrent(recoveredController) else { return }
                        if deferPublicationUntilRouting {
                            guard stageCodexNativeSessionStartResult(
                                recoveredStartResult,
                                for: session,
                                preferenceGeneration: preferenceGenerationAtStart,
                                runID: runID,
                                runAttemptID: runAttemptIDAtEntry,
                                controller: recoveredController
                            ) else {
                                _ = invalidateCodexControllerForReconnect(
                                    session: session,
                                    expectedController: recoveredController,
                                    source: "stale-uncommitted-start",
                                    preserveRunID: true
                                )
                                return
                            }
                        } else {
                            guard session.runID == runID,
                                  session.activeRunAttemptID == runAttemptIDAtEntry,
                                  session.codexController.map({ Self.sameCodexControllerInstance($0, recoveredController) }) == true
                            else { return }
                            applyCodexNativeSessionStartResult(
                                recoveredStartResult,
                                to: session,
                                preferenceGenerationAtStart: preferenceGenerationAtStart
                            )
                            await ensureCodexToolTrackingForReadySessionIfNeeded(for: session, runID: runID)
                        }
                        return
                    } catch {
                        effectiveError = error
                        startupError = error
                    }
                }
            }
            handoverStartup?.failed = true
            guard mayRecoverStart() else { return }
            let freshStartFallbackFailure = effectiveError as? CodexFreshStartFallbackFailure
            if let freshStartFallbackFailure {
                effectiveError = freshStartFallbackFailure.underlyingError
            }
            let attemptedResume = freshStartFallbackFailure == nil && Self.isCodexResumeAttempt(existingRef)
            let isOversizedResume = attemptedResume
                && CodexAppServerClient.isStdoutFrameBudgetExceededError(effectiveError)
            let isControlPlaneTimeout = !isOversizedResume && CodexAppServerClient.isTimeoutError(effectiveError)
            let resumeTimeoutCount: Int? = {
                guard attemptedResume, isControlPlaneTimeout, let existingRef else { return nil }
                return recordCodexResumeTimeoutIfNeeded(
                    session: session,
                    existingRef: existingRef,
                    error: effectiveError
                )
            }()
            if resumeTimeoutCount == nil {
                resetCodexResumeTimeoutState(for: session)
            }
            let invalidatedTimedOutController = (isControlPlaneTimeout || isOversizedResume)
                ? invalidateCodexControllerForReconnect(
                    session: session,
                    expectedController: session.codexController,
                    source: isOversizedResume ? "resume-frame-too-large" : (attemptedResume ? "resume-timeout" : "start-timeout"),
                    preserveRunID: preserveExistingRunID
                )
                : false
            if !invalidatedTimedOutController {
                markCodexReconnectNeeded(for: session, source: "ensure-error")
            }
            if isOversizedResume {
                session.codexOversizedResumeTarget = Self.oversizedResumeTarget(for: session)
                appendOversizedResumeFailure(to: session)
            } else {
                if attemptedResume, isControlPlaneTimeout {
                    session.codexNativeStartupDisposition = .resumeTimedOut
                }
                let failureMessage: String
                if attemptedResume, isControlPlaneTimeout {
                    failureMessage = Self.resumeTimeoutFailureMessage(error: effectiveError, consecutiveTimeouts: resumeTimeoutCount ?? 1)
                } else if freshStartFallbackFailure != nil, isControlPlaneTimeout {
                    let detail: String = if case let CodexAppServerClient.ClientError.requestFailed(failure) = effectiveError {
                        "\(failure.method): \(effectiveError.localizedDescription)"
                    } else {
                        effectiveError.localizedDescription
                    }
                    failureMessage = "Codex native start failed: \(String(detail.prefix(120))). The fresh-thread start outcome is unconfirmed; a new thread may have been created. The original conversation was retained and no user turn was sent."
                } else {
                    failureMessage = "\(Self.codexNativeSessionFailurePrefix(attemptedResume: attemptedResume)) \(effectiveError.localizedDescription)"
                }
                // Only turn/start carries the handover. A definite fresh thread/start refusal
                // can return it to the composer before the error row changes the source revision.
                if let handoverStartup, existingRef == nil,
                   case let CodexAppServerClient.ClientError.requestFailed(failure) = startupError,
                   failure.method == "thread/start", failure.code != nil, !CodexAppServerClient.isTimeoutError(startupError)
                {
                    guard mayRecoverStart() else { return }
                    await handoverStartup.reject(failureMessage)
                    guard ownsFailedStart(), providerLaunchInput?.isCurrent(for: session) != false else { return }
                }
                var errorItem = AgentChatItem.error(failureMessage, sequenceIndex: session.nextSequenceIndex)
                if attemptedResume, isControlPlaneTimeout {
                    errorItem.recoveryDiagnostic = AgentTranscriptRecoveryDiagnostic(
                        id: errorItem.id, timestamp: errorItem.timestamp, sequenceIndex: errorItem.sequenceIndex,
                        reason: AgentTranscriptRecoveryDiagnostic.resumeTimedOutReason,
                        outcome: AgentTranscriptRecoveryDiagnostic.resumeStoppedOutcome,
                        previousConversationID: session.codexConversationID,
                        text: errorItem.text, itemKind: .error
                    )
                }
                session.appendItem(errorItem)
            }
            presentationRuntime.requestUIRefresh(for: session, urgent: true)
        }
    }
}
