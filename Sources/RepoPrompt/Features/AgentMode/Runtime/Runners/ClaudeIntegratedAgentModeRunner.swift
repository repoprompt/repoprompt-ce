import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptProcess
import RepoPromptProviderQuota
import RepoPromptSettingsCore

@MainActor
final class ClaudeIntegratedAgentModeRunner {
    private enum ConsumeEventsOutcome {
        case completed
        case cancelled
        case failed(errorText: String?, shouldShutdownSession: Bool)
        case claudeSizeFailure(ClaudeTurnSizeFailure)
    }

    /// Claude's native stream reports terminal cancellation and failure as values,
    /// while the shared transient execution core accepts those classifications as
    /// thrown errors. This marker is intentionally runner-local: the coordinator
    /// and native controller remain the authorities for the underlying terminal
    /// event and its provider-specific metadata.
    private struct NativeTerminalFailure: Error {}

    private let claudeCoordinator: ClaudeAgentModeCoordinator
    private let hooks: AgentModeRunService.Hooks
    private let terminalCommitBarrier: AgentRunTerminalCommitBarrier
    private let quotaService: ClaudeRunRateLimitTelemetryService

    #if DEBUG
        private func reasoningDebug(_ message: @autoclosure () -> String) {
            guard ClaudeReasoningExtractionFeature.isEnabled else { return }
            let line = "[ClaudeReasoningDebug][Runner] \(message())"
            print(line)
            ClaudeReasoningDebugLog.append(line)
        }
    #else
        private func reasoningDebug(_ message: @autoclosure () -> String) {}
    #endif

    init(
        claudeCoordinator: ClaudeAgentModeCoordinator,
        hooks: AgentModeRunService.Hooks,
        terminalCommitBarrier: AgentRunTerminalCommitBarrier,
        quotaService: ClaudeRunRateLimitTelemetryService = WindowStatesManager.shared.providerQuotaRuntime.claudeTelemetry
    ) {
        self.claudeCoordinator = claudeCoordinator
        self.hooks = hooks
        self.terminalCommitBarrier = terminalCommitBarrier
        self.quotaService = quotaService
    }

    /// Whether cancelling an attempt on `runID` must keep that run's committed MCP route.
    ///
    /// True only while the session still owns this exact reused process run: its Claude controller is
    /// attached and its process run identity is still `runID`. That is the case for an attempt that
    /// ended before its provider call — for example a retracted Auto-wake — whose provider process and
    /// MCP connection outlive it. User Stop and provider identity resets detach the controller and
    /// clear the run identity first (`prepareClaudeCancelSync`), so their cancellation keeps revoking.
    static func cancellationPreservesRunRoute(session: AgentTabSession, runID: UUID) -> Bool {
        session.claudeController != nil
            && AgentModeProcessRunIdentity.existingProcessRunID(for: session) == runID
    }

    /// Cancels one attempt's bootstrap lease. Every cancellation in this runner goes through here so
    /// the run-ownership decision is made in exactly one place, at cleanup time.
    static func cancelAttemptLease(_ lease: MCPBootstrapLease, session: AgentTabSession?, runID: UUID) async {
        let preservesRoute = session.map { cancellationPreservesRunRoute(session: $0, runID: runID) } ?? false
        await lease.cancelAndCleanup(preservingCommittedRoute: preservesRoute)
    }

    func adoptProviderTurn(session: AgentTabSession, listener: ClaudeControllerEventListener, turnID: UUID) -> Bool {
        guard let runID = AgentModeProcessRunIdentity.existingProcessRunID(for: session),
              session.claudeController != nil, listener.pendingProviderTurnID == turnID,
              listener.subscription == nil, listener.isCurrent(),
              let cleanup = listener.routingCleanup as? AgentSessionRuntimeHost.RunRoutingCleanup,
              let subscription = listener.reserve()
        else { return false }
        let attemptID = UUID()
        if case .refused = claudeCoordinator.prepareAdoptedRunRoute(session: session, runID: runID, attemptID: attemptID, cleanup: cleanup) {
            listener.close(subscription, returningTail: false)
            listener.terminalPublished(for: subscription)
            return false
        }
        session.preserveRequestReplyBeforeContinuation()
        let owner = session.beginRunAttempt(source: "claudeNative.providerInitiated", attemptID: attemptID)
        session.claudeTerminalAnchor = (owner, .none)
        session.beginProviderInitiatedTurnAccounting()
        session.activeReasoningItemID = nil
        session.reasoningItemIDsByGroupID.removeAll()
        session.codexReasoningSegmentsByKey.removeAll()
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        session.clearClaudeCooperativeSettlementHolds()
        session.claudeExpectedTurnIDs = [turnID]
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus("Thinking…", source: .transport)
        session.runState = .running
        session.recordRunProgress(ownership: owner, kind: .providerEvent, stage: .running)
        session.installRunAttemptTerminalResources(ownership: owner) { [weak session, claudeCoordinator] state in
            {
                guard let session, state == .cancelled || state == .failed else { return }
                await claudeCoordinator.cleanupAdoptedRun(session: session, runID: runID, cleanup: cleanup)
            }
        }
        hooks.presentation.setAgentRunActive(session, true)
        hooks.bindingObservation.updateBindings(session)
        hooks.persistence.scheduleSave(session)
        session.agentTask = Task { [weak self, weak session] in
            guard let self, let session else { listener.close(subscription, returningTail: false)
                return
            }
            defer {
                listener.close(subscription, returningTail: true)
                listener.terminalPublished(for: subscription)
            }
            await claudeCoordinator.ensureClaudeToolTrackingIfNeeded(for: session, runID: runID)
            let outcome = await consumeEvents(
                next: { await subscription.next() },
                close: { listener.close(subscription, returningTail: true) },
                session: session, runID: runID, runAttemptID: owner.attemptID
            )
            let state: AgentSessionRunState
            let error: String?
            var sizeFailure: ClaudeTurnSizeFailure?
            switch outcome {
            case .completed: (state, error) = (.completed, nil)
            case .cancelled: (state, error) = (.cancelled, nil)
            case let .failed(message, _): (state, error) = (.failed, message)
            case let .claudeSizeFailure(failure):
                (state, error) = (.failed, nil)
                sizeFailure = failure
            }
            await finalize(
                session: session,
                runID: runID,
                ownership: owner,
                attachmentReservationID: nil,
                terminalState: state,
                errorText: error,
                notifyTurnComplete: state == .completed,
                shouldShutdownSession: state == .failed && sizeFailure == nil,
                sizeFailure: sizeFailure
            )
        }
        return true
    }

    #if DEBUG
        enum StartupBoundary: Equatable { case taskEntry, toolTrackingCompleted, providerInitializationStarted }
        var testAtClaudeStartupBoundary: ((StartupBoundary) -> Void)?
    #endif

