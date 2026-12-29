import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime

package enum ClaudeNativeSessionIntent: Equatable {
    case runAttempt(ownership: AgentRunOwnership, runID: UUID)
    case reconnect(
        runID: UUID,
        providerSessionID: String,
        currency: AgentPersistentBindingTransitionToken
    )

    package var runID: UUID {
        switch self {
        case let .runAttempt(_, runID), let .reconnect(runID, _, _):
            runID
        }
    }

    package var allowsFreshStartRecovery: Bool {
        if case .runAttempt = self {
            return true
        }
        return false
    }

    package func isCurrent(
        activeRunOwnership: AgentRunOwnership?,
        runID: UUID?,
        providerSessionID: String?,
        bindingTransitionToken: AgentPersistentBindingTransitionToken,
        matchesCurrentRunAttempt: (AgentRunOwnership, UUID?) -> Bool
    ) -> Bool {
        switch self {
        case let .runAttempt(ownership, expectedRunID):
            matchesCurrentRunAttempt(ownership, expectedRunID)
        case let .reconnect(expectedRunID, expectedProviderSessionID, currency):
            bindingTransitionToken == currency
                && activeRunOwnership == nil
                && runID == expectedRunID
                && providerSessionID == expectedProviderSessionID
        }
    }
}

package extension AgentTabSession {
    func matchesClaudeNativeSessionIntent(_ intent: ClaudeNativeSessionIntent) -> Bool {
        intent.isCurrent(
            activeRunOwnership: activeRunOwnership,
            runID: runID,
            providerSessionID: providerSessionID,
            bindingTransitionToken: persistentBindingTransitionToken(),
            matchesCurrentRunAttempt: { isCurrentRunAttemptForCurrentBinding($0, expectedRunID: $1) }
        )
    }

    @discardableResult
    func applyProviderSessionIDIfNeeded(
        _ candidate: String?,
        scheduleSave: Bool = true
    ) -> Bool {
        guard let candidate = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !candidate.isEmpty,
              providerSessionID != candidate
        else {
            return false
        }
        providerSessionID = candidate
        providerCleanupHandle = ProviderConversationCleanupHandle.resolved(
            provider: selectedAgent.rawValue,
            explicit: nil,
            providerSessionID: candidate,
            codexConversationID: codexConversationID,
            codexRolloutPath: codexRolloutPath
        )
        guard scheduleSave else { return true }
        isDirty = true
        return true
    }

    func retireClaudeTrackedTurnIDs(_ retiredIDs: Set<UUID>) {
        claudeExpectedTurnIDs.subtract(retiredIDs)
        let protected = claudeSupersedingProtectedTurnIDs.intersection(retiredIDs)
        claudeSupersedingProtectedTurnIDs.subtract(retiredIDs)
        pendingSupersedingTurnCompletions = max(0, pendingSupersedingTurnCompletions - protected.count)
    }

    func resetClaudeRuntimeTransientState() {
        pendingSupersedingTurnCompletions = 0
        claudeSupersedingProtectedTurnIDs.removeAll()
        clearClaudeCooperativeSettlementHolds()
        clearClaudeReasoningStatus(clearDisplayedStatus: true)
        setRunningStatus(nil, source: nil)
    }
}

