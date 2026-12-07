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
    // MARK: - Agent Run Lifecycle

    /// Start an agent run for the given tab.
    @discardableResult
    func startAgentRun(
        tabID: UUID,
        initialMessage: String,
        attachments: [AgentFileAttachment] = [],
        taggedFileAttachments: [AgentTaggedFileAttachment] = [],
        codexFallbackContext: TabSession.CodexFallbackSubmissionContext? = nil,
        appliedWorkflow: AgentWorkflowDefinition? = nil,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        directStartOptions: AgentDirectRunStartOptions = .default,
        startOutcome: AgentRunStartOutcomeRecorder? = nil,
        providerSwitchPreparation: AgentProviderSwitchSendPreparation? = nil
    ) async -> CodexAgentModeCoordinator.NativeSendOutcome? {
        let host = runtimeHost
        guard !isAwaitingWorkspaceAdoption else {
            startOutcome?.recordStartFailure(message: Self.staleComposerSubmitTargetMessage)
            return .preDispatchRejected(message: Self.staleComposerSubmitTargetMessage)
        }
        if let activation = host.workspaceActivation {
            guard let session = host.scope.sessions[tabID],
                  let command = try? host.scope.admit(session: session, expectedWorkspaceID: activation.key.owner.workspaceID)
            else {
                startOutcome?.recordStartFailure(message: Self.staleComposerSubmitTargetMessage)
                return .preDispatchRejected(message: Self.staleComposerSubmitTargetMessage)
            }
            return await host.startCanonicalRequest(
                command: command, message: initialMessage, attachments: attachments, taggedFileAttachments: taggedFileAttachments,
                codexFallbackContext: codexFallbackContext, autoEffortSelection: autoEffortSelection,
                options: directStartOptions, outcome: startOutcome, providerSwitchPreparation: providerSwitchPreparation
            )
        }
        let session: TabSession
        if directStartOptions.periodicWakeID != nil {
            guard let existing = sessions[tabID] else { return nil }
            session = existing
        } else {
            session = self.session(for: tabID)
        }
        if let sessionID = session.activeAgentSessionID,
           AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID)
           || AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID)
        { return nil }
        return await runtimeSessionStore.startup.start(
            session: session, initialMessage: initialMessage, attachments: attachments,
            taggedFileAttachments: taggedFileAttachments, codexFallbackContext: codexFallbackContext,
            appliedWorkflow: appliedWorkflow, autoEffortSelection: autoEffortSelection,
            directStartOptions: directStartOptions, startOutcome: startOutcome,
            providerSwitchPreparation: providerSwitchPreparation,
            claudeCoordinator: claudeCoordinator, links: linkExecutionRuntime, environment: makeRunStartEnvironment()
        )
    }

    /// A runtime start supplies the exact bound session. Sidebar selection is not lookup authority.
    /// The environment's workspace fence still protects this mutable host content store.
    func runtimeInputWorkspacePaths() -> [String] {
        guard workspaceManager?.activeWorkspaceID != nil else { return [] }
        return currentWorkspacePaths()
    }

    func runtimeInputWorkspaceSource(session: TabSession) -> AgentSessionProviderInputRuntime.WorkspaceSource? {
        guard workspaceManager?.activeWorkspaceID != nil,
              let store = promptManager?.workspaceFileContextStore else { return nil }
        let lookupSource: AgentWorkspaceLookupContextSource? = session.worktreeBindingTransitionInProgress ? nil : .init(
            activeAgentSessionID: session.activeAgentSessionID, worktreeBindings: session.worktreeBindings
        )
        return .init(store: store, lookupSource: lookupSource)
    }

    func makeRunStartEnvironment() -> AgentSessionRunStartRuntime.Environment {
        _ = persistenceRuntime
        var environment = AgentSessionRunStartRuntime.Environment(
            currentWorkspaceID: { self.workspaceManager?.activeWorkspaceID },
            prepareSession: { await self.prepareSessionForRunStart(tabID: $0.tabID, session: $0) },
            availabilityFailure: { agent in
                AgentModelCatalog.isAgentAvailable(agent, availability: self.agentAvailabilityContext)
                    ? nil : self.unavailableAgentMessage(for: agent)
            },
            bindSession: { session in
                var creation: AgentSessionCreationHandle?
                guard let id = self.ensureSessionBoundToTab(session, onCreated: { creation = $0 }) else { return nil }
                return .init(sessionID: id, creation: creation)
            },
            providerSwitchRefusal: { AgentSessionLinkExecutionRuntime.providerSwitchStartRefusal($0).message },
            input: providerInputRuntime,
            workspacePaths: { self.runtimeInputWorkspacePaths() },
            inputWorkspace: { self.runtimeInputWorkspaceSource(session: $0) },
            initialThreadInput: { session in
                self.captureInitialThreadInput(tabID: session.tabID, workspace: self.runtimeInputWorkspaceSource(session: session))
            },
            composition: { self.runComposition },
            workspaceCaptureOrder: .afterSkillExpansion
        )
        #if DEBUG
            environment.test_startOverride = { session, user, initial in
                guard let hook = self.test_providerSwitchStart else { return false }
                await hook(session, user, initial)
                return true
            }
        #endif
        return environment
    }

    #if DEBUG
        func test_handleStreamResult(
            _ result: AIStreamResult,
            session: TabSession,
            runID: UUID,
            runAttemptID: UUID
        ) async {
            await handleStreamResult(result, session: session, runID: runID, runAttemptID: runAttemptID)
        }

        static func test_claudeReasoningStatusPreview(from rawBuffer: String) -> String? {
            AgentSessionStreamRuntime.claudeReasoningStatusPreview(from: rawBuffer)
        }
    #endif

    private func handleStreamResult(_ result: AIStreamResult, session: TabSession, runID: UUID, runAttemptID: UUID) async {
        if result.type == "tool_call" || result.type == "tool_result" { _ = runService }
        await streamRuntime.handleStreamResult(result, session: session, runID: runID, runAttemptID: runAttemptID)
    }

    // MARK: - Tool Event Filtering

    static func isRepoPromptTool(_ name: String) -> Bool {
        MCPIntegrationHelper.isRepoPromptToolName(name)
    }

    static func isExplicitRepoPromptTool(_ name: String) -> Bool {
        MCPIntegrationHelper.isRepoPromptToolNameWithServerPrefix(name)
    }

    func makeRunCancelTarget(
        tabID: UUID,
        session: TabSession,
        expectedPendingUserInputReceipt: CodexServerRequestReceipt? = nil
    ) -> AgentRunCancelTarget {
        AgentRunCancelTarget(
            tabID: tabID,
            expectedRunID: session.runID,
            expectedActiveAgentSessionID: session.activeAgentSessionID,
            expectedRunAttemptID: session.activeRunAttemptID,
            expectedPendingUserInputReceipt: expectedPendingUserInputReceipt,
            expectedPendingComposerAttemptID: session.composerStartCancellation?.canWithdraw(on: session) == true
                ? session.composerStartCancellation?.attemptID : nil,
            expectedPendingComposerSession: session.composerStartCancellation?.canWithdraw(on: session) == true
                ? ObjectIdentifier(session) : nil
        )
    }

    /// Cancel the agent run for a tab.
    ///
    /// Terminal publication and synchronous provider detachment are the default return point.
    /// Callers that destroy provider-owned infrastructure can explicitly await terminal teardown.
    func cancelAgentRun(
        tabID: UUID,
        completion: AgentModeRunService.CancellationCompletion = .terminalPublished,
        origin: AgentModeRunService.CancellationOrigin = .explicitStop
    ) async {
        guard let session = sessions[tabID] else { return }
        if origin == .explicitStop, let start = session.composerStartCancellation, start.canWithdraw(on: session) {
            prepareAgentRunCancellation(session: session, intent: .userStop, origin: origin)
            runService.withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
            if completion == .terminalTeardownCompleted { _ = await start.awaitFinalization() }
            _ = await runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).awaitOracleBackgroundDrain(for: session)
            return
        }
        if let operation = repromptOperations[tabID] {
            operation.invalidate(reason: "The run was stopped.")
            if !session.runState.isActive {
                if origin == .explicitStop { _ = await runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).awaitOracleBackgroundDrain(for: session) }
                return
            }
        }
        retireTimedOutManagedStopIfEligible(session)
        await runService.cancelRun(tabID: tabID, session: session, completion: completion, origin: origin)
    }

    /// Releases a managed-Stop gate whose cleanup never started, or whose started teardown
    /// outlived its deadline after the run already settled. Never retires an executing
    /// cleanup inside its deadline. Shared by every local Stop surface and local submission,
    /// because a settled run no longer shows a Stop control.
    @discardableResult
    func retireTimedOutManagedStopIfEligible(_ session: TabSession) -> Bool {
        guard !session.runState.isActive,
              session.stopState.forceRetireUnclaimedStop(
                  binding: session.persistentSessionBindingIdentity,
                  runIsTerminal: session.runState.isTerminalForCommit
              )
        else { return false }
        session.noteMonitorObservationInputsChanged()
        requestUIRefresh(tabID: session.tabID, urgent: true)
        return true
    }

    /// Cancel a render-time run target, refusing if the live tab no longer matches that target.
    /// - Returns: `true` when cancellation was routed to the guarded target; `false` when refused.
    @discardableResult
    func cancelAgentRun(
        target: AgentRunCancelTarget,
        completion: AgentModeRunService.CancellationCompletion = .terminalPublished
    ) async -> Bool {
        guard let session = sessions[target.tabID] else {
            logRejectedCancelTarget(target, session: nil, reason: "missing_session")
            resyncAfterRejectedCancelTarget(target)
            return false
        }
        if let attemptID = target.expectedPendingComposerAttemptID {
            guard ObjectIdentifier(session) == target.expectedPendingComposerSession,
                  target.expectedActiveAgentSessionID == session.activeAgentSessionID,
                  let start = session.composerStartCancellation, start.attemptID == attemptID,
                  start.canWithdraw(on: session)
            else {
                resyncAfterRejectedCancelTarget(target)
                return false
            }
            await cancelAgentRun(tabID: target.tabID, completion: completion, origin: .explicitStop)
            return true
        }
        retireTimedOutManagedStopIfEligible(session)
        if !session.runState.isActive,
           target.expectedActiveAgentSessionID == session.activeAgentSessionID,
           let revision = session.lastTerminalCommitRevision,
           revision.expectedRunID == target.expectedRunID,
           revision.ownership.attemptID == target.expectedRunAttemptID,
           let owner = session.oracleBackgroundOwner,
           OracleBackgroundInvocationRegistry.shared.hasLiveOwner(owner)
        {
            prepareAgentRunCancellation(session: session, intent: .userStop, origin: .explicitStop)
            _ = await runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).awaitOracleBackgroundDrain(for: session)
            return true
        }
        if let rejectionReason = cancelTargetRejectionReason(target, session: session) {
            logRejectedCancelTarget(target, session: session, reason: rejectionReason)
            resyncAfterRejectedCancelTarget(target)
            return false
        }
        await runService.cancelRun(
            tabID: target.tabID, session: session, completion: completion, origin: .explicitStop
        )
        return true
    }

    private func cancelTargetRejectionReason(_ target: AgentRunCancelTarget, session: TabSession) -> String? {
        guard session.runState.isActive else { return "inactive_run" }
        guard let expectedRunID = target.expectedRunID else { return "missing_expected_run_id" }
        if session.runID != expectedRunID {
            return "run_id_mismatch"
        }
        if session.activeAgentSessionID != target.expectedActiveAgentSessionID {
            return "agent_session_id_mismatch"
        }
        if session.activeRunAttemptID != target.expectedRunAttemptID {
            return "run_attempt_id_mismatch"
        }
        if let expectedPendingUserInputReceipt = target.expectedPendingUserInputReceipt,
           session.pendingUserInputRequest?.receipt != expectedPendingUserInputReceipt
        {
            return "pending_user_input_request_mismatch"
        }
        return nil
    }

    private func logRejectedCancelTarget(_ target: AgentRunCancelTarget, session: TabSession?, reason: String) {
        Self.steeringDebugLog(
            "[AgentCancelTarget] rejected reason=\(reason) targetTab=\(target.tabID) expectedRun=\(target.expectedRunID?.uuidString ?? "nil") liveRun=\(session?.runID?.uuidString ?? "nil")"
        )
        #if DEBUG
            perfRecorder.event(
                "agent.cancelTarget.rejected",
                tabID: target.tabID,
                fields: [
                    "reason": reason,
                    "expectedRunID": perfRecorder.shortID(target.expectedRunID),
                    "liveRunID": perfRecorder.shortID(session?.runID),
                    "expectedAgentSessionID": perfRecorder.shortID(target.expectedActiveAgentSessionID),
                    "liveAgentSessionID": perfRecorder.shortID(session?.activeAgentSessionID),
                    "expectedRunAttemptID": perfRecorder.shortID(target.expectedRunAttemptID),
                    "liveRunAttemptID": perfRecorder.shortID(session?.activeRunAttemptID),
                    "expectedPendingInputRequestID": target.expectedPendingUserInputReceipt?.requestID.displayValue ?? "nil",
                    "livePendingInputRequestID": session?.pendingUserInputRequest?.receipt.requestID.displayValue ?? "nil",
                    "liveRunState": session?.runState.rawValue ?? "missing"
                ]
            )
        #endif
    }

    private func resyncAfterRejectedCancelTarget(_ target: AgentRunCancelTarget) {
        if let currentTabID, currentTabID == target.tabID {
            syncActiveUIState(tabID: currentTabID, invalidation: [.composer, .runInteraction])
        }
        requestUIRefresh(tabID: target.tabID, urgent: true)
        if let currentTabID, currentTabID != target.tabID {
            requestUIRefresh(tabID: currentTabID, urgent: true)
        }
    }

    func claimComposerSubmitAttempt(_ attempt: AgentComposerSubmitAttempt) -> AgentComposerSubmitClaimResult {
        claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: true)
    }

    /// Internal rather than private because a cross-session send must claim a target tab that is
    /// almost never the focused tab in its window. Passing `requireActiveTabOwnership: false` is the
    /// only supported way to do that; nothing else about the admission machinery is relaxed.
    func claimComposerSubmitAttempt(
        _ attempt: AgentComposerSubmitAttempt,
        requireActiveTabOwnership: Bool,
        awaitsExecutor: Bool = false,
        adoptsLocalReprompt: Bool = false,
        allowsPendingStartWithdrawal: Bool = true
    ) -> AgentComposerSubmitClaimResult {
        let target = attempt.target
        if requireActiveTabOwnership, let operation = repromptOperations[target.tabID],
           operation.phase != .completed
        {
            return .rejected(.activeAttemptExists(activeAttemptID: operation.id))
        }
        if requireActiveTabOwnership, currentTabID != target.tabID {
            let rejection = AgentComposerSubmitClaimRejection.targetRejected(reason: "inactive_composer_tab")
            logRejectedSubmitTarget(
                target,
                session: sessions[target.tabID],
                reason: rejection.diagnosticReason,
                attempt: attempt
            )
            resyncAfterRejectedSubmitTarget(target)
            return .rejected(rejection)
        }
        let source = sessions[target.tabID]
        let foregroundDraftCarrier: ComposeTabState? = if source?.isUnsentForegroundComposer == true,
                                                          target.route == .createAgentSessionFromSourceTab,
                                                          let workspaceID = runtimeHost.workspaceActivation?.key.owner.workspaceID,
                                                          workspaceManager?.activeWorkspaceID == workspaceID
        {
            workspaceManager?.composeTab(with: target.tabID)
        } else {
            nil
        }
        let result = composerSubmitRuntime.claim(
            attempt,
            presentationRejection: submitTargetRejectionReason(target, session: source),
            foregroundDraftCarrier: foregroundDraftCarrier,
            publishesPresentation: false,
            awaitsExecutor: awaitsExecutor,
            allowsPendingStartWithdrawal: allowsPendingStartWithdrawal
        )
        switch result {
        case let .claimed(claim):
            if requireActiveTabOwnership || adoptsLocalReprompt { adoptRepromptPreparation(into: claim) }
            // Transfer local preparation before publishing the rotated submission token. An
            // earlier UI refresh would invalidate and discard that still-unadopted preparation.
            runtimeSessionStore.presentation.composerClaimChanged(claim.sourceSession)
            logComposerSubmitClaimAccepted(claim)
        case let .rejected(rejection):
            logRejectedSubmitTarget(target, session: sessions[target.tabID], reason: rejection.diagnosticReason, attempt: attempt)
            resyncAfterRejectedSubmitTarget(target)
        }
        return result
    }

    @discardableResult
    func releaseComposerSubmitClaim(_ claim: AgentComposerSubmitClaim) -> Bool {
        let released = claim.scope.submissions.release(claim)
        logComposerSubmitClaimRelease(claim, accepted: released)
        return released
    }

    func clearComposerDraftIfUnchanged(for claim: AgentComposerSubmitClaim) {
        if claim.scope.executableHost?.workspaceActivation != nil {
            claim.scope.submissions.clearSubmittedDraft(claim)
            return
        }
        let attempt = claim.attempt
        let session = claim.sourceSession
        guard ObjectIdentifier(session) == attempt.sourceTabSessionIdentity,
              session.draftMutationGeneration == claim.draftMutationGeneration,
              session.draftText == attempt.rawDraftSnapshot
        else { return }
        claim.cancellation.oweDraftRestoration(attempt.rawDraftSnapshot)
        storeDraftText(for: attempt.sourceTabID, "")
    }

    func submitTargetRejectionReason(
        _ target: AgentComposerSubmitTarget,
        session: TabSession?,
        validateSubmissionToken: Bool = true
    ) -> String? {
        if hasDetachedClosingPresentation { return "presentation_closed" }
        let liveHasLinkedSession = hasLinkedAgentSession(for: target.tabID)
        let liveSourceAgentSessionID = composerSourceAgentSessionID(tabID: target.tabID, session: session)
        let liveRunState = session?.runState ?? .idle
        let liveRunID = session?.runID
        let liveRunAttemptID = session?.activeRunAttemptID
        let liveInitialStartLocation = initialStartLocationProps(tabID: target.tabID)?.selection

        if let session,
           ObjectIdentifier(session) != target.expectedSourceTabSessionIdentity
        {
            return "source_session_identity_mismatch"
        }
        if session?.restorationAdmissionFailureMessage != nil {
            return "restoration_unavailable"
        }
        if validateSubmissionToken, session?.composerSubmissionToken != target.expectedSubmissionToken {
            return "submission_token_mismatch"
        }
        if workspaceSwitchInFlight, (target.expectedInitialStartLocation ?? .local) == .local {
            return "workspace_switch_in_flight"
        }

        switch target.route {
        case .existingAgentSession:
            guard liveHasLinkedSession else { return "linked_state_mismatch" }
            guard let expectedSourceAgentSessionID = target.expectedSourceAgentSessionID else {
                return "missing_expected_agent_session_id"
            }
            guard liveSourceAgentSessionID == expectedSourceAgentSessionID else {
                return "agent_session_id_mismatch"
            }
            guard liveInitialStartLocation == target.expectedInitialStartLocation else {
                return "initial_start_location_mismatch"
            }
            return nil
        case .createAgentSessionFromSourceTab:
            guard !liveHasLinkedSession else { return "linked_state_mismatch" }
            guard liveSourceAgentSessionID == target.expectedSourceAgentSessionID else {
                return "agent_session_id_mismatch"
            }
            guard liveRunState == target.expectedRunState else {
                return "run_state_mismatch"
            }
            if liveRunState.isActive, target.expectedRunID == nil {
                return "missing_expected_run_id"
            }
            guard liveRunID == target.expectedRunID else {
                return "run_id_mismatch"
            }
            guard liveRunAttemptID == target.expectedRunAttemptID else {
                return "run_attempt_id_mismatch"
            }
            guard liveInitialStartLocation == target.expectedInitialStartLocation else {
                return "initial_start_location_mismatch"
            }
            if liveSourceAgentSessionID != nil || liveRunState.isActive || liveRunID != nil || liveRunAttemptID != nil {
                return "unlinked_source_has_run_identity"
            }
            return nil
        }
    }

    func logRejectedSubmitTarget(
        _ target: AgentComposerSubmitTarget,
        session: TabSession?,
        reason: String,
        attempt: AgentComposerSubmitAttempt? = nil,
        activeAttempt: AgentComposerSubmitAttempt? = nil
    ) {
        let liveSourceAgentSessionID = composerSourceAgentSessionID(tabID: target.tabID, session: session)
        let reportedAttempt = attempt ?? session?.activeComposerSubmitAttempt
        let reportedActiveAttempt = activeAttempt ?? session?.activeComposerSubmitAttempt
        Self.steeringDebugLog(
            "[AgentSubmitTarget] rejected reason=\(reason) attempt=\(reportedAttempt?.id.uuidString ?? "nil") activeClaim=\(reportedActiveAttempt?.id.uuidString ?? "nil") route=\(target.route.rawValue) targetTab=\(target.tabID) expectedRun=\(target.expectedRunID?.uuidString ?? "nil") liveRun=\(session?.runID?.uuidString ?? "nil")"
        )
        #if DEBUG
            perfRecorder.event(
                "agent.submitTarget.rejected",
                tabID: target.tabID,
                fields: [
                    "reason": reason,
                    "attemptID": perfRecorder.shortID(reportedAttempt?.id),
                    "activeClaimID": perfRecorder.shortID(reportedActiveAttempt?.id),
                    "route": target.route.rawValue,
                    "targetTabID": perfRecorder.shortID(target.tabID),
                    "currentTabID": perfRecorder.shortID(currentTabID),
                    "expectedSourceTabSessionIdentity": String(describing: target.expectedSourceTabSessionIdentity),
                    "liveSourceTabSessionIdentity": session.map { String(describing: ObjectIdentifier($0)) } ?? "nil",
                    "expectedSourceAgentSessionID": perfRecorder.shortID(target.expectedSourceAgentSessionID),
                    "liveSourceAgentSessionID": perfRecorder.shortID(liveSourceAgentSessionID),
                    "expectedPersistentBindingSessionID": perfRecorder.shortID(target.expectedPersistentBindingIdentity?.sessionID),
                    "livePersistentBindingSessionID": perfRecorder.shortID(session?.persistentSessionBindingIdentity?.sessionID),
                    "expectedPersistentBindingGeneration": perfRecorder.shortID(target.expectedPersistentBindingIdentity?.generation),
                    "livePersistentBindingGeneration": perfRecorder.shortID(session?.persistentSessionBindingIdentity?.generation),
                    "expectedBindingTransitionGeneration": String(target.expectedBindingTransitionGeneration),
                    "liveBindingTransitionGeneration": session.map { String($0.bindingTransitionGeneration) } ?? "nil",
                    "liveBindingTransitionInProgress": String(session?.bindingTransitionInProgress ?? false),
                    "expectedRunState": target.expectedRunState.rawValue,
                    "liveRunState": session?.runState.rawValue ?? "idle",
                    "expectedRunID": perfRecorder.shortID(target.expectedRunID),
                    "liveRunID": perfRecorder.shortID(session?.runID),
                    "expectedRunAttemptID": perfRecorder.shortID(target.expectedRunAttemptID),
                    "liveRunAttemptID": perfRecorder.shortID(session?.activeRunAttemptID),
                    "expectedSubmissionToken": perfRecorder.shortID(target.expectedSubmissionToken),
                    "liveSubmissionToken": perfRecorder.shortID(session?.composerSubmissionToken)
                ]
            )
        #endif
    }

    private func logComposerSubmitClaimAccepted(_ claim: AgentComposerSubmitClaim) {
        let attempt = claim.attempt
        Self.steeringDebugLog(
            "[AgentSubmitClaim] accepted attempt=\(attempt.id) targetTab=\(attempt.sourceTabID) token=\(attempt.capturedSubmissionToken)"
        )
        #if DEBUG
            perfRecorder.event(
                "agent.submitClaim.accepted",
                tabID: attempt.sourceTabID,
                fields: [
                    "attemptID": perfRecorder.shortID(attempt.id),
                    "sourceTabSessionIdentity": String(describing: attempt.sourceTabSessionIdentity),
                    "capturedSubmissionToken": perfRecorder.shortID(attempt.capturedSubmissionToken),
                    "liveSubmissionToken": perfRecorder.shortID(claim.sourceSession.composerSubmissionToken),
                    "inputRevision": String(attempt.inputRevision),
                    "persistentBindingSessionID": perfRecorder.shortID(claim.sourceSession.persistentSessionBindingIdentity?.sessionID),
                    "persistentBindingGeneration": perfRecorder.shortID(claim.sourceSession.persistentSessionBindingIdentity?.generation),
                    "bindingTransitionGeneration": String(claim.sourceSession.bindingTransitionGeneration),
                    "composerTargetPublishedNil": String(currentTabID != attempt.sourceTabID || ui.composer.props.submitTarget == nil)
                ]
            )
        #endif
    }

    private func logComposerSubmitClaimRelease(_ claim: AgentComposerSubmitClaim, accepted: Bool) {
        let attempt = claim.attempt
        Self.steeringDebugLog(
            "[AgentSubmitClaim] release accepted=\(accepted) attempt=\(attempt.id) targetTab=\(attempt.sourceTabID) activeClaim=\(claim.sourceSession.activeComposerSubmitAttempt?.id.uuidString ?? "nil")"
        )
        #if DEBUG
            perfRecorder.event(
                accepted ? "agent.submitClaim.released" : "agent.submitClaim.releaseSkipped",
                tabID: attempt.sourceTabID,
                fields: [
                    "attemptID": perfRecorder.shortID(attempt.id),
                    "activeClaimID": perfRecorder.shortID(claim.sourceSession.activeComposerSubmitAttempt?.id),
                    "sourceTabSessionIdentity": String(describing: attempt.sourceTabSessionIdentity),
                    "liveSourceTabSessionIdentity": String(describing: ObjectIdentifier(claim.sourceSession)),
                    "currentTabID": perfRecorder.shortID(currentTabID)
                ]
            )
        #endif
    }

    func resyncAfterRejectedSubmitTarget(_ target: AgentComposerSubmitTarget) {
        if let currentTabID {
            syncActiveUIState(tabID: currentTabID, invalidation: [.composer, .runInteraction])
        }
        if currentTabID != target.tabID {
            requestUIRefresh(tabID: target.tabID, urgent: true)
        }
    }

    func oracleToolSettlementCallbacks(tabID: UUID, sessionID: UUID?, runID: UUID?, invocationID: UUID, toolName: String) -> OracleToolSettlementCallbacks? {
        guard let session = sessions[tabID], let sessionID, let runID,
              session.activeAgentSessionID == sessionID, session.runID == runID else { return nil }
        return runService.oracleToolSettlementCallbacks(session: session, invocationID: invocationID, toolName: toolName, isOwnerCurrent: { [weak self, weak session] in
            guard let self, let session else { return false }
            return sessions[tabID] === session
        })
    }

    /// Cancel all active MCP tool executions for a given runID.
    @discardableResult
    func cancelActiveToolsForRun(runID: UUID, reason: String? = nil) -> Int {
        mcpRunToolCanceller(runID, reason)
    }

    // MARK: - Share Thoughts (MCP Tool Support)

    /// Share agent thoughts/reasoning with the user (called by MCP tools)
    /// Adds a thinking-style message to the target tab's chat transcript.
    /// Falls back to the active tab when no explicit tab ID is provided.
    func shareThoughts(_ thoughts: String, title: String? = nil, tabID: UUID? = nil) {
        guard let resolvedTabID = tabID ?? currentTabID else { return }
        let session = session(for: resolvedTabID)
        guard session.operationAdmissionFailureMessage == nil else { return }

        let displayText = if let title, !title.isEmpty {
            "**\(title)**\n\n\(thoughts)"
        } else {
            thoughts
        }

        let thinkingItem = AgentChatItem.thinking(displayText, sequenceIndex: session.nextSequenceIndex)
        session.appendItem(thinkingItem)
        updateBindingsFromSession(session)
        persistenceRuntime.scheduleSave(for: resolvedTabID)
    }

    func shareThoughts(
        _ thoughts: String,
        title: String? = nil,
        target: AgentSessionLifecycleAuthority.MutationTarget
    ) throws {
        _ = try requireCurrentAgentSessionLifecycleTarget(target, intent: .shareThoughts)
        if let session = sessions[target.tabID], let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        shareThoughts(thoughts, title: title, tabID: target.tabID)
    }

    // MARK: - Wait for Instruction (MCP Tool Support)

    static func shouldHideAgentToolFromTranscript(_ name: String?) -> Bool {
        AgentTranscriptIO.shouldHideToolFromTranscript(name)
    }

    /// Wait for the user to provide the next instruction (called by MCP tools)
    func waitForNextUserInstruction(
        tabID: UUID,
        prompt: String? = nil,
        timeoutSeconds: TimeInterval? = nil,
        lifecycleTarget: AgentSessionLifecycleAuthority.MutationTarget? = nil
    ) async throws -> UserInstructionResponse {
        let original = session(for: tabID)
        guard let sessionID = original.activeAgentSessionID,
              let writer = try? runtimeWriter(sessionID: sessionID),
              writer.scope === runtimeSessionStore, writer.session === original
        else {
            throw MCPError.invalidParams("The Agent session is unavailable for its instruction wait.")
        }
        let bindingToken = original.currentRestorationBindingToken
        let session = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: true)
        guard sessions[tabID] === original, session === original,
              session.currentRestorationBindingToken == bindingToken
        else {
            throw MCPError.invalidParams("The Agent session changed while preparing to wait.")
        }
        if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        if let lifecycleTarget {
            _ = try requireCurrentAgentSessionLifecycleTarget(
                lifecycleTarget,
                intent: .waitForInstruction
            )
        }

        guard case let .success(command) = writer.admitCommand() else {
            throw MCPError.invalidParams("The Agent session changed while preparing to wait.")
        }
        try linkExecutionRuntime.replacePriorInstructionWait(command: command)
        guard command.isCurrent else { throw MCPError.invalidParams("The Agent session changed while replacing its wait.") }
        let waitID = UUID()

        // Check for queued instructions first
        if !session.pendingInstructions.isEmpty {
            let queuedText = session.pendingInstructions.removeFirst()
            let inputFence = AgentRunStartStopFence(session: session)
            var returnedInstruction = false
            defer {
                // Dequeue owns this original input until physical return, including both
                // augmentation and optional Read proof. Never restore into a rebound payload.
                if !returnedInstruction, sessions[session.tabID] === session,
                   inputFence.binding == session.persistentSessionBindingIdentity
                {
                    if inputFence.permitsStart(of: session) {
                        session.pendingInstructions.insert(queuedText, at: 0)
                        session.isDirty = true
                    } else if let draft = queuedText.localDraftText {
                        restoreComposerDraft(
                            tabID: session.tabID, text: draft,
                            message: "Restored local queued instruction after refused preparation",
                            strategy: .prependAlways
                        )
                    }
                }
            }
            let text = await augmentUserMessageForProviderSend(
                queuedText.providerText,
                agent: session.selectedAgent,
                session: session,
                skipsSlashExpansion: queuedText.skipsSlashExpansion
            )
            guard command.isCurrent, sessions[tabID] === session, session.currentRestorationBindingToken == bindingToken,
                  session.operationAdmissionFailureMessage == nil
            else {
                throw MCPError.invalidParams("The Agent session changed while preparing its queued instruction.")
            }
            // The queue stored undecorated text; this is the immediate-continuation variant of the
            // waiting-instruction dispatch, so it renders the membership revision that is current
            // now. Returning the response *is* the acceptance boundary here: the provider consumes it
            // as this wait's result with no further failure point.
            let dispatchID = AgentSessionLinkPromptDispatchID.waitingContinuation(waitID: waitID)
            let monitoring = linkExecutionRuntime.agentSessionLinkDecoratedProviderText(text, session: session, dispatchID: dispatchID)
            let proof = await linkExecutionRuntime.agentSessionLinkProveProviderInput(for: session, claim: monitoring.claim)
            guard command.isCurrent else { throw CancellationError() }
            if monitoring.claim?.localInput != nil {
                guard !Task.isCancelled, sessions[session.tabID] === session, inputFence.permitsStart(of: session) else { throw CancellationError() }
                if let lifecycleTarget {
                    _ = try requireCurrentAgentSessionLifecycleTarget(lifecycleTarget, intent: .waitForInstruction)
                }
            }
            // This immediate return genuinely bypasses the installed continuation's handoff.
            let released = linkExecutionRuntime.agentSessionLinkHandoffProviderInput(for: session, dispatchID: dispatchID, claim: monitoring.claim, proof: proof)
            guard !released.mustAbortDispatch else { throw CancellationError() }
            let response = UserInstructionResponse(text: released.text(text), timedOut: false, elapsedSeconds: 0)
            linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(released.claim)
            returnedInstruction = true
            return response
        }

        // Compose the existing cancellation owner now; a timeout must not need a live VM to
        // lazily create execution services, including for an otherwise unowned instruction wait.
        if timeoutSeconds != nil { _ = runService }
        return try await linkExecutionRuntime.waitForInstruction(
            command: command, waitID: waitID, prompt: prompt, timeoutSeconds: timeoutSeconds
        )
    }

    func waitForNextUserInstruction(
        target: AgentSessionLifecycleAuthority.MutationTarget,
        prompt: String? = nil,
        timeoutSeconds: TimeInterval? = nil
    ) async throws -> UserInstructionResponse {
        try await waitForNextUserInstruction(
            tabID: target.tabID,
            prompt: prompt,
            timeoutSeconds: timeoutSeconds,
            lifecycleTarget: target
        )
    }

    // MARK: - Ask User Question (MCP Tool Support)

    /// Legacy single-question adapter retained until the public MCP ask_user schema migrates.
    func askUserQuestion(
        tabID: UUID,
        question: String,
        options: [String]? = nil,
        context: String? = nil,
        multiSelect: Bool = false,
        timeoutSeconds: TimeInterval = ContextBuilderDefaults.questionTimeoutSeconds
    ) async throws -> UserQuestionResponse {
        let questionID = "response"
        let interaction = AgentAskUserInteraction(
            title: "Question",
            context: context,
            timeoutSeconds: timeoutSeconds,
            questions: [
                AgentAskUserQuestion(
                    id: questionID,
                    question: question,
                    options: (options ?? []).map { AgentAskUserOption(label: $0) },
                    allowsMultiple: multiSelect,
                    allowsCustom: true
                )
            ]
        )
        let response = try await askUser(tabID: tabID, interaction: interaction)
        if response.timedOut {
            return .timeout(elapsedSeconds: response.elapsedSeconds)
        }
        if response.skipped {
            return .skipped(elapsedSeconds: response.elapsedSeconds)
        }
        let answer = response.answersByQuestionID[questionID]
        if answer?.skipped == true {
            return .skipped(elapsedSeconds: response.elapsedSeconds)
        }
        return .answered(answer?.answers.joined(separator: "\n") ?? "", elapsedSeconds: response.elapsedSeconds)
    }

    func canPresentAskUserInteraction(tabID: UUID) -> Bool {
        guard let session = sessions[tabID], let sessionID = session.activeAgentSessionID,
              let writer = try? runtimeWriter(sessionID: sessionID) else { return false }
        // Loading may still be needed; availability requires a stable owner, not completed hydration.
        return writer.scope === runtimeSessionStore && writer.session === session && !runtimeSessionStore.isRetiring
    }

    func askUserInteraction(
        tabID: UUID,
        interaction: AgentAskUserInteraction
    ) async throws -> AgentAskUserResponse {
        try await askUser(tabID: tabID, interaction: interaction)
    }

    func askUserInteraction(
        target: AgentSessionLifecycleAuthority.MutationTarget,
        interaction: AgentAskUserInteraction,
        preparePresentation: (@MainActor (AgentSessionRuntimeStore.Command) async throws -> Void)? = nil
    ) async throws -> AgentAskUserResponse {
        try await askUser(
            tabID: target.tabID,
            interaction: interaction,
            lifecycleTarget: target,
            preparePresentation: preparePresentation
        )
    }

    func askUser(
        tabID: UUID,
        interaction: AgentAskUserInteraction,
        lifecycleTarget: AgentSessionLifecycleAuthority.MutationTarget? = nil,
        preparePresentation: (@MainActor (AgentSessionRuntimeStore.Command) async throws -> Void)? = nil
    ) async throws -> AgentAskUserResponse {
        try Task.checkCancellation()
        let original = session(for: tabID)
        guard let sessionID = original.activeAgentSessionID,
              let writer = try? runtimeWriter(sessionID: sessionID),
              writer.scope === runtimeSessionStore, writer.session === original
        else {
            throw MCPError.invalidParams("The Agent session is unavailable for its question.")
        }
        let bindingToken = original.currentRestorationBindingToken
        let session = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: true)
        try Task.checkCancellation()
        guard sessions[tabID] === original, session === original,
              session.currentRestorationBindingToken == bindingToken
        else {
            throw MCPError.invalidParams("The Agent session changed while preparing its question.")
        }
        if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        if let lifecycleTarget {
            _ = try requireCurrentAgentSessionLifecycleTarget(lifecycleTarget, intent: .askUser)
        }
        guard case let .success(command) = writer.admitCommand() else {
            throw MCPError.invalidParams("The Agent session changed while preparing its question.")
        }
        if let preparePresentation {
            // Sample management after hydration. The reveal can suspend while switching tabs.
            try await preparePresentation(command)
            try Task.checkCancellation()
            if let lifecycleTarget {
                _ = try requireCurrentAgentSessionLifecycleTarget(lifecycleTarget, intent: .askUser)
            }
        }
        return try await interactionRuntime.askUser(command: command, interaction: interaction)
    }

    #if DEBUG
        func test_settleRejectedACPSteeringSubmission(
            id: UUID, session: TabSession, stopFence: AgentRunStartStopFence
        ) {
            runService.settleRejectedACPSteeringSubmission(id: id, session: session, stopFence: stopFence)
        }

        func test_submitWaitingClaudeAttachment(
            session: TabSession,
            text: String,
            attachment: AgentFileAttachment
        ) -> UserTurnSubmissionResult {
            submitPreparedUserTurn(
                tabID: session.tabID, session: session, trimmedText: text,
                attachmentsToSend: [attachment], taggedFilesToSend: [], activeWorkflow: nil
            )
        }

        func test_resumeStaleACPFlush(
            session: TabSession, runID: UUID, runAttemptID: UUID, stopFence: AgentRunStartStopFence
        ) {
            runService.test_resumeStaleACPFlush(
                session: session, runID: runID, runAttemptID: runAttemptID, stopFence: stopFence
            )
        }

        func test_requeueDequeuedACPSteeringAfterStop(
            _ instructions: [TabSession.ACPSteeringInstruction],
            session: TabSession, stopFence: AgentRunStartStopFence
        ) {
            runService.test_requeueDequeuedACPSteeringAfterStop(
                instructions, session: session, stopFence: stopFence
            )
        }
    #endif

    @discardableResult
    func prepareAgentRunCancellation(
        session: TabSession,
        intent: DomainAgentRunCancellationIntent,
        origin: AgentModeRunService.CancellationOrigin
    ) -> (@MainActor () async -> Void)? {
        interactionRuntime.prepareRunCancellation(session: session, intent: intent, origin: origin, links: linkExecutionRuntime)
    }

    // MARK: - Helpers

    func buildInitialThreadMessageIfNeeded(
        tabID: UUID,
        session: TabSession,
        initialMessage: String,
        assumeFreshProvider: Bool = false
    ) async -> String {
        await providerInputRuntime.buildInitialThreadMessageIfNeeded(
            session: session, initialMessage: initialMessage, assumeFreshProvider: assumeFreshProvider,
            input: { self.captureInitialThreadInput(tabID: tabID, workspace: self.providerWorkspaceSource(tabID: tabID, session: session)) },
            isCurrent: { true }
        )
    }

    private func buildInitialThreadContextBlock(tabID: UUID) async -> String? {
        let context = await initialThreadContext(tabID: tabID, session: sessions[tabID])
        let block = AgentSessionProviderInputRuntime.composeInitialThreadMessage(
            initialMessage: "",
            fileTree: context.fileTree,
            promptText: context.promptText
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !block.isEmpty else { return nil }
        return block
    }

    private func initialThreadContext(tabID: UUID, session: TabSession?) async -> (fileTree: String, promptText: String?) {
        guard let input = captureInitialThreadInput(tabID: tabID, workspace: providerWorkspaceSource(tabID: tabID, session: session)) else {
            return ("", nil)
        }
        return await providerInputRuntime.initialThreadContext(input)
    }

    /// Capture presentation-owned prompt/selection values only; no provider input work or session mutation.
    func captureInitialThreadInput(
        tabID: UUID, workspace: AgentSessionProviderInputRuntime.WorkspaceSource?
    ) -> AgentSessionProviderInputRuntime.InitialThreadInput? {
        guard let promptManager, let workspace else { return nil }
        let isActiveTab = tabID == currentTabID
        if isActiveTab {
            workspaceManager?.publishActiveComposeTabSnapshot(commitToMemory: true)
        }
        let tabState = workspaceManager?.composeTab(with: tabID)
        let promptText = isActiveTab ? promptManager.promptText : tabState?.promptText
        let selection = tabState?.selection ?? StoredSelection()
        return .init(workspace: workspace, selection: selection, promptText: promptText)
    }

    nonisolated static func composeClaudeResumeRecoveryHandoffPayload(
        sourceTabName: String, sourceAgentName: String, transcriptXML: String,
        initialThreadContextBlock: String?, deliveryID: String
    ) -> String {
        AgentSessionHandoffRuntime.composeResumeRecoveryPayload(
            sourceTabName: sourceTabName, sourceAgentName: sourceAgentName,
            transcriptXML: transcriptXML, initialThreadContextBlock: initialThreadContextBlock,
            deliveryID: deliveryID
        )
    }

    nonisolated static func composeSessionHandoffPayload(
        sourceTabName: String,
        sourceAgentName: String,
        sourceModelName: String,
        fileContentsBlock: String?,
        transcriptXML: String,
        deliveryID: String
    ) -> String {
        let trimmedFileContentsBlock = fileContentsBlock?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTranscriptXML = transcriptXML.trimmingCharacters(in: .whitespacesAndNewlines)

        var payloadSections: [String] = []
        if let trimmedFileContentsBlock,
           !trimmedFileContentsBlock.isEmpty
        {
            payloadSections.append(trimmedFileContentsBlock)
        }
        return AgentSessionHandoffRuntime.forkedSessionEnvelope(
            sourceTabName: sourceTabName, deliveryID: deliveryID,
            introduction: "You are continuing a session started with \(sourceAgentName) (\(sourceModelName)). Below is a snapshot of the file system state analyzed by that agent, along with the exchange made with the user up until this point.",
            sections: payloadSections, transcriptXML: trimmedTranscriptXML
        )
    }

    func notifyAgentTurnComplete(for session: TabSession) {
        guard let state = attentionNotificationState(for: session, includeInteraction: false) else { return }
        NotificationService.shared.agentNotifications.postTurnOutcome(
            .completed(preview: latestAssistantPreviewText(in: session)),
            for: state
        )
    }

    func notifyAgentTurnFailed(for session: TabSession, errorText: String?) {
        guard let state = attentionNotificationState(for: session, includeInteraction: false) else { return }
        NotificationService.shared.agentNotifications.postTurnOutcome(.failed(message: errorText), for: state)
    }

    private func latestAssistantPreviewText(in session: TabSession) -> String? {
        AgentTranscriptIO.latestAssistantPreviewText(from: session.transcript)
    }

    /// Check if a tab has an active agent run
    func isTabRunning(_ tabID: UUID) -> Bool {
        tabsWithActiveAgentRun.contains(tabID)
    }

    func runState(for tabID: UUID) -> AgentSessionRunState {
        sessions[tabID]?.runState ?? .idle
    }

    func isTabWaiting(_ tabID: UUID) -> Bool {
        guard let session = sessions[tabID] else { return false }
        return session.runState == .waitingForUser || session.runState == .waitingForQuestion || session.runState == .waitingForApproval
    }

    /// Get pending structured ask_user interaction for a tab (for UI)
    func pendingAskUser(for tabID: UUID?) -> AgentAskUserPendingState? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.uiPendingAskUser
    }

    /// Legacy single-question snapshot shim retained for tests and old call sites during migration.
    func pendingQuestion(for tabID: UUID?) -> DiscoveryQuestion? {
        pendingAskUser(for: tabID)?.legacyDiscoveryQuestion
    }

    func pendingUserInputRequest(for tabID: UUID?) -> AgentRequestUserInputRequest? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.uiPendingUserInputRequest
    }

    func pendingApproval(for tabID: UUID?) -> AgentApprovalRequest? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.uiPendingApproval
    }

    func pendingCodexHookReview(for tabID: UUID?) -> AgentCodexHookReviewRequest? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.uiPendingCodexHookReview
    }

    func pendingPermissionsRequest(for tabID: UUID?) -> AgentPermissionsRequest? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.uiPendingPermissionsRequest
    }

    func pendingMCPElicitationRequest(for tabID: UUID?) -> AgentMCPElicitationRequest? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.uiPendingMCPElicitationRequest
    }

    func pendingApplyEditsReview(for tabID: UUID?) -> PendingApplyEditsReview? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.uiPendingApplyEditsReview
    }
}

