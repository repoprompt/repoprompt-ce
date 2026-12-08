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
    /// Explicit disarm revokes authority before retiring the physical operation.
    func revokeCodexComputerUse(session: AgentTabSession, reason: String) async {
        session.codexController?.revokeComputerUseAutoApproval()
        session.codexComputerUseArmingRequestID = nil
        guard session.pendingCodexComputerUseActivation != nil
            || session.codexControllerFeatureState?.computerUseEnabled == true
        else {
            // A concurrent disarm may not yet have stopped the process.
            if session.codexComputerUseRevocationDepth > 0 || codexControllerRetirementTaskByTabID[session.tabID]?.includesComputerUse == true {
                await awaitCodexControllerRetirement(for: session.tabID)
            }
            return
        }
        let releaseAdmission = session.holdCodexComputerUseAdmission()
        session.codexComputerUseRevocationDepth += 1
        defer {
            session.codexComputerUseRevocationDepth -= 1
            releaseAdmission()
        }
        let attemptID = session.activeRunAttemptID
        let runID = session.runID
        let hadActiveOperation = session.runState.isActive || hasCodexStartupClaim(for: session)
        let target = captureCodexCancellationTarget(session, expectedRunID: runID)
        session.pendingCodexComputerUseActivation = nil
        clearCodexPendingAuthRetryTurn(session)
        drainCodexTerminalBuffersForCancellation(session)
        _ = invalidateCodexControllerForReconnect(
            session: session,
            expectedController: session.codexController,
            source: "computer-use-revoked-\(reason)",
            preserveRunID: true,
            beforeShutdown: {
                guard let target else { return }
                if let identity = target.authoritativeTurnIdentity {
                    _ = try? await target.controller.interruptUserTurn(expectedTurnID: identity.turnID)
                } else {
                    _ = try? await target.controller.reconcileAndInterruptCurrentTurn()
                }
            }
        )
        let retiredTracking = toolTrackingByTabID[session.tabID]
        let originalTracking = retiredTracking?.trackedRunID == runID ? retiredTracking : nil
        if originalTracking != nil { toolTrackingByTabID.removeValue(forKey: session.tabID) }
        if hadActiveOperation {
            await failCodexStartupBeforeLaunch(
                session: session,
                error: CodexAppServerClient.ClientError.executableUnavailable(CodexComputerUseWorkflow.ineligibleMessage),
                reason: "computer-use-revoked-\(reason)"
            )
        }
        await awaitCodexControllerRetirement(for: session.tabID)
        await originalTracking?.stopTracking()
        // Never let a late teardown take the controller/run identity of a successor.
        if session.activeRunAttemptID == attemptID, session.runID == runID, session.codexController == nil {
            AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        }
    }

    /// A native await is not an eligibility lease. Check the exact activation and controller
    /// again before staging/publishing a thread or physically delivering any companion input.
    func validateCodexComputerUseScope(
        session: AgentTabSession,
        controller: any CodexSessionControlling,
        activationID: UUID?
    ) async -> Bool {
        guard activationID != nil || session.codexControllerFeatureState?.computerUseEnabled == true else { return true }
        let runID = session.runID
        let attemptID = session.activeRunAttemptID
        let controllerGeneration = session.codexControllerGeneration
        guard let activationID, !Task.isCancelled,
              session.pendingCodexComputerUseActivation?.id == activationID,
              session.codexController.map(ObjectIdentifier.init) == ObjectIdentifier(controller)
        else {
            if session.pendingCodexComputerUseActivation == nil,
               session.codexController.map(ObjectIdentifier.init) == ObjectIdentifier(controller)
            {
                await revokeCodexComputerUse(session: session, reason: "activation-drift")
            }
            return false
        }
        let admitted = await (try? computerUseForNextTurn(session: session)) == true
        guard session.runID == runID, session.activeRunAttemptID == attemptID,
              session.codexControllerGeneration == controllerGeneration,
              session.codexController.map(ObjectIdentifier.init) == ObjectIdentifier(controller) else { return false }
        if let currentActivationID = session.pendingCodexComputerUseActivation?.id, currentActivationID != activationID { return false }
        guard admitted, !Task.isCancelled,
              session.pendingCodexComputerUseActivation?.id == activationID,
              session.codexControllerFeatureState?.computerUseEnabled == true,
              session.codexController.map(ObjectIdentifier.init) == ObjectIdentifier(controller)
        else {
            // A replaced controller belongs to its own startup, not to this suspended check.
            if session.codexController.map(ObjectIdentifier.init) == ObjectIdentifier(controller) {
                await revokeCodexComputerUse(session: session, reason: "eligibility-drift")
            }
            return false
        }
        return true
    }

    /// A Computer-Use-including controller retirement still in flight, or an
    /// ownership-transition hold, is a transient admission fence: it resolves on its own.
    private func computerUseTransientFenceActive(session: AgentTabSession) -> Bool {
        !session.codexComputerUseOwnershipTransitionHolds.isEmpty
            || codexControllerRetirementTaskByTabID[session.tabID]?.includesComputerUse == true
    }

    func computerUseForNextTurn(session: AgentTabSession) async throws -> Bool {
        guard let activation = session.pendingCodexComputerUseActivation else { return false }
        // A transient fence waits and re-evaluates; it never disarms. Any other refusal is
        // structural and behaves exactly as before. A superseded attempt leaves the armed
        // activation for its successor to evaluate.
        while session.pendingCodexComputerUseActivation?.id == activation.id,
              computerUseAdmissionMessage(session: session) == CodexComputerUseWorkflow.ineligibleMessage,
              computerUseTransientFenceActive(session: session),
              !Task.isCancelled
        {
            await awaitCodexComputerUseRetirement(for: session.tabID)
            if !session.codexComputerUseOwnershipTransitionHolds.isEmpty {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        // A vanished activation or superseded attempt reports not-admitted; teardown and the
        // successor own the outcome. A live activation that refused disarms.
        guard !Task.isCancelled, session.pendingCodexComputerUseActivation?.id == activation.id else {
            return false
        }
        guard computerUseAdmissionMessage(session: session) == nil else {
            session.codexComputerUseArmingRequestID = nil
            session.pendingCodexComputerUseActivation = nil
            throw CodexAppServerClient.ClientError.executableUnavailable(
                computerUseAdmissionMessage(session: session) ?? CodexComputerUseWorkflow.ineligibleMessage
            )
        }
        return true
    }

    func nativeSlashCommandAvailabilityMessage(
        _ command: NativeSlashCommand,
        argumentsText: String,
        session: AgentTabSession,
        effectiveRunState: AgentSessionRunState? = nil,
        deferComputerUseRuntimeCheckUntilArming: Bool = false
    ) -> String? {
        let runState = effectiveRunState ?? session.runState
        guard session.selectedAgent == .codexExec else {
            return "Native Codex slash commands are only available in Codex agent sessions."
        }
        if Self.hasBlockedOversizedResume(session) {
            return Self.oversizedResumeFailureMessage()
        }
        if hasCodexStartupClaim(for: session) {
            return "Wait for Codex routing confirmation before using a native command."
        }
        switch command {
        case .compact:
            guard !runState.isActive else {
                return "Wait for the current Codex turn to finish before using /compact."
            }
            guard hasKnownCodexThread(session) else {
                return "Start a Codex conversation before using /compact."
            }
            return nil
        case .computerUse:
            if let message = computerUseAdmissionMessage(session: session, checkRuntime: !deferComputerUseRuntimeCheckUntilArming) { return message }
            guard !runState.isActive || runState == .waitingForUser else {
                return "Wait for the current Codex turn to finish before starting a /computer-use workflow."
            }
            return nil
        case .goal:
            guard CodexGoalSupport.isEnabled else {
                return CodexGoalSupport.disabledMessage
            }
            if runState.isActive,
               session.codexController != nil,
               session.codexControllerFeatureState?.goalSupportEnabled == false
            {
                return "Codex goal support will be available after the current Codex turn finishes and reconnects."
            }
            switch Self.goalSlashAction(from: argumentsText) {
            case .setObjective:
                return nil
            case .show:
                return hasKnownCodexThread(session) ? nil : "Start a Codex conversation before using /goal."
            case .clear:
                return hasKnownCodexThread(session) ? nil : "Start a Codex conversation before clearing a goal."
            case .pause:
                return hasKnownCodexThread(session) ? nil : "Start a Codex conversation before pausing a goal."
            case .resume:
                return hasKnownCodexThread(session) ? nil : "Start a Codex conversation before resuming a goal."
            }
        }
    }

    func executeNativeSlashCommand(
        _ command: NativeSlashCommand,
        argumentsText: String,
        session: AgentTabSession,
        selectedWorkflowForGoal: AgentWorkflowDefinition? = nil,
        semanticRunStateForControlCommand: AgentSessionRunState? = nil
    ) async -> NativeSlashCommandExecutionResult {
        switch command {
        case .compact:
            await executeCompactSlashCommand(session: session)
        case .goal:
            await executeGoalSlashCommand(
                argumentsText: argumentsText,
                session: session,
                selectedWorkflow: selectedWorkflowForGoal,
                semanticRunState: semanticRunStateForControlCommand
            )
        case .computerUse:
            .failed("/computer-use starts a guided Codex turn and cannot be executed as a control-plane command.")
        }
    }

    private func executeCompactSlashCommand(
        session: AgentTabSession
    ) async -> NativeSlashCommandExecutionResult {
        if let message = nativeSlashCommandAvailabilityMessage(.compact, session: session) {
            return .failed(message)
        }
        let launchInput: AgentProviderLaunchInput?
        do {
            launchInput = try await captureCodexLaunchInput(for: session)
        } catch {
            return .failed("Codex context compaction could not prepare its workspace.")
        }
        if session.codexController == nil, hasPersistedCodexThreadMetadata(session) {
            session.codexNeedsReconnect = true
        }
        await ensureCodexNativeSession(
            session: session,
            allowMissingRolloutFallback: false,
            forIdleNativeCompact: true,
            providerLaunchInput: launchInput
        )
        let workspaceIsCurrent = await launchInput?.validate(for: session) ?? true
        guard workspaceIsCurrent, launchInput?.isCurrent(for: session) != false,
              nativeSlashCommandAvailabilityMessage(.compact, session: session) == nil,
              let controller = session.codexController,
              controller.hasActiveThread
        else {
            return .failed(
                Self.hasBlockedOversizedResume(session)
                    ? Self.oversizedResumeFailureMessage()
                    : "Start a Codex conversation before using /compact."
            )
        }
        beginCodexCompaction(session)
        do {
            try await controller.compactThread()
            return .succeeded("Requested Codex context compaction.")
        } catch {
            unwindFailedCodexCompactionStart(session)
            return .failed("Codex context compaction failed: \(error.localizedDescription)")
        }
    }

    /// Restores the idle state a compaction that failed to start leaves behind. Shared by the local
    /// `/compact` command and the overseer path so the two can never unwind differently.
    private func unwindFailedCodexCompactionStart(_ session: AgentTabSession) {
        resetTrackedCodexTurns(session)
        if !session.codexFallbackQueue.isEmpty || session.codexFallbackDispatchInFlight != nil {
            abandonCodexFallbackQueue(
                session: session,
                reason: "Codex queued follow-ups were cancelled because context compaction failed to start."
            )
        }
        if let ownership = session.activeRunOwnership {
            _ = session.endRunAttempt(ifCurrent: ownership, source: "codex.compaction.startFailed")
        }
        presentationRuntime.setAgentRunActive(session, isActive: false)
        session.runState = .idle
        setRunningStatus(nil, source: nil, session: session)
        presentationRuntime.requestUIRefresh(for: session, urgent: true)
        persistenceRuntime?.scheduleSave(for: session)
    }

    /// Starts a native Codex compaction for an overseer-authorized, already-admitted target.
    ///
    /// The same core as the local `/compact` command, with one addition the local path does not need:
    /// preparing the session can suspend (reconnect or resume), so `isStillAdmissible` is re-checked
    /// after that suspension and immediately before the run is claimed. Nothing is sent when it no
    /// longer holds. Never falls back to a fresh thread, and never sends a message.
    func startOversightCompaction(
        session: AgentTabSession,
        expectedThreadID: String,
        selfCompactDispatchID: AgentSelfCompactionDispatchID? = nil,
        isStillAdmissible: () -> Bool
    ) async -> OversightCompactionStart {
        guard nativeSlashCommandAvailabilityMessage(.compact, session: session) == nil,
              session.codexConversationID == expectedThreadID
        else {
            return .notStarted
        }
        let launchInput: AgentProviderLaunchInput?
        do {
            launchInput = try await captureCodexLaunchInput(for: session)
        } catch {
            return .notStarted
        }
        guard isStillAdmissible(), session.codexConversationID == expectedThreadID else {
            return .notStarted
        }
        if session.codexController == nil, hasPersistedCodexThreadMetadata(session) {
            session.codexNeedsReconnect = true
        }
        // Never a fresh thread: compacting an empty replacement would report success while the
        // conversation the overseer meant is no longer attached.
        await ensureCodexNativeSession(
            session: session,
            allowMissingRolloutFallback: false,
            forIdleNativeCompact: true,
            providerLaunchInput: launchInput
        )
        let workspaceIsCurrent = await launchInput?.validate(for: session) ?? true
        guard workspaceIsCurrent, launchInput?.isCurrent(for: session) != false,
              isStillAdmissible(),
              session.codexConversationID == expectedThreadID,
              nativeSlashCommandAvailabilityMessage(.compact, session: session) == nil,
              let controller = session.codexController,
              controller.hasActiveThread
        else {
            return .notStarted
        }
        beginCodexCompaction(session)
        if let selfCompactDispatchID {
            guard session.selfCompactNativeCompletion?.bindCompact(
                selfCompactDispatchID,
                runID: session.runID,
                runAttemptID: session.activeRunAttemptID
            ) == true else {
                unwindFailedCodexCompactionStart(session)
                return .notStarted
            }
        }
        do {
            try await controller.compactThread()
            return .started
        } catch {
            unwindFailedCodexCompactionStart(session)
            return .startFailed(error.localizedDescription)
        }
    }

    private func executeGoalSlashCommand(
        argumentsText: String,
        session: AgentTabSession,
        selectedWorkflow: AgentWorkflowDefinition?,
        semanticRunState: AgentSessionRunState?
    ) async -> NativeSlashCommandExecutionResult {
        let effectiveRunState = semanticRunState ?? session.runState
        if let message = nativeSlashCommandAvailabilityMessage(
            .goal,
            argumentsText: argumentsText,
            session: session,
            effectiveRunState: effectiveRunState
        ) {
            return .failed(message)
        }
        if session.codexController == nil, hasPersistedCodexThreadMetadata(session) {
            session.codexNeedsReconnect = true
        }
        await ensureCodexNativeSession(
            session: session,
            deferReconnectForCurrentActiveTurn: effectiveRunState.isActive,
            semanticRunState: effectiveRunState
        )
        defer {
            scheduleCodexIdleShutdownIfNeeded(
                for: session,
                reason: "native-goal-command",
                effectiveRunState: effectiveRunState
            )
        }
        guard !hasCodexStartupClaim(for: session),
              let controller = session.codexController,
              controller.hasActiveThread
        else {
            return .failed(
                Self.hasBlockedOversizedResume(session)
                    ? Self.oversizedResumeFailureMessage()
                    : "Codex goal command failed: session not ready."
            )
        }

        let action = Self.goalSlashAction(from: argumentsText)
        do {
            switch action {
            case .show:
                if let goal = try await controller.getThreadGoal() {
                    return .succeeded(Self.formatThreadGoal(goal))
                }
                return .succeeded("No Codex goal is set. Use /goal <objective> to set one.")
            case .clear:
                let cleared = try await controller.clearThreadGoal()
                return .succeeded(cleared ? "Cleared Codex goal." : "No Codex goal was set.")
            case .pause:
                let goal = try await controller.setThreadGoalStatus(.paused)
                return .succeeded("Paused Codex goal: \(Self.shortObjective(goal.objective))")
            case .resume:
                let goal = try await controller.setThreadGoalStatus(.active)
                return .succeeded("Resumed Codex goal: \(Self.shortObjective(goal.objective))")
            case let .setObjective(objective):
                let includeBuiltInCleanupGuidance = GlobalSettingsStore.shared.showBuiltInWorkflowCleanupGuidance()
                let composition: GoalObjectiveComposition
                switch Self.composeGoalObjective(
                    rawObjective: objective,
                    selectedWorkflow: selectedWorkflow,
                    housekeeping: (routingOwner?.catalogRouteToolSupport ?? (routingOwner?.identity.kind == .independent ? .none : .unrestricted)).workflowHousekeeping(enabled: includeBuiltInCleanupGuidance)
                ) {
                case let .success(value):
                    composition = value
                case let .failure(message):
                    return .failed(message)
                }
                _ = try await controller.setThreadGoalObjective(composition.objective)
                return .succeeded("Set Codex goal: \(Self.shortObjective(objective))")
            }
        } catch {
            return .failed("Codex goal command failed: \(error.localizedDescription)")
        }
    }

    private static func shortObjective(_ objective: String, limit: Int = 240) -> String {
        let trimmed = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        let prefix = trimmed.prefix(max(0, limit - 1))
        return "\(prefix)…"
    }

    private static func formatThreadGoal(_ goal: CodexNativeSessionController.ThreadGoal) -> String {
        var lines = [
            "Current Codex goal:",
            goal.objective,
            "",
            "Status: \(displayName(for: goal.status))"
        ]
        if let tokenBudget = goal.tokenBudget {
            lines.append("Tokens: \(goal.tokensUsed)/\(tokenBudget)")
        } else {
            lines.append("Tokens used: \(goal.tokensUsed)")
        }
        return lines.joined(separator: "\n")
    }

    static func displayName(for status: CodexNativeSessionController.ThreadGoalStatus) -> String {
        switch status {
        case .active:
            "Active"
        case .paused:
            "Paused"
        case .blocked:
            "Blocked"
        case .usageLimited:
            "Usage limited"
        case .budgetLimited:
            "Budget limited"
        case .complete:
            "Complete"
        }
    }

    func effectiveCodexSelection(
        for session: AgentTabSession
    ) -> (model: String?, reasoningEffort: String?, serviceTier: String?) {
        let parsed = CodexModelSpecifier(raw: session.selectedModelRaw)
        let normalizedModel = Self.normalizedCodexSelectionModelRaw(from: session.selectedModelRaw)
        let normalizedSpecifier = CodexModelSpecifier(raw: normalizedModel)
        let options = reasoningEffortOptions(forModelRaw: normalizedModel, agentKind: .codexExec)
        let defaultEffort = defaultReasoningEffort(forModelRaw: normalizedModel, agentKind: .codexExec)
        let explicitEffort = CodexReasoningEffort.parse(session.selectedReasoningEffortRaw)
        let lastUsed = lastUsedReasoningEffort(
            forModelRaw: normalizedModel,
            validOptions: options,
            includeGlobalFallback: true
        )
        let chosenEffort: CodexReasoningEffort? = {
            guard !options.isEmpty else { return nil }
            if let explicitEffort, options.contains(explicitEffort) {
                return explicitEffort
            }
            if let parsedEffort = parsed.reasoningEffort, options.contains(parsedEffort) {
                return parsedEffort
            }
            if let lastUsed, options.contains(lastUsed) {
                return lastUsed
            }
            if let defaultEffort, options.contains(defaultEffort) {
                return defaultEffort
            }
            if options.contains(.medium) {
                return .medium
            }
            return options.first
        }()
        let model = normalizedSpecifier.appServerModelParam
        return (
            model,
            chosenEffort?.rawValue,
            normalizedSpecifier.appServerServiceTierParam
        )
    }

    private func beginCodexCompaction(_ session: AgentTabSession) {
        assert(terminalCommitBarrier != nil, "Host composition must install terminal ownership before native compaction")
        if session.activeRunOwnership == nil {
            _ = session.beginRunAttempt(source: "codex.compaction")
        }
        session.codexPendingTurnKind = .compact
        session.runState = .running
        let compactionStartedAt = Date()
        session.codexLastEventAt = compactionStartedAt
        recordCodexWatchdogProgress(for: session, at: compactionStartedAt)
        updateCodexStallWatchdogState(for: session)
        setRunningStatus("Compacting context…", source: .transport, session: session, urgent: true)
        presentationRuntime.setAgentRunActive(session, isActive: true)
        presentationRuntime.requestUIRefresh(for: session, urgent: true)
        persistenceRuntime?.scheduleSave(for: session)
    }

    func beginTrackedCodexUserTurn(_ session: AgentTabSession) {
        session.codexPendingTurnKind = .user
    }

    func installAuthoritativeCodexTurnForStart(
        turnID: String?,
        session: AgentTabSession,
        sourceController: (any CodexSessionControlling)?
    ) -> AgentTabSession.CodexTurnKind? {
        guard let controller = sourceController ?? session.codexController,
              let activeController = session.codexController,
              Self.sameCodexControllerInstance(activeController, controller),
              let threadID = session.codexConversationID,
              let runAttemptID = session.activeRunAttemptID
        else {
            recordRejectedCodexTurnStart(
                reason: "missing_scope",
                eventTurnID: turnID,
                session: session
            )
            return nil
        }
        let kind = session.codexPendingTurnKind ?? .unknown
        let controllerInstanceID = ObjectIdentifier(controller)
        if let turnID = turnID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !turnID.isEmpty
        {
            if let current = session.codexAuthoritativeActiveTurn,
               current.turnID == turnID,
               authoritativeCodexTurnIsCurrent(current, session: session)
            {
                session.codexPendingTurnKind = nil
                session.codexRoutingObservedTurnID = turnID
                return current.turnKind
            }
            let candidate = AgentTabSession.CodexAuthoritativeTurnIdentity(
                threadID: threadID,
                turnID: turnID,
                turnKind: kind,
                controllerInstanceID: controllerInstanceID,
                controllerGeneration: session.codexControllerGeneration,
                runID: session.runID,
                runAttemptID: runAttemptID
            )
            if let current = session.codexAuthoritativeActiveTurn {
                if let reconciliation = session.codexPendingSteerLifecycleReconciliation,
                   reconciliation.priorIdentity == current,
                   reconciliation.acceptedDispatchTurnID == turnID,
                   authoritativeCodexTurnIsCurrent(current, session: session)
                {
                    let reconciled = AgentTabSession.CodexAuthoritativeTurnIdentity(
                        threadID: current.threadID,
                        turnID: turnID,
                        turnKind: current.turnKind,
                        controllerInstanceID: current.controllerInstanceID,
                        controllerGeneration: current.controllerGeneration,
                        runID: current.runID,
                        runAttemptID: current.runAttemptID
                    )
                    rebindCodexFallbackBlockers(
                        from: codexFallbackBlockingTurn(for: current),
                        to: codexFallbackBlockingTurn(for: reconciled),
                        session: session
                    )
                    session.codexAuthoritativeActiveTurn = reconciled
                    session.codexPendingSteerLifecycleReconciliation = nil
                    session.codexPendingTurnKind = nil
                    session.codexRoutingObservedTurnID = turnID
                    return reconciled.turnKind
                }
                recordRejectedCodexTurnStart(
                    reason: "authoritative_identity_mismatch",
                    eventTurnID: turnID,
                    session: session
                )
                return nil
            }
            session.codexAnonymousActiveTurn = nil
            session.codexAuthoritativeActiveTurn = candidate
            session.codexPendingTurnKind = nil
            session.codexRoutingObservedTurnID = turnID
            return kind
        }

        let candidate = AgentTabSession.CodexAnonymousTurnLiveness(
            threadID: threadID,
            turnKind: kind,
            controllerInstanceID: controllerInstanceID,
            controllerGeneration: session.codexControllerGeneration,
            runID: session.runID,
            runAttemptID: runAttemptID
        )
        guard session.codexAuthoritativeActiveTurn == nil else {
            recordRejectedCodexTurnStart(
                reason: "nil_id_with_authoritative_turn",
                eventTurnID: nil,
                session: session
            )
            return nil
        }
        if let current = session.codexAnonymousActiveTurn,
           current != candidate
        {
            recordRejectedCodexTurnStart(
                reason: "anonymous_identity_mismatch",
                eventTurnID: nil,
                session: session
            )
            return nil
        }
        session.codexAnonymousActiveTurn = candidate
        session.codexPendingTurnKind = nil
        return kind
    }

    struct CorrelatedCodexTurnCompletion {
        let turnKind: AgentTabSession.CodexTurnKind
        let authoritativeIdentity: AgentTabSession.CodexAuthoritativeTurnIdentity?
    }

    func correlatedCodexTurnKindForCompletion(
        turnID: String?,
        session: AgentTabSession
    ) -> CorrelatedCodexTurnCompletion? {
        if let turnID = turnID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !turnID.isEmpty
        {
            guard let identity = session.codexAuthoritativeActiveTurn else {
                recordRejectedCodexTurnCompletion(
                    reason: "missing_authoritative_identity",
                    eventTurnID: turnID,
                    session: session
                )
                return nil
            }
            guard authoritativeCodexTurnIsCurrent(identity, session: session) else {
                recordRejectedCodexTurnCompletion(
                    reason: "stale_authoritative_identity",
                    eventTurnID: turnID,
                    session: session
                )
                return nil
            }
            let completedIdentity: AgentTabSession.CodexAuthoritativeTurnIdentity
            if identity.turnID == turnID {
                completedIdentity = identity
            } else if let reconciliation = session.codexPendingSteerLifecycleReconciliation,
                      reconciliation.priorIdentity == identity,
                      reconciliation.acceptedDispatchTurnID == turnID
            {
                completedIdentity = .init(
                    threadID: identity.threadID,
                    turnID: turnID,
                    turnKind: identity.turnKind,
                    controllerInstanceID: identity.controllerInstanceID,
                    controllerGeneration: identity.controllerGeneration,
                    runID: identity.runID,
                    runAttemptID: identity.runAttemptID
                )
                rebindCodexFallbackBlockers(
                    from: codexFallbackBlockingTurn(for: identity),
                    to: codexFallbackBlockingTurn(for: completedIdentity),
                    session: session
                )
            } else {
                recordRejectedCodexTurnCompletion(
                    reason: "turn_id_mismatch",
                    eventTurnID: turnID,
                    session: session
                )
                return nil
            }
            session.codexAuthoritativeActiveTurn = nil
            session.codexPendingSteerLifecycleReconciliation = nil
            if session.codexRoutingObservedTurnID == identity.turnID
                || session.codexRoutingObservedTurnID == turnID
            {
                session.codexRoutingObservedTurnID = nil
            }
            return .init(
                turnKind: completedIdentity.turnKind,
                authoritativeIdentity: completedIdentity
            )
        }

        if let identity = session.codexAuthoritativeActiveTurn,
           session.codexAnonymousActiveTurn == nil,
           authoritativeCodexTurnIsCurrent(identity, session: session)
        {
            let blocker = codexFallbackBlockingTurn(for: identity)
            let queueDependsOnExactIdentity = session.codexFallbackQueue.contains {
                $0.blockingTurn == blocker
            } || session.codexFallbackDispatchInFlight?.blockingTurn == blocker
            guard !queueDependsOnExactIdentity else {
                recordRejectedCodexTurnCompletion(
                    reason: "nil_id_would_destroy_fifo_recovery",
                    eventTurnID: nil,
                    session: session
                )
                return nil
            }
            session.codexAuthoritativeActiveTurn = nil
            session.codexPendingSteerLifecycleReconciliation = nil
            if session.codexRoutingObservedTurnID == identity.turnID {
                session.codexRoutingObservedTurnID = nil
            }
            return .init(
                turnKind: identity.turnKind,
                authoritativeIdentity: identity
            )
        }
        if let anonymous = session.codexAnonymousActiveTurn,
           session.codexAuthoritativeActiveTurn == nil,
           anonymousCodexTurnIsCurrent(anonymous, session: session)
        {
            session.codexAnonymousActiveTurn = nil
            return .init(
                turnKind: anonymous.turnKind,
                authoritativeIdentity: nil
            )
        }
        recordRejectedCodexTurnCompletion(
            reason: "no_single_active_turn",
            eventTurnID: nil,
            session: session
        )
        return nil
    }

    private func codexTurnTupleIsCurrent(
        threadID: String, controllerInstanceID: ObjectIdentifier, controllerGeneration: UUID,
        runID: UUID?, runAttemptID: UUID, session: AgentTabSession
    ) -> Bool {
        guard let controller = session.codexController else { return false }
        return threadID == session.codexConversationID
            && controllerInstanceID == ObjectIdentifier(controller)
            && controllerGeneration == session.codexControllerGeneration
            && runID == session.runID
            && runAttemptID == session.activeRunAttemptID
    }

    func authoritativeCodexTurnIsCurrent(
        _ identity: AgentTabSession.CodexAuthoritativeTurnIdentity,
        session: AgentTabSession
    ) -> Bool {
        codexTurnTupleIsCurrent(
            threadID: identity.threadID, controllerInstanceID: identity.controllerInstanceID,
            controllerGeneration: identity.controllerGeneration, runID: identity.runID,
            runAttemptID: identity.runAttemptID, session: session
        )
    }

    private func anonymousCodexTurnIsCurrent(
        _ identity: AgentTabSession.CodexAnonymousTurnLiveness,
        session: AgentTabSession
    ) -> Bool {
        codexTurnTupleIsCurrent(
            threadID: identity.threadID, controllerInstanceID: identity.controllerInstanceID,
            controllerGeneration: identity.controllerGeneration, runID: identity.runID,
            runAttemptID: identity.runAttemptID, session: session
        )
    }

    private func recordRejectedCodexTurnStart(
        reason: String,
        eventTurnID: String?,
        session: AgentTabSession
    ) {
        #if DEBUG
            perfRecorder.increment(
                "codex.turn_start.rejected.\(reason)",
                tabID: session.tabID
            )
            perfRecorder.event(
                "codex.turnStartRejected",
                tabID: session.tabID,
                fields: [
                    "reason": reason,
                    "eventTurnID": eventTurnID ?? "nil",
                    "authoritativeTurnID": session.codexAuthoritativeActiveTurn?.turnID ?? "nil"
                ]
            )
        #endif
    }

    private func recordRejectedCodexTurnCompletion(
        reason: String,
        eventTurnID: String?,
        session: AgentTabSession
    ) {
        #if DEBUG
            perfRecorder.increment(
                "codex.turn_completion.rejected.\(reason)",
                tabID: session.tabID
            )
            perfRecorder.event(
                "codex.turnCompletionRejected",
                tabID: session.tabID,
                fields: [
                    "reason": reason,
                    "eventTurnID": eventTurnID ?? "nil",
                    "currentTurnID": session.codexAuthoritativeActiveTurn?.turnID ?? "nil"
                ]
            )
        #endif
    }

    func markCodexContextCompacted(_ session: AgentTabSession) {
        session.contextCompactedAt = Date()
        usageRuntime.refreshCodexContextUsageSnapshot(for: session)
        if shouldManageCodexTooling, let threadID = session.codexConversationID,
           compactedCodexThread(for: session) == nil
        {
            // `thread/compact/start` and subsequent `turn/start` calls do not carry RepoPrompt's
            // per-thread MCP config. Keep this separate from transport failure while the compacted
            // turn and any pending interactions still belong to the existing controller.
            session.codexTurnState.compactionReconnect = .init(threadID: threadID, attemptID: session.activeRunAttemptID)
        }
        session.isDirty = true
        presentationRuntime.requestUIRefresh(for: session)
        persistenceRuntime?.scheduleSave(for: session)
    }

    func compactedCodexThread(for session: AgentTabSession) -> CodexTurnRuntimeState.CompactionReconnect? {
        guard let intent = session.codexTurnState.compactionReconnect,
              intent.threadID == session.codexConversationID else { return nil }
        return intent
    }

    func resetTrackedCodexTurns(_ session: AgentTabSession) {
        session.codexPendingTurnKind = nil
        session.codexAuthoritativeActiveTurn = nil
        session.codexAnonymousActiveTurn = nil
        session.codexRoutingObservedTurnID = nil
        session.codexPendingSteerLifecycleReconciliation = nil
    }

    /// A steer the server accepted into a different turn already delivered the
    /// user's input, so this rebinds lifecycle identity without resending.
    func reconcileAcceptedCodexSteerMismatch(
        from identity: AgentTabSession.CodexAuthoritativeTurnIdentity,
        acceptedTurnID: String,
        controller: any CodexSessionControlling,
        session: AgentTabSession
    ) async {
        guard session.codexAuthoritativeActiveTurn == identity,
              authoritativeCodexTurnIsCurrent(identity, session: session),
              session.codexController.map(ObjectIdentifier.init) == ObjectIdentifier(controller)
        else { return }
        logCodex(
            "[AgentModeVM] sendCodexNativeMessage: steer accepted into different turn expected=\(identity.turnID) actual=\(acceptedTurnID); reconciling without resend"
        )
        let reconciliation = AgentTabSession.CodexPendingSteerLifecycleReconciliation(
            priorIdentity: identity,
            acceptedDispatchTurnID: acceptedTurnID
        )
        session.codexPendingSteerLifecycleReconciliation = reconciliation
        let prepared = await controller.prepareLifecycleAuthorityReconciliationAfterAcceptedMismatch(
            expectedCurrentTurnID: identity.turnID,
            acceptedDispatchTurnID: acceptedTurnID
        )
        if !prepared {
            logCodex(
                "[AgentModeVM] sendCodexNativeMessage: controller lifecycle authority unavailable for accepted steer turn=\(acceptedTurnID); relying on session-level reconciliation"
            )
        }
        if session.codexPendingSteerLifecycleReconciliation == reconciliation,
           session.codexAuthoritativeActiveTurn != identity
        {
            session.codexPendingSteerLifecycleReconciliation = nil
        }
    }

    func codexFallbackBlockingTurn(
        for identity: AgentTabSession.CodexAuthoritativeTurnIdentity
    ) -> AgentTabSession.CodexFallbackBlockingTurn {
        .init(
            threadID: identity.threadID,
            turnID: identity.turnID,
            controllerInstanceID: identity.controllerInstanceID,
            controllerGeneration: identity.controllerGeneration,
            runID: identity.runID,
            runAttemptID: identity.runAttemptID
        )
    }

    func recoverableCodexFallbackBlockingTurn(
        session: AgentTabSession
    ) -> AgentTabSession.CodexFallbackBlockingTurn? {
        if let identity = session.codexAuthoritativeActiveTurn {
            return codexFallbackBlockingTurn(for: identity)
        }
        // An owner turn that has been accepted but has not yet reached its lifecycle start
        // still owns the thread, so anything queued in that window belongs behind it.
        if let hookGateOwnerBlocker = session.codexFallbackHookGateOwnerBlocker {
            return hookGateOwnerBlocker
        }
        guard let inFlight = session.codexFallbackDispatchInFlight else {
            return nil
        }
        switch inFlight.state {
        case .dispatching, .awaitingLifecycleStart, .lifecycleStarted:
            return inFlight.blockingTurn
        case .queued, .eligibleForSuccessor:
            return nil
        }
    }

    func fallbackSubmissionContext(
        _ context: AgentTabSession.CodexFallbackSubmissionContext?,
        text: String,
        attachments: [AgentFileAttachment],
        stopFence: AgentRunStartStopFence
    ) -> AgentTabSession.CodexFallbackSubmissionContext {
        context ?? .init(
            queueID: UUID(),
            providerText: text,
            attachments: attachments,
            taggedFileAttachments: [],
            draftText: text,
            optimisticUserItemID: nil,
            origin: .manual,
            dispatchTicket: nil,
            stopFence: stopFence
        )
    }

    func detachCodexFallbackAttachmentReservation(
        _ reservationID: UUID?,
        session: AgentTabSession
    ) {
        guard let reservationID else { return }
        switch session.attachmentTurnState {
        case .idle:
            return
        case let .reserved(storedID, _), let .consumed(storedID, _):
            guard storedID == reservationID else { return }
            session.attachmentTurnState = .idle
        }
    }
}
