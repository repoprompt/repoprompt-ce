import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

@MainActor
final class ACPIntegratedAgentModeRunner {
    let antigravityPermission: (AgentProviderPermissionProfile) -> AgentProviderRuntimePermissionBinding

    typealias PromptPhase = ACPPromptPhase
    typealias TransientOperationResult = ACPTransientOperationResult
    typealias TransientExecutionClassification = ACPTransientExecutionClassification

    /// Set when a provider control command's run ends without anything reaching the provider and
    /// its controller is retained, so the deferred lease is cleaned up as after a completed turn
    /// rather than signalling a routing failure for the run ID the retained controller keeps using.
    private final class ProviderControlLeaseDisposition {
        var controllerRetained = false
    }

    static let acpFireAndForgetCommandWindow: TimeInterval = ACPExecutionPolicy.fireAndForgetCommandWindow
    static let acpBackgroundCompactionSettleDuration: TimeInterval = ACPExecutionPolicy.backgroundCompactionSettleDuration

    let hooks: AgentModeRunService.Hooks
    let terminalCommitBarrier: AgentRunTerminalCommitBarrier
    let toolTrackingHooks: AgentToolTrackingHooks
    let antigravityHostIsDrained: (UUID) -> Bool
    let droppedTransport: (UUID) async -> ACPDeferredRouteRecovery.Evidence?
    let toolTrackingState = ToolTrackingState()
    /// Host-owned callbacks for ACP attempt steering readiness and exact terminal cut.
    var onACPSteeringAttemptReady: (@MainActor (AgentTabSession) -> Void)?
    var onACPSteeringTerminalCut: (@MainActor (AgentTabSession, AgentRunOwnership, ACPAgentSessionController?, AgentSessionRunState) -> Void)?

    func log(_ message: String, runID: UUID) {
        guard AgentRuntimeProviderService.enableDebugLogging else { return }
        print("[ACP-Runner] run=\(runID) \(message)")
    }

    func displayText(for error: Error) -> String {
        ACPExecutionPolicy.displayText(for: error)
    }

    static func displayText(for error: Error) -> String {
        ACPExecutionPolicy.displayText(for: error)
    }

    static func executeTransientOperation(
        _ operation: () async throws -> TransientOperationResult
    ) async -> TransientExecutionClassification {
        await ACPExecutionPolicy.executeTransientOperation(operation)
    }

    init(
        hooks: AgentModeRunService.Hooks,
        terminalCommitBarrier: AgentRunTerminalCommitBarrier,
        toolTrackingHooks: AgentToolTrackingHooks,
        antigravityHostIsDrained: @escaping (UUID) -> Bool = { _ in false },
        droppedTransport: @escaping (UUID) async -> ACPDeferredRouteRecovery.Evidence? = ACPDeferredRouteRecovery.droppedTransport(runID:),
        antigravityPermission: @escaping (AgentProviderPermissionProfile) -> AgentProviderRuntimePermissionBinding = { profile in
            let level = profile.antigravityPermissionLevel(loadUserConfigured: { AntigravityAgentToolPreferences.permissionLevel() })
            return .init(acpSessionModeID: level.rawValue, autoApproveAllACPToolPermissions: level == .yolo)
        }
    ) {
        self.antigravityPermission = antigravityPermission
        self.hooks = hooks
        self.terminalCommitBarrier = terminalCommitBarrier
        self.toolTrackingHooks = toolTrackingHooks
        self.antigravityHostIsDrained = antigravityHostIsDrained
        self.droppedTransport = droppedTransport
    }

    typealias ExistingControllerProbe = ACPExistingControllerProbe
    typealias StartupBoundary = ACPStartupBoundary

    #if DEBUG
        var testAtStartupBoundary: ((StartupBoundary) -> Void)?
        var testPromptConsumerCreated: (() -> Void)?
        // Synchronous: tests invalidate ownership at a real post-await admission boundary.
        var testAfterExistingControllerProbe: ((ExistingControllerProbe) -> Void)?
    #endif

    func prepareRun(
        tabID: UUID, session: AgentTabSession, origin: AgentSessionRuntimeStore.Command,
        providerLaunchInput: AgentProviderLaunchInput? = nil, workspace: AgentRunWorkspaceInput,
        initialUserMessage: String, initialMessageForRun: String, attachments: [AgentFileAttachment],
        runRequest: ACPRunRequest, startOutcome: AgentRunStartOutcomeRecorder? = nil,
        providerControlCommand: AgentProviderControlCommand? = nil,
        makeLease: @escaping (_ runID: UUID) -> MCPBootstrapLease,
        stopFence: AgentRunStartStopFence? = nil, localComposerCandidate: UUID? = nil,
        initialUserItemID: UUID? = nil
    ) async -> AgentRunResourceRequest? {
        var candidateTransferred = false
        defer { if !candidateTransferred, startOutcome?.submitterOwnsPreWriteDelivery != true, origin.writer.session === session, origin.writer.ownsPersistentClaim { session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained) } }
        guard let receipt = AgentSessionRuntimeStore.WriterReceipt(origin),
              origin.writer.session === session, origin.isCurrent
        else { return nil }
        guard session.operationAdmissionFailureMessage == nil else { return nil }
        guard stopFence?.permitsStart(of: session) ?? true,
              await providerLaunchInput?.validate(for: session) ?? true,
              origin.isCurrent, providerLaunchInput?.isCurrent(for: session) != false,
              session.operationAdmissionFailureMessage == nil,
              stopFence?.permitsStart(of: session) ?? true else { return nil }
        let attachmentReservationID = hooks.prepareNonCodexTurnInputs(
            session: session, attachments: attachments,
            initialUserMessage: initialUserMessage, initialMessageForRun: initialMessageForRun
        )
        if let attachmentReservationID { startOutcome?.onQueuedFileReservation?(attachmentReservationID) }
        session.activeReasoningItemID = nil
        session.reasoningItemIDsByGroupID.removeAll()
        session.codexReasoningSegmentsByKey.removeAll()

        guard stopFence?.permitsStart(of: session) ?? true else { return nil }
        let binding = session.currentRestorationBindingToken
        let ownership = session.beginRunAttempt(source: "acp")
        startOutcome?.recordNewAttempt(ownership)
        let steeringLedger = AgentACPSteeringAttemptLedger(ownership: ownership)
        steeringLedger.onReady = { [weak self, weak session] in
            guard let self, let session else { return }
            onACPSteeringAttemptReady?(session)
        }
        session.acpSteeringAttemptLedger = steeringLedger
        session.acpWorkspaceAdmission = AgentACPWorkspaceAdmission(input: workspace, ownership: ownership, session: session)
        let runAttemptID = ownership.attemptID
        session.recordRunProgress(ownership: ownership, kind: .stageTransition, stage: .preparingRuntime)
        session.runState = .running
        hooks.presentation.setAgentRunActive(session, true)
        setRunningStatus(initialTransportStatusText(for: runRequest.agentKind), source: .transport, session: session, urgent: true)

