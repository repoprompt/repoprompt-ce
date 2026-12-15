import Foundation
import MCP
import OSLog
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

extension ClaudeControllerLaunchPolicy {
    @MainActor
    static func resolve(
        permissionMode: String?,
        profile: AgentProviderPermissionProfile,
        defaults: UserDefaults,
        securePermissions: AgentPermissionSecureStore?
    ) -> ClaudeControllerLaunchPolicy {
        resolve(
            permissionMode: permissionMode,
            isSafeDefaults: profile == .mcpSafeDefaults,
            bashToolEnabled: {
                ClaudeAgentToolPreferences.bashToolEnabled(
                    defaults: defaults,
                    secureStore: securePermissions
                )
            },
            mcpStrictModeEnabled: {
                ClaudeAgentToolPreferences.mcpStrictModeEnabled(
                    defaults: defaults,
                    secureStore: securePermissions
                )
            }
        )
    }
}

@MainActor
extension ClaudeAgentModeCoordinator {
    /// Private evidence about the previous input, not a live usage reading. The runner retains
    /// at most one witness and may only use it for the native completion naming `inputID`.
    struct OverflowInputEvidence {
        let inputID: UUID
        let writer: AgentSessionRuntimeStore.WriterReceipt
        let intent: ClaudeNativeSessionIntent
        let installation: UUID
        let controllerID: ObjectIdentifier
        let conversation: String
        let model: String
        let compactBoundary: UUID?
        let compactedAt: Date?
        let withdrawnVouchRevision: UInt64
    }

    func overflowInputEvidenceIsCurrent(_ evidence: OverflowInputEvidence, for session: AgentTabSession) -> Bool {
        !Task.isCancelled && evidence.writer.disposition(for: session) == .current
            && intentIsCurrent(evidence.intent, for: session)
            && session.selectedAgent == .claudeCode && session.selectedModelRaw == evidence.model
            && session.providerSessionID == evidence.conversation
            && session.claudeController.map { ObjectIdentifier($0) } == evidence.controllerID
            && controllerListeners[session.tabID]?.hasInstallation(evidence.installation) == true
            && session.claudeCompactBoundaryID == evidence.compactBoundary
            && session.contextCompactedAt == evidence.compactedAt
            && session.contextCountVouchRevision == evidence.withdrawnVouchRevision
            && session.claudeAcceptedHostTurnIDs == [evidence.inputID]
    }

    @discardableResult
    func sendClaudeNativeMessage(
        session: AgentTabSession,
        text: String,
        attachments _: [AgentFileAttachment],
        intent: ClaudeNativeSessionIntent,
        allowsCatalogRouteControllerRecovery: Bool,
        cooperativeSteering: CooperativeSteeringContext? = nil,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        providerControlCommand: AgentProviderControlCommand? = nil,
        selfCompactDispatchID: AgentSelfCompactionDispatchID? = nil,
        reinstallRunRoutingPolicy: (@MainActor () async -> Bool)? = nil,
        inputAttemptChanged: (@MainActor (Bool) -> Void)? = nil,
        providerLaunchInput: AgentProviderLaunchInput? = nil,
        routingLease: MCPBootstrapLease? = nil,
        inputResourcesAreCurrent callerResourcesAreCurrent: @escaping @MainActor () -> Bool = { true },
        validateInputResources: (@MainActor () async -> Bool)? = nil,
        overflowEvidence: (writer: AgentSessionRuntimeStore.WriterReceipt, accept: (OverflowInputEvidence) -> Void)? = nil
    ) async -> ClaudeNativeSendOutcome {
        let inputResourcesAreCurrent = {
            callerResourcesAreCurrent() && providerLaunchInput?.isCurrent(for: session) != false
        }
        guard inputResourcesAreCurrent() else { return .failed(message: "The input resource generation changed before Claude dispatch.") }
        guard intentIsCurrent(intent, for: session) else { return .superseded }
        let isSelfNote = selfCompactDispatchID?.stage == .note
        let proactiveCompact = providerControlCommand?.claudeWakeCompaction
        let isCooperativeSteering = cooperativeSteering != nil
        let usesExistingControllerOnly = isSelfNote || proactiveCompact != nil || isCooperativeSteering
        let isMaintenance = providerControlCommand != nil || isSelfNote
        let auditTurnID = session.pendingTurnRuntimeAnchors.first?.userItemID
        var handler = toolHandler(for: session)
        if !isCooperativeSteering {
            handler.resetTurnState(for: session)
        }

        // One logical dispatch spans the whole bounded controller-retry loop below: a recycled
        // controller is a transport retry of the *same* user turn, so every attempt must carry a
        // byte-equivalent oversight supplement rather than re-deciding per attempt.
        let promptDispatchID = AgentSessionLinkPromptDispatchID.claudeNativeSend(UUID())
        @discardableResult
        func invalidateWakeUsageAfterSend(_ controller: any NativeAgentRuntimeControlling, previousVouch: UInt64) -> UInt64? {
            // A new count can arrive while the stdin call is suspended. Only retire the vouch
            // that existed before the write, never a newer provider reading.
            if session.contextCountVouchRevision == previousVouch,
               intentIsCurrent(intent, for: session), sessionOwnsClaudeController(controller, for: session)
            {
                session.invalidateClaudeWakeUsage()
                return session.contextCountVouchRevision
            }
            return nil
        }
        /// A control command acts only on the conversation it was admitted for and never interrupts.
        /// A rebind, a fresh-start fallback after a failed resume (whose staged recovery handoff stays
        /// for the next ordinary turn), or a turn in flight all refuse it.
        func controlCommandRefusal(
            _ command: AgentProviderControlCommand,
            controller: any NativeAgentRuntimeControlling
        ) async -> ClaudeNativeSendOutcome? {
            // The only suspension comes first; every identity fact is then checked synchronously, so
            // nothing can rebind between this answer and the caller's next step.
            let turnInFlight = await controller.hasTurnInFlight
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session),
                  command.claudeWakeCompaction?.isCurrent(for: session) != false
            else {
                return .superseded
            }
            // The admitted app-session incarnation: run preparation can suspend after the admitting
            // transaction's last fence, and a rebind may keep the provider conversation.
            guard session.persistentSessionBindingIdentity == command.expectedBinding,
                  !session.bindingTransitionInProgress
            else {
                return recordSendFailure(
                    "The session was rebound before the requested command could run, so it was not run.",
                    session: session,
                    intent: intent
                )
            }
            guard session.providerSessionID == command.expectedProviderConversation else {
                return recordSendFailure(
                    "Claude could not resume the conversation the requested command was for, so it was not run.",
                    session: session,
                    intent: intent
                )
            }
            guard !turnInFlight else {
                return recordSendFailure(
                    "Claude could not run the requested command because a provider turn is still in flight.",
                    session: session,
                    intent: intent
                )
            }
            return nil
        }
        /// The same refusal is reachable from three predicates that fail for different reasons and
        /// are indistinguishable in the UI, which cost a full diagnostic cycle. The bracketed code
        /// names the branch; it carries no identifiers or user content.
        func routeVerificationFailure(_ code: String) -> String {
            "\(session.selectedAgent.displayName) could not verify the exact RepoPrompt MCP route required for active oversight. No provider message was sent. Retry the run. \(ClaudeCoordinatorPolicy.routeVerificationFailureMarkerPrefix)\(code)]"
        }