    func startRun(
        tabID: UUID,
        session: AgentTabSession,
        origin: AgentSessionRuntimeStore.Command,
        providerLaunchInput: AgentProviderLaunchInput? = nil,
        initialUserMessage: String,
        initialMessageForRun: String,
        attachments: [AgentFileAttachment],
        makeLease: (_ runID: UUID) -> MCPBootstrapLease,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        providerControlCommand: AgentProviderControlCommand? = nil,
        selfCompactDispatchID: AgentSelfCompactionDispatchID? = nil,
        stopFence: AgentRunStartStopFence? = nil,
        localComposerCandidate: UUID? = nil,
        initialUserItemID: UUID? = nil,
        preparedEvents: ClaudeAttemptEventReservation? = nil,
        startOutcome: AgentRunStartOutcomeRecorder? = nil
    ) async {
        // The service transfers only admitted work, without an intervening await. A refused direct
        // caller has no authority to repair a note prepared under a different admission.
        guard case .restored = origin.requirement, origin.writer.session === session, origin.isCurrent,
              providerLaunchInput?.isCurrent(for: session) != false,
              let receipt = AgentSessionRuntimeStore.WriterReceipt(origin)
        else {
            if let preparedEvents {
                preparedEvents.listener.close(preparedEvents.subscription, returningTail: false)
                preparedEvents.listener.terminalPublished(for: preparedEvents.subscription)
            }
            startOutcome?.recordStartFailure(message: nil)
            return
        }
        let dedicatedNoteID = selfCompactDispatchID.flatMap { $0.stage == .note ? $0 : nil }
        var handedToRunTask = false
        var reservedEvents = preparedEvents
        defer {
            if !handedToRunTask {
                if startOutcome?.submitterOwnsPreWriteDelivery != true, receipt.disposition(for: session) != .claimLost {
                    session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained)
                }
                if let reservedEvents {
                    reservedEvents.listener.close(reservedEvents.subscription, returningTail: receipt.disposition(for: session) != .claimLost)
                    reservedEvents.listener.terminalPublished(for: reservedEvents.subscription)
                }
            }
            if let dedicatedNoteID, !handedToRunTask, receipt.disposition(for: session) != .claimLost {
                AgentSelfCompactParkedPrefix.reparkUnattemptedDedicatedNote(dedicatedNoteID, session: session) {
                    hooks.persistence.scheduleSave(session)
                }
            }
        }
        guard stopFence?.permitsStart(of: session) ?? true else { return }
        guard !session.pendingHandoff.awaitsLocalClaudeOverflowInput || localComposerCandidate != nil else {
            startOutcome?.recordStartFailure(message: "The fresh Claude conversation is waiting for local composer input.")
            return
        }
        let runID = session.claudeController.flatMap { _ in
            AgentModeProcessRunIdentity.existingProcessRunID(for: session)
        } ?? AgentModeProcessRunIdentity.startFreshProcessRun(for: session)
        if let current = reservedEvents,
           !current.listener.isCurrent() || current.listener.subscription !== current.subscription
        {
            current.listener.close(current.subscription, returningTail: true)
            current.listener.terminalPublished(for: current.subscription)
            reservedEvents = nil
        }
        if reservedEvents == nil { reservedEvents = claudeCoordinator.reserveEvents(for: session) }
        guard let (listener, subscription) = reservedEvents else {
            let message = ClaudeCoordinatorPolicy.inputNotSentMessage
            startOutcome?.recordStartFailure(message: message)
            if localComposerCandidate != nil {
                session.appendItem(.error(message, sequenceIndex: session.nextSequenceIndex))
                session.isDirty = true
                hooks.persistence.scheduleSave(session)
                hooks.bindingObservation.updateBindings(session)
            }
            return
        }
        // A direct submission carries its own row and prepared message. FIFO estimates
        // belong to instructions that were accepted into a provider queue.
        let attachmentReservationID = hooks.prepareNonCodexTurnInputs(
            session: session, attachments: attachments,
            initialUserMessage: initialUserMessage, initialMessageForRun: initialMessageForRun,
            consumesQueuedEstimate: initialUserItemID == nil
        )
        if let attachmentReservationID { startOutcome?.onQueuedFileReservation?(attachmentReservationID) }
        session.activeReasoningItemID = nil
        session.reasoningItemIDsByGroupID.removeAll()
        session.codexReasoningSegmentsByKey.removeAll()

        let lease = makeLease(runID)
        guard stopFence?.permitsStart(of: session) ?? true else {
            Task { await lease.cancelAndCleanup() }
            return
        }
        let ownership = session.beginRunAttempt(source: "claudeNative")
        startOutcome?.recordNewAttempt(ownership)
        session.installRunAttemptTerminalResources(ownership: ownership) { [weak session] terminalState in
            {
                switch terminalState {
                case .failed:
                    await lease.failAndRelease()
                case .cancelled:
                    await Self.cancelAttemptLease(lease, session: session, runID: runID)
                default:
                    break
                }
            }
        }
        let runAttemptID = ownership.attemptID
        if let dispatchID = providerControlCommand?.selfCompactDispatchID,
           dispatchID.stage == .compact
        {
            guard session.selfCompactDispatchIsCurrent?() != false,
                  session.selfCompactNativeCompletion?.bindCompact(
                      dispatchID, runID: runID, runAttemptID: runAttemptID
                  ) == true
            else {
                await finalize(
                    session: session, runID: runID, ownership: ownership,
                    attachmentReservationID: attachmentReservationID, terminalState: .failed,
                    errorText: nil, notifyTurnComplete: false
                )
                return
            }
        }
        session.recordRunProgress(ownership: ownership, kind: .stageTransition, stage: .preparingRuntime)
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus("Thinking…", source: .transport)
        session.runState = .running
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        session.clearClaudeCooperativeSettlementHolds()
        session.claudeExpectedTurnIDs.removeAll()
        let parkedIDs = listener.providerTurnIDs.union(listener.pendingProviderTurnID.map { [$0] } ?? [])
        session.claudeExpectedTurnIDs.formUnion(parkedIDs)
        session.claudeSupersedingProtectedTurnIDs.formUnion(parkedIDs)
        session.pendingSupersedingTurnCompletions = parkedIDs.count
        hooks.presentation.setAgentRunActive(session, true)
        hooks.bindingObservation.updateBindings(session)