        let dedicatedNoteID = AgentSelfCompactParkedPrefix.preparedDedicatedNoteID(
            initialMessageForRun, session: session
        )
        var handedToRunTask = false
        defer {
            if let dedicatedNoteID, !handedToRunTask, origin.writer.ownsPersistentClaim {
                AgentSelfCompactParkedPrefix.reparkUnattemptedDedicatedNote(
                    dedicatedNoteID, session: session
                ) { hooks.persistence.scheduleSave(session) }
            }
        }
        let freshRunRequest = runRequest
        let installAntigravityPermissionAuthority: (ACPAgentSessionController) -> Void = { controller in
            guard runRequest.agentKind == .antigravity else { return }
            let authority = origin.writer.scope.executableHost?.providerBindingService
                .antigravityFullAccessAuthority(for: session.permissionProfile) ?? { false }
            controller.updateAntigravityFullAccessAuthority(authority)
        }
        // Keep the original process and Stop generation across every probe, including a
        // negative transport lookup. Only our synchronous replacement clears the run ID.
        let existingRunID = session.runID
        let existingStopFence = stopFence ?? AgentRunStartStopFence(session: session)
        let admitExistingController: (ExistingControllerProbe, ACPAgentSessionController?) async -> Bool = { [self] probe, controller in
            #if DEBUG
                testAfterExistingControllerProbe?(probe)
            #endif
            let resourcesCurrent = await providerLaunchInput?.validate(for: session) ?? true
            guard isStartupStillCurrent(session: session, runAttemptID: runAttemptID) else {
                startOutcome?.recordStartFailure(message: nil)
                return false
            }
            let expectedRunID = probe == .replacementShutdown ? nil : existingRunID
            if resourcesCurrent, origin.isCurrent, providerLaunchInput?.isCurrent(for: session) != false,
               startOutcome?.allowsStartup() != false, !Task.isCancelled,
               existingStopFence.permitsStart(of: session),
               session.selectedAgent == runRequest.agentKind, session.runID == expectedRunID,
               session.acpController === controller { return true }
            startOutcome?.recordStartFailure(message: nil)
            // A lost claim cannot retire a controller or settle attachments now shared with a
            // successor. The still-exclusive original claim can cancel this unsent attempt.
            if origin.writer.ownsPersistentClaim, session.currentRestorationBindingToken == binding {
                await settleBeforeProviderSend(
                    session: session, ownership: ownership, runID: session.runID, retainController: true,
                    attachmentReservationID: attachmentReservationID,
                    receipt: receipt, delivery: startOutcome?.preWriteDelivery
                )
            }
            return false
        }
        // A provider control command acts only on the live session that advertised it. It never
        // replaces, starts, or shuts down a controller, so it cannot fall through to a fresh one.
        if let providerControlCommand {
            await startProviderControlCommandRun(
                tabID: tabID, session: session, ownership: ownership, command: providerControlCommand,
                runRequest: runRequest, attachmentReservationID: attachmentReservationID,
                admitExistingController: admitExistingController, receipt: receipt,
                providerLaunchInput: providerLaunchInput, makeLease: makeLease
            )
            return nil
        }
        if dedicatedNoteID != nil, session.acpController == nil {
            await failProviderControlCommandBeforeSend(
                session: session, runAttemptID: runAttemptID, attachmentReservationID: attachmentReservationID,
                errorText: "The self-compaction note has no live ACP session, so it was not sent."
            )
            return nil
        }
        if let existingController = session.acpController {
            let isCompatible = await existingController.isCompatibleWith(request: runRequest)
            guard await admitExistingController(.compatibility, existingController) else { return nil }
            let recovery = await ACPDeferredRouteRecovery.probeDroppedRoute(
                controller: existingController, isCompatible: isCompatible, dedicatedNoteID: dedicatedNoteID,
                runRequest: runRequest, session: session, origin: origin, tabID: tabID, droppedTransport: droppedTransport
            )
            let hasReusableSession = isCompatible ? await existingController.hasReusableSession : false
            guard await admitExistingController(.reusability, existingController) else { return nil }
            if dedicatedNoteID != nil, !isCompatible || !hasReusableSession
                || AgentModeProcessRunIdentity.existingProcessRunID(for: session) == nil
            {
                await failProviderControlCommandBeforeSend(
                    session: session, runAttemptID: runAttemptID, attachmentReservationID: attachmentReservationID,
                    errorText: "The self-compaction note could not reuse its live ACP session, so it was not sent."
                )
                return nil
            }
            if let runID = recovery.droppedRunID,
               !ACPDeferredRouteRecovery.commitDroppedRouteReplacement(
                   runID: runID, session: session, runRequest: runRequest,
                   origin: origin, antigravityHostIsDrained: antigravityHostIsDrained, retirement: recovery.retirement
               )
            {
                startOutcome?.recordStartFailure(message: ACPDeferredRouteRecovery.busyRefusal(for: runRequest.agentKind))
                await settleBeforeProviderSend(
                    session: session, ownership: ownership, runID: session.runID, retainController: true,
                    attachmentReservationID: attachmentReservationID,
                    receipt: receipt, delivery: startOutcome?.preWriteDelivery
                )
                return nil
            }
            if isCompatible, hasReusableSession, recovery.droppedRunID == nil,
               let runID = AgentModeProcessRunIdentity.existingProcessRunID(for: session)
            {
                guard isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID) else { return nil }
                installAntigravityPermissionAuthority(existingController)
                let preWriteDelivery = dedicatedNoteID == nil ? startOutcome?.takePreWriteDelivery() : nil
                launchReusedSessionRun(
                    tabID: tabID, session: session, ownership: ownership, runID: runID,
                    initialUserMessage: initialUserMessage, initialMessageForRun: initialMessageForRun,
                    dedicatedNoteID: dedicatedNoteID, attachments: attachments, controller: existingController,
                    runRequest: runRequest, attachmentReservationID: attachmentReservationID,
                    providerControlCommand: nil, receipt: receipt, providerLaunchInput: providerLaunchInput,
                    makeLease: makeLease, startOutcome: startOutcome, localComposerCandidate: localComposerCandidate
                )
                candidateTransferred = true
                handedToRunTask = true
                if startOutcome?.recoverUnwrittenProviderSwitch != nil || startOutcome?.acpInitialDelivery != nil || preWriteDelivery != nil {
                    startOutcome?.recordAccepted()
                }
                return nil
            }

