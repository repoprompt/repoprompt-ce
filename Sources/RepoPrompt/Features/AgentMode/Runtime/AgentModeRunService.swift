import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

extension AgentSessionRuntimeStore.Scope {
    /// Provider events enter through the canonical scope, never through a presenter callback.
    func adoptClaudeProviderTurn(session: AgentTabSession, listener: ClaudeControllerEventListener, turnID: UUID, fence: AgentRunStartStopFence) async -> AgentModeRunService.ClaudeProviderTurnAdoption {
        guard sessions[session.tabID] === session else { return .superseded }
        do {
            let command = try admit(session: session)
            guard let execution else { return .refused(command.writer) }
            return await execution.adoptClaudeProviderTurn(command: command, listener: listener, turnID: turnID, fence: fence)
        } catch let .command(writer, _) {
            return .refused(writer)
        } catch {
            return .superseded
        }
    }
}

@MainActor
final class AgentModeRunService {
    private let dependencies: Dependencies
    private let hooks: Hooks
    private let headlessRunner: HeadlessAgentModeRunner
    private let codexRunner: CodexIntegratedAgentModeRunner
    private let claudeRunner: ClaudeIntegratedAgentModeRunner
    private let acpRunner: ACPIntegratedAgentModeRunner
    private let terminalCommitBarrier: AgentRunTerminalCommitBarrier

    /// Capture before suspension. The barrier remains the producer owner; a host drain retains
    /// this receipt rather than looking up a later run's teardown by tab ID.
    func captureTerminalTeardown(for session: AgentTabSession) -> AgentRunTerminalCommitBarrier.TeardownReceipt? {
        terminalCommitBarrier.captureTerminalTeardown(tabID: session.tabID, lifecycle: session.runLifecycle)
    }

    /// Forward only; the barrier remains the owner of teardown/settlement evidence.
    func providerSwitchTerminalIsSettled(_ session: AgentTabSession) -> Bool {
        terminalCommitBarrier.isSettled(
            tabID: session.tabID, lifecycle: session.runLifecycle,
            hasAcceptedWork: session.agentTask != nil || session.mcpFollowUpRunPending
                || !session.pendingInstructions.isEmpty || !session.pendingClaudeSteeringInstructions.isEmpty
                || !session.pendingACPSteeringInstructions.isEmpty || !session.codexFallbackQueue.isEmpty
                || session.codexFallbackDispatchInFlight != nil || session.codexFallbackPumpTask != nil
                || session.scheduledACPFollowUp != nil
        )
    }

    private let perfRecorder: any AgentModePerfRecording

    #if DEBUG
        var testBeforeCancellationCommit: (@MainActor (AgentTabSession) async -> Void)?
        var testACPRunner: ACPIntegratedAgentModeRunner {
            acpRunner
        }

        var testAfterACPExistingControllerProbe: ((ACPIntegratedAgentModeRunner.ExistingControllerProbe) -> Void)? {
            get { acpRunner.testAfterExistingControllerProbe }
            set { acpRunner.testAfterExistingControllerProbe = newValue }
        }

        var testAtACPStartupBoundary: ((ACPIntegratedAgentModeRunner.StartupBoundary) -> Void)? {
            get { acpRunner.testAtStartupBoundary }
            set { acpRunner.testAtStartupBoundary = newValue }
        }

        func test_consumeClaudeTerminalEvents(
            _ events: AsyncStream<NativeAgentRuntimeEvent>, session: AgentTabSession,
            runID: UUID, owner: AgentRunOwnership
        ) async -> AgentRunTerminalCommitRevision? {
            await claudeRunner.testConsumeAndFinalizeQuietEvents(events, session: session, runID: runID, owner: owner)
        }

        func test_publishNaturalCompletion(_ session: AgentTabSession, supportsFollowUp: Bool = false) async {
            guard let ownership = session.activeRunOwnership else { return }
            _ = await terminalCommitBarrier.commit(.init(
                binding: hooks.bindTerminalSession(session),
                ownership: ownership,
                expectedRunID: session.runID,
                terminalState: .completed,
                source: "test.naturalCompletion",
                attachmentDisposition: .deleteFiles,
                finalizeNonCodexUsage: false,
                supportsFollowUp: supportsFollowUp,
                notifyTurnComplete: false,
                providerDrainGeneration: session.providerTerminalDrainGeneration,
                prepareProviderState: {
                    session.provider = nil
                    return nil
                }
            ))
        }
    #endif

    private static let enableSteeringDebugLogging = false

    private func steeringDebugLog(_ message: @autoclosure () -> String) {
        #if DEBUG
            guard Self.enableSteeringDebugLogging else { return }
            print(message())
        #endif
    }

    init(
        dependencies: Dependencies,
        hooks: Hooks,
        toolTrackingHooks: AgentToolTrackingHooks,
        antigravityHostIsDrained: @escaping (UUID) -> Bool = { _ in false },
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    ) {
        self.dependencies = dependencies
        self.perfRecorder = perfRecorder
        self.hooks = hooks
        let terminalCommitBarrier = AgentRunTerminalCommitBarrier(perfRecorder: perfRecorder)
        self.terminalCommitBarrier = terminalCommitBarrier
        dependencies.codexCoordinator.installTerminalCommitBarrier(
            terminalCommitBarrier,
            terminalSessionBinder: { hooks.bindTerminalSession($0) }
        )
        headlessRunner = HeadlessAgentModeRunner(
            hooks: hooks,
            terminalCommitBarrier: terminalCommitBarrier
        )
        codexRunner = CodexIntegratedAgentModeRunner(
            mcpServerEnabler: dependencies.mcpServerEnabler,
            codexCoordinator: dependencies.codexCoordinator,
            hooks: hooks
        )
        claudeRunner = ClaudeIntegratedAgentModeRunner(
            claudeCoordinator: dependencies.claudeCoordinator,
            hooks: hooks,
            terminalCommitBarrier: terminalCommitBarrier
        )
        acpRunner = ACPIntegratedAgentModeRunner(
            hooks: hooks,
            terminalCommitBarrier: terminalCommitBarrier,
            toolTrackingHooks: toolTrackingHooks,
            antigravityHostIsDrained: antigravityHostIsDrained,
            antigravityPermission: { profile in
                dependencies.providerRuntimePermissionResolver(.antigravity, profile)
            }
        )
    }

    func adoptClaudeProviderTurn(
        command: AgentSessionRuntimeStore.Command,
        listener: ClaudeControllerEventListener,
        turnID: UUID,
        fence: AgentRunStartStopFence
    ) async -> ClaudeProviderTurnAdoption {
        let writer = command.writer
        let session = writer.session
        func admissionRefusal() -> ClaudeProviderTurnAdoption? {
            guard command.rejection != nil else { return nil }
            return writer.isCurrent ? .refused(writer) : .superseded
        }
        guard writer.scope.execution === self else { return .refused(writer) }
        if let refusal = admissionRefusal() { return refusal }
        let activation = session.mcpControlActivationGeneration
        defer {
            if writer.isCurrentOrSlotReplaced,
               session.currentRestorationBindingToken == writer.identity.restoration,
               session.mcpControlActivationGeneration == activation, fence.permitsStart(of: session),
               listener.subscription == nil || session.activeRunOwnership != nil
            {
                session.mcpFollowUpRunPending = false
                writer.scope.mcp.handleObservedMCPStateChange(for: session)
            }
        }
        await listener.awaitTerminalPublication()
        if let refusal = admissionRefusal() { return refusal }
        if let previous = session.lastTerminalCommitRevision {
            await terminalCommitBarrier.awaitTerminalPublication(for: previous.ownership, lifecycle: session.runLifecycle)
            if let refusal = admissionRefusal() { return refusal }
        }
        if session.mcpControlContext != nil, session.lastTerminalCommitRevision != nil {
            guard case .accepted = session.runLifecycle.lastTerminalPublicationResult else { return .refused(writer) }
        }
        guard !Task.isCancelled, listener.isCurrent(), fence.permitsStart(of: session),
              listener.pendingProviderTurnID == turnID, listener.subscription == nil,
              listener.runtimeFailure == nil,
              !session.runLifecycle.terminalCommitInProgress,
              !session.runState.isActive, session.agentTask == nil,
              session.pendingInstructions.isEmpty, session.operationAdmissionFailureMessage == nil
        else { return listener.subscription != nil ? .accepted : .refused(writer) }
        let prepared = await writer.scope.mcp.prepareClaudeProviderEpoch(command: command, fence: fence)
        if let refusal = admissionRefusal() { return refusal }
        guard prepared, !Task.isCancelled, listener.isCurrent(), fence.permitsStart(of: session),
              listener.pendingProviderTurnID == turnID, listener.subscription == nil, listener.runtimeFailure == nil,
              !session.runState.isActive, session.agentTask == nil, session.pendingInstructions.isEmpty,
              session.operationAdmissionFailureMessage == nil
        else { return listener.subscription != nil ? .accepted : .refused(writer) }
        return claudeRunner.adoptProviderTurn(session: session, listener: listener, turnID: turnID) ? .accepted : .refused(writer)
    }

    func oracleToolSettlementCallbacks(
        session: AgentTabSession,
        invocationID: UUID,
        toolName: String,
        isOwnerCurrent: @escaping @MainActor @Sendable () -> Bool
    ) -> OracleToolSettlementCallbacks? {
        guard session.selectedAgent.acpProviderID != nil else { return nil }
        return acpRunner.oracleToolSettlementCallbacks(session: session, invocationID: invocationID, toolName: toolName, isOwnerCurrent: isOwnerCurrent)
    }

    /// Whether this session's run pipeline sends `command` as its exact native text.
    ///
    /// Claude Code always does. An ACP session does only while its live controller advertises the
    /// command in the admitted provider session (see `AgentProviderControlCommand.acpSession`). The
    /// Claude-compatible variants share the CLI but their backends are not verified to honor the
    /// native command, and headless runtimes have no undecorated path.
    static func dispatchesProviderControlCommand(
        _ command: AgentProviderControlCommand,
        for session: AgentTabSession
    ) -> Bool {
        if session.selectedAgent == .claudeCode {
            return true
        }
        return AgentProviderControlCommand.acpSession(
            session,
            advertises: command.kind,
            inProviderConversation: command.expectedProviderConversation
        )
    }

    /// Claude and Codex use correlated completion. ACP self-compaction is admitted only for
    /// runtimes whose advertised `compact` is a native command, and only after that support was
    /// recorded on the attempt.
    private static func allowsSelfCompactDispatch(_ session: AgentTabSession) -> Bool {
        if session.selectedAgent == .codexExec || session.selectedAgent == .claudeCode {
            return true
        }
        return AgentProviderControlCommand.acpRuntimeAdvertisesNativeCommands(session.selectedAgent)
            && session.selfCompactState.active?.admittedSupport == .acpAdvertisedCommand
    }

