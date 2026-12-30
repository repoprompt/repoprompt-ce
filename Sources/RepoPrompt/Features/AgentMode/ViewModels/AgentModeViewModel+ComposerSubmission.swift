import Foundation
import RepoPromptAgentRuntime

@MainActor
extension AgentModeViewModel {
    func enqueuePresentedComposerInput(
        _ attempt: AgentComposerSubmitAttempt, text: String, active: Bool, presentationStore: AgentComposerUIStore
    ) -> AgentComposerActions.Submission {
        switch claimComposerSubmitForImmediatePresentation(attempt, requireActiveTabOwnership: active, presentationStore: presentationStore) {
        case let .claimed(claim):
            .accepted(claim.scope.retainMessageEffect(for: claim.sourceSession) { [self] in
                defer {
                    if presentationStore !== ui.composer { presentationStore.pendingSubmissions[claim.attempt.id] = nil }
                }
                return await executePresentedComposerSubmitAttempt(
                    text: text, claim: claim,
                    createAndActivateSessionTab: (active || foregroundDraftCarriersByAttemptID[claim.receipt.attemptID] != nil) ? nil : { nil }
                )
            })
        case let .rejected(rejection):
            .rejected(rejection)
        }
    }

    /// Local UI handoff, distinct from eventual provider dispatch. The existing claim remains
    /// the only admission authority; the pending row is merely its visible projection.
    func claimComposerSubmitForImmediatePresentation(
        _ attempt: AgentComposerSubmitAttempt, requireActiveTabOwnership: Bool = true,
        presentationStore: AgentComposerUIStore? = nil
    ) -> AgentComposerSubmitClaimResult {
        let result = claimComposerSubmitAttempt(
            attempt, requireActiveTabOwnership: requireActiveTabOwnership, awaitsExecutor: true,
            adoptsLocalReprompt: true
        )
        guard case let .claimed(claim) = result else { return result }
        let submittedRepromptDraft = repromptUIStore.submittedDraftSnapshot(tabID: attempt.sourceTabID)
        ui.composer.pendingSubmissions[attempt.id] = .init(
            id: attempt.id,
            sourceTabID: attempt.sourceTabID,
            destinationTabID: attempt.sourceTabID,
            text: attempt.rawDraftSnapshot,
            repromptDraft: submittedRepromptDraft,
            originalDraft: repromptDispatchOriginals[attempt.id]
        )
        if let presentationStore, presentationStore !== ui.composer { presentationStore.pendingSubmissions[attempt.id] = ui.composer.pendingSubmissions[attempt.id] }
        // Move recovery ownership into the pending send, rather than discarding it.
        repromptUIStore.clearSubmittedDraft(submittedRepromptDraft)
        // claim captured the exact original before this clear. Any later typing is a new draft.
        claim.scope.submissions.captureSubmittedDraft(claim)
        return result
    }

    func movePendingComposerSubmission(_ claim: AgentComposerSubmitClaim, to tabID: UUID) {
        guard var pending = ui.composer.pendingSubmissions[claim.attempt.id], pending.destinationTabID != tabID else { return }
        pending.destinationTabID = tabID
        ui.composer.pendingSubmissions[pending.id] = pending
    }

    func cancelPresentedComposerSubmission(id: UUID) async {
        guard let sourceTabID = withdrawPresentedComposerSubmission(id: id, explicitCancellation: true) else { return }
        await cancelFreshTaskRouting(tabID: sourceTabID)
    }

    /// A departing presenter relinquishes only its unpublished local submissions. An admitted
    /// attempt and programmatic submissions do not belong to the presenter's pending rows.
    func withdrawUnpublishedComposerSubmissionsForPresentationLoss() {
        for id in Array(ui.composer.pendingSubmissions.keys) {
            _ = withdrawPresentedComposerSubmission(id: id, explicitCancellation: false)
        }
    }

