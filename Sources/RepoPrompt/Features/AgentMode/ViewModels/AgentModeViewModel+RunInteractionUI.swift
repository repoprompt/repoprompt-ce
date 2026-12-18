import Foundation

@MainActor
extension AgentModeViewModel {
    func makeRunInteractionUISnapshot() -> AgentRunInteractionUISnapshot {
        let tabID = currentTabID
        let session = activeSession
        return AgentRunInteractionUISnapshot(
            currentTabID: tabID,
            runState: runState,
            runningStatusText: runningStatusText,
            activeAgentRunStartedAt: activeAgentRunStartedAt,
            waitingPrompt: waitingPrompt,
            pendingAskUser: pendingAskUser(for: tabID),
            pendingUserInputRequest: pendingUserInputRequest(for: tabID),
            pendingApproval: pendingApproval(for: tabID),
            pendingCodexHookReview: pendingCodexHookReview(for: tabID),
            pendingPermissionsRequest: pendingPermissionsRequest(for: tabID),
            pendingMCPElicitationRequest: pendingMCPElicitationRequest(for: tabID),
            pendingApplyEditsReview: pendingApplyEditsReview(for: tabID),
            pendingWorktreeMergeReview: pendingWorktreeMergeReview(for: tabID),
            activeWorktreeMergeConflict: activeWorktreeMergeConflictOperation(for: tabID),
            activeRunID: session?.runID,
            activeAgentSessionID: session?.activeAgentSessionID,
            activeRunAttemptID: session?.activeRunAttemptID,
            latestUserSequenceIndex: session?.items.last(where: { $0.kind == .user })?.sequenceIndex,
            canForkCurrentSession: canForkCurrentSession,
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw,
            selectedReasoningEffortRaw: selectedReasoningEffortRaw
        )
    }

    /// Activation can precede UI hydration, so use the live interaction rather than a cached card.
    func pendingQuestionFocusKey(tabID: UUID) -> String? {
        let snapshot = makeRunInteractionUISnapshot()
        return snapshot.currentTabID == tabID ? snapshot.pendingQuestionFocusKey : nil
    }

    func syncRunInteractionUIState() {
        #if DEBUG
            test_syncRunInteractionCallCount += 1
        #endif
        ui.runInteraction.update(makeRunInteractionUISnapshot())
    }
}
