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
    let dependencies: Dependencies
    let hooks: Hooks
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

    func steeringDebugLog(_ message: @autoclosure () -> String) {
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
        acpRunner.onACPSteeringAttemptReady = { [weak self] session in
            guard let self,
                  session.runState == .running,
                  session.selectedAgent.acpProviderID != nil,
                  !session.pendingACPSteeringInstructions.isEmpty,
                  session.acpSteeringFlushTask == nil
            else { return }
            Task { @MainActor [weak self, weak session] in
                guard let self, let session else { return }
                _ = await submitQueuedACPSteeringIfSupported(session: session)
            }
        }
        acpRunner.onACPSteeringTerminalCut = { [weak self] session, ownership, controller, terminalState in
            self?.settleACPSteeringForTerminal(
                session: session,
                ownership: ownership,
                controller: controller,
                terminalState: terminalState
            )
        }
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
        func queueAllowsAdoption() -> Bool {
            listener.allowsAdoption(over: session.pendingInstructions, after: session.lastTerminalCommitRevision?.commitID)
        }
        guard !Task.isCancelled, listener.isCurrent(), fence.permitsStart(of: session),
              listener.pendingProviderTurnID == turnID, listener.subscription == nil,
              listener.runtimeFailure == nil,
              !session.runLifecycle.terminalCommitInProgress,
              !session.runState.isActive, session.agentTask == nil,
              queueAllowsAdoption(), session.operationAdmissionFailureMessage == nil
        else { return listener.subscription != nil ? .accepted : .refused(writer) }
        let prepared = await writer.scope.mcp.prepareClaudeProviderEpoch(command: command, fence: fence)
        if let refusal = admissionRefusal() { return refusal }
        guard prepared, !Task.isCancelled, listener.isCurrent(), fence.permitsStart(of: session),
              listener.pendingProviderTurnID == turnID, listener.subscription == nil, listener.runtimeFailure == nil,
              !session.runState.isActive, session.agentTask == nil, queueAllowsAdoption(),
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
        batchID: UUID = UUID(),
        ledger: AgentACPSteeringAttemptLedger? = nil,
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
            batchID: batchID,
            ledger: ledger,
            writeReceipt: writeReceipt,
            inputResourcesAreCurrent: inputResourcesAreCurrent, validateInputResources: validateInputResources,
            onBudgetRefusal: onBudgetRefusal
        )
        steeringDebugLog("[AgentRunSteeringWake] ACP active submit runner returned sent=\(sent) agent=\(selectedAgent.rawValue) model=\(runRequest.modelString ?? "default") runID=\(String(describing: targetRunID)) attempt=\(String(describing: targetRunAttemptID))")
        return sent
    }

    private func failBeforeProviderStartup(session: AgentTabSession, message: String) async {
        let ownership = session.activeRunOwnership ?? session.beginRunAttempt(source: "runService.startupFailure", beginsProviderRun: false)
        hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
        if session.selectedAgent.acpProviderID != nil {
            settleACPSteeringForTerminal(
                session: session,
                ownership: ownership,
                controller: nil,
                terminalState: .failed
            )
        }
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

    private func withdrawRolloverRows(_ session: AgentTabSession) {
        for entry in session.pendingInstructions {
            if let rollover = entry.acpManagedContext {
                withdrawManagedACPSteering(rollover.segments, session: session, stopFence: entry.stopFence)
            }
        }
    }

    private func restoreLocalFollowUpInputs(_ session: AgentTabSession) -> [String] {
        withdrawRolloverRows(session)
        return AgentSessionDraftRuntime.restoreLocalFollowUpInputs(session)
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

    private func preserveRestoredFileQueue(_ session: AgentTabSession) {
        guard session.pendingInstructions.contains(where: {
            $0.queuedTurn?.attachments.isEmpty == false && $0.stopFence?.binding == session.persistentSessionBindingIdentity
        }) else { return }
        AgentSessionDraftRuntime.preserveQueuedEditor(session)
        hooks.persistence.scheduleSave(session)
        hooks.presentation.requestUIRefresh(session, true)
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
                + restoreLocalFollowUpInputs(session)
        )
        .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !drafts.isEmpty {
            hooks.queuedWorkRecovery.restoreDraftText(session, drafts.joined(separator: "\n"), "Restored queued messages after changing execution location", strategy)
        }
        preserveRestoredFileQueue(session)
    }

    /// Concatenates all queued Claude steering draft texts and restores them to the composer.
    private func restoreAllQueuedClaudeSteeringDrafts(
        tabID: UUID,
        session: AgentTabSession,
        strategy: DraftRestorationStrategy
    ) {
        restoreQueuedClaudeSteeringDrafts(tabID: tabID, session: session, strategy: strategy, matching: { _ in true })
    }

    /// Synchronously retracts queued producers at managed-stop claim time. A naturally completed
    /// run must not leave pre-stop follow-ups armed when its cleanup admission later fails.
    func withdrawQueuedWorkForManagedStop(tabID: UUID, session: AgentTabSession) {
        // Queue and transcript observers can schedule a save during the first removal.
        session.isDirty = true
        session.claudeSteeringFlushTask?.cancel()
        session.claudeSteeringFlushTask = nil
        session.acpSteeringFlushTask?.cancel()
        session.acpSteeringFlushTask = nil
        session.acpSteeringFlushID = nil
        let unwrittenInFlightACP = session.acpSteeringAttemptLedger.flatMap { ledger in
            ledger.close(ownership: ledger.ownership, reason: "stop")
        } ?? []
        session.acpSteeringAttemptLedger = nil

        // Preserve the existing relative Stop restoration order: steering drafts first, then
        // unattempted queued follow-up drafts prepended above them in FIFO order.
        restoreAllQueuedClaudeSteeringDrafts(tabID: tabID, session: session, strategy: .prependAlways)
        session.pendingClaudeSteeringInstructions.removeAll()
        let allUnwrittenACP = unwrittenInFlightACP + session.pendingACPSteeringInstructions
        restoreLocalACPSteeringDrafts(allUnwrittenACP, tabID: tabID, session: session)
        withdrawManagedACPSteering(allUnwrittenACP, session: session)
        session.pendingACPSteeringInstructions.removeAll()

        if let scheduled = session.scheduledACPFollowUp {
            session.scheduledACPFollowUp = nil
            // An installed task alone can classify its initial write. Stop still owns
            // all siblings that have not crossed into a provider task.
            var allScheduled = scheduled.queuedInstructions
            if scheduled.initialDelivery?.installed != true {
                allScheduled.insert(.init(instruction: scheduled.instruction, stopFence: scheduled.stopFence), at: 0)
            }
            for item in allScheduled {
                if let context = item.instruction.acpManagedContext {
                    withdrawManagedACPSteering(context.segments, session: session, stopFence: item.stopFence)
                }
            }
            let current = allScheduled.filter { $0.stopFence.binding == session.persistentSessionBindingIdentity }
            let local = current.flatMap(\.instruction.localACPSegments)
            if AgentSessionDraftRuntime.restoreAttachments(
                session: session, attachments: local.flatMap(\.attachments), taggedFiles: local.flatMap(\.taggedFileAttachments)
            ) {
                session.isDirty = true
            }
            let drafts = current.compactMap(\.instruction.restorableDraftText)
            if !drafts.isEmpty {
                hooks.queuedWorkRecovery.restoreDraftText(
                    session, drafts.joined(separator: "\n"), "Restored local ACP follow-up after Stop", .prependAlways
                )
            }
        }
        let localPending = restoreLocalFollowUpInputs(session).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !localPending.isEmpty {
            hooks.queuedWorkRecovery.restoreDraftText(
                session, localPending.joined(separator: "\n"),
                "Restored local queued instructions after Stop", .prependAlways
            )
        }
        preserveRestoredFileQueue(session)
        session.pendingInstructions.removeAll()
        session.pendingNonCodexUserInputTokenQueue.removeAll()
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        session.claudeExpectedTurnIDs.removeAll()
        session.clearClaudeCooperativeSettlementHolds()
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
        let unwrittenInFlightACPCancel = session.acpSteeringAttemptLedger.flatMap { ledger in
            ledger.close(ownership: ledger.ownership, reason: "cancelRun.\(intent)")
        } ?? []
        session.acpSteeringAttemptLedger = nil
        if !unwrittenInFlightACPCancel.isEmpty {
            session.pendingACPSteeringInstructions.insert(contentsOf: unwrittenInFlightACPCancel, at: 0)
        }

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
            withdrawRolloverRows(session)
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