    private func withdrawPresentedComposerSubmission(id: UUID, explicitCancellation: Bool) -> UUID? {
        guard let pending = ui.composer.pendingSubmissions[id],
              let session = sessions[pending.sourceTabID],
              let attempt = session.activeComposerSubmitAttempt, attempt.id == id,
              let claim = composerSubmitRuntime.cleanupClaim(attempt: attempt, session: session) else { return nil }
        // The original draft can acquire its own writer during the first save.
        // The cleanup claim retains that receipt even after the tab stops being a draft.
        if !explicitCancellation, claim.canonicalHost != nil,
           claim.cancellation.sourceWriterIdentity != nil || claim.sourceSession.isUnsentForegroundComposer
        {
            return nil
        }
        // This receipt restores the draft while an entered producer still owes its own finalizer.
        let withdrawn = if explicitCancellation {
            claim.cancellation.withdraw(on: session) || claim.cancellation.cancelPresentedInput(on: session)
        } else {
            claim.cancellation.withdrawForPresentationDeparture(on: session)
        }
        guard withdrawn else { return nil }
        finishWithdrawnComposerSubmission(session: session, attemptID: id)
        return pending.sourceTabID
    }

    /// Always finish a UI handoff even if the asynchronous execution rejects a stale claim.
    /// The restoration ledger composes rejected text above newer typing, including on inactive tabs.
    func executePresentedComposerSubmitAttempt(
        text: String, claim: AgentComposerSubmitClaim, createAndActivateSessionTab: (() async -> UUID?)? = nil
    ) async -> UserTurnSubmissionResult {
        let result = await executeComposerSubmitAttempt(
            text: text, claim: claim, createAndActivateSessionTab: createAndActivateSessionTab
        )
        if case let .blocked(message) = result {
            claim.cancellation.restoreOwedDraftIfNeeded(message: message)
        }
        finishPresentedComposerSubmitAttempt(claim, result: result)
        return result
    }

    /// Idempotent cleanup also covers cancellation before the asynchronous executor starts.
    func clearRepromptSubmissionState(claimID: UUID) {
        autoWorkflowJudgments.removeValue(forKey: claimID)?.cancel()
        repromptSpeculations.removeValue(forKey: claimID)?.cancel(runtime: modelRouterRuntime)
        repromptAudits[claimID] = nil
        repromptDispatchTexts[claimID] = nil
        repromptDispatchOriginals[claimID] = nil
    }

    func finishWithdrawnComposerSubmission(session: AgentTabSession, attemptID: UUID) {
        foregroundDraftCarriersByAttemptID.removeValue(forKey: attemptID)
        guard let pending = ui.composer.pendingSubmissions[attemptID],
              pending.sourceTabID == session.tabID else { return }
        ui.composer.pendingSubmissions[attemptID] = nil
        restorePendingComposerRepromptMetadata(pending, message: "Send cancelled. Your draft was restored.")
        clearRepromptSubmissionState(claimID: attemptID)
    }

    private func restorePendingComposerRepromptMetadata(_ pending: AgentComposerPendingSubmission, message: String) {
        repromptUIStore.restoreCancelledDraft(
            pending.repromptDraft.cancelledDraft, tabID: pending.sourceTabID,
            currentDraft: draftRuntime.text(for: pending.sourceTabID)
        )
        if repromptUIStore.recoveries[pending.sourceTabID] == nil {
            if let original = pending.originalDraft, pending.text != original {
                repromptUIStore.recover(
                    tabID: pending.sourceTabID, text: pending.text, originalDraft: original,
                    reason: message, currentDraft: draftRuntime.text(for: pending.sourceTabID), requiresDecision: true
                )
            } else {
                repromptUIStore.recoveries[pending.sourceTabID] = pending.repromptDraft.recovery
            }
        }
    }

    func finishPresentedComposerSubmitAttempt(_ claim: AgentComposerSubmitClaim, result: UserTurnSubmissionResult) {
        guard let pending = ui.composer.pendingSubmissions.removeValue(forKey: claim.attempt.id) else { return }
        if case let .blocked(message) = result,
           sessions[claim.attempt.sourceTabID] === claim.sourceSession
        {
            restorePendingComposerRepromptMetadata(pending, message: message)
        }
        if case .blocked = result { clearRepromptSubmissionState(claimID: claim.attempt.id) }
        // The executor owns release. UI cleanup is not evidence of producer completion.
    }
}