/// Runtime-owned per-tab Claude controller lifecycle, epoch, and resume-transfer state machine.
@MainActor
package final class ClaudeControllerLifecycleState {
    package var controllerLaunchSettingsByTabID: [UUID: ClaudeControllerLaunchSettings] = [:]
    private var controllerRetirementGenerationByTabID: [UUID: UUID] = [:]
    private var pendingResumeTransferTasksByTabID: [UUID: Task<NativeAgentRuntimeSessionRef, Never>] = [:]
    private var pendingResumeTransferGenerationByTabID: [UUID: UUID] = [:]
    private var pendingResumeTransferEpochByTabID: [UUID: UUID] = [:]
    private var claudeRuntimeEpochByTabID: [UUID: UUID] = [:]
    private var retiredResumeTransferTasksByTabID: [UUID: [Task<NativeAgentRuntimeSessionRef, Never>]] = [:]
    /// Exact retirements of withdrawn pending providers, retained until they finish so a later
    /// teardown-completed cancellation can still join them after the listener was detached.
    private var withdrawnProviderRetirementsByTabID: [UUID: [Task<NativeAgentRuntimeSessionRef, Never>]] = [:]

    package init() {}

    package func sessionOwnsClaudeController(
        _ controller: any NativeAgentRuntimeControlling,
        for session: AgentTabSession
    ) -> Bool {
        guard let currentController = session.claudeController else { return false }
        return ObjectIdentifier(currentController as AnyObject) == ObjectIdentifier(controller as AnyObject)
    }

    package func hasTurnInFlight(for session: AgentTabSession) async -> Bool {
        guard let controller = session.claudeController else { return false }
        return await controller.hasTurnInFlight
    }

    @discardableResult
    package func updateProviderSessionIDIfNeeded(
        _ candidate: String?,
        for session: AgentTabSession,
        scheduleSave: Bool = true,
        onSave: () -> Void
    ) -> Bool {
        guard session.applyProviderSessionIDIfNeeded(candidate, scheduleSave: scheduleSave) else {
            return false
        }
        guard scheduleSave else { return true }
        onSave()
        return true
    }

    package func currentClaudeRuntimeEpoch(for tabID: UUID) -> UUID {
        if let epoch = claudeRuntimeEpochByTabID[tabID] {
            return epoch
        }
        let epoch = UUID()
        claudeRuntimeEpochByTabID[tabID] = epoch
        return epoch
    }

    /// Rotates the session's Claude runtime context epoch. Resume transfers
    /// stamped with the previous epoch can no longer pass the write guard, so a
    /// late detached-controller teardown cannot stamp its old session reference
    /// onto the new provider context. In-memory only; never persisted.
    package func rotateClaudeRuntimeEpoch(for tabID: UUID) {
        claudeRuntimeEpochByTabID[tabID] = UUID()
    }

    package func beginControllerRetirement(for tabID: UUID) -> UUID {
        let generation = UUID()
        controllerRetirementGenerationByTabID[tabID] = generation
        return generation
    }

    package func isCurrentControllerRetirement(_ generation: UUID, for tabID: UUID) -> Bool {
        controllerRetirementGenerationByTabID[tabID] == generation
    }

    @discardableResult
    package func completeControllerRetirement(_ generation: UUID, for tabID: UUID) -> Bool {
        guard controllerRetirementGenerationByTabID[tabID] == generation else {
            return false
        }
        controllerRetirementGenerationByTabID.removeValue(forKey: tabID)
        return true
    }

    package func invalidateControllerRetirement(for tabID: UUID) {
        controllerRetirementGenerationByTabID.removeValue(forKey: tabID)
    }

    package func hasPendingResumeTransfer(for tabID: UUID) -> Bool {
        pendingResumeTransferTasksByTabID[tabID] != nil
            || retiredResumeTransferTasksByTabID[tabID]?.isEmpty == false
    }

    package func invalidatePendingResumeTransfer(for tabID: UUID) {
        if let task = pendingResumeTransferTasksByTabID[tabID] {
            retiredResumeTransferTasksByTabID[tabID, default: []].append(task)
        }
        pendingResumeTransferTasksByTabID.removeValue(forKey: tabID)
        pendingResumeTransferGenerationByTabID.removeValue(forKey: tabID)
        pendingResumeTransferEpochByTabID.removeValue(forKey: tabID)
    }

    @discardableResult
    package func beginResumeTransfer(
        for tabID: UUID,
        contextEpoch: UUID?,
        captureProviderSessionID: Bool = true,
        operation: @escaping @MainActor () async -> NativeAgentRuntimeSessionRef
    ) -> Task<NativeAgentRuntimeSessionRef, Never> {
        guard pendingResumeTransferTasksByTabID[tabID] == nil else {
            let task = Task {
                await operation()
            }
            retiredResumeTransferTasksByTabID[tabID, default: []].append(task)
            return task
        }
        let generation = UUID()
        pendingResumeTransferGenerationByTabID[tabID] = generation
        pendingResumeTransferEpochByTabID[tabID] = captureProviderSessionID ? contextEpoch : nil
        let task = Task {
            await operation()
        }
        pendingResumeTransferTasksByTabID[tabID] = task
        return task
    }

    package func awaitPendingResumeTransfer(
        for session: AgentTabSession,
        onSave: () -> Void
    ) async {
        let tabID = session.tabID
        let retiredTasks = retiredResumeTransferTasksByTabID.removeValue(forKey: tabID) ?? []
        for task in retiredTasks {
            _ = await task.value
        }

        guard let task = pendingResumeTransferTasksByTabID[tabID],
              let generation = pendingResumeTransferGenerationByTabID[tabID]
        else {
            return
        }
        let sessionRef = await task.value
        guard pendingResumeTransferGenerationByTabID[tabID] == generation else {
            // Invalidated mid-await (moved to retired by a provider identity
            // reset or context clear); drain the retired latch so
            // hasPendingResumeTransfer cannot wedge.
            retiredResumeTransferTasksByTabID.removeValue(forKey: tabID)
            return
        }
        let contextEpoch = pendingResumeTransferEpochByTabID.removeValue(forKey: tabID)
        pendingResumeTransferTasksByTabID.removeValue(forKey: tabID)
        pendingResumeTransferGenerationByTabID.removeValue(forKey: tabID)
        // A transfer that outlives its provider context (forced switch whose
        // stop outlasted the managed-stop deadline, same-family switch such as
        // Claude → Claude-compatible, or a switch-back) must not write a Claude
        // session reference — or a destination-stamped cleanup handle — onto
        // the new provider context. The latch is already cleared above, so this
        // cannot wedge hasPendingResumeTransfer.
        guard session.selectedAgent.usesClaudeNativeRuntime,
              let contextEpoch,
              contextEpoch == claudeRuntimeEpochByTabID[tabID]
        else {
            retiredResumeTransferTasksByTabID.removeValue(forKey: tabID)
            return
        }
        updateProviderSessionIDIfNeeded(
            sessionRef.sessionID,
            for: session,
            onSave: onSave
        )
    }

    package func retainWithdrawnProviderRetirement(
        _ retirement: Task<NativeAgentRuntimeSessionRef, Never>,
        tabID: UUID
    ) {
        withdrawnProviderRetirementsByTabID[tabID, default: []].append(retirement)
        Task { [weak self] in
            _ = await retirement.value
            guard let self else { return }
            withdrawnProviderRetirementsByTabID[tabID]?.removeAll { $0 == retirement }
            if withdrawnProviderRetirementsByTabID[tabID]?.isEmpty == true {
                withdrawnProviderRetirementsByTabID[tabID] = nil
            }
        }
    }

    package func withdrawnProviderRetirements(
        for tabID: UUID
    ) -> [Task<NativeAgentRuntimeSessionRef, Never>] {
        withdrawnProviderRetirementsByTabID[tabID] ?? []
    }

    package func cancelAndClearAll() {
        controllerLaunchSettingsByTabID.removeAll()
        controllerRetirementGenerationByTabID.removeAll()
        let resumeTransferTasks = Array(pendingResumeTransferTasksByTabID.values)
            + retiredResumeTransferTasksByTabID.values.flatMap(\.self)
        resumeTransferTasks.forEach { $0.cancel() }
        pendingResumeTransferTasksByTabID.removeAll()
        pendingResumeTransferGenerationByTabID.removeAll()
        pendingResumeTransferEpochByTabID.removeAll()
        claudeRuntimeEpochByTabID.removeAll()
        retiredResumeTransferTasksByTabID.removeAll()
    }

    package func discardTabState(for tabID: UUID) {
        controllerLaunchSettingsByTabID.removeValue(forKey: tabID)
        controllerRetirementGenerationByTabID.removeValue(forKey: tabID)
        pendingResumeTransferTasksByTabID.removeValue(forKey: tabID)?.cancel()
        pendingResumeTransferGenerationByTabID.removeValue(forKey: tabID)
        pendingResumeTransferEpochByTabID.removeValue(forKey: tabID)
        let retiredTasks = retiredResumeTransferTasksByTabID.removeValue(forKey: tabID) ?? []
        retiredTasks.forEach { $0.cancel() }
        claudeRuntimeEpochByTabID.removeValue(forKey: tabID)
    }
}