        let isPeriodic = session.oversight.pendingAutoWake?.isPeriodic == true
        let recordsHandoff = !isPeriodic && providerControlCommand == nil && selfCompactDispatchID == nil
        // Only the producer can identify its newly appended row. An Auto-wake can follow an
        // unanswered historical user row, so even a trailing-row check cannot establish ownership.
        let rollbackUserItemID = providerControlCommand == nil && selfCompactDispatchID == nil && !isPeriodic
            ? initialUserItemID
            : nil
        let queuedDelivery = startOutcome?.installQueuedClaudeDelivery()
        let preWriteDelivery = (queuedDelivery == nil && recordsHandoff) ? startOutcome?.takePreWriteDelivery() : nil
        session.agentTask = Task { [weak self, weak session, weak startOutcome, hooks] in
            var attempted = false
            defer { queuedDelivery?(attempted) }
            defer { preWriteDelivery?.abandonPreWrite() }
            let dispatchObservation = providerLaunchInput?.dispatchObservation
            defer { dispatchObservation?.finish() }
            guard let session else { return }
            defer {
                if receipt.disposition(for: session) != .claimLost {
                    session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained)
                }
                if let dedicatedNoteID, Self.ownsStartupTail(session, receipt: receipt, ownership: ownership, runID: runID) {
                    AgentSelfCompactParkedPrefix.reparkUnattemptedDedicatedNote(dedicatedNoteID, session: session) {
                        hooks.persistence.scheduleSave(session)
                    }
                }
            }
            guard let self else { listener.close(subscription, returningTail: false)
                return
            }
            defer {
                listener.close(subscription, returningTail: Self.ownsStartupTail(session, receipt: receipt, ownership: ownership, runID: runID))
                listener.terminalPublished(for: subscription)
            }
            #if DEBUG
                testAtClaudeStartupBoundary?(.taskEntry)
            #endif
            guard await admitStartupLease(
                session: session, receipt: receipt, ownership: ownership, runID: runID,
                providerLaunchInput: providerLaunchInput,
                listener: listener, subscription: subscription, lease: lease, acquired: false,
                attachmentReservationID: attachmentReservationID,
                recordsHandoff: recordsHandoff,
                preWriteDelivery: preWriteDelivery
            ) else { return }
            await withTaskCancellationHandler {
                let acquired = await lease.acquire()
                if acquired {
                    guard await self.admitStartupLease(
                        session: session, receipt: receipt, ownership: ownership, runID: runID,
                        providerLaunchInput: providerLaunchInput,
                        listener: listener, subscription: subscription, lease: lease, acquired: true,
                        attachmentReservationID: attachmentReservationID,
                        recordsHandoff: recordsHandoff,
                        preWriteDelivery: preWriteDelivery
                    ) else { return }
                }
                guard acquired else {
                    guard Self.ownsStartupAttempt(session, receipt: receipt, ownership: ownership, runID: runID) else {
                        listener.close(subscription, returningTail: false)
                        return
                    }
                    listener.close(subscription, returningTail: true)
                    await self.handleAcquireFailure(
                        tabID: tabID,
                        session: session,
                        lease: lease,
                        runID: runID,
                        ownership: ownership,
                        receipt: receipt,
                        attachmentReservationID: attachmentReservationID
                    )
                    return
                }

                await self.claudeCoordinator.ensureClaudeToolTrackingIfNeeded(
                    for: session,
                    runID: runID
                )

                #if DEBUG
                    self.testAtClaudeStartupBoundary?(.toolTrackingCompleted)
                #endif
                guard await self.admitStartupLease(
                    session: session, receipt: receipt, ownership: ownership, runID: runID,
                    providerLaunchInput: providerLaunchInput,
                    listener: listener, subscription: subscription, lease: lease, acquired: true,
                    attachmentReservationID: attachmentReservationID,
                    recordsHandoff: recordsHandoff,
                    preWriteDelivery: preWriteDelivery
                ) else { return }

                let providerName = session.selectedAgent.rawValue
                var startupRefused = false
                var didSendToProvider = false
                var compactBoundaryVerified = false
                var routeRefusalMessage: String?
                var nativeFailureMetadata: (errorText: String?, shouldShutdownSession: Bool)?
                var claudeSizeFailure: ClaudeTurnSizeFailure?
                var overflowInput: ClaudeAgentModeCoordinator.OverflowInputEvidence?
                var overflowTerminalInputID: UUID?
                let report = await DomainAgentRunExecutionCore.execute(
                    failureText: { _ in nativeFailureMetadata?.errorText ?? "" }
                ) {
                    await lease.providerInitializationStarted(provider: providerName)
                    #if DEBUG
                        self.testAtClaudeStartupBoundary?(.providerInitializationStarted)
                    #endif
                    guard await self.admitStartupLease(
                        session: session, receipt: receipt, ownership: ownership, runID: runID,
                        providerLaunchInput: providerLaunchInput,
                        listener: listener, subscription: subscription, lease: lease, acquired: true,
                        attachmentReservationID: attachmentReservationID,
                        recordsHandoff: recordsHandoff,
                        preWriteDelivery: preWriteDelivery
                    ) else {
                        startupRefused = true
                        await lease.providerInitializationCompleted(provider: providerName, outcome: "superseded")
                        return .superseded
                    }
                    let sendOutcome = await self.claudeCoordinator.sendClaudeNativeMessage(
                        session: session,
                        text: initialMessageForRun,
                        attachments: attachments,
                        intent: .runAttempt(ownership: ownership, runID: runID),
                        // The reserved attempt inbox migrates with a replacement controller;
                        // only its old stream incarnation is retired.
                        allowsCatalogRouteControllerRecovery: true,
                        autoEffortSelection: autoEffortSelection,
                        providerControlCommand: providerControlCommand,
                        selfCompactDispatchID: selfCompactDispatchID,
                        // A replacement process's MCP child needs this run's one-shot admission
                        // policy re-armed; the lease that installed it still owns it here.
                        reinstallRunRoutingPolicy: { await lease.reinstallPolicyForReplacementProcess() },
                        inputAttemptChanged: { attempted = $0 },
                        providerLaunchInput: providerLaunchInput,
                        routingLease: lease,
                        overflowEvidence: (receipt, { overflowInput = $0 })
                    )
                    queuedDelivery?(sendOutcome == .sent || attempted)
                    if sendOutcome == .sent {
                        preWriteDelivery?.confirmWriteAttempted()
                        session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained)
                    } else {
                        if attempted, sendOutcome != .superseded {
                            preWriteDelivery?.confirmWriteAttempted()
                        }
                        dispatchObservation?.finish()
                    }
                    if let dedicatedNoteID, sendOutcome != .sent {
                        AgentSelfCompactParkedPrefix.reparkUnattemptedDedicatedNote(dedicatedNoteID, session: session) {
                            self.hooks.persistence.scheduleSave(session)
                        }
                    }
                    let providerInitializationOutcome = switch sendOutcome {
                    case .sent:
                        "ready"
                    case .failed:
                        Task.isCancelled ? "cancelled" : "failed"
                    case .superseded:
                        "superseded"
                    }
                    await lease.providerInitializationCompleted(
                        provider: providerName,
                        outcome: providerInitializationOutcome
                    )

                    switch sendOutcome {
                    case .sent:
                        didSendToProvider = true
                        if !isPeriodic, providerControlCommand == nil, selfCompactDispatchID == nil { self.hooks.providerInput.recordPendingHandoffSendOutcome(session, true) }
                    case let .failed(message):
                        nativeFailureMetadata = (errorText: nil, shouldShutdownSession: false)
                        if ClaudeCoordinatorPolicy.isRouteVerificationFailure(message) {
                            routeRefusalMessage = message
                        }
                        throw NativeTerminalFailure()
                    case .superseded:
                        return .superseded
                    }

                    if queuedDelivery == nil {
                        self.hooks.attachments.stageConsumedAttachmentFilesForDeferredCleanup(attachments, session)
                        self.hooks.attachments.markAttachmentsConsumed(session, attachmentReservationID)
                    }
                    _ = await lease.releaseWhenRouted()

                    session.recordRunProgress(ownership: ownership, kind: .stageTransition, stage: .running)
                    let compactInputID = if providerControlCommand?.claudeWakeCompaction != nil,
                                            session.claudeExpectedTurnIDs.count == 1
                    {
                        session.claudeExpectedTurnIDs.first
                    } else {
                        nil as UUID?
                    }
                    switch await self.consumeEvents(
                        next: { await subscription.next() },
                        close: { listener.close(subscription, returningTail: true) },
                        session: session,
                        runID: runID,
                        runAttemptID: runAttemptID,
                        compactInputID: compactInputID,
                        onVerifiedCompact: { compactBoundaryVerified = true },
                        overflowInputID: overflowInput?.inputID,
                        onOverflowTerminal: { overflowTerminalInputID = $0 }
                    ) {
                    case .completed:
                        return .completed(assistantText: nil)
                    case .cancelled:
                        throw CancellationError()
                    case let .failed(errorText, shouldShutdownSession):
                        nativeFailureMetadata = (errorText, shouldShutdownSession)
                        throw NativeTerminalFailure()
                    case let .claudeSizeFailure(failure):
                        claudeSizeFailure = failure
                        throw NativeTerminalFailure()
                    }
                }