    func prepareRun(
        tabID: UUID,
        session: AgentTabSession,
        origin: AgentSessionRuntimeStore.Command,
        providerLaunchInput: AgentProviderLaunchInput? = nil,
        workspace: AgentRunWorkspaceInput,
        initialUserMessage: String,
        initialMessageForRun: String,
        attachments: [AgentFileAttachment],
        codexFallbackContext: AgentTabSession.CodexFallbackSubmissionContext? = nil,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        providerControlCommand: AgentProviderControlCommand? = nil,
        selfCompactDispatchID: AgentSelfCompactionDispatchID? = nil,
        startOutcome: AgentRunStartOutcomeRecorder? = nil,
        stopFence: AgentRunStartStopFence? = nil,
        localComposerCandidate: UUID? = nil,
        initialUserItemID: UUID? = nil,
        preparedClaudeEvents: ClaudeAttemptEventReservation? = nil
    ) async -> StartPreparation {
        var claudeEventsTransferred = false
        defer {
            if !claudeEventsTransferred, let preparedClaudeEvents {
                preparedClaudeEvents.listener.close(
                    preparedClaudeEvents.subscription,
                    returningTail: origin.writer.session === session && origin.writer.ownsPersistentClaim
                )
                preparedClaudeEvents.listener.terminalPublished(for: preparedClaudeEvents.subscription)
            }
        }
        var candidateTransferred = false
        defer {
            if !candidateTransferred, origin.writer.session === session, origin.writer.ownsPersistentClaim {
                session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained)
            }
        }
        // A queued turn can arrive before terminal teardown has even called the lease.
        // Join only this controller's published attempt, then repeat normal admission below.
        if session.selectedAgent == .antigravity, let controller = session.acpController,
           let previous = session.lastTerminalCommitRevision
        {
            await terminalCommitBarrier.awaitTerminalTeardown(for: previous.ownership, lifecycle: session.runLifecycle)
            guard !Task.isCancelled, session.selectedAgent == .antigravity, session.acpController === controller,
                  session.lastTerminalCommitRevision?.ownership == previous.ownership
            else {
                startOutcome?.recordStartFailure(message: nil)
                return .completed(nil)
            }
        }
        guard case .restored = origin.requirement, origin.writer.session === session, origin.isCurrent,
              startOutcome?.allowsStartup() != false, providerLaunchInput?.isCurrent(for: session) != false
        else {
            startOutcome?.recordStartFailure(message: nil)
            return .completed(nil)
        }
        guard stopFence?.permitsStart(of: session) ?? true else {
            startOutcome?.recordStartFailure(message: "This scheduled run was cancelled by Stop.")
            return .completed(nil)
        }
        assert(session.tabID == tabID, "AgentModeRunService.prepareRun requires the originating tab ID to match the AgentTabSession tab ID")
        if let message = session.operationAdmissionFailureMessage {
            startOutcome?.recordStartFailure(message: message)
            return .completed(session.selectedAgent == .codexExec ? .preDispatchRejected(message: message) : nil)
        }
        let selectedAgent = session.selectedAgent
        guard providerControlCommand?.claudeWakeCompaction?.isCurrent(for: session) != false else {
            startOutcome?.recordStartFailure(message: nil)
            return .completed(nil)
        }
        if let selfCompactDispatchID {
            guard session.selfCompactState.active?.id == selfCompactDispatchID.requestID,
                  selfCompactDispatchID.stage == .note
                  ? session.selfCompactNoteDispatchIsCurrent(selfCompactDispatchID)
                  : session.selfCompactDispatchIsCurrent?() != false,
                  Self.allowsSelfCompactDispatch(session),
                  (selfCompactDispatchID.stage == .compact) == (providerControlCommand != nil)
            else {
                startOutcome?.recordStartFailure(message: nil)
                return .completed(nil)
            }
        }
        // A control command is only ever routed to a runtime that dispatches it natively and
        // undecorated. Any other runtime would send it as ordinary prose, so it never starts at all.
        if let providerControlCommand,
           !Self.dispatchesProviderControlCommand(providerControlCommand, for: session)
        {
            let message = "\(selectedAgent.displayName) does not support this provider command."
            startOutcome?.recordStartFailure(message: message)
            return .completed(nil)
        }
        let workspacePath: String?
        do {
            workspacePath = try workspace.resolve(bindings: session.worktreeBindings)
        } catch {
            let message = AgentRunExecutionContracts.providerStartupFailureMessage(for: error)
            await failBeforeProviderStartup(session: session, message: message)
            // The non-Codex return is `nil`, which is indistinguishable from success. The recorder is
            // the only channel that tells a caller this run never reached a provider.
            startOutcome?.recordStartFailure(message: message)
            return .completed(selectedAgent == .codexExec ? .failed(message: message) : nil)
        }

        // Every path that reaches a provider from here is a new turn, and a new turn is exactly what
        // cancels a background ACP compaction. Held deliveries never get here, so this is the
        // session's own user (or its own queued work) choosing to proceed: the hold protects nothing
        // any more.
        session.endACPBackgroundCompactionSettle()

        if selectedAgent == .codexExec {
            let outcome = await codexRunner.startRun(
                tabID: tabID,
                session: session,
                origin: origin,
                providerLaunchInput: providerLaunchInput,
                initialMessageForRun: initialMessageForRun,
                attachments: attachments,
                fallbackContext: codexFallbackContext,
                autoEffortSelection: autoEffortSelection,
                selfCompactDispatchID: selfCompactDispatchID,
                stopFence: stopFence,
                startOutcome: startOutcome
            )
            startOutcome?.record(codexOutcome: outcome)
            return .completed(outcome)
        }

        let runtimePermission = dependencies.providerRuntimePermissionResolver(selectedAgent, session.permissionProfile)
        let acpRunRequest = session.acpRunInput.makeRequest(
            workspacePath: workspacePath,
            attachments: attachments,
            runtimePermission: runtimePermission
        )

