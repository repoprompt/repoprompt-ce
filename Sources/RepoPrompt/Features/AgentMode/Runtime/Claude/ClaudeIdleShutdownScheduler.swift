import Foundation
import OSLog
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime

/// Owns the per-tab idle retirement timer for native Claude processes.
///
/// Mirrors Codex's 5-minute idle reaper while using `claimIdleRetirement()` so concurrent
/// user or provider work always wins atomically and conversations without a resumable
/// `providerSessionID` are never torn down.
@MainActor
final class ClaudeIdleShutdownScheduler {
    nonisolated static let defaultDelayNanos: UInt64 = 300_000_000_000

    private static let logger = Logger(subsystem: "com.repoprompt.agents", category: "ClaudeIdleLifecycle")

    let tasksByTabID = PerKeyTaskStore<UUID>()
    private let delayNanos: UInt64

    init(delayNanos: UInt64 = defaultDelayNanos) {
        self.delayNanos = delayNanos
    }

    deinit {
        tasksByTabID.cancelAll()
    }

    @discardableResult
    func scheduleIfNeeded(
        for session: AgentTabSession,
        reason: String,
        coordinator: ClaudeAgentModeCoordinator
    ) -> Task<Void, Never>? {
        guard coordinator.hostCapabilities.isSessionCurrent(session) else { return nil }
        let tabID = session.tabID
        guard let controller = session.claudeController, canSchedule(for: session, coordinator: coordinator) else {
            cancel(for: tabID)
            return nil
        }
        let runID = session.runID
        let binding = session.persistentSessionBindingIdentity
        let generation = session.bindingTransitionGeneration
        let epoch = coordinator.currentClaudeRuntimeEpoch(for: session)
        let installation = coordinator.controllerListeners[tabID]?.installationWitness
        let delay = delayNanos
        let registration = UUID()
        Self.logger.debug(
            "Scheduled Claude idle shutdown tabID=\(tabID.uuidString, privacy: .public) delayNanos=\(delay) reason=\(reason, privacy: .public)"
        )
        let task = Task { [weak self, weak coordinator, weak session, weak controller] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self else { return }
            defer { self.tasksByTabID.remove(tabID, matching: registration) }
            guard let coordinator, let session, let controller else { return }

            @MainActor func stillIdle() -> Bool {
                !Task.isCancelled && session.runID == runID
                    && session.bindingTransitionGeneration == generation
                    && session.persistentSessionBindingIdentity == binding
                    && coordinator.sessionOwnsClaudeController(controller, for: session)
                    && coordinator.controllerListeners[tabID]?.installationWitness == installation
                    && coordinator.currentClaudeRuntimeEpoch(for: session) == epoch
                    && self.canSchedule(for: session, coordinator: coordinator)
            }
            // A stored ID can still name a rejected resume while a fresh controller is
            // starting. Only the live process can vouch for the conversation we retire.
            guard stillIdle(), let idle = await controller.claimIdleRetirement(), stillIdle(),
                  let resumeSessionID = Self.normalizedResumeSessionID(idle.sessionID),
                  tasksByTabID.remove(tabID, matching: registration), idle.claim.commit()
            else { return }
            let cleanup = coordinator.controllerListeners[tabID]?.routingCleanup as? AgentSessionRuntimeHost.RunRoutingCleanup
            guard let detached = coordinator.detachClaudeController(
                controller, from: session, removeToolTracking: true, preservingAttemptEvents: false
            ) else { return }
            if let runID { session.clearRunID(ifCurrent: runID) }

            // Register before yielding so the next send and tab teardown both join
            // this process's exit. Never interrupt an idle turn or recapture its ID.
            let retirement = coordinator.lifecycleState.beginResumeTransfer(
                for: tabID, contextEpoch: detached.contextEpoch, captureProviderSessionID: false
            ) {
                await detached.controller.shutdown()
                await coordinator.stopToolTracking(detached, for: session)
                if let runID, let cleanup {
                    await coordinator.cleanupAdoptedRun(session: session, runID: runID, cleanup: cleanup)
                }
                return NativeAgentRuntimeSessionRef(sessionID: resumeSessionID)
            }
            coordinator.lifecycleState.retainWithdrawnProviderRetirement(retirement, tabID: tabID)
            _ = coordinator.updateProviderSessionIDIfNeeded(resumeSessionID, for: session)
            Self.logger.info(
                "Retiring idle Claude process tabID=\(tabID.uuidString, privacy: .public) reason=\(reason, privacy: .public)"
            )
            coordinator.hostCapabilities.requestUIRefresh(session, false)
            await coordinator.awaitPendingClaudeResumeTransferIfNeeded(for: session)
        }
        tasksByTabID.set(tabID, registration: registration, task: task)
        return task
    }

    func cancel(for tabID: UUID) {
        tasksByTabID.cancel(tabID)
    }

    func cancelAll() {
        tasksByTabID.cancelAll()
    }

    private func canSchedule(
        for session: AgentTabSession,
        coordinator: ClaudeAgentModeCoordinator
    ) -> Bool {
        let listener = coordinator.controllerListeners[session.tabID]
        guard session.selectedAgent.usesClaudeNativeRuntime,
              coordinator.hostCapabilities.isSessionCurrent(session),
              !session.runState.isActive,
              session.activeRunOwnership == nil,
              !session.bindingTransitionInProgress,
              !session.terminalCommitInProgress,
              !session.isComposerSubmissionInFlight,
              !session.oversight.pendingAutoWakeOwnsTransportBoundary,
              session.selfCompactAdmissionPendingID == nil,
              !session.hasBindingBlockingInteraction,
              session.pendingSupersedingTurnCompletions == 0,
              session.claudeSteeringFlushTask == nil,
              !session.hasActiveClaudeCooperativeSettlementHolds(),
              session.pendingClaudeSteeringInstructions.isEmpty,
              session.pendingInstructions.isEmpty,
              !session.mcpFollowUpRunPending,
              !coordinator.hasPendingProviderAdoption(for: session),
              !coordinator.hasPendingResumeTransfer(for: session),
              listener?.runtimeFailure == nil, listener?.isCurrent() != false,
              listener?.subscription == nil, listener?.pendingApprovalIDs.isEmpty != false
        else {
            return false
        }
        if let runID = session.runID {
            guard !coordinator.hasActiveChildAgentRunWaits(runID),
                  !coordinator.mcpRunActivity(runID).hasActiveTools
            else {
                return false
            }
        }
        return true
    }

    private static func normalizedResumeSessionID(_ candidate: String?) -> String? {
        guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }
}