                // The startup gate already settled its original attempt or released captured-only
                // resources. Never feed its refusal into post-coordinator shared-state cleanup.
                guard !startupRefused else { return }
                listener.close(subscription, returningTail: true)
                switch report.result {
                case .superseded:
                    if self.claudeCoordinator.runAttemptIsCurrent(
                        ownership,
                        runID: runID,
                        for: session
                    ) {
                        if !isPeriodic, providerControlCommand == nil, selfCompactDispatchID == nil { self.hooks.providerInput.recordPendingHandoffSendOutcome(session, false) }
                        let shouldRecover = preWriteDelivery?.preparePreWriteRecovery(
                            for: session,
                            eligible: !attempted && !didSendToProvider && receipt.disposition(for: session) == .current
                        ) == true
                        let revision = await self.finalize(
                            session: session,
                            runID: runID,
                            ownership: ownership,
                            attachmentReservationID: attachmentReservationID,
                            terminalState: .cancelled,
                            errorText: nil,
                            notifyTurnComplete: false,
                            attachmentDisposition: shouldRecover ? .keepFiles : .deleteFiles
                        )
                        if revision == nil {
                            await Self.cancelAttemptLease(lease, session: session, runID: runID)
                        }
                        preWriteDelivery?.finishAfterFinalize(
                            for: session, shouldRecover: shouldRecover,
                            providerDisplayName: session.selectedAgent.displayName, unwrittenRunID: runID,
                            attemptID: ownership.attemptID, writer: receipt, revision: revision
                        )
                    } else {
                        preWriteDelivery?.abandonPreWrite()
                        await Self.cancelAttemptLease(lease, session: session, runID: runID)
                    }
                case let .terminal(outcome):
                    let terminalState: AgentSessionRunState = switch outcome.kind {
                    case .completed: .completed
                    case .cancelled: .cancelled
                    case .failed: .failed
                    }
                    if !didSendToProvider {
                        if !isPeriodic, providerControlCommand == nil, selfCompactDispatchID == nil { self.hooks.providerInput.recordPendingHandoffSendOutcome(session, false) }
                    }
                    let revision = await self.finalize(
                        session: session,
                        runID: runID,
                        ownership: ownership,
                        attachmentReservationID: attachmentReservationID,
                        terminalState: terminalState,
                        errorText: outcome.kind == .failed ? nativeFailureMetadata?.errorText : nil,
                        notifyTurnComplete: outcome.kind == .completed && providerControlCommand?.claudeWakeCompaction == nil,
                        shouldShutdownSession: outcome.kind == .failed
                            && (nativeFailureMetadata?.shouldShutdownSession == true || listener.runtimeFailure != nil),
                        sizeFailure: outcome.kind == .failed ? claudeSizeFailure : nil,
                        overflowInput: overflowInput,
                        overflowTerminalInputID: overflowTerminalInputID
                    )
                    if compactBoundaryVerified, outcome.kind == .completed, revision != nil {
                        startOutcome?.claudeWakeCompactionVerified = true
                    }
                    // Route refusals happen before any provider write, so the user's message was never
                    // sent. Mirror Codex: withdraw the unsent row and hand the text back for a resend.
                    if queuedDelivery == nil, outcome.kind == .failed, !didSendToProvider,
                       routeRefusalMessage != nil,
                       let rollbackUserItemID
                    {
                        self.hooks.queuedWorkRecovery.restoreRouteRefusedUnsentTurn(
                            session,
                            rollbackUserItemID,
                            "\(session.selectedAgent.displayName) did not send because the RepoPrompt MCP route could not be verified. Your message was restored."
                        )
                    }
                }
            } onCancel: {}
        }
        handedToRunTask = true
        if providerControlCommand?.claudeWakeCompaction != nil {
            startOutcome?.claudeWakeCompactionTask = session.agentTask
        }
        startOutcome?.recordAccepted()
    }

    /// The Claude config directory the native `claude` process is launched with: the same
    /// environment composition as `ClaudeNativeProcessSessionController` (cached shell env
    /// layered over the app env), so `CLAUDE_CONFIG_DIR` set only in a shell profile counts.
    private static func claudeRunUsageProfileID() async -> String {
        let environment = await ProcessEnvironmentBuilder.build(ProcessEnvironmentRequest(purpose: .claudeNative)).environment
        let filtered = await ProviderEnvironmentFiltering.filter(environment, for: .claudeCode)
        return ClaudeUsageCredentialProfile.current(environment: filtered).id
    }

    #if DEBUG

        func testConsumeTurnStatus(_ events: [NativeAgentRuntimeEvent], session: AgentTabSession, runID: UUID, owner: AgentRunOwnership) async -> NativeAgentRuntimeTurnStatus {
            let stream = AsyncStream<NativeAgentRuntimeEvent> { continuation in
                for event in events {
                    continuation.yield(event)
                }
                continuation.finish()
            }
            switch await consumeEvents(stream, session: session, runID: runID, runAttemptID: owner.attemptID) {
            case .completed: return .completed
            case .cancelled: return .cancelled
            case .failed: return .failed
            case let .claudeSizeFailure(failure): return .claudeSizeFailure(failure)
            }
        }
    #endif

    private func consumeEvents(
        _ events: AsyncStream<NativeAgentRuntimeEvent>,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID
    ) async -> ConsumeEventsOutcome {
        var iterator = events.makeAsyncIterator()
        return await consumeEvents(next: { await iterator.next().map(ClaudeAttemptEvent.native) }, close: {}, session: session, runID: runID, runAttemptID: runAttemptID)
    }

    private func consumeEvents(
        next: () async -> ClaudeAttemptEvent?,
        close: () -> Void,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        compactInputID: UUID? = nil,
        onVerifiedCompact: () -> Void = {},
        overflowInputID: UUID? = nil,
        onOverflowTerminal: (UUID) -> Void = { _ in }
    ) async -> ConsumeEventsOutcome {
        defer { close() }
        var eligibleOverflowInputID = overflowInputID
        var observedCompactBoundary = false
        var exitedDueToAttemptMismatch = false
        // Keyed answers may settle several unprotected inputs across separate events.
        // Keep their strongest outcome until the existing settlement boundary is terminal.
        var unprotectedTurnStatus: NativeAgentRuntimeTurnStatus = .completed
        var answeredUnprotected = false
        var hostIDsAtFirstSuccessor: Set<UUID>?
        // Only first-party Claude owns this subscription telemetry. No extra request or
        // process is started; compatible launchers cannot populate Claude account usage.
        var quotaLease: UUID?
        if session.selectedAgent == .claudeCode,
           session.runID == runID, session.activeRunAttemptID == runAttemptID,
           let ingressOwner = session.activeRunOwnership,
           session.isCurrentRunAttemptForCurrentBinding(ingressOwner)
        {
            // Diagnostics toggle OR connected Claude usage display (see
            // `GlobalSettingsStore.claudeRunTelemetryRecordingEnabled`): the pill stays current
            // during runs by default, and this per-run sync never switches that off.
            let recordsTelemetry = GlobalSettingsStore.shared.claudeRunTelemetryRecordingEnabled(
                profileID: ClaudeUsageCredentialProfile.current().id
            )
            await quotaService.setEnabled(recordsTelemetry)
            // Attribute the run to its Claude config directory so the usage pill only adopts
            // telemetry from the same profile it reads usage for.
            let profileID = recordsTelemetry ? await Self.claudeRunUsageProfileID() : nil
            if session.runID == runID, session.activeRunAttemptID == runAttemptID {
                quotaLease = await quotaService.beginObservation(credentialProfileID: profileID)
            }
        }
        // Ending the lease reports a finished run, which is when Claude usage actually moved;
        // the usage service then spends one activity-admitted read off the main actor.
        defer {
            if let quotaLease {
                Task { [quotaService] in await quotaService.endObservation(lease: quotaLease) }
            }
        }

        func strongest(_ current: NativeAgentRuntimeTurnStatus, _ next: NativeAgentRuntimeTurnStatus) -> NativeAgentRuntimeTurnStatus {
            switch (current, next) {
            case (.cancelled, .claudeSizeFailure), (.claudeSizeFailure, .cancelled): .cancelled
            case (_, .claudeSizeFailure): next
            case (.claudeSizeFailure, _): current
            case (.failed, _), (_, .failed): .failed
            case (.cancelled, _), (_, .cancelled): .cancelled
            default: .completed
            }
        }
        var completedProtectedStatuses: [UUID: NativeAgentRuntimeTurnStatus] = [:]
        var abandonedProtectedIDs: Set<UUID> = []
        eventLoop: while let item = await next() {
            guard session.runID == runID,
                  session.activeRunAttemptID == runAttemptID,
                  let ingressOwner = session.activeRunOwnership,
                  session.isCurrentRunAttemptForCurrentBinding(ingressOwner)
            else {
                exitedDueToAttemptMismatch = true
                break eventLoop
            }

            if let ownership = session.activeRunOwnership, ownership.attemptID == runAttemptID {
                session.recordRunProgress(ownership: ownership, kind: .providerEvent, stage: .running)
            }

            let event: NativeAgentRuntimeEvent
            switch item {
            case let .native(value): event = value
            case let .steeringReleased(ids, inputWasAttempted):
                if inputWasAttempted { return .failed(errorText: nil, shouldShutdownSession: true) }
                abandonedProtectedIDs.formUnion(ids)
                for id in ids {
                    if let status = completedProtectedStatuses[id] {
                        unprotectedTurnStatus = strongest(unprotectedTurnStatus, status)
                    }
                }
                fallthrough
            case .settlementRecheck:
                let hasRetainedOutcome = answeredUnprotected
                    || abandonedProtectedIDs.contains(where: { completedProtectedStatuses[$0] != nil })
                if hasRetainedOutcome,
                   !session.hasActiveClaudeCooperativeSettlementHolds(for: runAttemptID),
                   session.claudeLiveSuccessorTurnIDs.isDisjoint(with: session.claudeExpectedTurnIDs),
                   session.claudeExpectedTurnIDs.isEmpty,
                   session.pendingClaudeSteeringInstructions.isEmpty,
                   session.claudeSteeringFlushTask == nil
                {
                    session.pendingSupersedingTurnCompletions = 0
                    session.claudeSupersedingProtectedTurnIDs.removeAll()
                    switch unprotectedTurnStatus {
                    case .completed: return .completed
                    case .cancelled: return .cancelled
                    case .failed: return .failed(errorText: nil, shouldShutdownSession: false)
                    case let .claudeSizeFailure(failure): return .claudeSizeFailure(failure)
                    }
                }
                continue eventLoop
            }
            if let knownHostIDs = hostIDsAtFirstSuccessor {
                let activeHostIDs = session.claudeLegacyHostTurnIDs
                if !activeHostIDs.subtracting(knownHostIDs).isEmpty {
                    // Only a newly registered legacy superseding host input resets earlier
                    // accumulated outcomes and live provider successors.
                    session.claudeLiveSuccessorTurnIDs.removeAll()
                    hostIDsAtFirstSuccessor = activeHostIDs
                    answeredUnprotected = false
                    unprotectedTurnStatus = .completed
                    completedProtectedStatuses.removeAll()
                    abandonedProtectedIDs.removeAll()
                }
            }
            switch event {
            case let .providerTurnStarted(id):
                eligibleOverflowInputID = nil
                let hasLivePredecessor = !session.claudeExpectedTurnIDs.isEmpty
                    || answeredUnprotected || !session.pendingClaudeSteeringInstructions.isEmpty
                    || session.claudeSteeringFlushTask != nil
                if session.claudeExpectedTurnIDs.insert(id).inserted {
                    session.claudeSupersedingProtectedTurnIDs.insert(id)
                    session.pendingSupersedingTurnCompletions += 1
                    if hasLivePredecessor {
                        if hostIDsAtFirstSuccessor == nil {
                            hostIDsAtFirstSuccessor = session.claudeLegacyHostTurnIDs
                        }
                        session.claudeLiveSuccessorTurnIDs.insert(id)
                    }
                    hooks.transcript.beginClaudeProviderOutputSegment(session)
                    session.claudeProviderOutputBoundary = (runAttemptID, session.nextSequenceIndex)
                }
            case let .stream(result):
                // A newer occupancy/window report invalidates history even if a subsequent
                // event leaves the live projection unknown. Aggregate result billing is neither.
                if result.type == "usage" || result.type == "message_stop" {
                    if result.contextUsedTokens != nil || (result.modelContextWindow ?? 0) > 0 {
                        eligibleOverflowInputID = nil
                    }
                }
                if let compactInputID, result.nativeCompactInputID == compactInputID {
                    observedCompactBoundary = true
                }
                if let evidence = result.claudeCompactEvidence {
                    if session.claudeExpectedTurnIDs == [evidence.turnID],
                       session.selfCompactState.active?.compactRunAttemptID == runAttemptID,
                       session.selfCompactState.active?.compactRunID == runID,
                       session.selfCompactState.active?.claudeOverflowHoldID != nil,
                       session.selfCompactState.active?.compactProviderConversation == evidence.conversationID
                    {
                        session.selfCompactState.active?.claudePostCompactTokens = evidence.postTokens
                    }
                    continue eventLoop
                }
                #if DEBUG
                    if ClaudeReasoningExtractionFeature.isEnabled, result.type == "reasoning" {
                        let text = result.reasoning ?? result.text ?? ""
                        reasoningDebug("stream reasoning run=\(runID.uuidString) attempt=\(runAttemptID.uuidString) tab=\(session.tabID.uuidString) len=\(text.count) snippet=\(AgentSessionStreamRuntime.claudeReasoningDebugSnippet(text))")
                    }
                #endif
                await hooks.transcript.handleHeadlessStreamResult(result, session, runID, runAttemptID)
            case let .rateLimit(info):
                if session.selectedAgent == .claudeCode, let quotaLease {
                    await quotaService.observe(info, lease: quotaLease, observedAt: Date())
                }
            case let .runtimeInit(status):
                // Only the window is recomputed, so usage provenance and vouches are left as they are.
                if claudeCoordinator.observeRuntimeInit(status, session: session) {
                    hooks.bindingObservation.updateBindings(session)
                }
                if status.isRepoPromptServerFailed {
                    return .failed(
                        errorText: ClaudeCoordinatorPolicy.mcpInitializationFailureMessage(sessionID: status.sessionID),
                        shouldShutdownSession: true
                    )
                }
            case let .approvalRequest(request):
                if case let .claudeControl(receipt) = request.requestID, let controller = session.claudeController {
                    let isCurrent: @MainActor @Sendable () -> Bool = {
                        !Task.isCancelled && session.claudeController === controller && session.runID == runID
                            && session.activeRunAttemptID == runAttemptID
                            && session.isCurrentRunAttemptForCurrentBinding(ingressOwner)
                    }
                    if await controller.autoApproveAdmittedPermissionRequest(id: receipt, admission: { @MainActor appliedMode in
                        guard isCurrent() else { return .stale }
                        return claudeCoordinator.claudeToolPermissionAdmission(for: session, appliedMode: appliedMode)
                    }) {
                        continue eventLoop
                    }
                    guard isCurrent() else { continue eventLoop }
                }
                if let ownership = session.activeRunOwnership, ownership.attemptID == runAttemptID {
                    session.recordRunProgress(ownership: ownership, kind: .interaction, stage: .waitingForInteraction)
                }
                let previousHead = session.pendingApproval
                session.enqueuePendingApproval(request)
                session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
                session.setRunningStatus(nil, source: nil)
                session.runState = .waitingForApproval
                if session.pendingApproval != previousHead {
                    hooks.interactions.publishPendingApprovalChange(session)
                }
                hooks.bindingObservation.updateBindings(session)
            case let .approvalCancelled(requestID):
                let previousHead = session.pendingApproval
                if session.removePendingApproval(requestID: .claudeControl(requestID)) != nil {
                    let wasWaitingForApproval = session.runState == .waitingForApproval
                    AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
                    if session.pendingApproval != previousHead {
                        hooks.interactions.publishPendingApprovalChange(session)
                    }
                    if wasWaitingForApproval, session.runState == .running {
                        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
                        session.setRunningStatus("Thinking…", source: .transport)
                    }
                    hooks.bindingObservation.updateBindings(session)
                }
            case .turnCompleted, .turnsCompleted:
                let ids: [UUID]
                let turnStatus: NativeAgentRuntimeTurnStatus
                let keyed: Bool
                switch event {
                case let .turnCompleted(id, status): (ids, turnStatus, keyed) = ([id], status, false)
                case let .turnsCompleted(group, status): (ids, turnStatus, keyed) = (group, status, true)
                default: preconditionFailure("Expected Claude completion")
                }
                let protectedIDs = Set(ids).intersection(session.claudeExpectedTurnIDs).intersection(session.claudeSupersedingProtectedTurnIDs)
                let answersSuccessor = !session.claudeLiveSuccessorTurnIDs.isDisjoint(with: ids)
                guard let settlement = Self.settleCompletedTurnIDsWithProtection(
                    ids, session: session, waitForAllUnprotected: keyed,
                    previouslyAnsweredUnprotected: answeredUnprotected,
                    liveSuccessorProviderIDs: session.claudeLiveSuccessorTurnIDs
                ) else {
                    continue eventLoop
                }
                session.claudeLiveSuccessorTurnIDs.subtract(ids)
                for id in protectedIDs {
                    completedProtectedStatuses[id] = turnStatus
                }
                if settlement.answeredUnprotected {
                    answeredUnprotected = true
                }
                if settlement.answeredUnprotected || answersSuccessor {
                    if hostIDsAtFirstSuccessor == nil, !protectedIDs.isEmpty {
                        hostIDsAtFirstSuccessor = session.claudeLegacyHostTurnIDs
                    }
                    unprotectedTurnStatus = strongest(unprotectedTurnStatus, turnStatus)
                }
                if !settlement.terminal {
                    if !session.runState.isActive { session.runState = .running }
                    hooks.presentation.setAgentRunActive(session, true)
                    hooks.bindingObservation.updateBindings(session)
                    eligibleOverflowInputID = nil
                    continue eventLoop
                }
                switch unprotectedTurnStatus {
                case .completed:
                    if observedCompactBoundary, let compactInputID, ids == [compactInputID], turnStatus == .completed {
                        onVerifiedCompact()
                    }
                    return .completed
                case .cancelled:
                    return .cancelled
                case .failed:
                    return .failed(errorText: nil, shouldShutdownSession: false)
                case let .claudeSizeFailure(failure):
                    if let inputID = eligibleOverflowInputID, ids == [inputID],
                       protectedIDs.isEmpty, turnStatus == .claudeSizeFailure(failure)
                    {
                        onOverflowTerminal(inputID)
                    }
                    return .claudeSizeFailure(failure)
                }
            case let .error(message):
                session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
                session.setRunningStatus(nil, source: nil)
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    #if !DEBUG
                        // Suppress known non-actionable abort side-effect errors (e.g. JSON parse
                        // errors from killed tool processes) in release builds.
                        if Self.isKnownNonActionableStreamError(trimmed) { continue eventLoop }
                    #endif
                    let errorItem = AgentChatItem.error(trimmed, sequenceIndex: session.nextSequenceIndex)
                    session.appendItem(errorItem)
                    hooks.bindingObservation.updateBindings(session)
                    hooks.persistence.scheduleSave(session)
                }
            }
        }

        // If we exited because the attempt changed (cancel / new attempt)
        // or the task was cancelled, this is expected — not a stream failure.
        if exitedDueToAttemptMismatch || Task.isCancelled {
            return .cancelled
        }

        // The events stream ended without a terminal turnCompleted event while this
        // attempt was still active.  This means the stream was finished or the Claude
        // process exited unexpectedly.
        return .failed(
            errorText: ClaudeCoordinatorPolicy.unexpectedStreamEndMessage,
            shouldShutdownSession: false
        )
    }

    /// A plural answer is one boundary: retire every target before deciding whether to return.
    /// nil means stale; false means a protected/partial completion; true means terminal.
    static func settleCompletedTurnIDs(_ ids: [UUID], session: AgentTabSession, waitForAllUnprotected: Bool = true) -> Bool? {
        settleCompletedTurnIDsWithProtection(ids, session: session, waitForAllUnprotected: waitForAllUnprotected)?.terminal
    }

    private static func settleCompletedTurnIDsWithProtection(
        _ ids: [UUID], session: AgentTabSession, waitForAllUnprotected: Bool,
        previouslyAnsweredUnprotected: Bool = false,
        liveSuccessorProviderIDs: Set<UUID> = []
    ) -> (terminal: Bool, answeredUnprotected: Bool)? {
        let matched = Set(ids).intersection(session.claudeExpectedTurnIDs)
        guard !matched.isEmpty else { return nil }
        let explicitlyProtected = matched.intersection(session.claudeSupersedingProtectedTurnIDs)
        let legacyProtectedCount = session.claudeSupersedingProtectedTurnIDs.isEmpty
            && session.pendingSupersedingTurnCompletions > 0 ? 1 : 0
        session.claudeExpectedTurnIDs.subtract(matched)
        session.claudeSupersedingProtectedTurnIDs.subtract(matched)
        session.pendingSupersedingTurnCompletions = max(
            0, session.pendingSupersedingTurnCompletions - explicitlyProtected.count - legacyProtectedCount
        )
        let answeredUnprotected = matched.count > explicitlyProtected.count + legacyProtectedCount
        let otherUnprotected = session.claudeExpectedTurnIDs.subtracting(session.claudeSupersedingProtectedTurnIDs)
        let hasCooperativeHolds = session.hasActiveClaudeCooperativeSettlementHolds()
        // A later provider execution is already in this inbox. Keep its owner until
        // its result; an unread-tail handback cannot recover a consumed start event.
        // Pre-send predecessors remain protected but do not hold up the host answer.
        // Active cooperative settlement holds unconditionally defer terminal publication
        // while keeping answered UUIDs removed above.
        guard answeredUnprotected || previouslyAnsweredUnprotected,
              !hasCooperativeHolds,
              liveSuccessorProviderIDs.isDisjoint(with: session.claudeExpectedTurnIDs),
              answeredUnprotected || (session.pendingClaudeSteeringInstructions.isEmpty && session.claudeSteeringFlushTask == nil),
              !previouslyAnsweredUnprotected || otherUnprotected.isEmpty,
              !waitForAllUnprotected || otherUnprotected.isEmpty
        else {
            return (false, answeredUnprotected)
        }
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        return (true, answeredUnprotected)
    }

    private static func ownsStartupAttempt(
        _ session: AgentTabSession,
        receipt: AgentSessionRuntimeStore.WriterReceipt,
        ownership: AgentRunOwnership,
        runID: UUID
    ) -> Bool {
        receipt.disposition(for: session) != .claimLost
            && session.isCurrentRunAttemptForCurrentBinding(ownership, expectedRunID: runID)
    }

    private static func ownsStartupTail(
        _ session: AgentTabSession,
        receipt: AgentSessionRuntimeStore.WriterReceipt,
        ownership: AgentRunOwnership,
        runID: UUID
    ) -> Bool {
        guard receipt.disposition(for: session) != .claimLost else { return false }
        return session.isCurrentRunAttemptForCurrentBinding(ownership, expectedRunID: runID)
            || (session.activeRunOwnership == nil && session.lastTerminalCommitRevision?.ownership == ownership)
    }

    /// A captured inbox and gate may be released after claim loss; shared state and routing policy
    /// remain the current owner's responsibility. Binding-transition attempts cannot use the
    /// terminal barrier either, so they never acquire settlement authority from this receipt.
    private func admitStartupLease(
        session: AgentTabSession,
        receipt: AgentSessionRuntimeStore.WriterReceipt,
        ownership: AgentRunOwnership,
        runID: UUID,
        providerLaunchInput: AgentProviderLaunchInput?,
        listener: ClaudeControllerEventListener,
        subscription: ClaudeAttemptEventSubscription,
        lease: MCPBootstrapLease,
        acquired: Bool,
        attachmentReservationID: UUID?,
        recordsHandoff: Bool,
        preWriteDelivery: AgentSessionMessageDelivery.Receipt? = nil
    ) async -> Bool {
        guard Self.ownsStartupAttempt(session, receipt: receipt, ownership: ownership, runID: runID) else {
            listener.close(subscription, returningTail: false)
            if acquired { await lease.releaseGateForDeferredRouting() }
            return false
        }
        let disposition = receipt.disposition(for: session)
        guard disposition != .current || providerLaunchInput?.isCurrent(for: session) == false else { return true }
        listener.close(subscription, returningTail: true)
        if Self.ownsStartupAttempt(session, receipt: receipt, ownership: ownership, runID: runID) {
            if recordsHandoff { hooks.providerInput.recordPendingHandoffSendOutcome(session, false) }
            if Self.ownsStartupAttempt(session, receipt: receipt, ownership: ownership, runID: runID) {
                let shouldRecover = preWriteDelivery?.preparePreWriteRecovery(
                    for: session, eligible: disposition == .current
                ) == true
                let revision = await finalize(
                    session: session, runID: runID, ownership: ownership,
                    attachmentReservationID: attachmentReservationID, terminalState: .cancelled,
                    errorText: nil, notifyTurnComplete: false,
                    attachmentDisposition: shouldRecover ? .keepFiles : .deleteFiles
                )
                preWriteDelivery?.finishAfterFinalize(
                    for: session, shouldRecover: shouldRecover,
                    providerDisplayName: session.selectedAgent.displayName, unwrittenRunID: runID,
                    attemptID: ownership.attemptID, writer: receipt, revision: revision
                )
            }
        }
        // Never re-resolve the controller or revoke its policy after an awaited terminal commit.
        if acquired { await lease.releaseGateForDeferredRouting() }
        return false
    }

    private func handleAcquireFailure(
        tabID _: UUID,
        session: AgentTabSession,
        lease: MCPBootstrapLease,
        runID: UUID,
        ownership: AgentRunOwnership,
        receipt: AgentSessionRuntimeStore.WriterReceipt,
        attachmentReservationID: UUID?
    ) async {
        let outcome = await lease.acquireFailureOutcome
        guard Self.ownsStartupAttempt(session, receipt: receipt, ownership: ownership, runID: runID) else { return }
        hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
        guard Self.ownsStartupAttempt(session, receipt: receipt, ownership: ownership, runID: runID) else { return }
        await hooks.commitAcquireFailure(
            session: session, outcome: outcome, runID: runID, ownership: ownership,
            attachmentReservationID: attachmentReservationID,
            source: "claudeNative.acquireFailure", supportsFollowUp: true,
            barrier: terminalCommitBarrier
        )
    }

    @discardableResult
    private func finalize(
        session: AgentTabSession,
        runID: UUID,
        ownership: AgentRunOwnership,
        attachmentReservationID: UUID?,
        terminalState: AgentSessionRunState,
        errorText: String?,
        notifyTurnComplete: Bool,
        shouldShutdownSession: Bool = false,
        attachmentDisposition: DomainAgentRunAttachmentTurnDisposition = .deleteFiles,
        sizeFailure: ClaudeTurnSizeFailure? = nil,
        overflowInput: ClaudeAgentModeCoordinator.OverflowInputEvidence? = nil,
        overflowTerminalInputID: UUID? = nil
    ) async -> AgentRunTerminalCommitRevision? {
        let hold = sizeFailure.flatMap { failure -> ClaudeContextAutoWakeHold? in
            guard failure.kind != .outputLimit else { return nil }
            let load = session.observationContextLoad
            let historyIsNearLimit: Bool = if let used = load?.usedTokens {
                ClaudeOverflowRecoveryPolicy.historyIsNearLimit(used: used, window: load?.windowTokens)
            } else if let overflowInput, overflowInput.inputID == overflowTerminalInputID {
                claudeCoordinator.overflowInputEvidenceIsCurrent(overflowInput, for: session)
            } else {
                false
            }
            let origin = failure.kind == .inputContextRejected
                && failure.conversationID != nil && failure.conversationID == session.providerSessionID
                && failure.conversationID != session.claudeOverflowRecoveryAttemptedConversation
                && historyIsNearLimit
                ? ownership.attemptID : nil
            if var existing = session.activeClaudeContextAutoWakeHold {
                guard let origin else { return existing }
                if existing.conversationID == failure.conversationID {
                    existing.recoveryOriginAttemptID = origin
                    return existing
                }
            }
            return .init(
                provider: session.selectedAgent, failure: failure,
                conversationID: failure.conversationID ?? session.providerSessionID,
                recoveryOriginAttemptID: origin
            )
        }
        let revision = await terminalCommitBarrier.commit(.init(
            binding: claudeCoordinator.bindingTerminalObservations(
                hooks.bindTerminalSession(session), session: session, owner: ownership, runID: runID
            ),
            ownership: ownership,
            expectedRunID: runID,
            terminalState: terminalState,
            source: "claudeNative.finalize",
            errorText: sizeFailure.map {
                $0.terminalMessage(
                    vouchedContextCount: session.vouchedContextCount?.tokens,
                    vouchedContextWindow: session.vouchedContextWindow?.tokens,
                    pausesAutoWake: hold != nil
                )
            } ?? errorText,
            failureReason: sizeFailure?.failureReason,
            attachmentReservationID: attachmentReservationID,
            attachmentDisposition: attachmentDisposition,
            finalizeNonCodexUsage: true,
            supportsFollowUp: true,
            notifyTurnComplete: notifyTurnComplete,
            terminalAnchor: session.terminalAnchor(for: ownership),
            prepareProviderState: { [claudeCoordinator] in
                if let hold { session.oversight.claudeContextAutoWakeHold = hold }
                session.pendingSupersedingTurnCompletions = 0
                session.claudeSupersedingProtectedTurnIDs.removeAll()
                session.claudeExpectedTurnIDs.removeAll()
                session.clearClaudeCooperativeSettlementHolds()
                guard shouldShutdownSession else { return nil }
                let oldController = claudeCoordinator.prepareClaudeCancelSync(session)
                return {
                    claudeCoordinator.beginClaudeResumeTransferIfNeeded(
                        for: session,
                        oldController: oldController
                    )
                    await claudeCoordinator.awaitPendingClaudeResumeTransferIfNeeded(for: session)
                }
            }
        ))
        if let revision, revision == session.lastTerminalCommitRevision, session.runID == runID,
           !shouldShutdownSession, !session.runState.isActive
        {
            claudeCoordinator.scheduleClaudeIdleShutdownIfNeeded(
                for: session,
                reason: "turn-\(terminalState.rawValue)"
            )
        }
        return revision
    }

    // MARK: - Error Filtering

    /// Returns `true` when the error message is a known non-actionable abort side
    /// effect (e.g. JSON parse errors from killed tool processes, MCP AbortErrors).
    /// These are suppressed in release builds to avoid alarming users.
    private static func isKnownNonActionableStreamError(_ message: String) -> Bool {
        ClaudeAbortArtifactFilter.shouldSuppressUserFacingError(message)
    }
}