extension AgentModeViewModel {
    func closeOracleBackgroundWindowAdmission() {
        runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).closeOracleBackgroundAdmission()
    }

    func joinOracleBackgroundWindowDrain() async {
        await runtimeSessionStore.interactions(routeID: runtimeHost.routeID, approvalStore: applyEditsApprovalStore).joinOracleBackgroundDrain()
    }
}

extension MCPPhysicalOracleToolService {
    func backgroundCaller(args: [String: Value], invocation: ToolInvocationContext, tool: String) async throws -> OracleBackgroundCaller? {
        guard let connectionID = invocation.connectionID, await liveRunPurpose(connectionID) == .agentModeRun else { return nil }
        guard let context = try? await requireCurrentTabContext(tool),
              let tabID = try? await resolveTabIDForAgentMode(args, connectionID),
              let window = try? requireTargetWindow()
        else { return nil }
        guard context.tabID == tabID, let workspaceID = context.workspaceID,
              window.workspaceManager.activeWorkspaceID == workspaceID,
              let sessionID = context.activeAgentSessionID, let runID = context.runID,
              let session = window.agentModeViewModel.session(for: tabID, createIfNeeded: false),
              session.activeAgentSessionID == sessionID, session.runID == runID,
              session.permitsBoundOperationAndSave, !session.bindingTransitionInProgress,
              let binding = session.persistentSessionBindingIdentity,
              session.authoritativeHydratedBinding == binding,
              session.authoritativeHydratedBindingTransitionGeneration == session.bindingTransitionGeneration
        else { return nil }
        let owner = OracleBackgroundInvocationRegistry.Owner(workspaceID: workspaceID, binding: binding)
        return OracleBackgroundCaller(session: session, owner: owner, runID: runID, bindingTransitionGeneration: session.bindingTransitionGeneration, stopFence: .init(session: session)) {
            !window.isClosing && !WindowStatesManager.shared.isTerminating && !window.workspaceManager.isSwitchingWorkspace
                && !session.bindingTransitionInProgress && !session.worktreeBindingTransitionInProgress && !session.isChangingExecutionLocation
                && !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: owner.binding.sessionID)
                && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: owner.binding.sessionID)
                && window.workspaceManager.activeWorkspaceID == owner.workspaceID
                && window.agentModeViewModel.session(for: owner.binding.tabID, createIfNeeded: false) === session
                && session.persistentSessionBindingIdentity == owner.binding
        }
    }
}

extension OracleBackgroundCaller {
    init(
        session: AgentTabSession,
        owner: OracleBackgroundInvocationRegistry.Owner,
        runID: UUID,
        bindingTransitionGeneration: UInt64,
        stopFence: AgentRunStartStopFence,
        settled: @escaping @MainActor @Sendable () -> Void = {},
        validate: @escaping @MainActor () -> Bool
    ) {
        let attempt = session.activeRunAttemptID
        let current: @MainActor () -> Bool = {
            validate() && session.runID == runID && session.activeRunAttemptID == attempt && stopFence.permitsStart(of: session)
        }
        self.init(owner: owner, runID: runID, validate: current, bindingIsCurrent: validate, admitsStart: {
            current() && session.bindingTransitionGeneration == bindingTransitionGeneration && session.runState.isActive
        }, installStopOwner: {
            if let previous = session.oracleBackgroundOwner, previous != owner,
               !OracleBackgroundInvocationRegistry.shared.isDrained(previous) { return false }
            session.oracleBackgroundOwner = owner
            return true
        }, settled: settled)
    }
}