        let windowID = dependencies.windowID
        let mcpServerEnabler = dependencies.mcpServerEnabler
        let connectionPolicyInstaller = dependencies.connectionPolicyInstaller
        let expectedPIDPolicyArmer = dependencies.expectedPIDPolicyArmer
        let taskLabelKind = session.mcpControlContext?.taskLabelKind
        let allowsAgentExternalControlTools = session.mcpControlContext != nil && session.parentSessionID == nil
        let claudeProcess = session.claudeController as? ClaudeCompatibleNativeSessionAdapter
        let acpProcess = session.acpController
        let routingOwner = dependencies.routingOwner
        let originatingContextSource = dependencies.originatingContextSource?()
        let makeLease: (_ runID: UUID) -> MCPBootstrapLease = { runID in
            self.dependencies.bindPendingOracleReviewContext(tabID, runID)
            let leaseSpec = MCPBootstrapLeaseSpec.agentMode(
                tabID: tabID,
                runID: runID,
                gateID: UUID(),
                windowID: windowID,
                agent: selectedAgent,
                taskLabelKind: taskLabelKind,
                allowsAgentExternalControlTools: allowsAgentExternalControlTools
            )
            return MCPBootstrapLease(
                spec: leaseSpec,
                perfRecorder: self.perfRecorder,
                mcpServerEnabler: mcpServerEnabler,
                policyInstaller: MCPBootstrapLease.agentModePolicyInstaller(connectionPolicyInstaller),
                expectedPIDPolicyArmer: expectedPIDPolicyArmer,
                routingOwner: routingOwner,
                originatingContextSource: originatingContextSource,
                processRegistrationProvider: {
                    if selectedAgent.usesClaudeNativeRuntime { return await claudeProcess?.routingProcessRegistration() }
                    if selectedAgent.acpProviderID != nil { return await acpProcess?.routingProcessRegistration(includeCompletedTurn: selectedAgent == .antigravity) }
                    return nil
                }
            )
        }
        if selectedAgent.usesClaudeNativeRuntime {
            candidateTransferred = true
            claudeEventsTransferred = true
            await claudeRunner.startRun(
                tabID: tabID,
                session: session,
                origin: origin,
                providerLaunchInput: providerLaunchInput,
                initialUserMessage: initialUserMessage,
                initialMessageForRun: initialMessageForRun,
                attachments: attachments,
                makeLease: makeLease,
                autoEffortSelection: autoEffortSelection,
                providerControlCommand: providerControlCommand,
                selfCompactDispatchID: selfCompactDispatchID,
                stopFence: stopFence,
                localComposerCandidate: localComposerCandidate,
                initialUserItemID: initialUserItemID,
                preparedEvents: preparedClaudeEvents,
                startOutcome: startOutcome
            )
            return .completed(nil)
        }
        if let acpRunRequest {
            candidateTransferred = true
            let resources = await acpRunner.prepareRun(
                tabID: tabID,
                session: session,
                origin: origin,
                providerLaunchInput: providerLaunchInput,
                workspace: workspace,
                initialUserMessage: initialUserMessage,
                initialMessageForRun: initialMessageForRun,
                attachments: attachments,
                runRequest: acpRunRequest,
                startOutcome: startOutcome,
                providerControlCommand: providerControlCommand,
                makeLease: makeLease,
                stopFence: stopFence,
                localComposerCandidate: localComposerCandidate,
                initialUserItemID: initialUserItemID
            )
            if let resources {
                return .resources(resources)
            }
            guard origin.writer.ownsPersistentClaim else {
                startOutcome?.recordStartFailure(message: nil)
                return .completed(nil)
            }
            recordNonCodexStartOutcome(startOutcome, session: session)
            return .completed(nil)
        }
        // A generic headless stream can defer its actual prompt beyond this authority.
        // Keep external submissions on the integrated runners with late input checks.
        guard providerLaunchInput?.dispatchFence == nil else {
            startOutcome?.recordStartFailure(message: nil)
            return .completed(nil)
        }
        candidateTransferred = true
        let resources = await headlessRunner.prepareRun(
            tabID: tabID,
            session: session,
            providerLaunchInput: providerLaunchInput,
            initialUserMessage: initialUserMessage,
            initialMessageForRun: initialMessageForRun,
            attachments: attachments,
            makeLease: makeLease,
            startOutcome: startOutcome,
            stopFence: stopFence,
            localComposerCandidate: localComposerCandidate
        )
        if let resources {
            return .resources(resources)
        }
        recordNonCodexStartOutcome(startOutcome, session: session)
        return .completed(nil)
    }

    /// Classifies a non-Codex runner return as accepted or rejected-before-startup.
    ///
    /// Every non-Codex runner performs the same synchronous prologue — begin an attempt, set
    /// `runState = .running`, then hand the provider work to `session.agentTask`. Any path that
    /// refuses explicitly keeps its recorded outcome, even if a successor run remains active.
    /// For legacy paths without a receipt, checking state rather than `agentTask` avoids
    /// mistaking a previous attempt's retained task for this one's acceptance.
    private func recordNonCodexStartOutcome(
        _ startOutcome: AgentRunStartOutcomeRecorder?,
        session: AgentTabSession
    ) {
        // A stale startup may leave a successor's run active. An explicit refusal must not
        // be overwritten by inferring acceptance from that shared run state.
        guard let startOutcome, !startOutcome.hasRecordedOutcome else { return }
        if session.runState.isActive {
            startOutcome.recordAccepted()
        } else {
            startOutcome.recordStartFailure(message: nil)
        }
    }

    /// Attempts to submit a prompt into an already-active ACP session.
    @discardableResult
    func submitActiveACPPromptIfSupported(
        session: AgentTabSession,
        messageForRun: String,
        attachments: [AgentFileAttachment],
        targetRunID: UUID?,
        targetRunAttemptID: UUID?,
        targetController: ACPAgentSessionController,
        writeReceipt: ACPAgentSessionController.PromptWriteReceipt? = nil,
        inputResourcesAreCurrent: @escaping @MainActor () -> Bool = { true },
        validateInputResources: (@MainActor () async -> Bool)? = nil,
        onBudgetRefusal: @MainActor () -> Void = {}
    ) async -> Bool {
        guard inputResourcesAreCurrent() else { return false }
        guard session.operationAdmissionFailureMessage == nil else { return false }
        let selectedAgent = session.selectedAgent
        let runtimePermission = dependencies.providerRuntimePermissionResolver(selectedAgent, session.permissionProfile)
        guard selectedAgent.acpProviderID != nil,
              session.runState == .running,
              attachments.isEmpty,
              session.runID == targetRunID,
              session.activeRunAttemptID == targetRunAttemptID,
              session.acpController === targetController
        else {
            steeringDebugLog("[AgentRunSteeringWake] ACP active submit guard rejected agent=\(selectedAgent.rawValue) state=\(session.runState.rawValue) attachments=\(attachments.count) runID=\(String(describing: session.runID)) targetRunID=\(String(describing: targetRunID)) attempt=\(String(describing: session.activeRunAttemptID)) targetAttempt=\(String(describing: targetRunAttemptID)) hasController=\(session.acpController != nil) controllerMatches=\(session.acpController === targetController)")
            return false
        }
        guard let admission = session.acpWorkspaceAdmission, admission.isCurrent(for: session) else {
            steeringDebugLog("[AgentRunSteeringWake] ACP workspace admission refused tab=\(session.tabID) missing=\(session.acpWorkspaceAdmission == nil) transitioning=\(session.bindingTransitionInProgress) bindingMatches=\(session.acpWorkspaceAdmission?.binding == session.currentRestorationBindingToken) ownerMatches=\(session.acpWorkspaceAdmission?.ownership == session.activeRunOwnership)")
            return false
        }
        let workspacePath: String?
        do {
            workspacePath = try admission.input.resolve(bindings: session.worktreeBindings)
        } catch {
            let message = AgentRunExecutionContracts.providerStartupFailureMessage(for: error)
            await failBeforeProviderStartup(session: session, message: message)
            return false
        }
        guard let runRequest = session.acpRunInput.makeRequest(
            workspacePath: workspacePath,
            attachments: attachments,
            runtimePermission: runtimePermission
        ) else {
            return false
        }
        let sent = await acpRunner.submitActivePrompt(
            session: session,
            messageForRun: messageForRun,
            attachments: attachments,
            runRequest: runRequest,
            targetRunID: targetRunID,
            targetRunAttemptID: targetRunAttemptID,
            targetController: targetController,
            writeReceipt: writeReceipt,
            inputResourcesAreCurrent: inputResourcesAreCurrent, validateInputResources: validateInputResources,
            onBudgetRefusal: onBudgetRefusal
        )
        steeringDebugLog("[AgentRunSteeringWake] ACP active submit runner returned sent=\(sent) agent=\(selectedAgent.rawValue) model=\(runRequest.modelString ?? "default") runID=\(String(describing: targetRunID)) attempt=\(String(describing: targetRunAttemptID))")
        return sent
    }

    @discardableResult
    func submitQueuedACPSteeringIfSupported(session: AgentTabSession) async -> Bool {
        guard session.selectedAgent.acpProviderID != nil,
              session.runState == .running
        else {
            return false
        }

        // If a flush task is already draining the queue, just return — it will
        // pick up the newly appended instruction on its next loop iteration.
        guard session.acpSteeringFlushTask == nil else {
            steeringDebugLog("[AgentRunSteeringWake] ACP flush already active tab=\(session.tabID) queue=\(session.pendingACPSteeringInstructions.count)")
            return true
        }
        guard !session.pendingACPSteeringInstructions.isEmpty else { return false }

        guard let runID = session.runID,
              let runAttemptID = session.activeRunAttemptID,
              let controller = session.acpController else { return false }

        let tabID = session.tabID
        let flushStopFence = AgentRunStartStopFence(session: session)
        let flushID = UUID()
        session.acpSteeringFlushID = flushID
        steeringDebugLog("[AgentRunSteeringWake] ACP flush start tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingACPSteeringInstructions.count)")
        session.acpSteeringFlushTask = Task { [weak self, weak session, controller] in
            guard let self, let session else { return }
            defer {
                if session.acpSteeringFlushID == flushID {
                    session.acpSteeringFlushTask = nil
                    session.acpSteeringFlushID = nil
                }
                if session.acpSteeringFlushTask == nil,
                   session.runState == .running,
                   session.selectedAgent.acpProviderID != nil,
                   !session.pendingACPSteeringInstructions.isEmpty
                {
                    Task { @MainActor [weak self, weak session] in
                        guard let self, let session else { return }
                        _ = await self.submitQueuedACPSteeringIfSupported(session: session)
                    }
                }
            }

            while true {
                guard !Task.isCancelled, session.acpSteeringFlushID == flushID else { return }
                guard isCurrentACPSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID, controller: controller) else {
                    requeueQueuedACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID },
                        reason: "stale ACP steering attempt before MCP idle wait",
                        stopFence: flushStopFence
                    )
                    return
                }
                guard !session.pendingACPSteeringInstructions.isEmpty else { return }

                if let first = session.pendingACPSteeringInstructions.first,
                   first.targetRunID != runID || first.targetRunAttemptID != runAttemptID
                {
                    requeueLeadingACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        while: { $0.targetRunID != runID || $0.targetRunAttemptID != runAttemptID },
                        reason: "queued ACP steering target no longer matches active run",
                        stopFence: flushStopFence
                    )
                    continue
                }

                // Cancel-first steering needs to consume the interrupted turn's terminal.
                // Antigravity's controller owns supersession once the new prompt is sent;
                // until then the original prompt may finish naturally.
                let masksTerminal = !controller.steersWithoutCancellingPrompt
                let supersedingBaseline = session.pendingSupersedingTurnCompletions
                if masksTerminal {
                    session.pendingSupersedingTurnCompletions += 1
                }
                let releaseSupersedingProtectionIfUnused = {
                    guard masksTerminal, session.runID == runID,
                          session.activeRunAttemptID == runAttemptID
                    else { return }
                    if session.pendingSupersedingTurnCompletions > supersedingBaseline {
                        session.pendingSupersedingTurnCompletions -= 1
                    }
                }

                // Wait for all active MCP tool executions to finish before interrupting.
                steeringDebugLog("[AgentRunSteeringWake] ACP flush waiting MCP idle tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingACPSteeringInstructions.count)")
                do {
                    try await session.awaitObserverWaitRelease(runID: runID, runAttemptID: runAttemptID)
                    try await dependencies.awaitNoActiveMCPTools(runID)
                    steeringDebugLog("[AgentRunSteeringWake] ACP flush MCP idle returned tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingACPSteeringInstructions.count)")
                } catch {
                    releaseSupersedingProtectionIfUnused()
                    steeringDebugLog("[AgentRunSteeringWake] ACP flush MCP idle cancelled tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) error=\(error)")
                    guard !Task.isCancelled, session.acpSteeringFlushID == flushID,
                          session.acpController === controller else { return }
                    requeueQueuedACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID },
                        reason: "ACP steering MCP idle wait was cancelled",
                        stopFence: flushStopFence
                    )
                    return
                }

                guard !Task.isCancelled, session.acpSteeringFlushID == flushID,
                      session.acpController === controller
                else {
                    releaseSupersedingProtectionIfUnused()
                    return
                }
                guard isCurrentACPSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID, controller: controller),
                      !session.pendingACPSteeringInstructions.isEmpty
                else {
                    releaseSupersedingProtectionIfUnused()
                    requeueQueuedACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID },
                        reason: "stale ACP steering attempt after MCP idle wait",
                        stopFence: flushStopFence
                    )
                    return
                }

                let queuedBatch = Array(session.pendingACPSteeringInstructions.prefix(while: {
                    $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID
                        && $0.skipsSlashExpansion == session.pendingACPSteeringInstructions.first?.skipsSlashExpansion
                }))
                guard !queuedBatch.isEmpty else { continue }
                session.pendingACPSteeringInstructions.removeFirst(queuedBatch.count)
                let steeringBatch = currentACPSteeringInstructions(queuedBatch, session: session)
                guard !steeringBatch.isEmpty else {
                    session.pendingNonCodexUserInputTokenQueue.removeFirst(min(queuedBatch.count, session.pendingNonCodexUserInputTokenQueue.count))
                    releaseSupersedingProtectionIfUnused()
                    continue
                }

                let providerTextForSend = coalescedACPProviderText(for: steeringBatch, cancelFirst: masksTerminal)
                var dequeuedUserInputTokens: [Int] = []
                let retainedIDs = Set(steeringBatch.map(\.id))
                for instruction in queuedBatch {
                    guard !session.pendingNonCodexUserInputTokenQueue.isEmpty else { break }
                    let tokens = session.pendingNonCodexUserInputTokenQueue.removeFirst()
                    if retainedIDs.contains(instruction.id) { dequeuedUserInputTokens.append(tokens) }
                }
                let steeringUserInputTokens = dequeuedUserInputTokens.count == steeringBatch.count
                    ? dequeuedUserInputTokens.reduce(0, +)
                    : hooks.usage.estimateRuntimeTokens(providerTextForSend)
                hooks.usage.addUserInputTokensToActiveNonCodexTurn(steeringUserInputTokens, session)

                var preparationRefused = false
                let augmentedSteeringText = await hooks.providerInput.augmentUserMessageForProviderSend(
                    providerTextForSend,
                    steeringBatch.flatMap(\.attachments),
                    steeringBatch.flatMap { $0.providerTaggedFileAttachments ?? $0.taggedFileAttachments },
                    session, steeringBatch.contains(where: \.skipsSlashExpansion),
                    {
                        if Task.isCancelled || session.acpSteeringFlushID != flushID
                            || session.acpController !== controller
                        {
                            preparationRefused = true
                        }
                        return !preparationRefused
                    }
                )
                // Augmentation suspended. A retired flush owns this dequeued batch, which teardown
                // cannot see in the queue; withdraw it rather than requeueing into a dead controller.
                guard augmentedSteeringText.dispatchIsCurrent(), !preparationRefused, !Task.isCancelled, session.acpSteeringFlushID == flushID,
                      session.acpController === controller
                else {
                    releaseSupersedingProtectionIfUnused()
                    withdrawManagedACPSteering(steeringBatch, session: session, stopFence: flushStopFence)
                    restoreLocalACPSteeringDrafts(steeringBatch, tabID: tabID, session: session, stopFence: flushStopFence)
                    return
                }
                // Re-prove every attributed endpoint before the provider call; if one went stale,
                // never send the already-coalesced batch containing it.
                guard flushStopFence.permitsStart(of: session),
                      hooks.queuedWorkRecovery.isCurrentSessionBinding(session, flushStopFence)
                else {
                    releaseSupersedingProtectionIfUnused()
                    withdrawManagedACPSteering(steeringBatch, session: session, stopFence: flushStopFence)
                    restoreLocalACPSteeringDrafts(steeringBatch, tabID: tabID, session: session, stopFence: flushStopFence)
                    return
                }
                let stillCurrent = currentACPSteeringInstructions(steeringBatch, session: session)
                if stillCurrent.count != steeringBatch.count {
                    releaseSupersedingProtectionIfUnused()
                    if steeringBatch.contains(where: { $0.runtimeInputAdmission?.isCurrent() == false }) {
                        let ids = Set(stillCurrent.map(\.id))
                        let retainedTokens = dequeuedUserInputTokens.enumerated().compactMap { index, tokens in
                            ids.contains(steeringBatch[index].id) ? tokens : nil
                        }
                        session.pendingACPSteeringInstructions.insert(contentsOf: stillCurrent, at: 0)
                        session.pendingNonCodexUserInputTokenQueue.insert(contentsOf: retainedTokens, at: 0)
                        continue // Recompose healthy siblings; never turn them into follow-ups for one stale managed row.
                    }
                    if !dequeuedUserInputTokens.isEmpty {
                        session.pendingNonCodexUserInputTokenQueue.insert(contentsOf: dequeuedUserInputTokens, at: 0)
                    }
                    requeueACPSteeringAsFollowUp(
                        stillCurrent, tabID: tabID, session: session,
                        reason: "ACP steering endpoint changed during preparation",
                        stopFence: flushStopFence
                    )
                    return
                }
                let managedSinks = steeringBatch.compactMap { $0.managed?.sink }
                let writeReceipt = ACPAgentSessionController.PromptWriteReceipt {
                    Task { @MainActor in
                        for sink in managedSinks {
                            sink.resolve(.delivered(.providerPromptWritten))
                        }
                    }
                }
                var exceededBudget = false
                let sent = await submitActiveACPPromptIfSupported(
                    session: session,
                    messageForRun: augmentedSteeringText.text,
                    attachments: steeringBatch.flatMap(\.attachments),
                    targetRunID: runID,
                    targetRunAttemptID: runAttemptID,
                    targetController: controller,
                    writeReceipt: writeReceipt,
                    inputResourcesAreCurrent: {
                        augmentedSteeringText.dispatchIsCurrent()
                            && steeringBatch.allSatisfy { $0.runtimeInputAdmission?.isCurrent() != false }
                    }, validateInputResources: augmentedSteeringText.validateResources,
                    onBudgetRefusal: { exceededBudget = true }
                )
                if !Task.isCancelled, session.acpSteeringFlushID == flushID,
                   session.acpController === controller,
                   hooks.queuedWorkRecovery.isCurrentSessionBinding(session, flushStopFence)
                {
                    if sent || writeReceipt.wasWritten {
                        hooks.providerInput.recordTaggedFileFailures(augmentedSteeringText.failures, session)
                    }
                    // An uncertain handoff write must not rearm that text for the next prompt.
                    hooks.providerInput.recordPendingHandoffSendOutcome(session, sent || writeReceipt.mayHaveBeenWritten)
                }
                if !sent, writeReceipt.mayHaveBeenWritten {
                    // A lost response or uncertain pipe write cannot prove that the provider
                    // missed the prompt. Do not replay it or release its managed idempotency key.
                    releaseSupersedingProtectionIfUnused()
                    for sink in managedSinks {
                        if writeReceipt.wasWritten {
                            sink.resolve(.delivered(.providerPromptWritten))
                        } else {
                            sink.resolve(.unconfirmed(message: AgentSessionLinkSendFailure.steerUnconfirmed.message))
                        }
                    }
                    return
                }
                if sent {
                    for sink in managedSinks {
                        sink.resolve(.delivered(.providerPromptWritten))
                    }
                    await hooks.continuation.signalMCPInstructionDelivered(session)
                }
                if !sent {
                    releaseSupersedingProtectionIfUnused()
                    // Requeuing this same over-budget prompt would fail again. Let the
                    // user shorten the draft and keep the passive notice for another send.
                    guard !exceededBudget, !Task.isCancelled, session.acpSteeringFlushID == flushID,
                          session.acpController === controller,
                          flushStopFence.permitsStart(of: session),
                          hooks.queuedWorkRecovery.isCurrentSessionBinding(session, flushStopFence)
                    else {
                        withdrawManagedACPSteering(steeringBatch, session: session, stopFence: flushStopFence)
                        restoreLocalACPSteeringDrafts(steeringBatch, tabID: tabID, session: session, stopFence: flushStopFence)
                        return
                    }
                    if steeringBatch.contains(where: { $0.runtimeInputAdmission?.isCurrent() == false }) {
                        let retained = currentACPSteeringInstructions(steeringBatch, session: session)
                        let ids = Set(retained.map(\.id))
                        let retainedTokens = dequeuedUserInputTokens.enumerated().compactMap { index, tokens in
                            ids.contains(steeringBatch[index].id) ? tokens : nil
                        }
                        session.pendingACPSteeringInstructions.insert(contentsOf: retained, at: 0)
                        session.pendingNonCodexUserInputTokenQueue.insert(contentsOf: retainedTokens, at: 0)
                        continue
                    }
                    session.pendingACPSteeringInstructions.insert(contentsOf: steeringBatch, at: 0)
                    if !dequeuedUserInputTokens.isEmpty {
                        session.pendingNonCodexUserInputTokenQueue.insert(contentsOf: dequeuedUserInputTokens, at: 0)
                    }
                    requeueQueuedACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID },
                        reason: "ACP interrupt+prompt send returned false",
                        stopFence: flushStopFence
                    )
                    return
                }
            }
        }

        return true
    }

    private func failBeforeProviderStartup(session: AgentTabSession, message: String) async {
        let ownership = session.activeRunOwnership ?? session.beginRunAttempt(source: "runService.startupFailure", beginsProviderRun: false)
        hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
        await terminalCommitBarrier.commit(.init(
            binding: hooks.bindTerminalSession(session),
            ownership: ownership,
            expectedRunID: session.runID,
            terminalState: .failed,
            source: "runService.startupFailure",
            errorText: message,
            attachmentDisposition: .deleteFiles,
            finalizeNonCodexUsage: session.selectedAgent != .codexExec,
            supportsFollowUp: false,
            notifyTurnComplete: false,
            prepareProviderState: {
                session.provider = nil
                return nil
            }
        ))
    }

    private func isCurrentACPSteeringAttempt(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        controller: ACPAgentSessionController
    ) -> Bool {
        session.runState == .running
            && session.selectedAgent.acpProviderID != nil
            && session.runID == runID
            && session.activeRunAttemptID == runAttemptID
            && session.acpController === controller
    }

    private func requeueQueuedACPSteeringAsFollowUp(
        tabID: UUID,
        session: AgentTabSession,
        matching shouldRequeue: (AgentTabSession.ACPSteeringInstruction) -> Bool,
        reason: String,
        stopFence: AgentRunStartStopFence
    ) {
        guard stopFence.permitsStart(of: session) else { return }
        let instructions = session.pendingACPSteeringInstructions.filter(shouldRequeue)
        guard !instructions.isEmpty else { return }
        session.pendingACPSteeringInstructions.removeAll(where: shouldRequeue)
        requeueACPSteeringAsFollowUp(instructions, tabID: tabID, session: session, reason: reason, stopFence: stopFence)
    }

    private func requeueLeadingACPSteeringAsFollowUp(
        tabID: UUID,
        session: AgentTabSession,
        while shouldRequeue: (AgentTabSession.ACPSteeringInstruction) -> Bool,
        reason: String,
        stopFence: AgentRunStartStopFence
    ) {
        guard stopFence.permitsStart(of: session) else { return }
        let instructions = Array(session.pendingACPSteeringInstructions.prefix(while: shouldRequeue))
        guard !instructions.isEmpty else { return }
        session.pendingACPSteeringInstructions.removeFirst(instructions.count)
        requeueACPSteeringAsFollowUp(instructions, tabID: tabID, session: session, reason: reason, stopFence: stopFence)
    }

    private func coalescedACPProviderText(
        for instructions: [AgentTabSession.ACPSteeringInstruction],
        cancelFirst: Bool
    ) -> String {
        let steeringTexts = instructions
            .map(\.providerText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !steeringTexts.isEmpty else { return "" }
        guard cancelFirst else { return steeringTexts.joined(separator: "\n\n") }

        var seenInterruptedTexts = Set<String>()
        let steeringTextSet = Set(steeringTexts)
        let interruptedTexts = instructions.compactMap { instruction -> String? in
            guard let text = instruction.interruptedPromptProviderText,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !steeringTextSet.contains(text),
                  seenInterruptedTexts.insert(text).inserted
            else {
                return nil
            }
            return text
        }

        guard !interruptedTexts.isEmpty || steeringTexts.count > 1 else {
            return steeringTexts[0]
        }

        let interruptedSection = interruptedTexts.isEmpty ? "" : """
        <interrupted_user_messages>
        \(interruptedTexts.enumerated().map { index, text in
            "<message index=\"\(index + 1)\">\n\(text)\n</message>"
        }.joined(separator: "\n"))
        </interrupted_user_messages>

        """
        let steeringSection = """
        <steering_messages>
        \(steeringTexts.enumerated().map { index, text in
            "<message index=\"\(index + 1)\">\n\(text)\n</message>"
        }.joined(separator: "\n"))
        </steering_messages>
        """

        return """
        \(interruptedSection)\(steeringSection)

        The active ACP prompt was cancelled so this steering could be delivered. Treat the interrupted user messages, if any, followed by the steering messages above as the latest user messages in chronological order.
        """
    }

    private func managedACPSteeringIsCurrent(
        _ managed: AgentTabSession.ACPSteeringManagedContext,
        session: AgentTabSession
    ) -> Bool {
        let candidate = managed.endpoint
        return session.tabID == candidate.tabID
            && session.activeAgentSessionID == candidate.sessionID
            && session.persistentSessionBindingIdentity?.generation == candidate.persistentBindingGeneration
            && session.bindingTransitionGeneration == candidate.bindingTransitionGeneration
            && !session.bindingTransitionInProgress
            && session.items.contains {
                $0.id == managed.attributedItemID && $0.crossSessionAttribution == managed.attribution
            }
    }

    private func withdrawManagedACPSteering(
        _ instructions: [AgentTabSession.ACPSteeringInstruction],
        session: AgentTabSession,
        stopFence: AgentRunStartStopFence? = nil
    ) {
        let mayMutateOriginalBinding = stopFence.map {
            hooks.queuedWorkRecovery.isCurrentSessionBinding(session, $0)
        } ?? true
        var removedRow = false
        for instruction in instructions {
            guard let managed = instruction.managed else { continue }
            if mayMutateOriginalBinding, instruction.runtimeInputAdmission?.ownsCleanup() != false,
               let index = session.items.firstIndex(where: { $0.id == managed.attributedItemID })
            {
                _ = session.removeItem(at: index)
                removedRow = true
            }
            if instruction.runtimeInputAdmission?.ownsCleanup() == false {
                managed.sink.resolve(.unconfirmed(message: "The originating ACP writer changed before input settlement."))
            } else {
                managed.sink.resolve(.notAccepted(message: "The ACP steer was withdrawn before the provider accepted it."))
            }
        }
        if removedRow {
            session.isDirty = true
            hooks.bindingObservation.updateBindings(session)
            hooks.persistence.scheduleSave(session)
        }
    }

    private func currentACPSteeringInstructions(
        _ instructions: [AgentTabSession.ACPSteeringInstruction],
        session: AgentTabSession
    ) -> [AgentTabSession.ACPSteeringInstruction] {
        let invalidLocal = instructions.filter { $0.managed == nil && $0.runtimeInputAdmission?.isCurrent() == false }
        if !invalidLocal.isEmpty {
            restoreLocalACPSteeringDrafts(invalidLocal, tabID: session.tabID, session: session)
        }
        return instructions.filter { instruction in
            guard let managed = instruction.managed else { return instruction.runtimeInputAdmission?.isCurrent() != false }
            guard managedACPSteeringIsCurrent(managed, session: session), instruction.runtimeInputAdmission?.isCurrent() != false else {
                withdrawManagedACPSteering([instruction], session: session)
                return false
            }
            return true
        }
    }

    #if DEBUG
        func test_resumeStaleACPFlush(
            session: AgentTabSession,
            runID: UUID,
            runAttemptID: UUID,
            stopFence: AgentRunStartStopFence
        ) {
            requeueQueuedACPSteeringAsFollowUp(
                tabID: session.tabID, session: session,
                matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID },
                reason: "test stale ACP flush", stopFence: stopFence
            )
        }

        func test_requeueDequeuedACPSteeringAfterStop(
            _ instructions: [AgentTabSession.ACPSteeringInstruction],
            session: AgentTabSession,
            stopFence: AgentRunStartStopFence
        ) {
            requeueACPSteeringAsFollowUp(
                instructions, tabID: session.tabID, session: session,
                reason: "test stopped ACP flush", stopFence: stopFence
            )
        }
    #endif

    func withdrawQueuedManagedACPSteering(id: UUID, session: AgentTabSession, stopFence: AgentRunStartStopFence) {
        guard let index = session.pendingACPSteeringInstructions.firstIndex(where: { $0.id == id }) else { return }
        let instruction = session.pendingACPSteeringInstructions.remove(at: index)
        if index < session.pendingNonCodexUserInputTokenQueue.count { session.pendingNonCodexUserInputTokenQueue.remove(at: index) }
        withdrawManagedACPSteering([instruction], session: session, stopFence: stopFence)
        restoreLocalACPSteeringDrafts([instruction], tabID: session.tabID, session: session, stopFence: stopFence)
    }

    /// Submission can lose the flush race to a terminal/attempt transition. The run service owns
    /// typed follow-up recovery too; no presentation is needed to retain managed provider text.
    func settleRejectedACPSteeringSubmission(
        id: UUID, session: AgentTabSession, stopFence: AgentRunStartStopFence
    ) {
        guard stopFence.permitsStart(of: session),
              let index = session.pendingACPSteeringInstructions.firstIndex(where: { $0.id == id }) else { return }
        let queued = session.pendingACPSteeringInstructions.remove(at: index)
        requeueACPSteeringAsFollowUp(
            [queued], tabID: session.tabID, session: session,
            reason: "submission lost active flush admission", stopFence: stopFence
        )
    }

    private func requeueACPSteeringAsFollowUp(
        _ instructions: [AgentTabSession.ACPSteeringInstruction],
        tabID: UUID,
        session: AgentTabSession,
        reason: String,
        stopFence: AgentRunStartStopFence
    ) {
        guard stopFence.permitsStart(of: session) else {
            withdrawManagedACPSteering(instructions, session: session, stopFence: stopFence)
            restoreLocalACPSteeringDrafts(instructions, tabID: tabID, session: session, stopFence: stopFence)
            return
        }
        let qualified = currentACPSteeringInstructions(instructions, session: session)
        // The generic pending-instruction queue cannot retain an external route proof.
        // Withdraw these producers instead of replaying their text on an unfenced successor.
        let external = qualified.filter { $0.runtimeInputAdmission?.externalInputFence != nil }
        withdrawManagedACPSteering(external, session: session, stopFence: stopFence)
        // A text-only follow-up cannot own local files. Return the entire
        // unsent row to its original composer before combining any siblings.
        let localFiles = qualified.filter {
            $0.managed == nil && (!$0.attachments.isEmpty || !$0.taggedFileAttachments.isEmpty)
        }
        if !localFiles.isEmpty {
            restoreLocalACPSteeringDrafts(localFiles, tabID: tabID, session: session, stopFence: stopFence)
        }
        let restoredIDs = Set(localFiles.map(\.id))
        let current = qualified.filter { $0.runtimeInputAdmission?.externalInputFence == nil && !restoredIDs.contains($0.id) }
        guard !current.isEmpty else { return }
        if let first = current.first, current.contains(where: { $0.skipsSlashExpansion != first.skipsSlashExpansion }) {
            var groups: [[AgentTabSession.ACPSteeringInstruction]] = []
            for instruction in current {
                if groups.last?.first?.skipsSlashExpansion == instruction.skipsSlashExpansion {
                    groups[groups.count - 1].append(instruction)
                } else {
                    groups.append([instruction])
                }
            }
            let startsTypedFollowUp = session.runState == .completed && session.acpController != nil
            for group in startsTypedFollowUp ? groups : Array(groups.reversed()) {
                requeueACPSteeringAsFollowUp(group, tabID: tabID, session: session, reason: reason, stopFence: stopFence)
            }
            return
        }
        let providerText = coalescedACPProviderText(
            for: current, cancelFirst: session.selectedAgent != .antigravity
        )
        guard !providerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            current.forEach { $0.managed?.sink.resolve(.notAccepted(message: "The ACP steer contained no provider text.")) }
            return
        }
        let localDrafts = current.filter { $0.managed == nil }
            .map(\.draftText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let followUp = AgentTabSession.PendingInstruction(
            providerText: providerText,
            localDraftText: localDrafts.isEmpty ? nil : localDrafts.joined(separator: "\n"),
            stopFence: stopFence,
            skipsSlashExpansion: current.contains(where: \.skipsSlashExpansion)
        )
        current.forEach { $0.managed?.sink.resolve(.delivered(.queuedFollowUp)) }
        if session.runState == .completed, session.acpController != nil {
            session.mcpFollowUpRunPending = true
            hooks.continuation.startTypedACPFollowUpRun(session, followUp)
            return
        }
        session.pendingInstructions.insert(followUp, at: 0)
        session.isDirty = true
        hooks.bindingObservation.updateBindings(session)
        hooks.persistence.scheduleSave(session)
    }

    /// Claims superseding protection for the currently outstanding Claude turn when
    /// a steering instruction has been accepted into the live queue. The claim is
    /// scoped to unprotected expected turn IDs rather than queued-message count so
    /// coalesced/stacked steering does not over-increment.
    func protectCurrentClaudeTurnForAcceptedSteeringIfNeeded(
        session: AgentTabSession,
        steeringID: UUID
    ) {
        guard session.selectedAgent.usesClaudeNativeRuntime,
              session.runState == .running || session.runState == .waitingForApproval,
              let runID = session.runID,
              let runAttemptID = session.activeRunAttemptID,
              let steeringIndex = session.pendingClaudeSteeringInstructions.firstIndex(where: { $0.id == steeringID })
        else {
            return
        }
        let steering = session.pendingClaudeSteeringInstructions[steeringIndex]
        guard !steering.isCooperative,
              steering.targetRunID == runID,
              steering.targetRunAttemptID == runAttemptID
        else {
            return
        }

        let claimableTurnIDs = session.claudeExpectedTurnIDs.subtracting(session.claudeSupersedingProtectedTurnIDs)
        let liveSuccessorIDs = session.claudeLiveSuccessorTurnIDs.intersection(session.claudeExpectedTurnIDs)
        guard !claimableTurnIDs.isEmpty || !liveSuccessorIDs.isEmpty else { return }

        session.claudeSupersedingProtectedTurnIDs.formUnion(claimableTurnIDs)
        session.pendingClaudeSteeringInstructions[steeringIndex].supersedingProtectedTurnIDs.formUnion(claimableTurnIDs.union(liveSuccessorIDs))
        session.pendingSupersedingTurnCompletions += claimableTurnIDs.count
    }

    private func releaseUnconsumedClaudeSupersedingProtection(
        for instructions: [AgentTabSession.ClaudeSteeringInstruction],
        session: AgentTabSession
    ) {
        let relevantInstructions = instructions.filter { $0.targetRunAttemptID == session.activeRunAttemptID }
        guard !relevantInstructions.isEmpty else { return }
        let claimedTurnIDs = Set(relevantInstructions.flatMap(\.supersedingProtectedTurnIDs))
        let laterProviderIDs = session.claudeLiveSuccessorTurnIDs
            .intersection(session.claudeExpectedTurnIDs)
            .intersection(session.claudeSupersedingProtectedTurnIDs)
        let protectedTurnIDs = claimedTurnIDs.union(laterProviderIDs)
        guard !protectedTurnIDs.isEmpty else { return }
        dependencies.claudeCoordinator.notifySteeringSettlement(session: session, protectedIDs: protectedTurnIDs)

        let unconsumedTurnIDs = protectedTurnIDs
            .intersection(session.claudeExpectedTurnIDs)
            .intersection(session.claudeSupersedingProtectedTurnIDs)
        guard !unconsumedTurnIDs.isEmpty else { return }

        session.claudeSupersedingProtectedTurnIDs.subtract(unconsumedTurnIDs)
        session.pendingSupersedingTurnCompletions = max(
            0,
            session.pendingSupersedingTurnCompletions - unconsumedTurnIDs.count
        )
    }

    private func awaitClaudeChildAgentRunWaitScopesDrained(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        timeoutSeconds: TimeInterval? = nil
    ) async -> Bool {
        let timeoutSeconds = timeoutSeconds ?? dependencies.childAgentRunWaitDrainTimeoutSeconds
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int64(timeoutSeconds * 1000)))
        while dependencies.activeAgentRunWaitQuery(runID) {
            guard isCurrentClaudeSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID) else {
                return false
            }
            guard ContinuousClock.now < deadline else {
                steeringDebugLog("[AgentRunSteeringWake] Claude flush child agent_run wait drain timed out tab=\(session.tabID) runID=\(runID) attempt=\(runAttemptID)")
                return false
            }
            do {
                try await Task.sleep(nanoseconds: 25_000_000)
            } catch {
                return false
            }
        }
        await Task.yield()
        return true
    }

    @discardableResult
    func submitQueuedClaudeSteeringIfSupported(session: AgentTabSession) async -> Bool {
        guard session.selectedAgent.usesClaudeNativeRuntime,
              session.runState == .running || session.runState == .waitingForApproval
        else {
            return false
        }

        // If a flush task is already draining the queue, just return — it will
        // pick up the newly appended instruction on its next loop iteration.
        guard session.claudeSteeringFlushTask == nil else {
            steeringDebugLog("[AgentRunSteeringWake] Claude flush already active tab=\(session.tabID) queue=\(session.pendingClaudeSteeringInstructions.count)")
            return true
        }

        guard !session.pendingClaudeSteeringInstructions.isEmpty else { return false }

        guard let runID = session.runID,
              let ownership = session.activeRunOwnership else { return false }
        let runAttemptID = ownership.attemptID

        if let firstQueuedSteering = session.pendingClaudeSteeringInstructions.first,
           !firstQueuedSteering.isCooperative
        {
            protectCurrentClaudeTurnForAcceptedSteeringIfNeeded(
                session: session,
                steeringID: firstQueuedSteering.id
            )
        }

        let tabID = session.tabID
        steeringDebugLog("[AgentRunSteeringWake] Claude flush start tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingClaudeSteeringInstructions.count)")
        let flushID = UUID()
        let task = Task { [weak self, weak session] in
            guard let self, let session else { return }
            @MainActor func ownsFlush() -> Bool {
                session.claudeSteeringFlushTask?.id == flushID
            }
            defer {
                let ownedSlot = ownsFlush()
                if ownedSlot { session.claudeSteeringFlushTask = nil }
                // A current-owner withdrawal may already have cleared the slot. Preserve its
                // original-attempt settlement signal, but never signal through a replacement.
                if ownedSlot || session.claudeSteeringFlushTask == nil, session.activeRunOwnership == ownership {
                    self.dependencies.claudeCoordinator.recheckSteeringSettlement(session: session)
                }
                if ownedSlot, session.runState == .running || session.runState == .waitingForApproval,
                   session.selectedAgent.usesClaudeNativeRuntime,
                   !session.pendingClaudeSteeringInstructions.isEmpty
                {
                    Task { @MainActor [weak self, weak session] in
                        guard let self, let session else { return }
                        _ = await self.submitQueuedClaudeSteeringIfSupported(session: session)
                    }
                }
            }

            @MainActor func restoreAttemptDrafts() {
                restoreQueuedClaudeSteeringDrafts(
                    tabID: tabID, session: session, strategy: .prependAlways,
                    matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID }
                )
            }
            while true {
                guard ownsFlush() else { return }
                guard isCurrentClaudeSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID) else {
                    restoreAttemptDrafts()
                    return
                }
                guard !session.pendingClaudeSteeringInstructions.isEmpty else { return }

                if let first = session.pendingClaudeSteeringInstructions.first,
                   first.targetRunID != runID || first.targetRunAttemptID != runAttemptID
                {
                    restoreLeadingQueuedClaudeSteeringDrafts(
                        tabID: tabID,
                        session: session,
                        strategy: .prependAlways,
                        while: { $0.targetRunID != runID || $0.targetRunAttemptID != runAttemptID }
                    )
                    continue
                }

                if let firstQueuedSteering = session.pendingClaudeSteeringInstructions.first,
                   !firstQueuedSteering.isCooperative
                {
                    protectCurrentClaudeTurnForAcceptedSteeringIfNeeded(
                        session: session,
                        steeringID: firstQueuedSteering.id
                    )
                }

                // Wait for all active MCP tool executions to finish before interrupting.
                steeringDebugLog("[AgentRunSteeringWake] Claude flush waiting MCP idle tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingClaudeSteeringInstructions.count)")
                do {
                    try await session.awaitObserverWaitRelease(runID: runID, runAttemptID: runAttemptID)
                    guard ownsFlush() else { return }
                    try await dependencies.awaitNoActiveMCPTools(runID)
                    steeringDebugLog("[AgentRunSteeringWake] Claude flush MCP idle returned tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingClaudeSteeringInstructions.count)")
                } catch {
                    steeringDebugLog("[AgentRunSteeringWake] Claude flush MCP idle cancelled tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) error=\(error)")
                    // Current-owner withdrawal restores its queue itself. A replaced flush
                    // must not restore instructions appended after that withdrawal.
                    guard ownsFlush() else { return }
                    restoreAllQueuedClaudeSteeringDrafts(tabID: tabID, session: session, strategy: .prependAlways)
                    return
                }

                // `agent_run` / `agent_explore` control tools are intentionally excluded from
                // ordinary active MCP tool tracking. Before a Claude native interrupt, also
                // wait briefly for parent-owned child-agent wait scopes to drain after the
                // upstream steering wake has had a chance to return `interrupted_by_steering`.
                guard ownsFlush() else { return }
                let childWaitsDrained = await awaitClaudeChildAgentRunWaitScopesDrained(
                    session: session,
                    runID: runID,
                    runAttemptID: runAttemptID
                )
                guard ownsFlush() else { return }
                guard childWaitsDrained else {
                    restoreAttemptDrafts()
                    return
                }

                // Claude Code handles steering as interrupt + queue/send follow-up prompt.
                // Keep the local MCP-idle and child-agent wait-scope gates above, but do not
                // block the queue on a stream-derived provider tool_result ack parity signal here.

                // Re-check state after waiting — run may have been cancelled during the wait
                guard isCurrentClaudeSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID),
                      !session.pendingClaudeSteeringInstructions.isEmpty
                else {
                    restoreAttemptDrafts()
                    return
                }

                // Keep recoverable input in the queue while preparation suspends. Current-owner
                // withdrawal can then restore it, rather than losing an already-dequeued draft.
                let steering = session.pendingClaudeSteeringInstructions[0]
                if steering.runtimeInputAdmission?.isCurrent() == false {
                    restoreQueuedClaudeSteeringDrafts(tabID: tabID, session: session, strategy: .prependAlways, matching: { $0.id == steering.id })
                    if !session.pendingNonCodexUserInputTokenQueue.isEmpty { session.pendingNonCodexUserInputTokenQueue.removeFirst() }
                    continue
                }
                var preparationRefused = false
                @MainActor func admitsPreparation() -> Bool {
                    if !ownsFlush()
                        || !self.isCurrentClaudeSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID)
                        || session.pendingClaudeSteeringInstructions.first?.id != steering.id
                    {
                        preparationRefused = true
                    }
                    return !preparationRefused
                }
                let augmentedSteeringText = await hooks.providerInput.augmentUserMessageForProviderSend(
                    steering.providerText,
                    steering.attachments,
                    steering.providerTaggedFileAttachments ?? steering.taggedFileAttachments,
                    session, steering.skipsSlashExpansion, admitsPreparation
                )
                guard ownsFlush() else { return }
                if steering.runtimeInputAdmission != nil,
                   steering.runtimeInputAdmission?.isCurrent() == false || !augmentedSteeringText.dispatchIsCurrent()
                {
                    restoreQueuedClaudeSteeringDrafts(tabID: tabID, session: session, strategy: .prependAlways, matching: { $0.id == steering.id })
                    if !session.pendingNonCodexUserInputTokenQueue.isEmpty { session.pendingNonCodexUserInputTokenQueue.removeFirst() }
                    continue
                }
                guard augmentedSteeringText.dispatchIsCurrent(), admitsPreparation() else {
                    if session.pendingClaudeSteeringInstructions.first?.id != steering.id,
                       isCurrentClaudeSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID)
                    {
                        continue
                    }
                    restoreQueuedClaudeSteeringDrafts(
                        tabID: tabID, session: session, strategy: .prependAlways,
                        matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID }
                    )
                    return
                }
                // Once dequeued, Stop cannot see this input. Recover it only when
                // the original writer survives and Claude never received the input.
                let sendFence = AgentRunStartStopFence(session: session)
                session.pendingClaudeSteeringInstructions.removeFirst()
                let dequeuedUserInputTokens: Int? = {
                    guard !session.pendingNonCodexUserInputTokenQueue.isEmpty else { return nil }
                    return session.pendingNonCodexUserInputTokenQueue.removeFirst()
                }()
                let cooperativeSteering = ClaudeAgentModeCoordinator.CooperativeSteeringContext(steering, attemptID: runAttemptID)
                steeringDebugLog("[AgentRunSteeringWake] Claude flush sending native \(cooperativeSteering != nil ? "cooperative" : "interrupt") id=\(steering.id) tab=\(tabID) runID=\(runID) attempt=\(runAttemptID)")
                var inputWasAttempted = false
                let sendOutcome = await dependencies.claudeCoordinator.sendClaudeNativeMessage(
                    session: session,
                    text: augmentedSteeringText.text,
                    attachments: [],
                    intent: .runAttempt(ownership: ownership, runID: runID),
                    // The active runner owns the current controller's event stream. Replacing it
                    // here would strand the runner, so steering must keep failing closed.
                    allowsCatalogRouteControllerRecovery: false,
                    cooperativeSteering: cooperativeSteering,
                    inputAttemptChanged: { inputWasAttempted = $0 },
                    providerLaunchInput: augmentedSteeringText.providerLaunchInput,
                    inputResourcesAreCurrent: {
                        augmentedSteeringText.dispatchIsCurrent() && steering.runtimeInputAdmission?.isCurrent() != false
                    }, validateInputResources: augmentedSteeringText.validateResources
                )
                steeringDebugLog("[AgentRunSteeringWake] Claude flush send completed id=\(steering.id) tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) outcome=\(String(describing: sendOutcome))")
                @MainActor func recoverDetachedInput() {
                    guard !inputWasAttempted else { return }
                    guard steering.runtimeInputAdmission?.ownsCleanup() != false,
                          self.hooks.queuedWorkRecovery.isCurrentSessionBinding(session, sendFence)
                    else {
                        self.releaseCooperativeSettlementHolds(for: [steering], session: session)
                        return
                    }
                    self.restoreClaudeSteeringDrafts([steering], session: session, strategy: .prependAlways)
                }
                switch sendOutcome {
                case .sent:
                    hooks.providerInput.recordTaggedFileFailures(augmentedSteeringText.failures, session)
                    hooks.providerInput.recordPendingHandoffSendOutcome(session, true)
                    await hooks.continuation.signalMCPInstructionDelivered(session)
                case .failed:
                    if inputWasAttempted, session.activeRunOwnership == ownership {
                        hooks.providerInput.recordTaggedFileFailures(augmentedSteeringText.failures, session)
                        dependencies.claudeCoordinator.notifySteeringSettlement(session: session, protectedIDs: steering.supersedingProtectedTurnIDs, inputWasAttempted: true)
                    }
                    guard ownsFlush() else {
                        recoverDetachedInput()
                        return
                    }
                    hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
                    // Re-insert the failed instruction so it's included in the restore.
                    // The coordinator deliberately leaves the live run state and
                    // ownership untouched; the owner event loop settles later.
                    var restoredSteering = steering
                    if inputWasAttempted {
                        // Draft recovery cannot unprotect buffered answers before the owner
                        // consumes the uncertain-write failure and retires the attempt.
                        restoredSteering.supersedingProtectedTurnIDs.removeAll()
                    }
                    session.pendingClaudeSteeringInstructions.insert(restoredSteering, at: 0)
                    if let dequeuedUserInputTokens {
                        session.pendingNonCodexUserInputTokenQueue.insert(dequeuedUserInputTokens, at: 0)
                    }
                    if !inputWasAttempted, steering.runtimeInputAdmission != nil,
                       steering.runtimeInputAdmission?.isCurrent() == false || !augmentedSteeringText.dispatchIsCurrent()
                    {
                        restoreQueuedClaudeSteeringDrafts(tabID: tabID, session: session, strategy: .prependAlways, matching: { $0.id == steering.id })
                        if dequeuedUserInputTokens != nil, !session.pendingNonCodexUserInputTokenQueue.isEmpty { session.pendingNonCodexUserInputTokenQueue.removeFirst() }
                        continue
                    }
                    restoreQueuedClaudeSteeringDrafts(
                        tabID: tabID, session: session, strategy: .prependAlways,
                        attemptedID: inputWasAttempted ? steering.id : nil, matching: { _ in true }
                    )
                    return
                case .superseded:
                    recoverDetachedInput()
                    return
                }
            }
        }

        session.claudeSteeringFlushTask = .init(id: flushID, task: task)
        return true
    }

    private func isCurrentClaudeSteeringAttempt(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID
    ) -> Bool {
        (session.runState == .running || session.runState == .waitingForApproval)
            && session.selectedAgent.usesClaudeNativeRuntime
            && session.runID == runID
            && session.activeRunAttemptID == runAttemptID
    }

    /// Withdraw before publishing recovery so reentrant Stop cannot restore the same instruction twice.
    private func restoreQueuedClaudeSteeringDrafts(
        tabID: UUID,
        session: AgentTabSession,
        strategy: DraftRestorationStrategy,
        attemptedID: UUID? = nil,
        matching shouldRestore: (AgentTabSession.ClaudeSteeringInstruction) -> Bool
    ) {
        let instructions = session.pendingClaudeSteeringInstructions.filter(shouldRestore)
        session.pendingClaudeSteeringInstructions.removeAll(where: shouldRestore)
        restoreClaudeSteeringDrafts(instructions, session: session, strategy: strategy, attemptedID: attemptedID)
    }

    /// Restores only the leading stale instructions so newer queued work remains eligible for a new flush task.
    private func restoreLeadingQueuedClaudeSteeringDrafts(
        tabID: UUID,
        session: AgentTabSession,
        strategy: DraftRestorationStrategy,
        while shouldRestore: (AgentTabSession.ClaudeSteeringInstruction) -> Bool
    ) {
        let instructions = Array(session.pendingClaudeSteeringInstructions.prefix(while: shouldRestore))
        guard !instructions.isEmpty else { return }
        session.pendingClaudeSteeringInstructions.removeFirst(instructions.count)
        restoreClaudeSteeringDrafts(instructions, session: session, strategy: strategy)
    }

    private func releaseCooperativeSettlementHolds(
        for instructions: [AgentTabSession.ClaudeSteeringInstruction],
        excluding excludedIDs: Set<UUID> = [],
        session: AgentTabSession
    ) {
        var releasedAny = false
        for instruction in instructions where instruction.isCooperative && !excludedIDs.contains(instruction.id) {
            guard let attemptID = instruction.targetRunAttemptID else { continue }
            if session.releaseClaudeCooperativeSettlementHold(id: instruction.id, attemptID: attemptID) {
                releasedAny = true
            }
        }
        if releasedAny {
            dependencies.claudeCoordinator.recheckSteeringSettlement(session: session)
        }
    }

    private func restoreClaudeSteeringDrafts(
        _ instructions: [AgentTabSession.ClaudeSteeringInstruction],
        session: AgentTabSession,
        strategy: DraftRestorationStrategy,
        attemptedID: UUID? = nil
    ) {
        guard !instructions.isEmpty else { return }
        // Settle only after the unsent draft is recoverable. An uncertain input
        // stays protected until its provider failure retires this attempt.
        defer {
            releaseCooperativeSettlementHolds(for: instructions, excluding: attemptedID.map { [$0] } ?? [], session: session)
        }
        releaseUnconsumedClaudeSupersedingProtection(for: instructions, session: session)
        // A failed write can still have reached Claude. Restore files only for instructions
        // that never crossed that boundary and whose original writer still owns cleanup.
        let unsent = instructions.filter { $0.id != attemptedID && $0.runtimeInputAdmission?.ownsCleanup() != false }
        restoreQueuedFiles(session: session, attachments: unsent.flatMap(\.attachments), tags: unsent.flatMap(\.taggedFileAttachments))
        let drafts = unsent
            .map(\.draftText)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !drafts.isEmpty else { return }
        let combined = drafts.joined(separator: "\n")
        hooks.queuedWorkRecovery.restoreDraftText(session, combined, "Restored queued steering messages", strategy)
    }

    private func restoreQueuedFiles(
        session: AgentTabSession, attachments: [AgentFileAttachment], tags: [AgentTaggedFileAttachment]
    ) {
        if AgentSessionDraftRuntime.restoreAttachments(
            session: session, attachments: attachments, taggedFiles: tags
        ) {
            session.isDirty = true
            hooks.presentation.requestUIRefresh(session, true)
            hooks.persistence.scheduleSave(session)
        }
    }

    private func restoreAllQueuedDraftsForExecutionLocationChange(
        tabID: UUID,
        session: AgentTabSession,
        strategy: DraftRestorationStrategy
    ) {
        let claude = session.pendingClaudeSteeringInstructions.filter { $0.runtimeInputAdmission?.ownsCleanup() != false }
        let acp = session.pendingACPSteeringInstructions.filter { $0.managed == nil && $0.runtimeInputAdmission?.ownsCleanup() != false }
        restoreQueuedFiles(
            session: session, attachments: claude.flatMap(\.attachments) + acp.flatMap(\.attachments),
            tags: claude.flatMap(\.taggedFileAttachments) + acp.flatMap(\.taggedFileAttachments)
        )
        let drafts = (
            claude.map(\.draftText) + acp.map(\.draftText)
                + AgentSessionDraftRuntime.restoreLocalFollowUpInputs(session)
        )
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        guard !drafts.isEmpty else { return }
        hooks.queuedWorkRecovery.restoreDraftText(session, drafts.joined(separator: "\n"), "Restored queued messages after changing execution location", strategy)
    }

    /// Concatenates all queued Claude steering draft texts and restores them to the composer.
    private func restoreAllQueuedClaudeSteeringDrafts(
        tabID: UUID,
        session: AgentTabSession,
        strategy: DraftRestorationStrategy
    ) {
        restoreQueuedClaudeSteeringDrafts(tabID: tabID, session: session, strategy: strategy, matching: { _ in true })
    }

    private func restoreLocalACPSteeringDrafts(
        _ instructions: [AgentTabSession.ACPSteeringInstruction],
        tabID: UUID,
        session: AgentTabSession,
        stopFence: AgentRunStartStopFence? = nil
    ) {
        if let stopFence,
           !hooks.queuedWorkRecovery.isCurrentSessionBinding(session, stopFence)
        {
            return
        }
        let local = instructions.filter { $0.managed == nil && $0.runtimeInputAdmission?.ownsCleanup() != false }
        restoreQueuedFiles(session: session, attachments: local.flatMap(\.attachments), tags: local.flatMap(\.taggedFileAttachments))
        let drafts = local.map(\.draftText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !drafts.isEmpty else { return }
        hooks.queuedWorkRecovery.restoreDraftText(
            session, drafts.joined(separator: "\n"), "Restored unsent local ACP steering", .prependAlways
        )
    }

    /// Synchronously retracts queued producers at managed-stop claim time. A naturally completed
    /// run must not leave pre-stop follow-ups armed when its cleanup admission later fails.
    func withdrawQueuedWorkForManagedStop(tabID: UUID, session: AgentTabSession) {
        session.claudeSteeringFlushTask?.cancel()
        session.claudeSteeringFlushTask = nil
        session.acpSteeringFlushTask?.cancel()
        session.acpSteeringFlushTask = nil
        session.acpSteeringFlushID = nil
        restoreAllQueuedClaudeSteeringDrafts(tabID: tabID, session: session, strategy: .prependAlways)
        session.pendingClaudeSteeringInstructions.removeAll()
        restoreLocalACPSteeringDrafts(session.pendingACPSteeringInstructions, tabID: tabID, session: session)
        if let scheduled = session.scheduledACPFollowUp {
            session.scheduledACPFollowUp = nil
            let drafts = ([AgentTabSession.ScheduledACPFollowUp.QueuedInstruction(
                instruction: scheduled.instruction, stopFence: scheduled.stopFence
            )] + scheduled.queuedInstructions)
                .filter { $0.stopFence.binding == session.persistentSessionBindingIdentity }
                .compactMap(\.instruction.localDraftText)
            if !drafts.isEmpty {
                hooks.queuedWorkRecovery.restoreDraftText(
                    session, drafts.joined(separator: "\n"), "Restored local ACP follow-up after Stop", .prependAlways
                )
            }
        }
        let localPending = AgentSessionDraftRuntime.restoreLocalFollowUpInputs(session)
        if !localPending.isEmpty {
            hooks.queuedWorkRecovery.restoreDraftText(
                session, localPending.joined(separator: "\n"),
                "Restored local queued instructions after Stop", .prependAlways
            )
        }
        session.pendingInstructions.removeAll()
        withdrawManagedACPSteering(session.pendingACPSteeringInstructions, session: session)
        session.pendingACPSteeringInstructions.removeAll()
        session.pendingNonCodexUserInputTokenQueue.removeAll()
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        session.claudeExpectedTurnIDs.removeAll()
        session.clearClaudeCooperativeSettlementHolds()
        session.isDirty = true
    }

    /// Withdraws a startup producer without manufacturing a cancelled run attempt.
    /// The exact-object admission is checked before the shared user-Stop preparation invalidates
    /// its generation. Only locally authored Claude draft text is restored.
    func withdrawPendingStartForSessionLink(
        tabID: UUID,
        session: AgentTabSession,
        admission: AgentRunCancellationAdmission
    ) -> Bool {
        guard admission.scope == .pendingStart, admission.claim(for: session) else { return false }
        _ = hooks.prepareForCancellation(session, .userStop, .explicitStop)
        withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
        return true
    }

    func cancelRun(
        tabID: UUID,
        session: AgentTabSession,
        intent: CancellationIntent = .userStop,
        completion: CancellationCompletion = .terminalPublished,
        origin: CancellationOrigin = .internalLifecycle,
        admission: AgentRunCancellationAdmission? = nil,
        outcomeRecorder: AgentRunCancellationOutcomeRecorder? = nil
    ) async {
        if let admission {
            // Pending starts are withdrawn synchronously by their producer owner, not terminalized.
            guard admission.scope != .pendingStart, admission.claim(for: session) else { return }
            outcomeRecorder?.recordCancellationInitiated()
        }
        let withdrawingProviderAdoption = dependencies.claudeCoordinator.hasPendingProviderAdoption(for: session)
            && session.activeRunOwnership == nil
        let providerTeardown = hooks.prepareForCancellation(session, intent, origin)
        let oracleDrain = intent == .userStop && origin == .explicitStop ? hooks.oracleCancellationDrain(session) : nil
        if withdrawingProviderAdoption {
            if intent == .userStop, origin == .explicitStop {
                withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
            }
            hooks.bindingObservation.updateBindings(session)
            hooks.persistence.scheduleSave(session)
            if let revision = session.lastTerminalCommitRevision {
                await terminalCommitBarrier.awaitTerminalPublication(for: revision.ownership, lifecycle: session.runLifecycle)
                if completion == .terminalTeardownCompleted {
                    await terminalCommitBarrier.awaitTerminalTeardown(for: revision.ownership, lifecycle: session.runLifecycle)
                }
            }
            if completion == .terminalTeardownCompleted { await providerTeardown?() }
            if let oracleDrain { _ = await OracleBackgroundInvocationRegistry.awaitDrain(oracleDrain, timeout: 30) }
            return
        }
        if session.runState == .cancelled,
           session.activeRunOwnership == nil,
           session.lastTerminalCommitRevision == nil
        {
            // A prior cancellation withdrew an unowned provider without creating an attempt.
            // Repeated cancellation must join its retirement, not invent an attempt to commit.
            if intent == .userStop, origin == .explicitStop {
                withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
            }
            if completion == .terminalTeardownCompleted { await providerTeardown?() }
            return
        }
        if session.runState.isTerminalForCommit,
           let revision = session.lastTerminalCommitRevision
        {
            // A settled run can still carry deferred instructions. Local Stop must withdraw
            // them without manufacturing another terminal attempt.
            if intent == .userStop, origin == .explicitStop {
                withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
            }
            await terminalCommitBarrier.awaitTerminalPublication(
                for: revision.ownership,
                lifecycle: session.runLifecycle
            )
            if completion == .terminalTeardownCompleted {
                await terminalCommitBarrier.awaitTerminalTeardown(
                    for: revision.ownership,
                    lifecycle: session.runLifecycle
                )
                // A provider withdrawn by an earlier publication-only cancellation may still be
                // retiring; teardown completion must include it.
                await providerTeardown?()
            }
            if let oracleDrain { _ = await OracleBackgroundInvocationRegistry.awaitDrain(oracleDrain, timeout: 30) }
            return
        }
        if oracleDrain != nil, !session.runState.isActive, session.activeRunOwnership == nil {
            withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
            if let oracleDrain { _ = await OracleBackgroundInvocationRegistry.awaitDrain(oracleDrain, timeout: 30) }
            return
        }
        hooks.interactions.cancelPendingQuestion(session)
        hooks.interactions.cancelPendingApproval(session)
        hooks.interactions.cancelPendingApplyEditsReview(session, "Run cancelled")
        hooks.interactions.cancelPendingWorktreeMergeReview(session, "Run cancelled")

        // Cancel steering flush tasks first so they don't race with cleanup.
        session.claudeSteeringFlushTask?.cancel()
        session.claudeSteeringFlushTask = nil
        session.acpSteeringFlushTask?.cancel()
        session.acpSteeringFlushTask = nil
        session.acpSteeringFlushID = nil

        // Stop withdraws all undelivered local queued work, including ACP steering
        // already moved to a binding-fenced follow-up. Never replay the active prompt
        // or put managed instructions in the user's composer.
        switch intent {
        case .userStop:
            withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
        case .executionLocationChange:
            restoreAllQueuedDraftsForExecutionLocationChange(tabID: tabID, session: session, strategy: .prependAlways)
        case .runtimeShutdown:
            // The cancelled terminal save must not overwrite durable local drafts with an empty queue.
            // Leave only editable recovery, never a provider instruction that could run on restart.
            session.composerState.recoveredQueue = AgentSessionPayloadBuilder.queuedDrafts(session) ?? []
        }

        let hadPendingTokenQueue = !session.pendingNonCodexUserInputTokenQueue.isEmpty
        let hadActiveTurnAccumulator = session.activeNonCodexTurnTokenAccumulator != nil
        let hadPendingInstructions = !session.pendingInstructions.isEmpty
            || !session.pendingClaudeSteeringInstructions.isEmpty
            || !session.pendingACPSteeringInstructions.isEmpty
        session.pendingNonCodexUserInputTokenQueue.removeAll()
        session.activeNonCodexTurnTokenAccumulator = nil
        session.pendingInstructions.removeAll()
        session.pendingClaudeSteeringInstructions.removeAll()
        withdrawManagedACPSteering(session.pendingACPSteeringInstructions, session: session)
        session.pendingACPSteeringInstructions.removeAll()
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        session.claudeExpectedTurnIDs.removeAll()
        session.clearClaudeCooperativeSettlementHolds()
        if hadPendingTokenQueue || hadActiveTurnAccumulator || hadPendingInstructions {
            session.isDirty = true
        }

        // Cancel all active MCP tool executions for this run (all providers) before stopping providers.
        cancelToolsBeforeStoppingProvider(
            session: session,
            reason: intent.cancellationReason
        )

        let ownership = session.activeRunOwnership ?? session.beginRunAttempt(source: "runService.cancel", beginsProviderRun: false)
        let cancellationLifecycle = session.runLifecycle
        let expectedRunID = session.runID
        let provider = session.provider
        let acpController = session.acpController
        let hasAttemptTerminalResources = session.runLifecycle.hasTerminalResources(for: ownership)
        let codexCancellationTarget = session.selectedAgent == .codexExec
            ? dependencies.codexCoordinator.captureCodexCancellationTarget(
                session,
                expectedRunID: expectedRunID
            )
            : nil
        session.agentTask?.cancel()

        if session.selectedAgent == .codexExec {
            dependencies.codexCoordinator.drainCodexTerminalBuffersForCancellation(session)
        }

        #if DEBUG
            await testBeforeCancellationCommit?(session)
        #endif
        let committedRevision = await terminalCommitBarrier.commit(.init(
            binding: hooks.bindTerminalSession(session),
            ownership: ownership,
            expectedRunID: expectedRunID,
            terminalState: .cancelled,
            source: "runService.cancel",
            completion: completion,
            attachmentDisposition: session.selectedAgent == .codexExec ? .restoreToPending : .deleteFiles,
            finalizeNonCodexUsage: session.selectedAgent != .codexExec,
            supportsFollowUp: false,
            notifyTurnComplete: false,
            terminalAnchor: session.terminalAnchor(for: ownership),
            providerDrainGeneration: session.providerTerminalDrainGeneration,
            providerBuffersAreDrained: { [dependencies] in
                session.selectedAgent != .codexExec
                    || dependencies.codexCoordinator.codexTerminalBuffersAreDrained(session)
            },
            prepareProviderState: { [dependencies] in
                if session.selectedAgent == .codexExec {
                    return dependencies.codexCoordinator.prepareCodexCancellationTeardown(
                        session,
                        expectedRunID: expectedRunID,
                        capturedTarget: codexCancellationTarget
                    )
                }
                if session.selectedAgent.usesClaudeNativeRuntime {
                    let oldController = dependencies.claudeCoordinator.prepareClaudeCancelSync(session)
                    session.provider = nil
                    return {
                        dependencies.claudeCoordinator.beginClaudeResumeTransferIfNeeded(
                            for: session,
                            oldController: oldController
                        )
                        await dependencies.claudeCoordinator.awaitPendingClaudeResumeTransferIfNeeded(for: session)
                    }
                }
                if let acpController {
                    if session.acpController === acpController {
                        session.acpController = nil
                    }
                    AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                    session.provider = nil
                    return {
                        await acpController.cancelPrompt()
                        await acpController.shutdown()
                    }
                }
                session.provider = nil
                // Barrier-validated: the terminal-commit barrier re-checked
                // expectedRunID synchronously before invoking this closure.
                AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                guard let provider, !hasAttemptTerminalResources else { return nil }
                return { await provider.dispose() }
            },
            postCommit: { revision, publicationResult in
                outcomeRecorder?.recordPrimaryPublication(
                    revision: revision,
                    result: publicationResult,
                    session: session
                )
            }
        ))
        let oracleDrained: Bool = if let oracleDrain { await OracleBackgroundInvocationRegistry.awaitDrain(oracleDrain, timeout: 30) }
        else { true }
        if completion == .terminalTeardownCompleted {
            await terminalCommitBarrier.awaitTerminalTeardown(
                for: ownership,
                lifecycle: cancellationLifecycle
            )
            if committedRevision?.ownership == ownership, oracleDrained {
                outcomeRecorder?.recordTeardownCompleted()
            }
        }
    }

    private func cancelToolsBeforeStoppingProvider(
        session: AgentTabSession,
        reason: String
    ) {
        guard let runID = session.runID else { return }
        dependencies.cancelMCPToolsForRun(runID, reason)
    }

    // MARK: - Provider Tool Stream Event Routing

    /// Routes a provider-stream tool event to the appropriate provider handler.
    /// Returns `true` when the event was consumed or suppressed, signaling
    /// `handleStreamResult` to skip its default tool processing.
    @discardableResult
    func handleProviderToolStreamEvent(
        _ result: AIStreamResult,
        session: AgentTabSession
    ) -> Bool {
        guard let event = AgentToolStreamEvent.from(result) else { return false }
        let agent = session.selectedAgent
        if agent.acpProviderID != nil {
            return acpRunner.handleToolStreamEvent(event, session: session)
        }
        if agent.usesClaudeNativeRuntime {
            return dependencies.claudeCoordinator.handleToolStreamEvent(event, session: session)
        }
        return false
    }

    #if DEBUG
        /// Drives the ACP active-steering dispatch directly.
        ///
        /// The steering path has its own composition and acceptance boundary, and it is otherwise only
        /// reachable through the composer/queue machinery. Exposing it keeps the runner-level parity
        /// tests focused on the adapter rather than on steering-queue plumbing.
        func test_submitACPActivePrompt(
            session: AgentTabSession,
            messageForRun: String,
            runRequest: ACPRunRequest,
            controller: ACPAgentSessionController
        ) async -> Bool {
            await acpRunner.submitActivePrompt(
                session: session,
                messageForRun: messageForRun,
                attachments: [],
                runRequest: runRequest,
                targetRunID: session.runID,
                targetRunAttemptID: session.activeRunAttemptID,
                targetController: controller
            )
        }
    #endif
}