            session.acpController = nil
            AgentModeProcessRunIdentity.clearProcessRunID(for: session)
            await existingController.shutdown()
            guard await admitExistingController(.replacementShutdown, nil) else { return nil }
        }
        guard origin.writer.ownsPersistentClaim else {
            startOutcome?.recordStartFailure(message: nil)
            return nil
        }
        let runID = AgentModeProcessRunIdentity.startFreshProcessRun(for: session)
        let lease = makeLease(runID)
        guard isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID) else { return nil }

        let stillCurrent = { [self] in
            origin.isCurrent && providerLaunchInput?.isCurrent(for: session) != false
                && session.currentRestorationBindingToken == binding
                && isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID)
                && (stopFence?.permitsStart(of: session) ?? true)
        }
        // Construction owns this not-yet-acquired lease and any uninstalled controller. Losing
        // the writer does not authorize terminal publication or attachment mutation on a new claim.
        let abandon: (String?) async -> Void = { [self] errorText in
            if origin.writer.ownsPersistentClaim, session.currentRestorationBindingToken == binding {
                if startOutcome?.submitterOwnsPreWriteDelivery != true {
                    session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained)
                }
                await settleBeforeProviderSend(
                    session: session, ownership: ownership, runID: runID, retainController: false,
                    attachmentReservationID: attachmentReservationID, errorText: errorText,
                    receipt: receipt, delivery: startOutcome?.preWriteDelivery
                )
            }
            startOutcome?.recordStartFailure(message: nil)
            await lease.cancelAndCleanup()
        }
        let refuse: () async -> Void = { await abandon(nil) }
        candidateTransferred = true
        return .acpProvider(
            agent: runRequest.agentKind,
            model: runRequest.modelString,
            preparation: AgentRunResourcePreparation(
                isCurrent: stillCurrent,
                refused: refuse,
                receive: { [self, session] result in
                    var candidateTransferred = false
                    defer { if !candidateTransferred, startOutcome?.submitterOwnsPreWriteDelivery != true, origin.writer.session === session, origin.writer.ownsPersistentClaim { session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained) } }
                    guard stillCurrent() else {
                        await refuse()
                        return nil
                    }
                    let provider: any ACPAgentProvider
                    do {
                        guard let created = try result.get() else {
                            await abandon("No ACP provider is registered for \(runRequest.agentKind.displayName).")
                            return nil
                        }
                        provider = created
                    } catch {
                        await abandon("ACP provider construction failed: \(error.localizedDescription)")
                        return nil
                    }
                    let support: ACPSupportResult
                    do {
                        support = try await provider.support(for: freshRunRequest)
                    } catch is CancellationError {
                        await abandon(nil)
                        return nil
                    } catch {
                        await abandon("ACP support preflight failed: \(error.localizedDescription)")
                        return nil
                    }
                    guard stillCurrent() else {
                        await refuse()
                        return nil
                    }
                    guard support == .supported else {
                        await abandon(support.reason ?? "\(runRequest.agentKind.displayName) ACP is not available.")
                        return nil
                    }
                    candidateTransferred = true
                    return .acpController(
                        provider: provider,
                        request: freshRunRequest,
                        preparation: AgentRunResourcePreparation(
                            isCurrent: stillCurrent,
                            refused: refuse,
                            receive: { [self, session] result in
                                var candidateTransferred = false
                                defer { if !candidateTransferred, startOutcome?.submitterOwnsPreWriteDelivery != true, origin.writer.session === session, origin.writer.ownsPersistentClaim { session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained) } }
                                let controller: ACPAgentSessionController
                                do {
                                    controller = try result.get()
                                } catch {
                                    await abandon("ACP controller init failed: \(error.localizedDescription)")
                                    return nil
                                }

                                guard stillCurrent() else {
                                    await controller.shutdown()
                                    await refuse()
                                    return nil
                                }
                                await controller.setExpectedMCPRunID(runID)
                                guard stillCurrent() else {
                                    await controller.shutdown()
                                    await refuse()
                                    return nil
                                }
                                installAntigravityPermissionAuthority(controller)
                                session.acpController = controller
                                let requiresPrePromptMCPRouting = runRequest.agentKind.requiresPrePromptAgentModeMCPRouting
                                session.installRunAttemptTerminalResources(ownership: ownership) { [weak self] terminalState in
                                    let trackerTeardown = self?.prepareToolTrackingTeardown(
                                        for: session, matchingOwnership: ownership, matchingRunID: runID
                                    )
                                    return {
                                        await trackerTeardown?()
                                        switch terminalState {
                                        case .failed:
                                            if requiresPrePromptMCPRouting {
                                                await lease.failAndRelease()
                                            } else {
                                                await lease.failAndCleanup()
                                            }
                                        case .cancelled:
                                            await lease.cancelAndCleanup()
                                        case .completed:
                                            if !requiresPrePromptMCPRouting {
                                                await lease.cleanupDeferredRouting(completedTurn: true)
                                            }
                                        default:
                                            break
                                        }
                                    }
                                }
                                let preWriteDelivery = startOutcome?.takePreWriteDelivery()
                                session.agentTask = makeTrackedRunTask(
                                    session: session, runID: runID, runAttemptID: runAttemptID,
                                    controller: controller, receipt: receipt, providerLaunchInput: providerLaunchInput, attachmentReservationID: attachmentReservationID,
                                    retainsController: false,
                                    clientNameHint: runRequest.agentKind.mcpClientNameHint, localComposerCandidate: localComposerCandidate,
                                    initialDelivery: startOutcome?.acpInitialDelivery, preWriteDelivery: preWriteDelivery
                                ) { runner, session in
                                    await runner.startFreshRun(
                                        tabID: tabID,
                                        session: session,
                                        runID: runID,
                                        runAttemptID: runAttemptID,
                                        initialUserMessage: initialUserMessage,
                                        initialMessageForRun: initialMessageForRun,
                                        attachments: attachments,
                                        controller: controller,
                                        runRequest: freshRunRequest,
                                        lease: lease,
                                        receipt: receipt, providerLaunchInput: providerLaunchInput,
                                        attachmentReservationID: attachmentReservationID,
                                        localComposerCandidate: localComposerCandidate,
                                        initialUserItemID: initialUserItemID,
                                        startOutcome: startOutcome
                                    )
                                }
                                candidateTransferred = true
                                startOutcome?.recordAccepted()
                                return nil
                            }
                        )
                    )
                }
            )
        )
    }

    private func makeTrackedRunTask(
        session: AgentTabSession, runID: UUID, runAttemptID: UUID, controller: ACPAgentSessionController,
        receipt: AgentSessionRuntimeStore.WriterReceipt, providerLaunchInput: AgentProviderLaunchInput?,
        attachmentReservationID: UUID?, retainsController: Bool, dedicatedNoteID: AgentSelfCompactionDispatchID? = nil,
        clientNameHint: String?, localComposerCandidate: UUID?,
        initialDelivery: AgentACPSteeringAttemptLedger.InitialDelivery?,
        preWriteDelivery: AgentSessionMessageDelivery.Receipt? = nil,
        operation: @escaping @MainActor (ACPIntegratedAgentModeRunner, AgentTabSession) async -> Void
    ) -> Task<Void, Never> {
        initialDelivery?.install()
        return Task { [weak self, weak session] in
            defer { initialDelivery?.finish() }
            defer { preWriteDelivery?.abandonPreWrite() }
            defer { providerLaunchInput?.dispatchObservation?.finish() }
            guard let session else { return }
            defer {
                if receipt.disposition(for: session) != .claimLost {
                    session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained)
                }
            }
            guard let self else { return }
            guard await admitStartupTask(
                .taskEntry, session: session, runID: runID, runAttemptID: runAttemptID,
                controller: controller, receipt: receipt, providerLaunchInput: providerLaunchInput, attachmentReservationID: attachmentReservationID,
                retainsController: retainsController, dedicatedNoteID: dedicatedNoteID, preWriteDelivery: preWriteDelivery
            ) else { return }
            if let clientNameHint {
                await startToolTracking(for: session, runID: runID, clientNameHint: clientNameHint)
            }
            guard await admitStartupTask(
                .toolTrackingCompleted, session: session, runID: runID, runAttemptID: runAttemptID,
                controller: controller, receipt: receipt, providerLaunchInput: providerLaunchInput, attachmentReservationID: attachmentReservationID,
                retainsController: retainsController, dedicatedNoteID: dedicatedNoteID, preWriteDelivery: preWriteDelivery
            ) else { return }
            await withTaskCancellationHandler {
                await operation(self, session)
            } onCancel: {}
        }
    }

    /// Runs one turn on the session's existing, reusable controller.
    private func launchReusedSessionRun(
        tabID: UUID,
        session: AgentTabSession,
        ownership: AgentRunOwnership,
        runID: UUID,
        initialUserMessage: String = "",
        initialMessageForRun: String,
        dedicatedNoteID: AgentSelfCompactionDispatchID?,
        attachments: [AgentFileAttachment],
        controller: ACPAgentSessionController,
        runRequest: ACPRunRequest,
        attachmentReservationID: UUID?,
        providerControlCommand: AgentProviderControlCommand?,
        receipt: AgentSessionRuntimeStore.WriterReceipt,
        providerLaunchInput: AgentProviderLaunchInput?,
        makeLease: @escaping (_ runID: UUID) -> MCPBootstrapLease,
        startOutcome: AgentRunStartOutcomeRecorder? = nil,
        localComposerCandidate: UUID? = nil
    ) {
        let runAttemptID = ownership.attemptID
        let deferredLease = runRequest.agentKind.requiresPrePromptAgentModeMCPRouting
            ? nil
            : makeLease(runID)
        let leaseDisposition = providerControlCommand == nil ? nil : ProviderControlLeaseDisposition()
        session.installRunAttemptTerminalResources(ownership: ownership) { [weak self] terminalState in
            let trackerTeardown = self?.prepareToolTrackingTeardown(
                for: session, matchingOwnership: ownership, matchingRunID: runID
            )
            return {
                await trackerTeardown?()
                switch terminalState {
                case .failed where leaseDisposition?.controllerRetained == true:
                    await deferredLease?.cleanupDeferredRouting(completedTurn: false)
                case .failed:
                    await deferredLease?.failAndCleanup()
                case .cancelled:
                    await deferredLease?.cancelAndCleanup()
                case .completed:
                    await deferredLease?.cleanupDeferredRouting(completedTurn: true)
                default:
                    break
                }
            }
        }
        session.agentTask = makeTrackedRunTask(
            session: session, runID: runID, runAttemptID: runAttemptID,
            controller: controller, receipt: receipt, providerLaunchInput: providerLaunchInput, attachmentReservationID: attachmentReservationID,
            retainsController: true, dedicatedNoteID: dedicatedNoteID,
            clientNameHint: runRequest.agentKind.mcpClientNameHint, localComposerCandidate: localComposerCandidate,
            initialDelivery: startOutcome?.acpInitialDelivery, preWriteDelivery: startOutcome?.transferredPreWriteDelivery
        ) { runner, session in
            await runner.continueRun(
                tabID: tabID,
                session: session,
                runID: runID,
                runAttemptID: runAttemptID,
                initialUserMessage: initialUserMessage,
                initialMessageForRun: initialMessageForRun,
                dedicatedNoteID: dedicatedNoteID,
                attachments: attachments,
                controller: controller,
                runRequest: runRequest,
                deferredLease: deferredLease,
                receipt: receipt, providerLaunchInput: providerLaunchInput,
                attachmentReservationID: attachmentReservationID,
                providerControlCommand: providerControlCommand,
                leaseDisposition: leaseDisposition,
                startOutcome: startOutcome,
                localComposerCandidate: localComposerCandidate
            )
        }
    }

    /// Starts a provider control command on the live controller that advertised it, or fails the run
    /// without touching that controller. The command text is RepoPrompt's own (`/compact`).
    private func startProviderControlCommandRun(
        tabID: UUID,
        session: AgentTabSession,
        ownership: AgentRunOwnership,
        command: AgentProviderControlCommand,
        runRequest: ACPRunRequest,
        attachmentReservationID: UUID?,
        admitExistingController: (ExistingControllerProbe, ACPAgentSessionController?) async -> Bool,
        receipt: AgentSessionRuntimeStore.WriterReceipt,
        providerLaunchInput: AgentProviderLaunchInput?,
        makeLease: @escaping (_ runID: UUID) -> MCPBootstrapLease
    ) async {
        let runAttemptID = ownership.attemptID
        let displayName = runRequest.agentKind.displayName
        // A control command never carries the staged handoff, on any path: it stays for the next
        // ordinary turn.
        hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
        guard let controller = session.acpController else {
            await failProviderControlCommandBeforeSend(
                session: session,
                runAttemptID: runAttemptID,
                attachmentReservationID: attachmentReservationID,
                errorText: "\(displayName) has no live ACP session, so the requested command was not run."
            )
            return
        }
        let isCompatible = await controller.isCompatibleWith(request: runRequest)
        guard await admitExistingController(.compatibility, controller) else { return }
        let hasReusableSession = await controller.hasReusableSession
        let isRetired = hasReusableSession ? false : await controller.isRetired
        guard await admitExistingController(.controlCommand, controller) else { return }
        guard hasReusableSession else {
            // A controller that can never run another turn is retired as after any failed turn; one
            // that is merely busy is left alone.
            await failProviderControlCommandBeforeSend(
                session: session,
                runAttemptID: runAttemptID,
                attachmentReservationID: attachmentReservationID,
                errorText: isRetired
                    ? "\(displayName) ACP session is no longer reusable, so the requested command was not run."
                    : "\(displayName) ACP session was busy, so the requested command was not run.",
                retiring: isRetired ? controller : nil
            )
            return
        }
        guard isCompatible,
              session.acpController === controller,
              let runID = AgentModeProcessRunIdentity.existingProcessRunID(for: session)
        else {
            await failProviderControlCommandBeforeSend(
                session: session,
                runAttemptID: runAttemptID,
                attachmentReservationID: attachmentReservationID,
                errorText: "\(displayName) could not reuse the live ACP session the requested command was for, so it was not run."
            )
            return
        }
        // Bind before handing the run to a task. Preparation can refuse before the command's
        // physical send seam; its terminal publication must still identify and settle this attempt.
        if let dispatchID = command.selfCompactDispatchID, dispatchID.stage == .compact {
            guard session.selfCompactDispatchIsCurrent?() != false,
                  session.selfCompactNativeCompletion?.bindCompact(
                      dispatchID, runID: runID, runAttemptID: runAttemptID
                  ) == true
            else {
                await failProviderControlCommandBeforeSend(
                    session: session, runAttemptID: runAttemptID,
                    attachmentReservationID: attachmentReservationID,
                    errorText: "\(displayName) did not run the requested command because self-compaction was no longer admissible."
                )
                return
            }
        }
        launchReusedSessionRun(
            tabID: tabID,
            session: session,
            ownership: ownership,
            runID: runID,
            initialMessageForRun: command.providerText,
            dedicatedNoteID: nil,
            attachments: [],
            controller: controller,
            runRequest: runRequest,
            attachmentReservationID: attachmentReservationID,
            providerControlCommand: command,
            receipt: receipt, providerLaunchInput: providerLaunchInput,
            makeLease: makeLease
        )
    }

    /// Fails a provider control command's run before any provider work. The session's controller and
    /// process-run identity stay exactly as they were, unless `retiring` names a controller that can
    /// no longer run turns, which is detached and shut down as after any failed turn.
    private func failProviderControlCommandBeforeSend(
        session: AgentTabSession,
        runAttemptID: UUID,
        attachmentReservationID: UUID?,
        errorText: String,
        retiring deadController: ACPAgentSessionController? = nil
    ) async {
        guard isStartupStillCurrent(session: session, runAttemptID: runAttemptID),
              let ownership = session.activeRunOwnership,
              ownership.attemptID == runAttemptID
        else { return }
        onACPSteeringTerminalCut?(session, ownership, nil, .failed)
        await terminalCommitBarrier.commit(.init(
            binding: hooks.bindTerminalSession(session),
            ownership: ownership,
            expectedRunID: session.runID,
            terminalState: .failed,
            source: "acp.providerControlRefused",
            errorText: errorText,
            attachmentReservationID: attachmentReservationID,
            attachmentDisposition: .deleteFiles,
            finalizeNonCodexUsage: true,
            supportsFollowUp: false,
            notifyTurnComplete: false,
            prepareProviderState: {
                guard let deadController else { return nil }
                // Only the session's own controller and run identity are retired; a controller that
                // replaced it meanwhile keeps both.
                if session.acpController === deadController {
                    session.acpController = nil
                    AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                }
                return { await deadController.shutdown() }
            }
        ))
    }

    func submitActivePrompt(
        session: AgentTabSession,
        messageForRun: String,
        attachments: [AgentFileAttachment],
        runRequest: ACPRunRequest,
        targetRunID: UUID?,
        targetRunAttemptID: UUID?,
        targetController: ACPAgentSessionController,
        batchID: UUID = UUID(),
        ledger: AgentACPSteeringAttemptLedger? = nil,
        writeReceipt: ACPAgentSessionController.PromptWriteReceipt? = nil,
        inputResourcesAreCurrent validateCurrentInput: @escaping @MainActor () -> Bool = { true },
        validateInputResources: (@MainActor () async -> Bool)? = nil,
        onBudgetRefusal: @MainActor () -> Void = {}
    ) async -> Bool {
        let inputResourcesAreCurrent: @MainActor () -> Bool = { [self] in
            guard validateCurrentInput(), ledger?.canWrite(batchID: batchID) != false else { return false }
            guard runRequest.agentKind == .antigravity, let mode = runRequest.sessionModeID else { return true }
            let current = antigravityPermission(session.permissionProfile)
            return current.acpSessionModeID == mode
                && current.autoApproveAllACPToolPermissions == runRequest.autoApproveAllToolPermissions
        }
        guard inputResourcesAreCurrent() else { return false }
        guard session.operationAdmissionFailureMessage == nil else { return false }
        guard runRequest.agentKind == session.selectedAgent,
              runRequest.agentKind.acpProviderID != nil,
              session.runState == .running,
              let controller = session.acpController,
              controller === targetController,
              let runID = session.runID,
              runID == targetRunID,
              let runAttemptID = session.activeRunAttemptID,
              runAttemptID == targetRunAttemptID
        else {
            let diagnosticRunID = session.runID ?? targetRunID ?? UUID()
            log("active prompt preflight rejected selected=\(session.selectedAgent.rawValue) request=\(runRequest.agentKind.rawValue) state=\(session.runState.rawValue) runID=\(String(describing: session.runID)) targetRunID=\(String(describing: targetRunID)) attempt=\(String(describing: session.activeRunAttemptID)) targetAttempt=\(String(describing: targetRunAttemptID)) hasController=\(session.acpController != nil) controllerMatches=\(session.acpController === targetController)", runID: diagnosticRunID)
            return false
        }
        guard await controller.isCompatibleWith(request: runRequest, forActiveSteering: true) else {
            log("active prompt preflight rejected incompatible ACP request model=\(runRequest.modelString ?? "default") workspace=\(runRequest.workspacePath ?? "nil")", runID: runID)
            return false
        }
        guard inputResourcesAreCurrent(), session.runState == .running,
              session.runID == runID,
              session.activeRunAttemptID == runAttemptID,
              session.acpController === controller
        else {
            log("active prompt preflight became stale after compatibility check state=\(session.runState.rawValue) runID=\(String(describing: session.runID)) attempt=\(String(describing: session.activeRunAttemptID))", runID: runID)
            return false
        }

        setRunningStatus("Thinking…", source: .transport, session: session, urgent: true)
        // Active steering must not reconfigure ACP session mode/model. Agent-mode UI
        // locks provider selection while a run is active, and reapplying Cursor/OpenCode
        // dynamic model aliases (notably Cursor `auto`) can fail before session/cancel.

        let steersWithoutCancel = controller.steersWithoutCancellingPrompt
        var replacementToken: ACPAgentSessionController.SteeringReplacementToken?
        let abandonReplacementIfNeeded = { [controller] in
            if let token = replacementToken {
                replacementToken = nil
                await controller.abandonSteeringReplacement(token: token)
            }
        }
        if !steersWithoutCancel {
            setRunningStatus("Interrupting…", source: .transport, session: session, urgent: true)
            log("active steering interrupt begin attempt=\(runAttemptID)", runID: runID)
            do {
                let disposition = try await controller.interruptActivePromptForSteering(replacementBatchID: batchID)
                switch disposition {
                case let .interrupted(token):
                    replacementToken = token
                    ledger?.recordActualCancel(batchID: batchID)
                    log("active steering interrupt settled attempt=\(runAttemptID) token=\(token.replacementBatchID)", runID: runID)
                case .predecessorCompleted:
                    // Predecessor settled naturally; route this batch to warm typed follow-up
                    // instead of writing into a finished attempt.
                    log("active steering skipped; predecessor already completed attempt=\(runAttemptID)", runID: runID)
                    return false
                case .readyWithoutPredecessor:
                    log("active steering continuing without active predecessor attempt=\(runAttemptID)", runID: runID)
                }
            } catch {
                let normalized = await controller.normalizeError(error)
                let normalizedText = displayText(for: normalized)
                log("active steering interrupt failed attempt=\(runAttemptID) raw=\(String(describing: error)) normalized=\(normalizedText)", runID: runID)
                return false
            }
        }

        guard inputResourcesAreCurrent(), session.runState == .running,
              session.runID == runID,
              session.activeRunAttemptID == runAttemptID,
              session.acpController === controller
        else {
            await abandonReplacementIfNeeded()
            log("active steering became stale after interrupt state=\(session.runState.rawValue) currentRunID=\(String(describing: session.runID)) currentAttempt=\(String(describing: session.activeRunAttemptID))", runID: runID)
            return false
        }

        var carry = AgentSelfCompactParkedPrefix.prepare(messageForRun, session: session) {
            hooks.persistence.scheduleSave(session)
        }
        if let dispatchID = carry.dispatchID,
           !session.selfCompactNoteDispatchIsCurrent(dispatchID)
        {
            if carry.exactNote {
                await abandonReplacementIfNeeded()
                return false
            }
            carry = .init(text: messageForRun, dispatchID: nil)
        }
        let agentMessage = carry.exactNote
            ? AgentMessage(systemPrompt: "", userMessage: carry.text, resumeSessionID: session.providerSessionID)
            : hooks.providerInput.buildHeadlessAgentMessage(
                session,
                carry.text,
                runID,
                attachments
            )
        // Active ACP steering is its own logical dispatch keyed by immutable batch UUID.
        // A false return proves only that completion was not observed. The caller must consult
        // its write receipt before requeueing: a written prompt with a lost response must never be replayed.
        let oversightDispatch = AgentSessionLinkPromptDispatchID.acpActiveSteering(batchID: batchID)
        var monitoring: AgentModeRunService.AgentSessionLinkDecoratedAgentMessage?
        var inputProof: AgentSessionLinkProviderInputRelease.Proof?
        if !carry.exactNote {
            let decorated = hooks.providerInput.decoratedAgentMessage(
                agentMessage,
                session: session,
                dispatchID: oversightDispatch
            )
            guard !decorated.mustAbortDispatch else {
                hooks.providerInput.recordAgentSessionLinkPhysicalDispatchNotAttempted(
                    session,
                    oversightDispatch
                )
                await abandonReplacementIfNeeded()
                return false
            }
            guard inputResourcesAreCurrent(), await validateInputResources?() ?? true,
                  inputResourcesAreCurrent()
            else {
                hooks.providerInput.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, oversightDispatch)
                await abandonReplacementIfNeeded()
                return false
            }
            guard retainPhysicalDispatchAfterProof(
                session: session, runID: runID, runAttemptID: runAttemptID,
                controller: controller, dispatch: oversightDispatch
            ) else {
                await abandonReplacementIfNeeded()
                return false
            }
            inputProof = await hooks.providerInput.proveAgentSessionLinkProviderInput(session, decorated.claim)
            guard inputResourcesAreCurrent() else {
                hooks.providerInput.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, oversightDispatch)
                await abandonReplacementIfNeeded()
                return false
            }
            guard retainPhysicalDispatchAfterProof(
                session: session, runID: runID, runAttemptID: runAttemptID,
                controller: controller, dispatch: oversightDispatch
            ) else {
                await abandonReplacementIfNeeded()
                return false
            }
            guard hooks.providerInput.acquireAgentSessionLinkPhysicalDispatch(
                session,
                oversightDispatch
            ) else {
                hooks.providerInput.recordAgentSessionLinkPhysicalDispatchNotAttempted(
                    session,
                    oversightDispatch
                )
                await abandonReplacementIfNeeded()
                return false
            }
            monitoring = decorated
        }
        if let dispatchID = carry.dispatchID {
            guard session.selfCompactNoteDispatchIsCurrent(dispatchID),
                  AgentSelfCompactParkedPrefix.markAttempted(dispatchID, session: session)
            else {
                // The failed claim does not own an attempt marker to clear.
                if !carry.exactNote {
                    hooks.providerInput.recordAgentSessionLinkPhysicalDispatchFailure(session, oversightDispatch)
                }
                await abandonReplacementIfNeeded()
                return false
            }
            hooks.persistence.scheduleSave(session)
        }

        func abandonBeforeWrite() {
            recordUnwrittenPrompt(session: session, carry: carry, oversightDispatch: oversightDispatch)
        }
        do {
            guard inputResourcesAreCurrent() else {
                abandonBeforeWrite()
                await abandonReplacementIfNeeded()
                return false
            }
            log("active steering session/prompt begin attempt=\(runAttemptID)", runID: runID)
            let released = inputProof.map { hooks.providerInput.handoffAgentSessionLinkProviderInput(session, oversightDispatch, monitoring?.claim, $0) }
            guard released?.mustAbortDispatch != true else {
                abandonBeforeWrite()
                await abandonReplacementIfNeeded()
                return false
            }
            let oracle = carry.exactNote ? nil : session.oracleBackgroundAwareness.reserve(session: session, providerID: ObjectIdentifier(controller))
            defer { session.oracleBackgroundAwareness.release(oracle) }
            let outbound = released?.message(agentMessage) ?? agentMessage
            let acknowledge = reserveWakeMarkerAcknowledgment(session: session, monitoring: monitoring, claim: released?.claim)
            let maximumTextBytes = runRequest.agentKind == .antigravity && released?.claim?.overseerMessage != nil
                ? AgentProviderHandover.antigravityMaximumPromptBytes : nil
            try await controller.prompt(
                oracle?.decorating(outbound) ?? outbound, request: runRequest,
                writeReceipt: writeReceipt, maximumTextBytes: maximumTextBytes, steeringActivePrompt: steersWithoutCancel,
                replacementToken: replacementToken,
                acknowledgeBeforeTerminal: acknowledge
            )
            session.oracleBackgroundAwareness.accept(oracle)
            acceptPromptInput(session: session, monitoring: acknowledge == nil ? monitoring : nil, claim: released?.claim, carry: carry)
            log("active steering session/prompt completed attempt=\(runAttemptID)", runID: runID)
            if ownsOriginalAttemptOrTerminal(session, runID: runID, runAttemptID: runAttemptID) {
                let identity = await controller.currentProviderSessionIdentity()
                if ownsOriginalAttemptOrTerminal(session, runID: runID, runAttemptID: runAttemptID) {
                    applyProviderSessionIdentity(identity, session: session)
                }
            }
            // A successful prompt return means the steering prompt was delivered and
            // completed at the ACP layer. The event consumer may already have handled
            // the terminal and finalized the run, so do not require the original
            // activeRunAttemptID to still be present here.
            return true
        } catch is ACPAgentSessionController.PromptTextBudgetExceeded {
            // The budget is checked on the serialized blocks, before the transport write.
            abandonBeforeWrite()
            onBudgetRefusal()
            await abandonReplacementIfNeeded()
            return false
        } catch {
            let definitelyUnwritten = writeReceipt?.mayHaveBeenWritten == false
            if definitelyUnwritten { abandonBeforeWrite() }
            await abandonReplacementIfNeeded()
            if !definitelyUnwritten {
                await recordPromptFailure(session: session, controller: controller, carry: carry, oversightDispatch: oversightDispatch)
            }
            let normalized = await controller.normalizeError(error)
            let normalizedText = displayText(for: normalized)
            log("active steering session/prompt failed attempt=\(runAttemptID) raw=\(String(describing: error)) normalized=\(normalizedText)", runID: runID)
            return false
        }
    }

    func ownsOriginalAttemptOrTerminal(_ session: AgentTabSession, runID: UUID, runAttemptID: UUID) -> Bool {
        (session.activeRunOwnership?.attemptID == runAttemptID && session.runID == runID)
            || (
                session.activeRunOwnership == nil
                    && session.lastTerminalCommitRevision?.ownership.attemptID == runAttemptID
                    && session.lastTerminalCommitRevision?.expectedRunID == runID
            )
    }

    func isStartupStillCurrent(session: AgentTabSession, runID: UUID? = nil, runAttemptID: UUID) -> Bool {
        session.activeRunAttemptID == runAttemptID && session.runState.isActive
            && (runID == nil || session.runID == runID)
    }

    /// No prompt was dispatched. Both startup paths settle the same draft and
    /// attachment receipt. Only a fresh startup may retire the process identity.
    private func settleBeforeProviderSend(
        session: AgentTabSession, ownership: AgentRunOwnership, runID: UUID?, retainController: Bool,
        attachmentReservationID: UUID?, errorText: String? = nil,
        receipt: AgentSessionRuntimeStore.WriterReceipt, delivery: AgentSessionMessageDelivery.Receipt?
    ) async {
        guard session.activeRunOwnership == ownership, session.runID == runID,
              isStartupStillCurrent(session: session, runAttemptID: ownership.attemptID) else { return }
        hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
        let terminalState: AgentSessionRunState = errorText == nil ? .cancelled : .failed
        onACPSteeringTerminalCut?(session, ownership, nil, terminalState)
        let shouldRecover = delivery?.preparePreWriteRecovery(
            for: session, eligible: receipt.disposition(for: session) == .current
        ) == true
        let source = retainController ? "acp.existingControllerStartupCancelled"
            : (errorText == nil ? "acp.startupCancelled" : "acp.startupFailure")
        let revision = await terminalCommitBarrier.commit(.init(
            binding: hooks.bindTerminalSession(session), ownership: ownership,
            expectedRunID: runID, terminalState: terminalState, source: source, errorText: errorText,
            attachmentReservationID: attachmentReservationID,
            attachmentDisposition: shouldRecover ? .keepFiles : .deleteFiles,
            finalizeNonCodexUsage: true, supportsFollowUp: false, notifyTurnComplete: false,
            prepareProviderState: {
                guard !retainController else { return nil }
                session.acpController = nil
                AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                return nil
            }
        ))
        delivery?.finishAfterFinalize(
            for: session, shouldRecover: shouldRecover, providerDisplayName: session.selectedAgent.displayName,
            unwrittenRunID: runID, attemptID: ownership.attemptID, writer: receipt, revision: revision
        )
    }

    /// Before prompt entry, only the admitted writer may publish or advance this
    /// attempt. Lost claims leave installed resources to the current owner's Stop path.
    func admitStartupTask(
        _ boundary: StartupBoundary, session: AgentTabSession, runID: UUID, runAttemptID: UUID,
        controller: ACPAgentSessionController, receipt: AgentSessionRuntimeStore.WriterReceipt,
        providerLaunchInput: AgentProviderLaunchInput?, attachmentReservationID: UUID?,
        retainsController: Bool, dedicatedNoteID: AgentSelfCompactionDispatchID? = nil,
        preWriteDelivery: AgentSessionMessageDelivery.Receipt? = nil
    ) async -> Bool {
        #if DEBUG
            testAtStartupBoundary?(boundary)
        #endif
        guard isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID),
              session.acpController === controller
        else { return false }
        let resourcesCurrent = await providerLaunchInput?.validate(for: session) ?? true
        guard isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID),
              session.acpController === controller else { return false }
        switch receipt.disposition(for: session) {
        case .current where resourcesCurrent && providerLaunchInput?.isCurrent(for: session) != false:
            return true
        case .claimLost:
            return false
        case let disposition:
            hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
            if let dedicatedNoteID {
                AgentSelfCompactParkedPrefix.reparkUnattemptedDedicatedNote(
                    dedicatedNoteID, session: session
                ) { hooks.persistence.scheduleSave(session) }
            }
            let shouldRecover = preWriteDelivery?.preparePreWriteRecovery(for: session, eligible: disposition == .current) == true
            let revision = await finalize(
                session: session, runID: runID, runAttemptID: runAttemptID,
                controller: controller, attachmentReservationID: attachmentReservationID,
                terminalState: .cancelled, errorText: nil, notifyTurnComplete: false,
                shouldShutdownController: !retainsController, retainsController: retainsController,
                attachmentDisposition: shouldRecover ? .keepFiles : .deleteFiles
            )
            preWriteDelivery?.finishAfterFinalize(
                for: session, shouldRecover: shouldRecover,
                providerDisplayName: session.selectedAgent.displayName, unwrittenRunID: runID,
                attemptID: runAttemptID, writer: receipt, revision: revision
            )
            return false
        }
    }

    private func retainRoutingCleanup(from lease: MCPBootstrapLease, on controller: ACPAgentSessionController) async -> Bool {
        guard let receipts = await lease.originatingRoutingCleanupReceipts() else { return true }
        guard !receipts.isEmpty else {
            await lease.cancelAndCleanup()
            return false
        }
        for receipt in receipts {
            guard await controller.retainRoutingCleanup(receipt) else {
                await lease.cancelAndCleanup()
                return false
            }
        }
        return true
    }

    private func startFreshRun(
        tabID: UUID, session: AgentTabSession, runID: UUID, runAttemptID: UUID,
        initialUserMessage: String = "", initialMessageForRun: String, attachments: [AgentFileAttachment],
        controller: ACPAgentSessionController, runRequest: ACPRunRequest, lease: MCPBootstrapLease,
        receipt: AgentSessionRuntimeStore.WriterReceipt, providerLaunchInput: AgentProviderLaunchInput?,
        attachmentReservationID: UUID?, localComposerCandidate: UUID? = nil, initialUserItemID: UUID?,
        startOutcome: AgentRunStartOutcomeRecorder? = nil
    ) async {
        let preWriteDelivery = startOutcome?.transferredPreWriteDelivery
        let isPeriodic = session.oversight.pendingAutoWake?.isPeriodic == true
        let modelDescription = runRequest.modelString ?? "default"
        let resumeDescription = runRequest.resumeSessionID ?? "nil"
        let workspaceDescription = runRequest.workspacePath ?? "nil"
        log("fresh start begin model=\(modelDescription) resume=\(resumeDescription) workspace=\(workspaceDescription)", runID: runID)
        var acquired = await lease.acquire()
        if acquired { acquired = await retainRoutingCleanup(from: lease, on: controller) }
        guard acquired else {
            log("lease acquire failed", runID: runID)
            await handleAcquireFailure(
                tabID: tabID, session: session, runID: runID, runAttemptID: runAttemptID,
                controller: controller, lease: lease, receipt: receipt, providerLaunchInput: providerLaunchInput,
                attachmentReservationID: attachmentReservationID, preWriteDelivery: preWriteDelivery
            )
            return
        }
        guard await admitStartupTask(
            .leaseAcquired, session: session, runID: runID, runAttemptID: runAttemptID,
            controller: controller, receipt: receipt, providerLaunchInput: providerLaunchInput, attachmentReservationID: attachmentReservationID,
            retainsController: false, preWriteDelivery: preWriteDelivery
        ) else {
            // This lease's serialization gate is operation-local. Policy and controller cleanup
            // remain with the installed attempt's terminal resources, not the stale task.
            await lease.releaseGateForDeferredRouting()
            return
        }

        var installedFreshSessionID: String?
        preWriteDelivery?.setPreWriteCleanup { [self] in
            clearUnwrittenFreshSessionIdentity(
                installedFreshSessionID, session: session, runID: runID, runAttemptID: runAttemptID, controller: controller, receipt: receipt
            )
        }
        let admitFresh: @MainActor (StartupBoundary) async -> Bool = { [self] boundary in
            await admitStartupTask(
                boundary, session: session, runID: runID, runAttemptID: runAttemptID,
                controller: controller, receipt: receipt, providerLaunchInput: providerLaunchInput, attachmentReservationID: attachmentReservationID,
                retainsController: false, preWriteDelivery: preWriteDelivery
            )
        }
        var providerInitializationCompleted = false
        var phase = PromptPhase.setup
        let classification = await Self.executeTransientOperation {
            do {
                let providerName = runRequest.agentKind.rawValue
                await lease.providerInitializationStarted(provider: providerName)
                guard await admitFresh(.bootstrapStarting) else { return .superseded }
                log("bootstrap begin", runID: runID)
                let permitsLaunch: (@Sendable () async -> Bool)? = if runRequest.agentKind == .antigravity {
                    { @MainActor [self, session] in
                        session.acpController === controller &&
                            antigravityPermission(session.permissionProfile).autoApproveAllACPToolPermissions == runRequest.autoApproveAllToolPermissions
                    }
                } else {
                    nil
                }
                let bootstrap = try await controller.bootstrap(permitsLaunch: permitsLaunch)
                providerInitializationCompleted = true
                await lease.providerInitializationCompleted(provider: providerName, outcome: "ready")
                log("bootstrap completed sessionID=\(bootstrap.sessionID)", runID: runID)
                guard await admitFresh(.bootstrapCompleted) else {
                    // Preserve cleanup of a late bootstrap after Stop detached this controller,
                    // but never retire the controller still reachable by a successor attempt.
                    if session.acpController !== controller { await controller.shutdown() }
                    return .superseded
                }
                guard let ingressOwner = session.activeRunOwnership,
                      session.isCurrentRunAttemptForCurrentBinding(ingressOwner)
                else { throw CancellationError() }
                var initialMessageForPromptTurn = initialMessageForRun
                if bootstrap.didFallbackToNewSessionAfterLoadFailure {
                    // Periodic turns preserve handoffs, so they cannot adopt a contextless replacement.
                    // Existing cancellation cleanup retires this unprompted controller.
                    guard !isPeriodic else { throw CancellationError() }

                    let stagedRecovery = await hooks.providerInput.stageResumeRecoveryHandoffIfNeeded(session)
                    guard await admitFresh(.resumeRecoveryStaged) else { return .superseded }
                    guard stagedRecovery, !Task.isCancelled,
                          session.isCurrentRunAttemptForCurrentBinding(ingressOwner, expectedRunID: runID)
                    else { throw CancellationError() }
                    initialMessageForPromptTurn = hooks.providerInput.prependPendingHandoffIfNeeded(initialMessageForRun, session)
                }
                applyProviderSessionIdentity(
                    bootstrap.providerSessionIdentity,
                    invalidatedResumeSessionID: bootstrap.invalidatedResumeSessionID,
                    session: session
                )
                installedFreshSessionID = runRequest.resumeSessionID == nil || bootstrap.didFallbackToNewSessionAfterLoadFailure
                    ? (bootstrap.providerSessionIdentity.loadSessionID ?? bootstrap.providerSessionIdentity.runtimeSessionID) : nil
                let previousModel = session.selectedModelRaw
                if syncACPSelectedModelFromRegistryIfNeeded(agentKind: runRequest.agentKind, session: session),
                   let initialUserItemID
                {
                    hooks.bindingObservation.providerResolvedDefaultModel(session, initialUserItemID, previousModel, ingressOwner)
                }
                session.isDirty = true
                hooks.persistence.scheduleSave(session)
                hooks.bindingObservation.updateBindings(session)

                guard try await configureControllerForRun(
                    session: session,
                    runID: runID,
                    runAttemptID: runAttemptID,
                    controller: controller,
                    runRequest: runRequest,
                    admission: { [self] in
                        #if DEBUG
                            testAtStartupBoundary?(.configuration)
                        #endif
                        return receipt.disposition(for: session) == .current
                            && isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID)
                            && session.acpController === controller
                    }
                ) else {
                    // A temporary interruption must not resume a partially applied sequence.
                    guard await admitFresh(.configuration) else { return .superseded }
                    throw CancellationError()
                }
                setRunningStatus(waitingForConnectionStatusText(for: runRequest.agentKind), source: .transport, session: session, urgent: true)

                if runRequest.agentKind.requiresPrePromptAgentModeMCPRouting {
                    let routed = await lease.releaseWhenRouted()
                    log("releaseWhenRouted routed=\(routed)", runID: runID)
                    guard routed else {
                        return .failed(
                            errorText: "RepoPrompt MCP routing did not complete before \(runRequest.agentKind.displayName) ACP prompt submission."
                        )
                    }
                } else {
                    await lease.releaseGateForDeferredRouting()
                    log("deferred MCP routing until ACP prompt", runID: runID)
                }

                guard await admitFresh(.routingReleased) else { return .superseded }
                let events = await controller.events
                guard await admitFresh(.promptStreamAcquired) else { return .superseded }
                phase = .entered
                return await runPromptTurn(
                    session: session,
                    runID: runID,
                    runAttemptID: runAttemptID,
                    initialUserMessage: initialUserMessage,
                    initialMessageForRun: initialMessageForPromptTurn,
                    attachments: attachments,
                    controller: controller,
                    runRequest: runRequest,
                    attachmentReservationID: attachmentReservationID,
                    events: events, receipt: receipt, providerLaunchInput: providerLaunchInput, retainsControllerOnRefusal: false, phase: &phase,
                    freshSessionID: installedFreshSessionID,
                    startOutcome: startOutcome,
                    localComposerCandidate: localComposerCandidate
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let normalized = await controller.normalizeError(error)
                let normalizedText = displayText(for: normalized)
                log("fresh start failed raw=\(String(describing: error)) normalized=\(normalizedText)", runID: runID)
                #if DEBUG
                    if phase == .setup { testAtStartupBoundary?(.prePromptFailure) }
                #endif
                return .failed(errorText: normalizedText)
            }
        }

        if !providerInitializationCompleted,
           case let .terminal(outcome) = classification.report.result,
           outcome.kind == .cancelled || outcome.kind == .failed
        {
            await lease.providerInitializationCompleted(
                provider: runRequest.agentKind.rawValue,
                outcome: outcome.kind == .cancelled ? "cancelled" : "failed"
            )
        }
        if case let .terminal(outcome) = classification.report.result, outcome.kind == .cancelled {
            log("fresh start cancelled", runID: runID)
        }
        // Normalize/diagnostic awaits can also lose the claim. Only this operation's gate
        // may be released; current-owner Stop retains installed policy/controller cleanup.
        if phase != .providerDispatch {
            if phase == .setup {
                if case .superseded = classification.report.result {
                    await lease.releaseGateForDeferredRouting()
                } else if receipt.disposition(for: session) == .claimLost {
                    await lease.releaseGateForDeferredRouting()
                }
            }
            guard receipt.disposition(for: session) != .claimLost else { return }
        }
        await settleTransientExecution(
            classification, session: session, runID: runID, runAttemptID: runAttemptID,
            controller: controller, attachmentReservationID: attachmentReservationID,
            receipt: receipt, preWriteDelivery: preWriteDelivery, agentKind: runRequest.agentKind
        )
    }

    private func continueRun(
        tabID _: UUID,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        initialUserMessage: String = "",
        initialMessageForRun: String,
        dedicatedNoteID: AgentSelfCompactionDispatchID?,
        attachments: [AgentFileAttachment],
        controller: ACPAgentSessionController,
        runRequest: ACPRunRequest,
        deferredLease: MCPBootstrapLease?,
        receipt: AgentSessionRuntimeStore.WriterReceipt,
        providerLaunchInput: AgentProviderLaunchInput?,
        attachmentReservationID: UUID?,
        providerControlCommand: AgentProviderControlCommand? = nil,
        leaseDisposition: ProviderControlLeaseDisposition? = nil,
        startOutcome: AgentRunStartOutcomeRecorder? = nil,
        localComposerCandidate: UUID? = nil
    ) async {
        let preWriteDelivery = startOutcome?.transferredPreWriteDelivery
        var phase = PromptPhase.setup
        let admitReused: (StartupBoundary) async -> Bool = { [self] boundary in
            await admitStartupTask(
                boundary, session: session, runID: runID, runAttemptID: runAttemptID,
                controller: controller, receipt: receipt, providerLaunchInput: providerLaunchInput, attachmentReservationID: attachmentReservationID,
                retainsController: true, dedicatedNoteID: dedicatedNoteID, preWriteDelivery: preWriteDelivery
            )
        }
        let classification = await Self.executeTransientOperation {
            defer {
                // Stop may already have ended this attempt. Its exact terminal receipt permits
                // re-parking, but a later attempt (even on the same writer) must remain untouched.
                let originalAttempt = session.activeRunOwnership?.attemptID == runAttemptID
                    || (
                        session.activeRunOwnership == nil
                            && session.lastTerminalCommitRevision?.ownership.attemptID == runAttemptID
                            && session.lastTerminalCommitRevision?.expectedRunID == runID
                    )
                if let dedicatedNoteID, phase == .setup, originalAttempt,
                   receipt.disposition(for: session) != .claimLost
                {
                    AgentSelfCompactParkedPrefix.reparkUnattemptedDedicatedNote(
                        dedicatedNoteID, session: session
                    ) { hooks.persistence.scheduleSave(session) }
                }
            }
            do {
                // A controller that can no longer run turns is retired as after any failed turn, even
                // when the turn was a control command that never got as far as sending.
                let reusable = await controller.hasReusableSession
                let retired = !reusable && providerControlCommand != nil ? await controller.isRetired : false
                guard await admitReused(.reusabilityProbed) else { return .superseded }
                guard reusable else {
                    guard providerControlCommand != nil else {
                        return .failed(errorText: "\(runRequest.agentKind.displayName) ACP session is no longer reusable.")
                    }
                    return Self.controlCommandUnreusableOutcome(isRetired: retired, runRequest: runRequest)
                }

                // A control command runs in the session exactly as it is: applying the run's model or
                // mode selections would be provider work the overseer never requested.
                if providerControlCommand == nil {
                    guard try await configureControllerForRun(
                        session: session,
                        runID: runID,
                        runAttemptID: runAttemptID,
                        controller: controller,
                        runRequest: runRequest,
                        admission: { [self] in
                            #if DEBUG
                                testAtStartupBoundary?(.configuration)
                            #endif
                            return isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID)
                                && session.acpController === controller
                                && receipt.disposition(for: session) == .current
                        }
                    ) else {
                        guard await admitReused(.configuration) else { return .superseded }
                        // Admission returned after an interrupted sequence; do not send with
                        // partially applied configuration or discard the still-warm controller.
                        hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
                        return .cancelledBeforeSend
                    }
                }

                if let deferredLease {
                    var acquired = await deferredLease.acquire()
                    if acquired { acquired = await retainRoutingCleanup(from: deferredLease, on: controller) }
                    guard await admitReused(.deferredLeaseAcquired) else { return .superseded }
                    guard acquired else {
                        let errorText = "RepoPrompt MCP routing policy could not be prepared before \(runRequest.agentKind.displayName) ACP prompt submission."
                        return providerControlCommand == nil
                            ? .failed(errorText: errorText)
                            : .refusedBeforeSend(errorText: errorText)
                    }
                    await deferredLease.releaseGateForDeferredRouting()
                    log("deferred MCP routing until ACP follow-up prompt", runID: runID)
                }

                let originatingHost = receipt.currentExecutableHost(for: session)
                let retainedProcess = if originatingHost?.route.identity.kind == .independent {
                    await controller.routingProcessRegistration()
                } else {
                    nil as MCPRunRoutingProcessRegistration?
                }
                guard await admitReused(.routingReleased) else { return .superseded }
                if let originatingHost, originatingHost.route.identity.kind == .independent,
                   originatingHost.route.runRouteBindings.connectionID(forRunID: runID) != nil
                {
                    // Reuse keeps the process and run ID, not the previous attempt's tool
                    // admission. The controller's exact cleanup receipt is the only renewal.
                    guard receipt.currentExecutableHost(for: session) === originatingHost,
                          let retainedProcess, let command = try? originatingHost.scope.admit(session: session),
                          originatingHost.route.renewAdoptedProviderAttempt(
                              runID: runID, tabID: session.tabID, writer: command.identity,
                              attemptID: runAttemptID, receipts: [retainedProcess.receipt]
                          )
                    else {
                        let message = "The retained ACP process no longer owns its RepoPrompt MCP route."
                        return providerControlCommand == nil ? .failed(errorText: message) : .refusedBeforeSend(errorText: message)
                    }
                }
                if let providerControlCommand {
                    phase = .entered
                    return await runProviderControlCommandTurn(
                        session: session, runID: runID, runAttemptID: runAttemptID,
                        command: providerControlCommand, controller: controller, runRequest: runRequest,
                        receipt: receipt, providerLaunchInput: providerLaunchInput, attachmentReservationID: attachmentReservationID, phase: &phase
                    )
                }
                let prepared = await controller.prepareForNextTurn()
                // Check the origin even on refusal: neither failure publication nor handoff
                // repair belongs to a writer that replaced the caller during preparation.
                guard await admitStartupTask(
                    .promptPrepared, session: session, runID: runID, runAttemptID: runAttemptID,
                    controller: controller, receipt: receipt, providerLaunchInput: providerLaunchInput, attachmentReservationID: attachmentReservationID,
                    retainsController: prepared, dedicatedNoteID: dedicatedNoteID, preWriteDelivery: preWriteDelivery
                ) else { return .superseded }
                guard prepared else {
                    hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
                    return .failed(errorText: "\(runRequest.agentKind.displayName) ACP session is no longer reusable.")
                }
                let events = await controller.events
                guard await admitReused(.promptStreamAcquired) else { return .superseded }
                phase = .entered
                return await runPromptTurn(
                    session: session,
                    runID: runID,
                    runAttemptID: runAttemptID,
                    initialUserMessage: initialUserMessage,
                    initialMessageForRun: initialMessageForRun,
                    attachments: attachments,
                    controller: controller,
                    runRequest: runRequest,
                    attachmentReservationID: attachmentReservationID,
                    events: events, receipt: receipt, providerLaunchInput: providerLaunchInput, retainsControllerOnRefusal: true, phase: &phase,
                    dedicatedNoteID: dedicatedNoteID,
                    startOutcome: startOutcome,
                    localComposerCandidate: localComposerCandidate
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let normalized = await controller.normalizeError(error)
                let normalizedText = displayText(for: normalized)
                log("continue failed raw=\(String(describing: error)) normalized=\(normalizedText)", runID: runID)
                #if DEBUG
                    if phase == .setup { testAtStartupBoundary?(.prePromptFailure) }
                #endif
                return .failed(errorText: normalizedText)
            }
        }

        if phase != .providerDispatch {
            let superseded = if case .superseded = classification.report.result { true } else { false }
            if phase == .setup, superseded || receipt.disposition(for: session) == .claimLost {
                await deferredLease?.releaseGateForDeferredRouting()
            }
            guard receipt.disposition(for: session) != .claimLost else { return }
        }
        if case .terminal = classification.report.result {
            leaseDisposition?.controllerRetained = classification.retainsController
        }
        await settleTransientExecution(
            classification, session: session, runID: runID, runAttemptID: runAttemptID,
            controller: controller, attachmentReservationID: attachmentReservationID,
            receipt: receipt, preWriteDelivery: preWriteDelivery, agentKind: runRequest.agentKind
        )
    }
}