        @MainActor func prepareClearTurn(_ controller: any NativeAgentRuntimeControlling) async -> ClaudeNativeSendOutcome? {
            if let providerControlCommand,
               let refusal = await controlCommandRefusal(providerControlCommand, controller: controller)
            {
                return refusal
            }
            // A control command or cooperative mid-turn steering never interrupts the active turn.
            let turnIsClear = if isMaintenance || isCooperativeSteering {
                true
            } else {
                await interruptClaudeTurnIfNeeded(
                    session: session,
                    intent: intent,
                    controller: controller,
                    handler: handler
                )
            }
            guard turnIsClear else {
                guard intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session)
                else {
                    return .superseded
                }
                return recordSendFailure(
                    "Claude native send failed because the active turn could not be interrupted safely.",
                    session: session,
                    intent: intent
                )
            }
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                return .superseded
            }
            return nil
        }

        @MainActor func recycleAndRefreshTracking(_ controller: any NativeAgentRuntimeControlling) async -> Bool {
            await recycleClaudeControllerForLaunchSettingsChange(
                session: session, existingController: controller,
                runtimeVariantChanged: effectiveClaudeRuntimeVariantChanged(for: session)
            )
            guard intentIsCurrent(intent, for: session) else { return false }
            await ensureClaudeToolTrackingIfNeeded(for: session, runID: intent.runID)
            handler = toolHandler(for: session)
            return true
        }

        @MainActor func refreshTrackingAfterRouteRetry() async -> Bool {
            guard intentIsCurrent(intent, for: session) else {
                hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                return false
            }
            await ensureClaudeToolTrackingIfNeeded(for: session, runID: intent.runID)
            handler = toolHandler(for: session)
            return true
        }

        @MainActor func acceptSentTurn(_ turnID: UUID, controller: any NativeAgentRuntimeControlling) async -> ClaudeNativeSendOutcome {
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                if !sessionOwnsClaudeController(controller, for: session) {
                    await controller.shutdown()
                }
                return .superseded
            }
            session.acceptClaudeHostTurn(turnID, isCooperative: isCooperativeSteering)
            if let cooperativeSteering {
                session.releaseClaudeCooperativeSettlementHold(
                    id: cooperativeSteering.holdID,
                    attemptID: cooperativeSteering.attemptID
                )
            }
            return .sent
        }

        // A controller this send launched (fresh start, or a replacement after a recycle) has a
        // RepoPrompt MCP child that may not have connected and committed its route yet, so its route
        // qualification may wait, boundedly, for the server-owned route token. A reused controller
        // never waits: a missing route there is a lost route and recycles at once, as before.
        var controllersLaunchedBySend: Set<ObjectIdentifier> = []
        var routeWaitSecondsSpent: TimeInterval = 0
        var hasRecycledAfterRouteWait = false

        for attempt in 0 ..< 3 {
            let controllerBeforeEnsure = session.claudeController.map { ObjectIdentifier($0 as AnyObject) }
            if isSelfNote {
                guard let selfCompactDispatchID,
                      session.selfCompactNoteDispatchIsCurrent(selfCompactDispatchID),
                      session.claudeController != nil,
                      !hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session, providerLaunchInput: providerLaunchInput),
                      session.providerSessionID == session.selfCompactState.active?.compactProviderConversation,
                      session.selfCompactState.active?.owner?.matchesLocalBinding(session) == true
                else { return .superseded }
            }
            if let proactiveCompact, !proactiveCompact.isCurrent(for: session) { return .superseded }
            switch usesExistingControllerOnly ? .ready : await ensureClaudeNativeSession(session: session, intent: intent, providerLaunchInput: providerLaunchInput, routingLease: routingLease, controlCommand: providerControlCommand?.isClaudeOverflowRecovery == true ? providerControlCommand : nil) {
            case .ready:
                break
            case let .failed(message):
                return recordSendFailure(message, session: session, intent: intent)
            case .superseded:
                return .superseded
            }
            guard intentIsCurrent(intent, for: session) else {
                return .superseded
            }
            guard let controller = session.claudeController else {
                if isCooperativeSteering {
                    return recordSendFailure(ClaudeCoordinatorPolicy.inputNotSentMessage, session: session, intent: intent)
                }
                return .superseded
            }
            if let cooperativeSteering,
               ObjectIdentifier(controller as AnyObject) != cooperativeSteering.expectedControllerID
            {
                return recordSendFailure(ClaudeCoordinatorPolicy.inputNotSentMessage, session: session, intent: intent)
            }
            guard await retainRoutingCleanup(from: routingLease, on: controller, for: session),
                  inputResourcesAreCurrent(), intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else { return .superseded }
            let ensuredControllerID = ObjectIdentifier(controller as AnyObject)
            if ensuredControllerID != controllerBeforeEnsure {
                controllersLaunchedBySend.insert(ensuredControllerID)
            }

            // A provider control command was admitted against an idle target for one conversation. A
            // stale admission is refused here rather than interrupting work the overseer never had
            // authority to stop.
            if let providerControlCommand,
               let refusal = await controlCommandRefusal(providerControlCommand, controller: controller)
            {
                return refusal
            }

            if hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session, providerLaunchInput: providerLaunchInput) {
                if proactiveCompact != nil { return .superseded }
                if isCooperativeSteering {
                    return recordSendFailure(ClaudeCoordinatorPolicy.inputNotSentMessage, session: session, intent: intent)
                }
                if let refusal = await prepareClearTurn(controller) { return refusal }
                guard await recycleAndRefreshTracking(controller) else { return .superseded }
                continue
            }

            let hasActiveSession = await controller.hasActiveSession
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                return .superseded
            }
            guard hasActiveSession else {
                return recordSendFailure(
                    "Claude native send failed because the provider session is not active.",
                    session: session,
                    intent: intent
                )
            }

            if let refusal = await prepareClearTurn(controller) { return refusal }

            // Reconcile the lifetime reader before sending: an EOF/reset may have replaced
            // its stream even while the attempt's recoverable inbox remains reserved.
            await reconcileEventListener(for: session, controller: controller)
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                return .superseded
            }

            // A control command carries no oversight supplement, so its ordinary native route
            // and conversation fences suffice without the additional oversight route proof.
            // Steering (recovery disallowed) never waits: it must keep failing closed at once.
            let mayWaitForRoute = !isMaintenance
                && allowsCatalogRouteControllerRecovery
                && controllersLaunchedBySend.contains(ensuredControllerID)
            var routeWait: AgentSessionLinkExecutionRuntime.ProviderInputRouteWait?
            let routeWaitBudget = min(
                providerInputRouteWaitTimeoutSeconds,
                providerInputRouteTotalWaitBudgetSeconds - routeWaitSecondsSpent
            )
            if mayWaitForRoute, routeWaitBudget > 0 {
                routeWait = .init(timeout: routeWaitBudget) { [weak self] in
                    guard let self else { return false }
                    return intentIsCurrent(intent, for: session)
                        && sessionOwnsClaudeController(controller, for: session)
                }
            }
            let routeWaitStartedAt = Date()
            var routeReadiness = !isMaintenance
                ? await hostCapabilities.qualifyAgentSessionLinkProviderInputRoute(session, routeWait)
                : .notRequired
            if routeWait != nil {
                routeWaitSecondsSpent += Date().timeIntervalSince(routeWaitStartedAt)
            }
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                return .superseded
            }
            let requiresFinalRouteFence = !isMaintenance
            switch routeReadiness {
            case .notRequired, .ready:
                break
            case .cancelled, .superseded:
                hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                return .superseded
            case .unavailable:
                // A freshly launched controller whose route wait ran out (or whose send already
                // spent the total budget) recycles at most once per send; a reused controller's
                // missing route keeps the immediate recycle. Both stay inside the attempt bound.
                let routeWaitTimedOut = mayWaitForRoute
                if allowsCatalogRouteControllerRecovery,
                   attempt < 2,
                   !(routeWaitTimedOut && hasRecycledAfterRouteWait),
                   await recycleClaudeControllerForCatalogRouteRecovery(
                       session: session,
                       existingController: controller,
                       reinstallRunRoutingPolicy: reinstallRunRoutingPolicy
                   )
                {
                    if routeWaitTimedOut {
                        hasRecycledAfterRouteWait = true
                    }
                    guard await refreshTrackingAfterRouteRetry() else { return .superseded }
                    continue
                }
                hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                return recordSendFailure(
                    routeVerificationFailure("unavailable"),
                    session: session,
                    intent: intent
                )
            }

            // Validate launch settings before ordinary-turn configuration application below.
            // Application can suspend, so the complete snapshot is fenced again before dispatch.
            if hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session, providerLaunchInput: providerLaunchInput) {
                if proactiveCompact != nil { return .superseded }
                if isCooperativeSteering {
                    return recordSendFailure(ClaudeCoordinatorPolicy.inputNotSentMessage, session: session, intent: intent)
                }
                guard await recycleAndRefreshTracking(controller) else { return .superseded }
                continue
            }

            if requiresFinalRouteFence,
               !hostCapabilities.hasCurrentAgentSessionLinkProviderInputRoute(session, routeReadiness)
            {
                if allowsCatalogRouteControllerRecovery,
                   attempt < 2,
                   await recycleClaudeControllerForCatalogRouteRecovery(
                       session: session,
                       existingController: controller,
                       reinstallRunRoutingPolicy: reinstallRunRoutingPolicy
                   )
                {
                    guard await refreshTrackingAfterRouteRetry() else { return .superseded }
                    continue
                }
                hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                return recordSendFailure(
                    routeVerificationFailure("fence"),
                    session: session,
                    intent: intent
                )
            }

            let controllerID = ObjectIdentifier(controller)
            if appliedAutoEffortByTabID[session.tabID]?.controllerID != controllerID {
                appliedAutoEffortByTabID.removeValue(forKey: session.tabID)
            }
            let selectedProvider = session.selectedAgent
            let selectedModelRaw = session.selectedModelRaw
            let selectedModel = effectiveClaudeModel(for: session)
            let manualEffort = currentClaudeEffortLevel(for: session)
            func configurationIsCurrent() -> Bool {
                !Task.isCancelled
                    && intentIsCurrent(intent, for: session)
                    && sessionOwnsClaudeController(controller, for: session)
                    && session.selectedAgent == selectedProvider
                    && session.selectedModelRaw == selectedModelRaw
                    && effectiveClaudeModel(for: session) == selectedModel
                    && currentClaudeEffortLevel(for: session) == manualEffort
            }
            let autoEffort: ClaudeCodeEffortLevel? = {
                guard let autoEffortSelection,
                      autoEffortSelection.isCurrent(
                          provider: session.selectedAgent,
                          selectedModelRaw: session.selectedModelRaw,
                          manualEffortRaw: manualEffort.rawValue,
                          configuration: autoEffortConfigurationProvider()
                      ),
                      AutoEffortModelPolicy.claudeEfforts(
                          modelRaw: session.selectedModelRaw,
                          advertised: AgentModelCatalog.supportedClaudeEfforts(
                              forSelectedModelRaw: session.selectedModelRaw,
                              agentKind: session.selectedAgent
                          )
                      ).contains(autoEffortSelection.effortRaw)
                else { return nil }
                return ClaudeCodeEffortLevel.parse(autoEffortSelection.effortRaw)
            }()
            if !isMaintenance,
               autoEffortSelection != nil, autoEffort == nil, let auditTurnID
            {
                session.updateAutomationAudit(turnID: auditTurnID) {
                    if $0.autoEffort.decision == .selected {
                        $0.autoEffort.application = .fallbackToManual
                        $0.autoEffort.fallbackApplied = true
                    }
                }
                hostCapabilities.scheduleSave(session)
            }
            var configurationProof: NativeAgentRuntimeConfigurationProof?
            if !isMaintenance {
                var appliedAutoEffort = autoEffort
                let application: NativeAgentRuntimeConfigurationApplication
                do {
                    application = try await controller.applyModelAndEffortWithProof(
                        model: selectedModel,
                        effortLevel: autoEffort ?? manualEffort
                    )
                } catch {
                    // Only optional Auto may fall back, and only for the same still-current model.
                    // Application failure is not a missing conversation or fresh-start recovery.
                    guard configurationIsCurrent() else { return .superseded }
                    let applicationError = (error as? NativeAgentRuntimeConfigurationFailure)?.underlyingError ?? error
                    if case NativeAgentRuntimeControllerError.liveModelSwitchRequiresRestart = applicationError {
                        if isCooperativeSteering {
                            return recordSendFailure(ClaudeCoordinatorPolicy.inputNotSentMessage, session: session, intent: intent)
                        }
                        await recycleClaudeControllerForLaunchSettingsChange(
                            session: session, existingController: controller, runtimeVariantChanged: false
                        )
                        guard intentIsCurrent(intent, for: session) else { return .superseded }
                        await ensureClaudeToolTrackingIfNeeded(for: session, runID: intent.runID)
                        handler = toolHandler(for: session)
                        continue
                    }
                    guard autoEffort != nil, let failure = error as? NativeAgentRuntimeConfigurationFailure else {
                        return recordSendFailure(
                            "Claude could not apply model and effort before sending: \(error.localizedDescription)",
                            session: session,
                            intent: intent
                        )
                    }
                    do {
                        application = try await controller.applyModelAndEffortWithProof(
                            model: selectedModel,
                            effortLevel: manualEffort,
                            replacingFailure: failure
                        )
                        appliedAutoEffort = nil
                    } catch {
                        guard configurationIsCurrent() else { return .superseded }
                        return recordSendFailure(
                            "Claude could not restore manual effort before sending: \(error.localizedDescription)",
                            session: session,
                            intent: intent
                        )
                    }
                }
                // A landed Auto write still needs restoration, even when it cannot authorize a turn.
                if application == .appliedButSuperseded, let appliedAutoEffort,
                   sessionOwnsClaudeController(controller, for: session), appliedAutoEffortByTabID[session.tabID] == nil
                {
                    appliedAutoEffortByTabID[session.tabID] = (controllerID, appliedAutoEffort)
                }
                guard configurationIsCurrent() else { return .superseded }
                guard autoEffort == nil || autoEffortSelection?.isCurrent(
                    provider: session.selectedAgent,
                    selectedModelRaw: session.selectedModelRaw,
                    manualEffortRaw: manualEffort.rawValue,
                    configuration: autoEffortConfigurationProvider()
                ) == true
                else {
                    return recordSendFailure(
                        "Claude effort selection changed while applying configuration. No message was sent; retry the turn.",
                        session: session,
                        intent: intent
                    )
                }
                switch application {
                case let .applied(proof):
                    configurationProof = proof
                case .appliedButSuperseded, .superseded, .notReady:
                    return recordSendFailure(
                        "Claude model configuration is not current or ready. No message was sent; retry the turn.",
                        session: session,
                        intent: intent
                    )
                }
                if hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session, providerLaunchInput: providerLaunchInput) {
                    continue
                }
                if routeReadiness == .notRequired,
                   !hostCapabilities.hasCurrentAgentSessionLinkProviderInputRoute(session, routeReadiness)
                {
                    routeReadiness = await hostCapabilities.qualifyAgentSessionLinkProviderInputRoute(session, nil)
                    guard configurationIsCurrent() else { return .superseded }
                }
                if requiresFinalRouteFence,
                   !hostCapabilities.hasCurrentAgentSessionLinkProviderInputRoute(session, routeReadiness)
                {
                    return recordSendFailure(
                        routeVerificationFailure("configuration-fence"),
                        session: session,
                        intent: intent
                    )
                }
                if let appliedAutoEffort {
                    appliedAutoEffortByTabID[session.tabID] = (controllerID, appliedAutoEffort)
                } else {
                    appliedAutoEffortByTabID.removeValue(forKey: session.tabID)
                }
                if let auditTurnID, autoEffort != nil {
                    session.updateAutomationAudit(turnID: auditTurnID) {
                        $0.autoEffort.application = appliedAutoEffort == nil ? .fallbackToManual : .controlAccepted
                        $0.autoEffort.fallbackApplied = appliedAutoEffort == nil
                    }
                    hostCapabilities.scheduleSave(session)
                }
            }

            // A provider control command is exactly its fixed native text: no staged handoff, oversight
            // supplement, dispatch claim, instruction packaging, or audit — any of those would turn it
            // into ordinary prose. The supplement it skips stays owed to the next ordinary turn.
            if let providerControlCommand {
                if let dispatchID = providerControlCommand.selfCompactDispatchID {
                    let active = session.selfCompactState.active
                    guard dispatchID == selfCompactDispatchID,
                          dispatchID.stage == .compact,
                          active?.id == dispatchID.requestID,
                          active?.compactRunID == intent.runID,
                          active?.phase == .dispatchingCompact || active?.phase == .awaitingCompactTurn,
                          session.selfCompactDispatchIsCurrent?() != false
                    else { return .superseded }
                }
                // The last check before the write: the controller has no atomic idle-send, so this
                // narrows the window to the send call itself.
                if let refusal = await controlCommandRefusal(providerControlCommand, controller: controller) {
                    return refusal
                }
                if providerControlCommand.selfCompactDispatchID != nil,
                   session.selfCompactDispatchIsCurrent?() == false
                {
                    return .superseded
                }
                if proactiveCompact != nil {
                    guard inputResourcesAreCurrent(), session.claudeExpectedTurnIDs.isEmpty else { return .superseded }
                }
                do {
                    let previousVouch = session.contextCountVouchRevision
                    defer { invalidateWakeUsageAfterSend(controller, previousVouch: previousVouch) }
                    let turnID: UUID
                    if proactiveCompact != nil {
                        turnID = try await controller.sendIsolatedCompact(expectedConversation: providerControlCommand.expectedProviderConversation)
                    } else if providerControlCommand.isClaudeOverflowRecovery {
                        guard let active = session.selfCompactState.active, active.claudeOverflowHoldID != nil,
                              providerControlCommand.selfCompactDispatchID?.requestID == active.id,
                              active.compactProviderConversation == providerControlCommand.expectedProviderConversation
                        else { return .superseded }
                        turnID = try await controller.compactContext(expectedConversationID: providerControlCommand.expectedProviderConversation)
                    } else {
                        turnID = try await controller.sendUserMessage(providerControlCommand.providerText)
                    }
                    return await acceptSentTurn(turnID, controller: controller)
                } catch {
                    guard intentIsCurrent(intent, for: session),
                          sessionOwnsClaudeController(controller, for: session)
                    else {
                        if !sessionOwnsClaudeController(controller, for: session) {
                            await controller.shutdown()
                        }
                        return .superseded
                    }
                    return recordSendFailure(
                        "Claude native command failed: \(error.localizedDescription)",
                        session: session,
                        intent: intent
                    )
                }
            }

            if let dispatchID = selfCompactDispatchID, dispatchID.stage == .note {
                let active = session.selfCompactState.active
                guard active?.id == dispatchID.requestID,
                      active?.owner?.matchesLocalBinding(session) == true,
                      active?.phase == .dispatchingNote,
                      active?.compactProviderConversation == session.providerSessionID,
                      text == active.map({ AgentSelfCompactNoteEnvelope.frame($0.note) }),
                      await !(controller.hasTurnInFlight),
                      intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session),
                      session.selfCompactNoteDispatchIsCurrent(dispatchID)
                else { return .superseded }
                var state = session.selfCompactState
                guard state.noteWillAttempt(dispatchID) else { return .superseded }
                session.selfCompactState = state
                hostCapabilities.scheduleSave(session)
                do {
                    let previousVouch = session.contextCountVouchRevision
                    defer { invalidateWakeUsageAfterSend(controller, previousVouch: previousVouch) }
                    let turnID = try await controller.sendUserMessage(text)
                    state = session.selfCompactState
                    if state.noteAccepted(dispatchID) {
                        session.appendItem(AgentChatItem.selfCompactionNoteRestored(sequenceIndex: session.nextSequenceIndex))
                        hostCapabilities.requestUIRefresh(session, true)
                    }
                    session.selfCompactState = state
                    hostCapabilities.scheduleSave(session)
                    guard intentIsCurrent(intent, for: session),
                          sessionOwnsClaudeController(controller, for: session)
                    else { return .superseded }
                    session.acceptClaudeHostTurn(turnID)
                    return .sent
                } catch {
                    state = session.selfCompactState
                    _ = state.noteTransportFailed(dispatchID)
                    session.selfCompactState = state
                    hostCapabilities.scheduleSave(session)
                    return recordSendFailure(
                        "Claude continuation note delivery is uncertain: \(error.localizedDescription)",
                        session: session,
                        intent: intent
                    )
                }
            }

            var attemptedParkedNoteID: AgentSelfCompactionDispatchID?
            func recordOrdinaryDispatchAttempt() {
                guard let auditTurnID else { return }
                session.updateAutomationAudit(turnID: auditTurnID) {
                    $0.providerDispatchAttempted = true
                }
                hostCapabilities.scheduleSave(session)
            }
            do {
                let outboundText = hostCapabilities.prependPendingHandoff(text, session)
                var selfCompactState = session.selfCompactState
                if selfCompactState.cancelStaleParkedNote(for: session) {
                    session.selfCompactState = selfCompactState
                    hostCapabilities.scheduleSave(session)
                }
                let parked = session.selfCompactState.parkedNote.flatMap { candidate in
                    session.selfCompactNoteDispatchIsCurrent(candidate.dispatchID) ? candidate : nil
                }
                let textWithNote = parked.map { $0.frame + "\n\n" + outboundText } ?? outboundText
                // Applied after handoff composition and before delivery-mode packaging, so the
                // oversight supplement remains the final RepoPrompt envelope in the user-message
                // channel regardless of native-system or XML instruction delivery.
                let monitoring = hostCapabilities.decorateAgentSessionLinkPrompt(
                    textWithNote,
                    session,
                    promptDispatchID
                )
                // A lane-update dispatch has no base user instruction. If its required batch was
                // revoked, acknowledged, revision-fenced, or omitted by the shared budget, stop before
                // `sendUserMessage`; `.superseded` is the quiet no-provider-call outcome.
                defer { withExtendedLifetime(monitoring.quietMarkerProducerLifetime) {} }
                guard !monitoring.mustAbortDispatch else {
                    hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                    return .superseded
                }
                guard await providerLaunchInput?.validate(for: session) ?? true,
                      inputResourcesAreCurrent(), !Task.isCancelled, intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session), configurationIsCurrent(),
                      !requiresFinalRouteFence || hostCapabilities.hasCurrentAgentSessionLinkProviderInputRoute(session, routeReadiness),
                      await validateInputResources?() ?? true,
                      inputResourcesAreCurrent(), !Task.isCancelled, intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session), configurationIsCurrent(),
                      !requiresFinalRouteFence || hostCapabilities.hasCurrentAgentSessionLinkProviderInputRoute(session, routeReadiness)
                else {
                    hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                    return .superseded
                }
                let inputProof = await hostCapabilities.proveLocalInput(session, monitoring.claim)
                guard inputResourcesAreCurrent() else {
                    hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                    return .failed(message: "The input resource generation changed before Claude dispatch.")
                }
                guard !Task.isCancelled, intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session)
                else {
                    hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                    return .superseded
                }
                guard hostCapabilities.acquireAgentSessionLinkPhysicalDispatch(
                    session,
                    promptDispatchID
                ) else {
                    hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                    return .superseded
                }
                let instructions = agentModeInstructionInjection(for: session)
                guard let configurationProof,
                      configurationIsCurrent(),
                      !hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session, providerLaunchInput: providerLaunchInput),
                      !requiresFinalRouteFence || hostCapabilities.hasCurrentAgentSessionLinkProviderInputRoute(session, routeReadiness)
                else {
                    hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                    return .superseded
                }
                if let parked {
                    var state = session.selfCompactState
                    guard state.noteWillAttempt(parked.dispatchID) else { return .superseded }
                    attemptedParkedNoteID = parked.dispatchID
                    session.selfCompactState = state
                    hostCapabilities.scheduleSave(session)
                }
                let released = hostCapabilities.handoffLocalInput(session, promptDispatchID, monitoring.claim, inputProof)
                guard !released.mustAbortDispatch else { return .superseded }
                let oracle = session.oracleBackgroundAwareness.reserve(session: session, providerID: ObjectIdentifier(controller))
                defer { session.oracleBackgroundAwareness.release(oracle) }
                let ordinaryText = released.text(textWithNote)
                let providerBoundText = providerBoundUserMessage(oracle?.decorating(ordinaryText) ?? ordinaryText, instructions: instructions)
                let inputInbox = controllerListeners[session.tabID]?.subscription
                inputInbox?.beginInputHandoff()
                defer { inputInbox?.endInputHandoff() }
                inputAttemptChanged?(true)
                let previousVouch = session.contextCountVouchRevision
                let priorLoad = overflowEvidence == nil ? nil : hostCapabilities.observationContextLoad(session)
                let priorConversation = session.providerSessionID
                let priorModel = session.selectedModelRaw
                let priorBoundary = session.claudeCompactBoundaryID
                let priorCompactedAt = session.contextCompactedAt
                let installation = controllerListeners[session.tabID]?.installationWitness
                var withdrawnVouchRevision: UInt64?
                let turnID: UUID
                do {
                    defer { withdrawnVouchRevision = invalidateWakeUsageAfterSend(controller, previousVouch: previousVouch) }
                    providerLaunchInput?.dispatchObservation?.beginAttempt()
                    turnID = try await controller.sendUserMessage(
                        providerBoundText,
                        configuration: configurationProof,
                        delivery: isCooperativeSteering ? .cooperativeNext : .standard
                    )
                }
                providerLaunchInput?.dispatchObservation?.confirmDispatch()
                session.oracleBackgroundAwareness.accept(oracle)
                recordOrdinaryDispatchAttempt()
                if let parked {
                    var state = session.selfCompactState
                    if state.noteAccepted(parked.dispatchID) {
                        session.appendItem(AgentChatItem.selfCompactionNoteRestored(sequenceIndex: session.nextSequenceIndex))
                        hostCapabilities.requestUIRefresh(session, true)
                    }
                    session.selfCompactState = state
                    hostCapabilities.scheduleSave(session)
                }
                if let auditTurnID {
                    let acceptedAutoEffortRaw = appliedAutoEffortByTabID[session.tabID].flatMap { applied in
                        applied.controllerID == controllerID && applied.effort == autoEffort
                            ? applied.effort.rawValue : nil
                    }
                    session.updateAutomationAudit(turnID: auditTurnID) {
                        $0.recordClaudeTurnAccepted(
                            autoEffortRaw: acceptedAutoEffortRaw,
                            manualEffortRaw: manualEffort.rawValue
                        )
                    }
                    hostCapabilities.scheduleSave(session)
                }
                // The returned provider turn ID is the acceptance signal. Acknowledge before the
                // currency guard: even a locally superseded turn delivered this supplement.
                hostCapabilities.acceptAgentSessionLinkPromptClaim(session, monitoring.dispatchContext, released.claim)
                let outcome = await acceptSentTurn(turnID, controller: controller)
                if outcome == .sent, let overflowEvidence, let installation, let withdrawnVouchRevision,
                   let priorConversation, !priorConversation.isEmpty, priorLoad?.confidence == .exact,
                   ClaudeOverflowRecoveryPolicy.historyIsNearLimit(used: priorLoad?.usedTokens, window: priorLoad?.windowTokens)
                {
                    let evidence = OverflowInputEvidence(
                        inputID: turnID, writer: overflowEvidence.writer, intent: intent,
                        installation: installation, controllerID: ObjectIdentifier(controller),
                        conversation: priorConversation, model: priorModel, compactBoundary: priorBoundary,
                        compactedAt: priorCompactedAt, withdrawnVouchRevision: withdrawnVouchRevision
                    )
                    if overflowInputEvidenceIsCurrent(evidence, for: session) { overflowEvidence.accept(evidence) }
                }
                return outcome
            } catch NativeAgentRuntimeControllerError.configurationNotCurrent,
                NativeAgentRuntimeControllerError.cancelledBeforeWrite,
                NativeAgentRuntimeControllerError.cooperativeSteeringUnsupported
            {
                inputAttemptChanged?(false)
                providerLaunchInput?.dispatchObservation?.confirmNotAttempted()
                // The controller guarantees zero writes for these typed refusals. Undo only this
                // note's attempt marker, never a replacement's state or a transport failure.
                if let attemptedParkedNoteID {
                    var state = session.selfCompactState
                    if state.noteDefinitivelyNotAttempted(attemptedParkedNoteID) {
                        session.selfCompactState = state
                        hostCapabilities.scheduleSave(session)
                    }
                }
                hostCapabilities.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, promptDispatchID)
                guard intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session)
                else { return .superseded }
                return recordSendFailure(
                    ClaudeCoordinatorPolicy.inputNotSentMessage,
                    session: session,
                    intent: intent
                )
            } catch {
                recordOrdinaryDispatchAttempt()
                if let attemptedParkedNoteID {
                    var state = session.selfCompactState
                    _ = state.noteTransportFailed(attemptedParkedNoteID)
                    session.selfCompactState = state
                    hostCapabilities.scheduleSave(session)
                }
                hostCapabilities.recordAgentSessionLinkPhysicalDispatchFailure(session, promptDispatchID)
                guard intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session)
                else {
                    if !sessionOwnsClaudeController(controller, for: session) {
                        await controller.shutdown()
                    }
                    return .superseded
                }
                return recordSendFailure(
                    "Claude native send failed: \(error.localizedDescription)",
                    session: session,
                    intent: intent
                )
            }
        }

        return recordSendFailure(
            "Claude native send failed because launch settings changed repeatedly before dispatch.",
            session: session,
            intent: intent
        )
    }

    /// Replaces a retained Claude process whose MCP connection disappeared between turns.
    ///
    /// The provider message has not been attempted when this runs. Retiring the controller keeps the
    /// process run and captured provider session ID, so the next iteration resumes the same Claude
    /// conversation while establishing a fresh RepoPrompt MCP connection and exact catalog route.
    ///
    /// The retired process's MCP child consumed (or still holds) the run's one-shot admission
    /// policy, so the replacement's child would be refused without a fresh one.
    /// `reinstallRunRoutingPolicy` re-arms it after retirement and before the replacement launches;
    /// a refusal ends the recovery, since the replacement could not be admitted.
    private func recycleClaudeControllerForCatalogRouteRecovery(
        session: AgentTabSession,
        existingController: any NativeAgentRuntimeControlling,
        reinstallRunRoutingPolicy: (@MainActor () async -> Bool)?
    ) async -> Bool {
        guard let detached = detachClaudeController(
            existingController,
            from: session,
            removeToolTracking: true
        ) else {
            return false
        }
        if let owner = session.activeRunOwnership, session.isCurrentRunAttemptForCurrentBinding(owner) {
            session.recordRunProgress(ownership: owner, kind: .stageTransition, stage: .retrying, retryIntent: .applicationManaged)
        }
        _ = await retireClaudeController(
            detached,
            for: session,
            captureProviderSessionID: true
        )
        if let reinstallRunRoutingPolicy {
            return await reinstallRunRoutingPolicy()
        }
        return true
    }

    private func recordSendFailure(
        _ message: String,
        session: AgentTabSession,
        intent: ClaudeNativeSessionIntent
    ) -> ClaudeNativeSendOutcome {
        guard intentIsCurrent(intent, for: session) else { return .superseded }
        if session.items.last?.kind != .error || session.items.last?.text != message {
            session.appendItem(
                AgentChatItem.error(
                    message,
                    sequenceIndex: session.nextSequenceIndex
                )
            )
        }
        session.isDirty = true
        hostCapabilities.requestUIRefresh(session, true)
        hostCapabilities.scheduleSave(session)
        return .failed(message: message)
    }

    /// Drain one request at a time. Superseding a steer while one reply is in
    /// flight must leave all later requests visible and answerable.
    static func cancelApprovalsForInterrupt(
        session: AgentTabSession,
        listener: ClaudeControllerEventListener?,
        isCurrent: () -> Bool,
        changed: () -> Void,
        cancel: (String) async -> Void
    ) async -> Bool {
        guard isCurrent() else { return false }
        var ids = listener?.pendingApprovalIDs ?? []
        let visible = session.pendingApprovals
        for request in visible {
            if case let .claudeControl(id) = request.requestID, !ids.contains(id) { ids.append(id) }
        }
        var handled: Set<String> = []
        for id in ids where handled.insert(id).inserted {
            guard isCurrent() else { return false }
            if let original = visible.first(where: { $0.requestID == .claudeControl(id) }) {
                guard session.pendingApprovals.contains(original) else { continue }
            }
            // A queued listener event may now be on screen.
            listener?.cancelPendingApproval(id)
            let removed = session.removePendingApprovals { $0.requestID == .claudeControl(id) }
            if !removed.isEmpty {
                AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
                if session.runState == .running {
                    session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
                    session.setRunningStatus("Thinking…", source: .transport)
                }
                changed()
            }
            await cancel(id)
        }
        return isCurrent()
    }

    private func interruptClaudeTurnIfNeeded(
        session: AgentTabSession,
        intent: ClaudeNativeSessionIntent,
        controller: any NativeAgentRuntimeControlling,
        handler: ClaudeAgentToolTrackingHandler
    ) async -> Bool {
        let listener = controllerListeners[session.tabID]
        let installation = listener?.installationWitness
        let run = session.runID
        let attempt = session.activeRunAttemptID
        func ownsInterrupt() -> Bool {
            !Task.isCancelled && session.runID == run && session.activeRunAttemptID == attempt
                && intentIsCurrent(intent, for: session) && sessionOwnsClaudeController(controller, for: session)
                && controllerListeners[session.tabID] === listener && listener?.installationWitness == installation
        }
        let hadTurnInFlight = await controller.hasTurnInFlight
        guard ownsInterrupt() else { return false }
        guard hadTurnInFlight else { return true }

        if let runID = session.runID {
            switch await awaitSteeringInterruptSafePoint(
                session: session,
                runID: runID,
                handler: handler
            ) {
            case .ready:
                break
            case let .timedOut(_, _, stillActive) where !stillActive:
                // Local MCP execution is already idle; a lagging provider ACK should not
                // bounce the queued steer if Claude accepts the native interrupt/resend.
                break
            case .cancelled, .timedOut:
                return false
            }
        }

        guard await Self.cancelApprovalsForInterrupt(
            session: session,
            listener: listener,
            isCurrent: ownsInterrupt,
            changed: { hostCapabilities.requestUIRefresh(session, true) },
            cancel: { await controller.respondToPermissionRequest(id: $0, decision: .cancel) }
        ) else { return false }
        let interruptOutcome = await controller.interruptTurn(reason: "interrupt")
        switch interruptOutcome {
        case .acknowledged, .noTurnInFlight:
            return true
        case .timedOut, .failed:
            // Race tolerance: the active turn may have naturally completed after our
            // initial hasTurnInFlight check but before the interrupt was acknowledged.
            // Re-check and only proceed if the turn has already ended.
            let stillInFlight = await controller.hasTurnInFlight
            return !stillInFlight
        }
    }

    /// Detaches the current Claude controller and its tool tracker synchronously
    /// so a replacement run cannot be affected by the old controller's async cleanup.
    func prepareClaudeCancelSync(_ session: AgentTabSession) -> DetachedClaudeController? {
        guard session.selectedAgent.usesClaudeNativeRuntime else { return nil }
        invalidateControllerRetirement(for: session)
        let detached = session.claudeController.flatMap {
            detachClaudeController($0, from: session, removeToolTracking: true, preservingAttemptEvents: false)
        }
        if detached == nil {
            clearClaudeControllerLaunchMetadata(for: session)
        }
        // Force reset: user cancel / provider identity transition — no run
        // survives, and this synchronous path decides that authoritatively.
        AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        session.clearClaudeCooperativeSettlementHolds()
        return detached
    }

    private func prepareClaudeProviderIdentityResetSync(
        _ session: AgentTabSession
    ) -> DetachedClaudeController? {
        let detached = prepareClaudeCancelSync(session)
        rotateClaudeRuntimeEpoch(for: session)
        invalidatePendingClaudeResumeTransfer(for: session)
        session.providerSessionID = nil
        session.providerCleanupHandle = nil
        return detached
    }

    func prepareFreshConversationAfterOverflow(_ session: AgentTabSession) {
        let detached = prepareClaudeProviderIdentityResetSync(session)
        beginClaudeResumeTransferIfNeeded(for: session, oldController: detached, captureProviderSessionID: false)
    }

    func handleProviderIdentityTransitionSync(
        session: AgentTabSession,
        from previousAgent: AgentProviderKind,
        to nextAgent: AgentProviderKind
    ) {
        guard previousAgent.usesClaudeNativeRuntime,
              !nextAgent.usesClaudeNativeRuntime || previousAgent != nextAgent
        else {
            return
        }
        let detached = prepareClaudeProviderIdentityResetSync(session)
        Task { await cancelClaudeRun(session, oldController: detached) }
    }

    func handleProviderIdentityTransition(
        session: AgentTabSession,
        from previousAgent: AgentProviderKind,
        to nextAgent: AgentProviderKind
    ) async {
        guard previousAgent.usesClaudeNativeRuntime,
              !nextAgent.usesClaudeNativeRuntime || previousAgent != nextAgent
        else {
            return
        }
        let detached = prepareClaudeProviderIdentityResetSync(session)
        await cancelClaudeRun(session, oldController: detached)
    }

    func prepareForConversationResetSync(_ session: AgentTabSession) {
        let detached = prepareClaudeCancelSync(session)
        invalidatePendingClaudeResumeTransfer(for: session)
        Task { await cancelClaudeRun(session, oldController: detached) }
    }

    @discardableResult
    func beginClaudeResumeTransferIfNeeded(
        for session: AgentTabSession,
        oldController: DetachedClaudeController?,
        captureProviderSessionID: Bool = true
    ) -> Task<NativeAgentRuntimeSessionRef, Never>? {
        guard let oldController else { return nil }
        return lifecycleState.beginResumeTransfer(
            for: session.tabID,
            contextEpoch: oldController.contextEpoch,
            captureProviderSessionID: captureProviderSessionID
        ) { [self, session] in
            await cancelClaudeRunAndCaptureSessionRef(session, oldController: oldController)
        }
    }

    func awaitPendingClaudeResumeTransferIfNeeded(
        for session: AgentTabSession
    ) async {
        await lifecycleState.awaitPendingResumeTransfer(for: session) { [hostCapabilities] in
            hostCapabilities.scheduleSave(session)
        }
    }

    func currentClaudeRuntimeEpoch(for session: AgentTabSession) -> UUID {
        lifecycleState.currentClaudeRuntimeEpoch(for: session.tabID)
    }

    /// Rotates the session's Claude runtime context epoch. Resume transfers
    /// stamped with the previous epoch can no longer pass the write guard, so a
    /// late detached-controller teardown cannot stamp its old session reference
    /// onto the new provider context. In-memory only; never persisted.
    func rotateClaudeRuntimeEpoch(for session: AgentTabSession) {
        lifecycleState.rotateClaudeRuntimeEpoch(for: session.tabID)
    }

    #if DEBUG
        /// Registers a transfer the way a detached-controller teardown would, for tests that
        /// need the completion path without a live controller.
        func test_registerResumeTransfer(for session: AgentTabSession, controller: any NativeAgentRuntimeControlling) {
            test_registerResumeTransfer(
                for: session,
                oldController: test_makeDetachedClaudeController(for: session, controller: controller)
            )
        }

        func test_registerResumeTransfer(for session: AgentTabSession, oldController: DetachedClaudeController) {
            beginClaudeResumeTransferIfNeeded(for: session, oldController: oldController)
        }
    #endif

    func hasPendingResumeTransfer(
        for session: AgentTabSession
    ) -> Bool {
        lifecycleState.hasPendingResumeTransfer(for: session.tabID)
    }

    func invalidatePendingClaudeResumeTransfer(
        for session: AgentTabSession
    ) {
        lifecycleState.invalidatePendingResumeTransfer(for: session.tabID)
    }

    /// Async cleanup for a synchronously detached controller after cancel.
    func cancelClaudeRun(
        _ session: AgentTabSession,
        oldController: DetachedClaudeController?
    ) async {
        guard let oldController else { return }
        _ = await cancelClaudeRunAndCaptureSessionRef(session, oldController: oldController)
    }

    private func cancelClaudeRunAndCaptureSessionRef(
        _ session: AgentTabSession,
        oldController: DetachedClaudeController
    ) async -> NativeAgentRuntimeSessionRef {
        let controller = oldController.controller
        for id in oldController.pendingPermissionIDs {
            await controller.respondToPermissionRequest(id: id, decision: .cancel)
        }
        let interruptOutcome = await controller.interruptTurn(reason: "interrupt")
        await stopToolTracking(oldController, for: session)
        if interruptOutcome == .acknowledged {
            // Give Claude ~200 ms to persist any in-flight state before we
            // tear down the process. The UI doesn't block on this — the
            // controller was already detached by prepareClaudeCancelSync.
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        let sessionRef = await controller.currentSessionRef()
        await controller.shutdown()
        return sessionRef
    }

    /// Final host drain has already captured this idle controller and its exact settlement
    /// receipt. Withdraw its listener before shutdown so expected EOF cannot masquerade as
    /// a provider failure, clear the original run identity, or enqueue a successor save.
    func finishControllerForHostDrain(_ controller: any NativeAgentRuntimeControlling, session: AgentTabSession) async {
        let handler: ClaudeAgentToolTrackingHandler?
        if sessionOwnsClaudeController(controller, for: session) {
            if let listener = controllerListeners.removeValue(forKey: session.tabID) {
                listener.isCurrent = { false }
                listener.retire()
            }
            handler = toolHandlerByTabID.removeValue(forKey: session.tabID)
        } else {
            handler = nil
        }
        await controller.shutdown()
        await handler?.stopTracking(for: session)
    }

    func shutdownClaudeSessionIfNeeded(_ session: AgentTabSession) async {
        guard session.claudeController != nil
            || hasPendingResumeTransfer(for: session)
            || session.selectedAgent.usesClaudeNativeRuntime
        else {
            return
        }
        await shutdownClaudeSession(session)
    }

    /// Tab/context-terminal shutdown with force semantics: every caller is
    /// tab-terminal (window/tab close, session delete, execution-location
    /// change), so any run present — including one that started during the
    /// awaits below — must not survive. Workspace-switch discard does not use
    /// this path; it transfers ownership synchronously via
    /// `detachForWorkspaceSwitchFinalizeSync` and retires the handle in the
    /// background.
    func shutdownClaudeSession(_ session: AgentTabSession) async {
        await awaitPendingClaudeResumeTransferIfNeeded(for: session)
        if let controller = session.claudeController {
            guard let detached = detachClaudeController(
                controller,
                from: session,
                removeToolTracking: true,
                preservingAttemptEvents: false
            ) else {
                return
            }
            guard await retireClaudeController(
                detached,
                for: session,
                captureProviderSessionID: true
            ) else {
                return
            }
        } else {
            invalidateControllerRetirement(for: session)
            clearClaudeControllerLaunchMetadata(for: session)
        }
        AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        session.clearClaudeCooperativeSettlementHolds()
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        await clearClaudeToolTracking(for: session)
    }

    /// Synchronous half of workspace-switch discard: transfers ownership of the
    /// session's Claude runtime (controller + tool tracker) into a detached
    /// handle and clears the coordinator's tab-scoped metadata for the tab.
    /// Runs on the main actor with no suspension, after all cancellation awaits
    /// and before the session map is cleared, so the captured handle is provably
    /// the discarded session's own. The caller retires the handle with
    /// `retireDetachedControllerForWorkspaceSwitch`.
    func detachForWorkspaceSwitchFinalizeSync(
        _ session: AgentTabSession
    ) -> DetachedClaudeController? {
        invalidateControllerRetirement(for: session)
        invalidatePendingClaudeResumeTransfer(for: session)
        let detached = session.claudeController.flatMap {
            detachClaudeController($0, from: session, removeToolTracking: true, preservingAttemptEvents: false)
        }
        if detached == nil {
            clearClaudeControllerLaunchMetadata(for: session)
        }
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        session.clearClaudeCooperativeSettlementHolds()
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        return detached
    }

    /// Background half of workspace-switch discard: retires a handle captured by
    /// `detachForWorkspaceSwitchFinalizeSync`. Instance-scoped only — reads no
    /// live session state and touches no tab-keyed coordinator registries, so a
    /// same-tab successor can never be affected. `discardedSession` is the
    /// discarded session object the tool tracker was correlated with; it is no
    /// longer reachable from the session map.
    func retireDetachedControllerForWorkspaceSwitch(
        _ detached: DetachedClaudeController,
        discardedSession session: AgentTabSession
    ) async {
        await detached.controller.shutdown()
        await stopToolTracking(detached, for: session)
    }

    private func clearClaudeToolTracking(
        for session: AgentTabSession
    ) async {
        guard let handler = toolHandlerByTabID.removeValue(forKey: session.tabID) else { return }
        await handler.stopTracking(for: session)
    }

    // MARK: - Tool Tracking Delegation

    /// Forwarding wrapper for callers that still reference the coordinator for provider tool calls.
    func handleClaudeProviderRepoPromptToolCall(
        invocationID: UUID?,
        toolName: String,
        argsJSON: String?,
        session: AgentTabSession
    ) {
        toolHandler(for: session).handleClaudeProviderRepoPromptToolCall(
            invocationID: invocationID,
            toolName: toolName,
            argsJSON: argsJSON,
            session: session
        )
    }

    /// Forwarding wrapper for callers that still reference the coordinator for suppression checks.
    func shouldSuppressClaudeProviderToolResult(
        toolName: String,
        argsJSON: String?,
        outputJSON: String,
        invocationID: UUID?,
        session: AgentTabSession
    ) -> Bool {
        toolHandler(for: session).shouldSuppressClaudeProviderToolResult(
            toolName: toolName,
            argsJSON: argsJSON,
            outputJSON: outputJSON,
            invocationID: invocationID,
            session: session
        )
    }

    // MARK: - Tool Tracking Public API

    /// Reset turn-scoped correlation state for the given session.
    func resetToolCorrelation(for session: AgentTabSession) {
        toolHandler(for: session).resetTurnState(for: session)
    }

    /// Forward a tracker tool call to the per-tab handler (used by tests and internal paths).
    func handleClaudeTrackerToolCall(
        invocationID: UUID,
        toolName: String,
        args: [String: Value]?,
        session: AgentTabSession
    ) {
        toolHandler(for: session).handleTrackerToolCall(
            invocationID: invocationID,
            toolName: toolName,
            args: args,
            session: session
        )
    }

    /// Forward a tracker tool result to the per-tab handler (used by tests and internal paths).
    func handleClaudeTrackerToolResult(
        invocationID: UUID,
        toolName: String,
        args: [String: Value]?,
        resultJSON: String,
        isError: Bool,
        session: AgentTabSession
    ) {
        toolHandler(for: session).handleTrackerToolResult(
            invocationID: invocationID,
            toolName: toolName,
            args: args,
            resultJSON: resultJSON,
            isError: isError,
            session: session
        )
    }

    // MARK: - Provider Stream Tool Event Handling

    /// Handle tool events from the Claude provider stream.
    /// Returns `true` when the event was consumed or suppressed.
    @discardableResult
    func handleToolStreamEvent(
        _ event: AgentToolStreamEvent,
        session: AgentTabSession
    ) -> Bool {
        toolHandler(for: session).handleProviderToolEvent(event, session: session)
    }

    func effectiveClaudeRuntimePermission(
        for session: AgentTabSession
    ) -> ClaudeControllerLaunchPolicy {
        guard let providerBindingService else {
            return ClaudeControllerLaunchPolicy(
                permissionMode: session.permissionProfile.claudePermissionMode,
                allowNativeBashTool: session.permissionProfile == .mcpSafeDefaults ? false : nil,
                mcpStrictMode: session.permissionProfile == .mcpSafeDefaults ? true : nil
            )
        }
        let permissionMode = providerBindingService.runtimePermission(
            for: session.selectedAgent,
            profile: session.permissionProfile
        ).claudePermissionMode
        let preferences = providerBindingService.preferences
        return ClaudeControllerLaunchPolicy.resolve(
            permissionMode: permissionMode,
            profile: session.permissionProfile,
            defaults: preferences.defaults,
            securePermissions: preferences.securePermissions
        )
    }

    private func unsupportedAutoFallback(
        for session: AgentTabSession
    ) -> ClaudeAgentToolPreferences.UnsupportedAutoPermissionFallback {
        session.parentSessionID == nil ? .autoApproveEdits : .fullAccess
    }

    func effectiveClaudePermissionResolution(
        for session: AgentTabSession,
        selectedModelRaw: String,
        runtimePermission: ClaudeControllerLaunchPolicy? = nil
    ) -> ClaudeAgentToolPreferences.PermissionModeResolution {
        ClaudeAgentToolPreferences.resolvePermissionMode(
            requestedMode: (runtimePermission ?? effectiveClaudeRuntimePermission(for: session)).permissionMode
                ?? session.permissionProfile.claudePermissionMode,
            agentKind: session.selectedAgent,
            selectedModelRaw: selectedModelRaw,
            unsupportedAutoFallback: unsupportedAutoFallback(for: session)
        )
    }

    func effectiveClaudeModel(for session: AgentTabSession) -> String? {
        effectiveClaudeModel(selectedModelRaw: session.selectedModelRaw)
    }

    func effectiveClaudeModel(selectedModelRaw: String) -> String? {
        ClaudeCoordinatorPolicy.effectiveClaudeModel(
            selectedModelRaw: selectedModelRaw,
            defaultModelRaw: AgentModel.defaultModel.rawValue
        )
    }

    func currentClaudeEffortLevel(for session: AgentTabSession) -> ClaudeCodeEffortLevel {
        let supported = AgentModelCatalog.supportedClaudeEfforts(
            forSelectedModelRaw: session.selectedModelRaw,
            agentKind: session.selectedAgent
        )
        let pinned = Self.validatedMCPPinnedEffort(
            modelRaw: session.selectedModelRaw,
            agentKind: session.selectedAgent,
            pinnedEffortRaw: session.selectedReasoningEffortRaw,
            isMCPOriginated: session.isMCPOriginated
        )
        if let pinned {
            retainClaudeEffort(pinned, for: session)
            return pinned
        }
        if let selected = ClaudeCodeEffortLevel.parse(session.selectedClaudeEffortRaw),
           supported.contains(selected)
        {
            return selected
        }
        let stored = providerBindingService?.claudeEffortLevel(
            forModelRaw: session.selectedModelRaw,
            agentKind: session.selectedAgent
        ) ?? ClaudeAgentToolPreferences.effortLevel(
            forModelRaw: session.selectedModelRaw,
            agentKind: session.selectedAgent
        )
        let selected = Self.resolvedMCPPinnedEffort(
            modelRaw: session.selectedModelRaw,
            agentKind: session.selectedAgent,
            pinnedEffortRaw: session.selectedReasoningEffortRaw,
            isMCPOriginated: session.isMCPOriginated,
            stored: stored
        )
        retainClaudeEffort(selected, for: session)
        return selected
    }

    private func retainClaudeEffort(_ effort: ClaudeCodeEffortLevel, for session: AgentTabSession) {
        // A cold persisted session is only an index projection, not a saveable payload.
        guard session.operationAdmissionFailureMessage == nil else { return }
        guard session.selectedClaudeEffortRaw != effort.rawValue else { return }
        session.selectedClaudeEffortRaw = effort.rawValue
        session.isDirty = true
        hostCapabilities.scheduleSave(session)
    }

    static func resolvedMCPPinnedEffort(
        modelRaw: String,
        agentKind: AgentProviderKind,
        pinnedEffortRaw: String?,
        isMCPOriginated: Bool,
        stored: ClaudeCodeEffortLevel
    ) -> ClaudeCodeEffortLevel {
        ClaudeCoordinatorPolicy.resolvedMCPPinnedEffort(
            pinnedEffortRaw: pinnedEffortRaw,
            explicitModelEffortRaw: ClaudeModelSpecifier(raw: modelRaw).explicitEffortLevel?.rawValue,
            isMCPOriginated: isMCPOriginated,
            supportedEfforts: AgentModelCatalog.supportedClaudeEfforts(
                forSelectedModelRaw: modelRaw,
                agentKind: agentKind
            ),
            stored: stored
        )
    }

    static func validatedMCPPinnedEffort(
        modelRaw: String,
        agentKind: AgentProviderKind,
        pinnedEffortRaw: String?,
        isMCPOriginated: Bool
    ) -> ClaudeCodeEffortLevel? {
        ClaudeCoordinatorPolicy.validatedMCPPinnedEffort(
            pinnedEffortRaw: pinnedEffortRaw,
            isMCPOriginated: isMCPOriginated,
            supportedEfforts: AgentModelCatalog.supportedClaudeEfforts(
                forSelectedModelRaw: modelRaw,
                agentKind: agentKind
            )
        )
    }

    private func agentModeInstructionInjection(for session: AgentTabSession) -> String {
        SystemPromptService.agentModePrompt(
            agentKind: session.selectedAgent,
            taskLabelKind: session.mcpControlContext?.taskLabelKind,
            codeMapsDisabled: GlobalSettingsStore.shared.globalCodeMapsDisabled()
        )
    }

    func agentModeSystemPromptOverride(for session: AgentTabSession) -> String? {
        ClaudeAgentToolPreferences.agentModePromptDelivery().nativeSystemPromptOverride(
            instructions: agentModeInstructionInjection(for: session)
        )
    }

    private func providerBoundUserMessage(_ outboundText: String, instructions: String) -> String {
        ClaudeCompatiblePluginBridge.providerBoundUserMessage(
            outboundText,
            instructions: instructions,
            delivery: ClaudeAgentToolPreferences.agentModePromptDelivery()
        )
    }
}
