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
    static let defaultDelayNanos: UInt64 = 300_000_000_000

    private static let logger = Logger(subsystem: "com.repoprompt.agents", category: "ClaudeIdleLifecycle")

    let tasksByTabID = PerKeyTaskStore<UUID>()
    private let delayNanos: UInt64

    init(delayNanos: UInt64 = defaultDelayNanos) {
        self.delayNanos = delayNanos
    }

    deinit {
        tasksByTabID.cancelAll()
    }

    func scheduleIfNeeded(
        for session: AgentTabSession,
        reason: String,
        coordinator: ClaudeAgentModeCoordinator
    ) {
        guard canSchedule(for: session, coordinator: coordinator) else {
            cancel(for: session.tabID)
            return
        }
        cancel(for: session.tabID)
        let tabID = session.tabID
        let delay = delayNanos
        let registration = UUID()
        Self.logger.debug(
            "Scheduled Claude idle shutdown tabID=\(tabID.uuidString, privacy: .public) delayNanos=\(delay) reason=\(reason, privacy: .public)"
        )
        tasksByTabID.set(
            tabID,
            registration: registration,
            task: Task { [weak self, weak coordinator, weak session] in
                try? await Task.sleep(nanoseconds: delay)
                guard let self else { return }
                defer { self.tasksByTabID.remove(tabID, matching: registration) }
                guard !Task.isCancelled, let coordinator, let session else { return }
                guard canSchedule(for: session, coordinator: coordinator),
                      let controller = session.claudeController
                else {
                    return
                }
                guard let idle = await controller.claimIdleRetirement() else { return }
                guard !Task.isCancelled,
                      canSchedule(for: session, coordinator: coordinator),
                      coordinator.sessionOwnsClaudeController(controller, for: session)
                else {
                    return
                }
                guard let resumeSessionID = Self.normalizedResumeSessionID(idle.sessionID)
                    ?? Self.normalizedResumeSessionID(session.providerSessionID)
                else {
                    return
                }
                guard idle.claim.commit() else { return }
                let runID = session.runID
                let cleanup = coordinator.controllerListeners[session.tabID]?.routingCleanup as? AgentSessionRuntimeHost.RunRoutingCleanup
                guard let detached = coordinator.detachClaudeController(
                    controller,
                    from: session,
                    removeToolTracking: true,
                    preservingAttemptEvents: false
                ) else {
                    return
                }
                AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                _ = coordinator.updateProviderSessionIDIfNeeded(resumeSessionID, for: session)
                Self.logger.info(
                    "Retiring idle Claude process tabID=\(tabID.uuidString, privacy: .public) reason=\(reason, privacy: .public)"
                )
                await coordinator.retireClaudeController(detached, for: session, captureProviderSessionID: false)
                if let runID, let cleanup {
                    await coordinator.cleanupAdoptedRun(session: session, runID: runID, cleanup: cleanup)
                }
                coordinator.hostCapabilities.requestUIRefresh(session, false)
            }
        )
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
        guard session.selectedAgent.usesClaudeNativeRuntime,
              session.claudeController != nil,
              coordinator.hostCapabilities.isSessionCurrent(session),
              !session.runState.isActive,
              session.activeRunOwnership == nil,
              !session.bindingTransitionInProgress,
              session.pendingApprovals.isEmpty,
              !session.hasPendingQuestionUI,
              session.pendingPermissionsRequest == nil,
              session.pendingApplyEditsReview == nil,
              session.pendingWorktreeMergeReview == nil,
              session.pendingClaudeSteeringInstructions.isEmpty,
              session.pendingInstructions.isEmpty,
              !session.mcpFollowUpRunPending,
              !coordinator.hasPendingProviderAdoption(for: session),
              coordinator.controllerListeners[session.tabID]?.subscription == nil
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
