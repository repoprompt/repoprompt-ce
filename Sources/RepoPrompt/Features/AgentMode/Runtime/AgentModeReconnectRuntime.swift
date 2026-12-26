import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts

@MainActor
enum AgentModeReconnectRuntime {
    /// An open menu can survive a rebind, process replacement, or even a complete warm turn.
    struct Target: Equatable {
        let writer: AgentSessionRuntimeStore.WriterIdentity
        let provider: AgentProviderKind
        let controller: ObjectIdentifier
        let runID: UUID?
        let terminalID: UUID?
        let stopFence: AgentRunStartStopFence

        @MainActor
        init?(_ command: AgentSessionRuntimeStore.Command) {
            let session = command.writer.session
            guard command.isCurrent, session.provider == nil else { return nil }
            if let acp = session.acpController, session.selectedAgent.acpProviderID == acp.providerID,
               session.claudeController == nil, session.codexController == nil
            {
                controller = ObjectIdentifier(acp)
            } else if let claude = session.claudeController, session.selectedAgent.usesClaudeNativeRuntime,
                      session.acpController == nil, session.codexController == nil
            {
                controller = ObjectIdentifier(claude)
            } else if let codex = session.codexController, session.selectedAgent == .codexExec,
                      session.acpController == nil, session.claudeController == nil
            {
                controller = ObjectIdentifier(codex)
            } else {
                return nil
            }
            writer = command.identity
            provider = session.selectedAgent
            runID = session.runID
            terminalID = session.lastTerminalCommitRevision?.commitID
            stopFence = AgentRunStartStopFence(session: session)
        }
    }

    static func canReconnect(
        _ target: Target,
        command: AgentSessionRuntimeStore.Command,
        runService: AgentModeRunService,
        owning claim: AgentSessionComposerSubmitClaim? = nil
    ) -> Bool {
        let scope = command.writer.scope
        let session = command.writer.session
        guard scope.execution === runService, Target(command) == target,
              scope.handoff.providerSwitchMutation == nil,
              scope.handoff.providerSwitchTransitionAdmission(session, ownsComposerClaim: claim != nil).isAdmissible(forcing: false),
              session.activeRunLiveness == nil, !session.hasBindingBlockingInteraction,
              session.pendingSupersedingTurnCompletions == 0, session.claudeSteeringFlushTask == nil,
              session.acpSteeringFlushTask == nil, !session.hasActiveClaudeCooperativeSettlementHolds(),
              session.codexNativeToolLiveness.inFlight.isEmpty, session.codexPendingTurnKind == nil,
              !runService.dependencies.codexCoordinator.hasCodexStartupClaim(for: session),
              runService.dependencies.codexCoordinator.pendingCodexStartsByTabID[session.tabID] == nil,
              session.codexAuthoritativeActiveTurn == nil, session.codexAnonymousActiveTurn == nil,
              session.codexPendingSteerLifecycleReconciliation == nil, session.codexPendingAuthRetryTurn == nil,
              session.codexFallbackHookGateOwnerBlocker == nil, session.codexFallbackSuccessorRetryTask == nil,
              session.codexFallbackSuccessorDispatchTask == nil else { return false }
        if let runID = session.runID,
           runService.dependencies.activeAgentRunWaitQuery(runID)
           || scope.executableHost?.route.toolExecutionRuntime.hasActiveToolExecutions(runID: runID) == true
        {
            return false
        }
        if let listener = runService.dependencies.claudeCoordinator.controllerListeners[session.tabID],
           listener.isBusy || listener.adoptionTask != nil || !listener.pendingApprovalIDs.isEmpty { return false }
        guard let claim else { return !session.isComposerSubmissionInFlight }
        return claim.command?.identity == target.writer && scope.submissions.isCurrent(claim)
    }

    /// Unlike Stop, reconnect publishes no terminal event and never consumes queued work. The
    /// caller holds the existing submit claim until the exact detached resources have drained.
    static func reconnect(
        _ target: Target,
        runService: AgentModeRunService,
        claim: AgentSessionComposerSubmitClaim,
        presentationCurrent: () -> Bool
    ) async -> Bool {
        guard let command = claim.command else { return false }
        let session = command.writer.session
        func current() -> Bool {
            !Task.isCancelled && presentationCurrent()
                && canReconnect(target, command: command, runService: runService, owning: claim)
        }
        guard current() else { return false }
        if let controller = session.acpController {
            guard let retirement = await controller.claimIdleRetirement(), current(),
                  session.acpController === controller, retirement.commit() else { return false }
            session.acpController = nil
            AgentModeProcessRunIdentity.clearProcessRunID(for: session)
            await controller.shutdown()
            return true
        }
        if let controller = session.claudeController {
            guard let idle = await controller.claimIdleRetirement(), current(),
                  session.claudeController === controller, idle.claim.commit() else { return false }
            let claude = runService.dependencies.claudeCoordinator
            guard let detached = claude.detachClaudeController(
                controller, from: session, removeToolTracking: true, preservingAttemptEvents: false
            ) else { return false }
            AgentModeProcessRunIdentity.clearProcessRunID(for: session)
            _ = claude.updateProviderSessionIDIfNeeded(idle.sessionID, for: session)
            await claude.retireClaudeController(detached, for: session, captureProviderSessionID: false)
        } else if let controller = session.codexController {
            do {
                try await AgentSessionWorktreeRuntime.requireIdleProvider(session)
            } catch {
                // An unreadable Codex thread cannot be proven idle.
                return false
            }
            guard current(), session.codexController === controller else { return false }
            let codex = runService.dependencies.codexCoordinator
            // A stopped first turn may have a live thread but no assistant rows.
            // Use the same mandatory resume as a context-window edit.
            let required = session.codexWindowResumeCandidateThreadID
            guard !controller.hasActiveThread || required != nil else { return false }
            if let required, session.codexWindowResumeThreadID != required {
                session.codexWindowResumeThreadID = required
                // Invalidation schedules the save when it first sets the reconnect flag.
                if session.codexNeedsReconnect {
                    session.isDirty = true
                    codex.persistenceRuntime?.scheduleSave(for: session)
                }
            }
            codex.cancelCodexThreadNameSync(for: session.tabID)
            let tracking = codex.toolTrackingByTabID.removeValue(forKey: session.tabID)
            guard codex.invalidateCodexControllerForReconnect(
                session: session, expectedController: controller, source: "manual-reconnect",
                preserveFallbackQueue: true, beforeShutdown: { await tracking?.stopTracking() }
            ) else { return false }
            await codex.codexControllerRetirementReceipt(for: controller)?.waitForCompletion()
        } else {
            return false
        }
        return true
    }
}
